import Foundation
import Network

/// 远程存储 —— 复刻 Android RemoteStore.java + RemoteTransfer.java。
/// 配置保存在 KeyValueStore（key = remote-servers，JSON 数组字符串，≤12 条，smb/webdav/ftp），
/// 列表返回 publicView（不含明文密码）。
/// v1 能力边界：
/// - remote-test：TCP 连通测速（NWConnection），所有类型可用；
/// - link-diagnose：backend 探测 + local/stream 占位（iOS 无本地代理）；
/// - remote-transfer-*：串行队列，仅 WebDAV 上传（URLSession PUT + MKCOL + HEAD 校验），
///   SMB / FTP 直传与下载任务联动（payloadProvider 钩子）待接入。
final class RemoteStorageService {
    /// 下载服务（他人域）接入点：taskId → {title, dirName, bytes, files:[{name, path}]}。
    static var payloadProvider: ((String) -> [String: Any]?)?

    static let serversKey = "remote-servers"
    static let transfersKey = "remote-transfers"
    private static let maxServers = 12
    private static let typeNameMap = ["smb": "Samba", "webdav": "WebDAV", "ftp": "FTP"]

    private weak var bridge: BridgeCenter?
    private let store = KeyValueStore.shared
    private let fm = FileManager.default

    /// 串行执行泵：AsyncStream 逐个消费 job（局域网带宽有限，上传互相排队，与 Android 一致）。
    /// job 跑在 Swift 协作线程池上，不再用 DispatchQueue + semaphore.wait 阻塞占死线程。
    private let transferPump = SerialJobPump()
    private let lock = NSLock()
    private var jobs: [TransferJob] = []
    private var loadedJobs = false

    init(bridge: BridgeCenter) {
        self.bridge = bridge
    }

    // MARK: - DispatchHub 动作

    func list() async throws -> Any? {
        return Self.storedServers().map { publicView($0) }
    }

    func save(_ args: [String: Any]) async throws -> Any? {
        guard let input = args["server"] as? [String: Any] else {
            throw BridgeError("缺少服务器配置")
        }
        var normalized = try normalizeServer(input)
        var servers = Self.storedServers()
        let id = normalized["id"] as? String ?? ""
        var replaced = false
        for (index, existing) in servers.enumerated() where (existing["id"] as? String) == id {
            // 编辑时密码留空 = 沿用旧密码（界面只拿得到 hasPass）。
            if ((normalized["pass"] as? String) ?? "").isEmpty {
                normalized["pass"] = (existing["pass"] as? String) ?? ""
            }
            servers[index] = normalized
            replaced = true
            break
        }
        if !replaced {
            if servers.count >= Self.maxServers {
                throw BridgeError("最多保存 \(Self.maxServers) 个存储")
            }
            servers.append(normalized)
        }
        Self.saveServers(servers)
        // Android 保存后会触发设备重上报（storages.syncDevice）；iOS v1 无跨服务互访，
        // 由 DeviceLinkService 下一次心跳时整体带上。
        return publicView(normalized)
    }

    func delete(_ args: [String: Any]) async throws -> Any? {
        let id = args["id"] as? String ?? ""
        var servers = Self.storedServers()
        let before = servers.count
        servers.removeAll { ($0["id"] as? String) == id }
        guard servers.count != before else { throw BridgeError("存储不存在") }
        Self.saveServers(servers)
        // 删除服务器时同步清理 Keychain 里的密码条目（SecItemDelete）。
        KeychainStore.delete(Self.passAccount(id))
        return ["ok": true]
    }

    func test(_ args: [String: Any]) async throws -> Any? {
        guard var input = args["server"] as? [String: Any] else {
            throw BridgeError("缺少服务器配置")
        }
        // withSecret：密码留空时按 id 补全。
        if ((input["pass"] as? String) ?? "").isEmpty, let id = input["id"] as? String {
            if let existing = Self.storedServers().first(where: { ($0["id"] as? String) == id }) {
                input["pass"] = existing["pass"] as? String ?? ""
            }
        }
        let normalized = try normalizeServer(input)
        let host = normalized["host"] as? String ?? ""
        let port = Self.asInt(normalized["port"]) ?? 0
        let ms = try await tcpPing(host: host, port: UInt16(clamping: port), timeout: 5)
        return ["ok": true, "ms": Int(ms), "address": describe(normalized)]
    }

    /// link-diagnose：{vid, base, items:[{group,name,ok,ms,detail}], at}。
    /// iOS v1：backend 探测 /api/health；local/stream 无本地代理，占位说明。
    func linkDiagnose(_ args: [String: Any]) async throws -> Any? {
        let vid = args["vid"] as? String ?? ""
        let base = (store.string("server-base") ?? "").trimmingCharacters(in: .whitespaces)
        var items: [[String: Any]] = [
            Self.diagnoseRow("local", "本地取址", false, 0, "iOS 端无本地代理，暂不支持"),
            Self.diagnoseRow("stream", "视频流直连", false, 0, "iOS 端无本地代理，暂不支持"),
        ]
        if base.isEmpty {
            items.append(Self.diagnoseRow("backend", "NAS 后端", false, 0, "未配置服务器地址"))
        } else {
            let healthPath = base.hasSuffix("/") ? base + "api/health" : base + "/api/health"
            if let url = URL(string: healthPath) {
                let started = Date()
                var ok = false
                var detail = ""
                do {
                    var request = URLRequest(url: url)
                    request.timeoutInterval = 10
                    let (_, response) = try await URLSession.shared.data(for: request)
                    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                    ok = (200..<300).contains(code)
                    detail = ok ? "HTTP \(code)" : "HTTP \(code)"
                } catch {
                    detail = error.localizedDescription
                }
                let ms = Int(Date().timeIntervalSince(started) * 1000)
                items.append(Self.diagnoseRow("backend", "NAS 后端", ok, ms, detail))
            } else {
                items.append(Self.diagnoseRow("backend", "NAS 后端", false, 0, "服务器地址非法"))
            }
        }
        return [
            "vid": vid,
            "base": base,
            "items": items,
            "at": Int(Date().timeIntervalSince1970 * 1000),
        ]
    }

    // MARK: - 传输（remote-transfer-*）

    func transferStart(_ args: [String: Any]) async throws -> Any? {
        let taskId = args["taskId"] as? String ?? ""
        let remoteId = args["remoteId"] as? String ?? ""
        guard !taskId.isEmpty else { throw BridgeError("下载任务不存在") }
        guard let server = Self.storedServers().first(where: { ($0["id"] as? String) == remoteId }) else {
            throw BridgeError("远程服务器配置不存在，请到设置里重新添加")
        }
        guard let payload = Self.payloadProvider?(taskId) else {
            throw BridgeError("下载任务不存在或下载服务未接入")
        }
        loadJobsIfNeeded()

        lock.lock()
        defer { lock.unlock() }
        // 同任务同服务器在跑 → 复用；终态 → 替换（列表不堆历史）。
        for (index, existing) in jobs.enumerated()
        where existing.taskId == taskId && existing.remoteId == remoteId {
            if existing.status == "queued" || existing.status == "running" {
                return existing.snapshot()
            }
            jobs.remove(at: index)
            break
        }
        let job = TransferJob(
            id: Self.randomId(12), taskId: taskId, remoteId: remoteId)
        job.serverName = server["name"] as? String ?? ""
        job.title = payload["title"] as? String ?? ""
        job.dirName = payload["dirName"] as? String ?? ""
        job.files = (payload["files"] as? [[String: Any]]) ?? []
        job.total = job.files.count
        job.totalBytes = Int64(Self.asInt(payload["bytes"]) ?? 0)
        job.detail = "排队中"
        jobs.insert(job, at: 0)
        trimJobs()
        persistJobs()
        let snapshot = job.snapshot()
        transferPump.enqueue { [weak self] in
            await self?.run(job, server: server)
        }
        return snapshot
    }

    func transferList() async throws -> Any? {
        loadJobsIfNeeded()
        lock.lock()
        defer { lock.unlock() }
        return jobs.map { $0.snapshot() }
    }

    func transferCancel(_ args: [String: Any]) async throws -> Any? {
        let id = args["id"] as? String ?? ""
        loadJobsIfNeeded()
        lock.lock()
        defer { lock.unlock() }
        for job in jobs where job.id == id {
            if job.status == "queued" || job.status == "running" {
                job.canceled = true
                job.status = "canceled"
                job.detail = "已取消"
                job.error = "已取消"
                persistJobs()
            }
        }
        return nil
    }

    // MARK: - 传输执行（串行泵逐个消费）

    /// async/await 版：job 在协作线程池执行，不再 semaphore.wait 阻塞串行队列线程。
    private func run(_ job: TransferJob, server: [String: Any]) async {
        let type = server["type"] as? String ?? ""
        if type != "webdav" {
            let name = Self.typeNameMap[type] ?? type
            fail(job, "\(name) 上传 iOS 端暂未支持（当前仅支持 WebDAV）")
            return
        }
        job.setStatus("running", detail: "连接服务器…")
        persistJobs()
        do {
            try await webdavUpload(job: job, server: server)
        } catch {
            if !job.canceled {
                fail(job, "WebDAV 上传失败：\(error.localizedDescription)")
            }
        }
    }

    private func webdavUpload(job: TransferJob, server: [String: Any]) async throws {
        let dir = Self.sanitize(job.dirName.isEmpty ? job.title : job.dirName, fallback: "download")
        let base = try webdavBaseURL(server)
        var headers: [String: String] = [:]
        if let user = server["user"] as? String, !user.isEmpty {
            let pass = server["pass"] as? String ?? ""
            let raw = "\(user):\(pass)".data(using: .utf8)?.base64EncodedString() ?? ""
            headers["Authorization"] = "Basic \(raw)"
        }
        // 目标路径 = 配置 path + 剧名目录，逐级 MKCOL（已存在回 405，忽略）。
        let pathSegments = ((server["path"] as? String) ?? "").split(separator: "/").map(String.init)
        let allSegments = pathSegments + [dir]
        var cumulative: [String] = []
        for segment in allSegments {
            cumulative.append(segment)
            let url = try Self.joinURL(base, segments: cumulative, trailingSlash: true)
            var mkcol = URLRequest(url: url)
            mkcol.httpMethod = "MKCOL"
            for (key, value) in headers { mkcol.setValue(value, forHTTPHeaderField: key) }
            mkcol.timeoutInterval = 15
            _ = try? await URLSession.shared.data(for: mkcol)
        }

        job.detail = "准备上传 \(job.total) 个文件"
        job.touch(persist: persistJobs)

        var unverified = 0
        let cleanup = server["cleanup"] as? Bool ?? true
        for (index, item) in job.files.enumerated() {
            if job.canceled { return }
            let filePath = item["path"] as? String ?? ""
            let name = item["name"] as? String ?? (filePath as NSString).lastPathComponent
            let fileURL = URL(fileURLWithPath: filePath)
            let size = (try? fm.attributesOfItem(atPath: filePath)[.size] as? Int) ?? 0
            if !fm.fileExists(atPath: filePath) || size == 0 {
                job.setDone(index + 1)
                continue
            }
            job.detail = "上传 \(name)（\(index + 1)/\(job.total)）"
            job.touch(persist: persistJobs)

            let target = try Self.joinURL(base, segments: allSegments + [name])
            var put = URLRequest(url: target)
            put.httpMethod = "PUT"
            for (key, value) in headers { put.setValue(value, forHTTPHeaderField: key) }
            put.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            put.timeoutInterval = 3600
            let (_, response) = try await URLSession.shared.upload(for: put, fromFile: fileURL)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                throw BridgeError("上传失败（HTTP \(code)）：\(name)")
            }
            // 传完立刻量一次远端大小：对不上说明传残了，这种绝不能删本地。
            // HEAD 校验失败（remote 保持 -1，拿不到远端大小）同样计入 unverified，
            // 与「远端大小和本地对不上」走同一路径——宁可保留本地也不误删。
            var remote: Int = -1
            if var head = URLRequest(url: target) as URLRequest? {
                head.httpMethod = "HEAD"
                head.timeoutInterval = 15
                for (key, value) in headers { head.setValue(value, forHTTPHeaderField: key) }
                if let (_, headResponse) = try? await URLSession.shared.data(for: head),
                   let http = headResponse as? HTTPURLResponse {
                    let length = Int(http.expectedContentLength)
                    if length >= 0 { remote = length }
                }
            }
            if remote != size { unverified += 1 }
            job.bytes += Int64(size)
            job.setDone(index + 1)
        }
        if job.canceled { return }

        job.setStatus("done", detail: "已传到 \(job.serverName) / \(dir)")
        job.bytes = max(job.bytes, job.totalBytes)
        persistJobs()
        if cleanup { cleanupLocal(job, unverified: unverified) }
    }

    /// 传完清本地：有大小对不上的、或同剧还有别的服务器在排队 → 保留本地。
    private func cleanupLocal(_ job: TransferJob, unverified: Int) {
        if unverified > 0 {
            job.detail = (job.detail ?? "") + "（有 \(unverified) 个文件大小对不上，本地已保留）"
            persistJobs()
            return
        }
        lock.lock()
        let hasPending = jobs.contains { other in
            other.id != job.id && other.taskId == job.taskId
                && (other.status == "queued" || other.status == "running")
        }
        lock.unlock()
        if hasPending {
            job.detail = (job.detail ?? "") + "（还有别的服务器在排队，本地先留着）"
            persistJobs()
            return
        }
        for item in job.files {
            if let path = item["path"] as? String { try? fm.removeItem(atPath: path) }
        }
        job.detail = (job.detail ?? "") + "，本地已清理"
        // Android 此处会连下载任务记录一起删（DownloadManager.delete）；
        // iOS v1 下载任务记录属 DownloadService 域，只清文件、保留传输完成记录。
        persistJobs()
    }

    private func fail(_ job: TransferJob, _ message: String) {
        job.canceled = false
        job.status = "failed"
        job.error = message
        job.detail = "传输失败"
        persistJobs()
    }

    // MARK: - Job 模型

    final class TransferJob {
        let id: String
        let taskId: String
        let remoteId: String
        var serverName = ""
        var title = ""
        var dirName = ""
        var status = "queued"   // queued | running | done | failed | canceled
        var detail = ""
        var error = ""
        var total = 0
        var done = 0
        var bytes: Int64 = 0
        var totalBytes: Int64 = 0
        let createdAt: Int = Int(Date().timeIntervalSince1970 * 1000)
        var canceled = false
        var files: [[String: Any]] = []

        init(id: String, taskId: String, remoteId: String) {
            self.id = id
            self.taskId = taskId
            self.remoteId = remoteId
        }

        func setStatus(_ value: String, detail text: String) {
            status = value
            detail = text
        }

        func setDone(_ count: Int) { done = count }

        func touch(persist: () -> Void) { persist() }

        var percent: Int {
            if totalBytes > 0 { return Int(max(0, min(100, bytes * 100 / totalBytes))) }
            if total > 0 { return max(0, min(100, done * 100 / total)) }
            return 0
        }

        func snapshot() -> [String: Any] {
            [
                "id": id, "taskId": taskId, "remoteId": remoteId,
                "serverName": serverName, "title": title, "dirName": dirName,
                "status": status, "detail": detail, "error": error,
                "total": total, "done": done,
                "bytes": Int(bytes), "totalBytes": Int(totalBytes), "percent": percent,
                "createdAt": createdAt, "files": files,
            ]
        }

        static func fromSnapshot(_ obj: [String: Any]) -> TransferJob {
            let job = TransferJob(
                id: obj["id"] as? String ?? Self.randomIdFallback,
                taskId: obj["taskId"] as? String ?? "",
                remoteId: obj["remoteId"] as? String ?? "")
            job.serverName = obj["serverName"] as? String ?? ""
            job.title = obj["title"] as? String ?? ""
            job.dirName = obj["dirName"] as? String ?? ""
            job.status = obj["status"] as? String ?? "failed"
            job.detail = obj["detail"] as? String ?? ""
            job.error = obj["error"] as? String ?? (job.status == "queued" || job.status == "running" ? "应用重启，任务中断" : "")
            if job.status == "queued" || job.status == "running" {
                job.status = "failed"
                job.error = "应用重启，任务中断"
                job.detail = "传输失败"
            }
            job.total = RemoteStorageService.asInt(obj["total"]) ?? 0
            job.done = RemoteStorageService.asInt(obj["done"]) ?? 0
            job.bytes = Int64(RemoteStorageService.asInt(obj["bytes"]) ?? 0)
            job.totalBytes = Int64(RemoteStorageService.asInt(obj["totalBytes"]) ?? 0)
            job.files = (obj["files"] as? [[String: Any]]) ?? []
            return job
        }

        private static var randomIdFallback: String {
            RemoteStorageService.randomId(12)
        }
    }

    // MARK: - Job 持久化

    private func loadJobsIfNeeded() {
        lock.lock()
        defer { lock.unlock() }
        guard !loadedJobs else { return }
        loadedJobs = true
        guard let text = store.string(Self.transfersKey),
              let data = text.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        jobs = array.map { TransferJob.fromSnapshot($0) }
    }

    private func persistJobs() {
        lock.lock()
        defer { lock.unlock() }
        persistJobsLocked()
    }

    private func persistJobsLocked() {
        let snapshots = jobs.map { $0.snapshot() }
        if let data = try? JSONSerialization.data(withJSONObject: snapshots),
           let text = String(data: data, encoding: .utf8) {
            store.set(text, for: Self.transfersKey)
        }
    }

    private func trimJobs() {
        while jobs.count > 40 {
            jobs.removeLast()
        }
    }

    // MARK: - 服务器配置（本地存储；密码走 Keychain，UserDefaults 只留非敏感字段）

    /// Keychain account：远程存储密码（kSecClassGenericPassword / com.veyra.ios）。
    static func passAccount(_ id: String) -> String { "remote-pass.\(id)" }

    static func storedServers() -> [[String: Any]] {
        guard let text = KeyValueStore.shared.string(serversKey),
              let data = text.data(using: .utf8),
              var array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        var migrated = false
        for (index, server) in array.enumerated() {
            let id = (server["id"] as? String) ?? ""
            let account = passAccount(id)
            if let legacy = server["pass"] as? String, !legacy.isEmpty {
                // 旧版本密码明文存 UserDefaults（remote-servers 的 pass 字段）：
                // 迁移时保留 array 内的明文，由下方 saveServers 统一写入 Keychain 并
                // 脱敏落盘（此处不能先置空——saveServers 对空 pass 会删 Keychain 条目）。
                KeychainStore.write(legacy, account: account)
                migrated = true
            } else {
                array[index]["pass"] = KeychainStore.read(account) ?? ""
            }
        }
        if migrated { saveServers(array) }
        return array
    }

    static func saveServers(_ servers: [[String: Any]]) {
        // 密码写入 Keychain，UserDefaults 里的 remote-servers JSON 只留空 pass 占位
        //（桥协议字段名不变，publicView 的 hasPass 由读取侧注入 pass 后计算）。
        var sanitized: [[String: Any]] = []
        for var server in servers {
            let id = (server["id"] as? String) ?? ""
            let pass = (server["pass"] as? String) ?? ""
            let account = passAccount(id)
            if pass.isEmpty {
                KeychainStore.delete(account)
            } else {
                KeychainStore.write(pass, account: account)
            }
            server["pass"] = ""
            sanitized.append(server)
        }
        if let data = try? JSONSerialization.data(withJSONObject: sanitized),
           let text = String(data: data, encoding: .utf8) {
            KeyValueStore.shared.set(text, for: serversKey)
        }
    }

    private func normalizeServer(_ input: [String: Any]) throws -> [String: Any] {
        let type = (input["type"] as? String ?? "").lowercased()
        guard ["smb", "webdav", "ftp"].contains(type) else {
            throw BridgeError("存储类型必须是 smb / webdav / ftp")
        }
        let host = Self.cleanHost(input["host"] as? String ?? "")
        guard !host.isEmpty else { throw BridgeError("缺少主机地址") }
        let secure = input["secure"] as? Bool ?? false
        let share = (input["share"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        if type == "smb", share.isEmpty { throw BridgeError("Samba 存储必须填写共享名") }
        let defaultPort: Int
        switch type {
        case "smb": defaultPort = 445
        case "ftp": defaultPort = secure ? 990 : 21
        default: defaultPort = secure ? 443 : 80
        }
        var port = Self.asInt(input["port"]) ?? 0
        if port <= 0 { port = defaultPort }
        var path = (input["path"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        while path.hasPrefix("/") { path = String(path.dropFirst()) }
        while path.hasSuffix("/") { path = String(path.dropLast()) }
        let user = input["user"] as? String ?? ""
        let pass = input["pass"] as? String ?? ""
        var name = (input["name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        if name.isEmpty {
            name = type == "smb" && !share.isEmpty ? "\(host)/\(share)" : host
            if name.count > 40 { name = String(name.prefix(40)) }
        }
        var id = input["id"] as? String ?? ""
        if id.isEmpty { id = "r" + Self.randomId(11) }
        return [
            "id": id, "name": name, "type": type,
            "host": host, "port": port, "share": share, "path": path,
            "user": user, "pass": pass, "secure": secure,
            "cleanup": (input["cleanup"] as? Bool ?? true),
        ]
    }

    /// 列表视图：不含明文密码。
    private func publicView(_ server: [String: Any]) -> [String: Any] {
        let type = server["type"] as? String ?? ""
        let secure = server["secure"] as? Bool ?? false
        return [
            "id": server["id"] ?? "",
            "name": server["name"] ?? "",
            "type": type,
            "host": server["host"] ?? "",
            "port": Self.asInt(server["port"]) ?? 0,
            "share": server["share"] ?? "",
            "path": server["path"] ?? "",
            "user": server["user"] ?? "",
            "secure": secure,
            "insecure": !secure,
            "cleanup": server["cleanup"] as? Bool ?? true,
            "hasPass": !((server["pass"] as? String) ?? "").isEmpty,
            "address": describe(server),
            "typeName": Self.typeNameMap[type] ?? type,
        ]
    }

    private func describe(_ server: [String: Any]) -> String {
        let type = server["type"] as? String ?? ""
        let host = server["host"] as? String ?? ""
        let port = Self.asInt(server["port"]) ?? 0
        let share = server["share"] as? String ?? ""
        let path = server["path"] as? String ?? ""
        let secure = server["secure"] as? Bool ?? false
        if type == "smb" {
            var out = "smb://\(host)"
            if !share.isEmpty { out += "/\(share)" }
            if !path.isEmpty { out += "/\(path)" }
            return out
        }
        let scheme = (type == "webdav" ? "http" : "ftp") + (secure ? "s" : "")
        let defaultPort: Int
        switch type {
        case "ftp": defaultPort = secure ? 990 : 21
        default: defaultPort = secure ? 443 : 80
        }
        let portText = port > 0 && port != defaultPort ? ":\(port)" : ""
        return "\(scheme)://\(host)\(portText)" + (path.isEmpty ? "" : "/\(path)")
    }

    /// 剥 scheme / 尾斜杠；host:port 形式拆出端口。
    static func cleanHost(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let schemeRange = value.range(of: "^[a-zA-Z][a-zA-Z0-9+.-]*://", options: .regularExpression) {
            value = String(value[schemeRange.upperBound...])
        }
        while value.hasSuffix("/") { value = String(value.dropLast()) }
        return value
    }

    // MARK: - WebDAV URL 组装

    private func webdavBaseURL(_ server: [String: Any]) throws -> URL {
        let host = server["host"] as? String ?? ""
        let secure = server["secure"] as? Bool ?? false
        let port = Self.asInt(server["port"]) ?? 0
        let scheme = secure ? "https" : "http"
        let portText = port > 0 ? ":\(port)" : ""
        guard let url = URL(string: "\(scheme)://\(host)\(portText)") else {
            throw BridgeError("服务器地址非法")
        }
        return url
    }

    private static func joinURL(_ base: URL, segments: [String], trailingSlash: Bool = false) throws -> URL {
        var url = base
        for segment in segments {
            let escaped = segment.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? segment
            url.appendPathComponent(escaped)
        }
        if trailingSlash {
            guard let text = URL(string: url.absoluteString + "/") else { throw BridgeError("路径非法") }
            return text
        }
        return url
    }

    /// 目录名消毒：去掉路径分隔符与 Windows 保留字符。
    static func sanitize(_ text: String, fallback: String) -> String {
        let cleaned = text
            .replacingOccurrences(of: "/", with: " ")
            .replacingOccurrences(of: "\\", with: " ")
            .replacingOccurrences(of: ":", with: " ")
            .replacingOccurrences(of: "*", with: " ")
            .replacingOccurrences(of: "?", with: " ")
            .replacingOccurrences(of: "\"", with: " ")
            .replacingOccurrences(of: "<", with: " ")
            .replacingOccurrences(of: ">", with: " ")
            .replacingOccurrences(of: "|", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? fallback : cleaned
    }

    // MARK: - TCP 测速

    private func tcpPing(host: String, port: UInt16, timeout: TimeInterval) async throws -> Double {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw BridgeError("端口非法")
        }
        return try await withCheckedThrowingContinuation { continuation in
            let guardBox = ResumeGuard()
            let connection = NWConnection(
                host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            let started = Date()
            let timer = DispatchWorkItem {
                if guardBox.claim() {
                    continuation.resume(throwing: BridgeError("连接超时（\(Int(timeout))s）"))
                }
                connection.cancel()
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if guardBox.claim() {
                        timer.cancel()
                        continuation.resume(returning: Date().timeIntervalSince(started) * 1000)
                    }
                    connection.cancel()
                case .failed(let error):
                    timer.cancel()
                    if guardBox.claim() {
                        continuation.resume(throwing: BridgeError("连接失败：\(error.localizedDescription)"))
                    }
                case .cancelled:
                    timer.cancel()
                default:
                    break
                }
            }
            connection.start(queue: .global())
        }
    }

    /// continuation 只能 resume 一次。
    private final class ResumeGuard {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if claimed { return false }
            claimed = true
            return true
        }
    }

    // MARK: - 工具

    private static func diagnoseRow(_ group: String, _ name: String, _ ok: Bool, _ ms: Int, _ detail: String) -> [String: Any] {
        ["group": group, "name": name, "ok": ok, "ms": ms, "detail": detail]
    }

    static func asInt(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let double = value as? Double { return Int(double) }
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }

    static func randomId(_ length: Int) -> String {
        let bytes = (0..<16).map { _ in UInt8.random(in: 0...255) }
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(length))
    }
}

// MARK: - 串行任务泵（替代 DispatchQueue + semaphore.wait 的阻塞方案）

/// AsyncStream 单消费者：生产者 yield 入队，消费者逐个 await 执行，
/// 保持串行语义（上传互相排队）同时不再占死一条 GCD 串行线程。
final class SerialJobPump {
    private let continuation: AsyncStream<() async -> Void>.Continuation

    init() {
        var cont: AsyncStream<() async -> Void>.Continuation!
        let stream = AsyncStream<() async -> Void> { cont = $0 }
        self.continuation = cont
        Task {
            for await work in stream {
                await work()
            }
        }
    }

    func enqueue(_ work: @escaping () async -> Void) {
        continuation.yield(work)
    }
}

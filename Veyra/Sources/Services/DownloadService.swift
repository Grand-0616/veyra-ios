import Foundation
import CommonCrypto
import Compression
#if canImport(UIKit)
import UIKit
#endif

/// 下载服务：NAS 下载（主力，全部走后端 /api/download/*）+ 本机下载（v1 降级方案）。
///
/// 端口自 Android DownloadManager / MainActivity download-* 分支：
/// - NAS：创建/列表/取消/合并/重试直接透传后端 REST；红果源在客户端预解析官方 vids 注入
///   （等价 HongguoAppApi.fetch），失败容忍由后端自行解析。
/// - 本机（v1 能力边界）：
///   · 黄果明文 mp4：URLSession 直下。
///   · 黄果 HLS（AES-128-CBC）：解析 m3u8 → 并发下分片 → CommonCrypto CBC 解密
///     （key 取 episodes[].key，32hex = 16B；IV = 显式或 mediaSeq+i 大端）→ 校验 TS 同步字节
///     → 按 Android 规则剥 PKCS7 → 顺序拼接为单集 mp4。
///   · 红果 CENC：本机不做——download-start 收到红果任务时若参数带 NAS 目标则转 NAS，
///     否则抛「红果内容请使用 NAS 下载」。
///   · ts 合并 / ffmpeg 转封装：v1 不做。多集合并在本机抛错，引导走 NAS 合并产物。
/// - 状态机照 Android：running|pulling|ready|done|failed|canceled；percent 0-90 下载 / 100 完成
///   （无合并阶段，90-99 留给转发 ready 态）。
/// - 持久化：Documents/downloads.json 原子写（tmp + rename）；启动恢复（running/pulling →
///   failed「已中断（应用重启）」，canceled 直接清掉）。
/// - 并发：全局最多 3 个本机下载任务同时跑（iOS 后台受限，不学 Android 的 10）。
/// - 进度：与 Android 一致，前端轮询 download-list 拿进度，无主动回调（bridge-contract 全工程
///   无 hgDownloadProgress 类回调），故不走 bridge.evaluate。
/// - v1 用 URLSession.shared（前台可用）；后台续传会话（identifier com.veyra.download）留待
///   接入 URLSession background + delegate，见文件尾注释。
final class DownloadService {
    private weak var bridge: BridgeCenter?
    private let account: AccountService
    private let content: ContentService   // 预留：内容模式 / episodes 预解析目前不依赖其 API
    private let backend = BackendClient.shared
    private let store = KeyValueStore.shared

    private var tasks: [DlTask] = []
    private let lock = NSRecursiveLock()
    private let gate = DownloadGate(limit: 3)          // 全局并发：本机下载任务 ≤ 3
    private let segmentConcurrency = 6                 // 单集内分片并发
    private static let mediaUA = "Mozilla/5.0 (Linux; Android 16) AppleWebKit/537.36 Chrome/124.0 Mobile Safari/537.36"

    init(bridge: BridgeCenter, account: AccountService, content: ContentService) {
        self.bridge = bridge
        self.account = account
        self.content = content
        loadPersisted()
    }

    // MARK: - 模型

    private final class DlTask {
        let id: String
        let source: String      // hongguo | huangguo
        let title: String
        var cover = ""
        var status = "running"  // running|pulling|ready|done|failed|canceled
        var percent = 0.0
        var doneCount = 0
        var totalCount = 1
        var detail = ""
        var output = ""
        var error = ""
        var debug = ""
        var nasTaskId = ""
        var remoteId = ""
        var keepRaw = false
        var episodes: [[String: Any]]
        var canceled = false
        /// 当前执行体（cancel() 时联动取消 Swift Task，让在途 URLSession 下载立即停止）
        var workerTask: Task<Void, Never>?
        var createdAt = Int(Date().timeIntervalSince1970 * 1000)

        init(id: String, source: String, title: String, episodes: [[String: Any]]) {
            self.id = id
            self.source = source
            self.title = title
            self.episodes = episodes
            self.totalCount = max(1, episodes.count)
        }

        func snapshot() -> [String: Any] {
            [
                "id": id, "source": source, "title": title, "cover": cover,
                "status": status, "percent": percent,
                "doneCount": doneCount, "totalCount": totalCount,
                "detail": detail, "output": output, "error": error, "debug": debug,
                "nasTaskId": nasTaskId, "remoteId": remoteId, "keepRaw": keepRaw,
                "episodes": episodes, "createdAt": createdAt,
            ]
        }
    }

    // MARK: - 目录与命名（照 Android：中间产物在任务目录，成品在剧集目录）

    private var downloadsRoot: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads")
    }
    private func taskDir(_ id: String) -> URL { downloadsRoot.appendingPathComponent("dl_\(id)") }
    private func episodeDir(_ title: String) -> URL { downloadsRoot.appendingPathComponent(sanitize(title)) }

    /// Android 同款 sanitize：替换文件系统非法字符与控制字符为 _，截 80。
    private func sanitize(_ raw: String) -> String {
        var t = raw.isEmpty ? "download" : raw
        let bad = Set("\\/:*?\"<>|\r\n\t")
        t = String(t.map { bad.contains($0) ? "_" : $0 })
        t = t.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        if t.isEmpty { t = "download" }
        if t.count > 80 { t = String(t.prefix(80)) }
        return t
    }

    private func episodeName(_ seq: Int) -> String { String(format: "第%02d集.mp4", max(1, seq)) }

    private func fileSizeOf(_ url: URL) -> Int {
        ((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize) ?? 0
    }

    private func isPlayable(_ url: URL) -> Bool { fileSizeOf(url) > 0 }

    // MARK: - 持久化（原子写：tmp + rename）

    private var persistFile: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("downloads.json")
    }

    private func persist() {
        lock.lock(); defer { lock.unlock() }
        let arr = tasks.map { $0.snapshot() }
        guard JSONSerialization.isValidJSONObject(arr),
              let data = try? JSONSerialization.data(withJSONObject: arr) else { return }
        let tmp = persistFile.appendingPathExtension("tmp")
        do {
            try data.write(to: tmp)
            // replaceItemAt 是同卷原子替换；失败退回普通 move，绝不直接截断旧 JSON。
            if (try? FileManager.default.replaceItemAt(persistFile, withItemAt: tmp)) != nil { return }
            try? FileManager.default.removeItem(at: persistFile)
            try FileManager.default.moveItem(at: tmp, to: persistFile)
        } catch { /* 保留旧文件，下次启动可恢复 */ }
    }

    private func loadPersisted() {
        guard let data = try? Data(contentsOf: persistFile),
              let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return }
        lock.lock(); defer { lock.unlock() }
        for o in arr {
            let id = o["id"] as? String ?? ""
            let source = o["source"] as? String ?? "huangguo"
            let title = o["title"] as? String ?? ""
            guard !id.isEmpty else { continue }
            let eps = (o["episodes"] as? [[String: Any]]) ?? []
            let t = DlTask(id: id, source: source, title: title, episodes: eps)
            t.cover = o["cover"] as? String ?? ""
            let saved = o["status"] as? String ?? ""
            if saved == "canceled" { continue }                     // 任务书：canceled 启动即清
            if saved == "running" || saved == "pulling" {
                t.status = "failed"
                t.detail = "已中断（应用重启）"
                t.error = "已中断（应用重启）"
            } else {
                t.status = saved.isEmpty ? "failed" : saved
                t.detail = o["detail"] as? String ?? ""
                t.error = o["error"] as? String ?? ""
            }
            t.percent = (o["percent"] as? Double) ?? 0
            t.doneCount = (o["doneCount"] as? Int) ?? 0
            t.totalCount = max((o["totalCount"] as? Int) ?? 1, 1)
            t.output = o["output"] as? String ?? ""
            t.debug = o["debug"] as? String ?? ""
            t.nasTaskId = o["nasTaskId"] as? String ?? ""
            t.remoteId = o["remoteId"] as? String ?? ""
            t.keepRaw = (o["keepRaw"] as? Bool) ?? false
            t.createdAt = (o["createdAt"] as? Int) ?? t.createdAt
            tasks.append(t)
        }
    }

    private func find(_ id: String) -> DlTask? {
        lock.lock(); defer { lock.unlock() }
        return tasks.first { $0.id == id }
    }

    // MARK: - 本机下载动作（DispatchHub: download-*）

    /// download-start：黄果明文 / AES-128-CBC HLS 本机直下；红果转 NAS。
    func start(_ args: [String: Any]) async throws -> [String: Any] {
        let source = args["source"] as? String ?? ""
        let title = (args["title"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        guard source == "hongguo" || source == "huangguo" else { throw BridgeError("无效来源") }
        guard !title.isEmpty else { throw BridgeError("缺少剧名") }
        let rawEps = args["episodes"] as? [[String: Any]] ?? []
        guard !rawEps.isEmpty else { throw BridgeError("没有可下载的分集") }
        for ep in rawEps {
            guard let url = ep["url"] as? String, url.hasPrefix("http") else {
                throw BridgeError("分集播放地址无效")
            }
            if let key = ep["key"] as? String, !key.isEmpty {
                guard key.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil else {
                    throw BridgeError("分集密钥无效")
                }
            }
        }

        // 红果 CENC：本机解密需要 ffmpeg（v1 不做）——带 NAS 目标就转 NAS，否则明确报错。
        if source == "hongguo" {
            let wantsNas = (args["nas"] as? Bool) == true
                || !(args["remoteId"] as? String ?? "").isEmpty
                || ((args["target"] as? [String: Any])?["kind"] as? String) == "nas"
            if wantsNas { return try await nasStart(args) }
            throw BridgeError("红果内容请使用 NAS 下载")
        }

        let id = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))
        let task = DlTask(id: id, source: source, title: title, episodes: rawEps)
        task.cover = args["cover"] as? String ?? ""
        task.remoteId = args["remoteId"] as? String ?? ""
        task.keepRaw = (args["keepRaw"] as? Bool) ?? false
        task.status = "running"
        task.detail = "排队中"
        lock.lock(); tasks.insert(task, at: 0); lock.unlock()
        persist()
        runDetached(task)
        return task.snapshot()
    }

    /// download-list：按当前内容模式过滤（红果/黄果互不可见）。v1 从 KV 兜底取模式。
    func list() async throws -> [[String: Any]] {
        let active = store.string("content-mode") ?? "hongguo"
        lock.lock(); defer { lock.unlock() }
        return tasks.filter { $0.source == active }.map { $0.snapshot() }
    }

    /// download-files：本机可播放产物。合并整剧优先，其次逐集「第NN集.mp4」。
    func files(_ args: [String: Any]) async throws -> [String: Any] {
        let id = args["id"] as? String ?? ""
        guard let task = find(id) else { throw BridgeError("任务不存在") }
        let safe = sanitize(task.title)
        let edir = episodeDir(task.title)
        var merged = ""
        let official = edir.appendingPathComponent("\(safe).mp4")
        if isPlayable(official) { merged = official.path }
        if merged.isEmpty {
            // 转发模式：NAS 合并成品落在任务目录 <safe>_全N集.mp4
            let fwd = taskDir(task.id).appendingPathComponent("\(safe)_全\(task.episodes.count)集.mp4")
            if isPlayable(fwd) { merged = fwd.path }
        }
        var eps: [[String: Any]] = []
        for entry in (try? FileManager.default.contentsOfDirectory(at: edir, includingPropertiesForKeys: [.fileSizeKey])) ?? [] {
            let name = entry.lastPathComponent
            guard fileSizeOf(entry) > 0,
                  name.range(of: "^第\\d+集(_\\d+)?\\.mp4$", options: .regularExpression) != nil else { continue }
            let no = Int(name.dropFirst().prefix(while: { $0.isNumber })) ?? 0
            eps.append(["index": no, "path": entry.path])
        }
        eps.sort { ($0["index"] as? Int ?? 0) < ($1["index"] as? Int ?? 0) }
        return [
            "title": task.title, "cover": task.cover, "source": task.source,
            "merged": merged, "episodes": eps,
        ]
    }

    /// remote-transfer-start 的载荷供给（RemoteStorageService.payloadProvider）：
    /// 合并成品优先，其次逐集「第NN集.mp4」。无可传文件返回 nil。
    func transferPayload(_ id: String) -> [String: Any]? {
        guard let task = find(id) else { return nil }
        let safe = sanitize(task.title)
        let edir = episodeDir(task.title)
        var items: [[String: Any]] = []
        var bytes = 0
        func append(_ url: URL) -> Bool {
            guard fileSizeOf(url) > 0 else { return false }
            items.append(["name": url.lastPathComponent, "path": url.path])
            bytes += fileSizeOf(url)
            return true
        }
        // 1) 官方合并成品 <剧名>.mp4；2) NAS 转发成品 <剧名>_全N集.mp4；3) 逐集回退。
        if append(edir.appendingPathComponent("\(safe).mp4")) {
            return ["title": task.title, "dirName": safe, "files": items, "bytes": bytes]
        }
        if append(taskDir(task.id).appendingPathComponent("\(safe)_全\(task.episodes.count)集.mp4")) {
            return ["title": task.title, "dirName": safe, "files": items, "bytes": bytes]
        }
        for entry in (try? FileManager.default.contentsOfDirectory(at: edir, includingPropertiesForKeys: [.fileSizeKey])) ?? [] {
            let name = entry.lastPathComponent
            guard fileSizeOf(entry) > 0,
                  name.range(of: "^第\\d+集(_\\d+)?\\.mp4$", options: .regularExpression) != nil else { continue }
            _ = append(entry)
        }
        guard !items.isEmpty else { return nil }
        return ["title": task.title, "dirName": safe, "files": items, "bytes": bytes]
    }

    /// download-cancel
    func cancel(_ args: [String: Any]) async throws -> [String: Any] {
        let id = args["id"] as? String ?? ""
        guard let task = find(id) else { throw BridgeError("任务不存在") }
        lock.lock()
        task.canceled = true
        // 联动取消执行体：在途 URLSession.download 立即抛 CancellationError 中断
        task.workerTask?.cancel()
        task.status = "canceled"
        task.detail = "已取消"
        lock.unlock()
        persist()
        return ["ok": true]
    }

    /// download-delete：清记录 + 任务目录 + （无其他同剧任务时的）剧集成品目录。
    func delete(_ args: [String: Any]) async throws -> [String: Any] {
        let id = args["id"] as? String ?? ""
        lock.lock()
        guard let task = tasks.first(where: { $0.id == id }) else { lock.unlock(); throw BridgeError("任务不存在") }
        tasks.removeAll { $0.id == id }
        let title = task.title
        let stillUsed = tasks.contains { $0.title == title }
        lock.unlock()
        try? FileManager.default.removeItem(at: taskDir(id))
        if !stillUsed { try? FileManager.default.removeItem(at: episodeDir(title)) }
        persist()
        return ["ok": true]
    }

    /// download-discard：只清记录与任务目录，不碰剧集目录里的成品。
    func discard(_ args: [String: Any]) async throws -> [String: Any] {
        let id = args["id"] as? String ?? ""
        lock.lock()
        guard tasks.contains(where: { $0.id == id }) else { lock.unlock(); throw BridgeError("任务不存在") }
        tasks.removeAll { $0.id == id }
        lock.unlock()
        try? FileManager.default.removeItem(at: taskDir(id))
        persist()
        return ["ok": true]
    }

    /// download-retry：失败/取消任务重跑（已落盘分集/分片复用）。
    func retry(_ args: [String: Any]) async throws -> [String: Any] {
        let id = args["id"] as? String ?? ""
        guard let task = find(id) else { throw BridgeError("任务不存在") }
        lock.lock()
        guard task.status == "failed" || task.status == "canceled" else { lock.unlock(); throw BridgeError("任务状态不支持重试") }
        task.canceled = false
        task.status = "running"
        task.percent = 0
        task.doneCount = 0
        task.error = ""
        task.detail = "重试中"
        lock.unlock()
        persist()
        runDetached(task)
        return ["ok": true]
    }

    /// download-merge：v1 无 ffmpeg。单集（或仅一个成品）直接转正为 <剧名>.mp4；
    /// 多集拼接抛错引导走 NAS 合并产物（download-forward-pull-merged）。
    func merge(_ args: [String: Any]) async throws -> [String: Any] {
        let id = args["id"] as? String ?? ""
        guard let task = find(id) else { throw BridgeError("任务不存在") }
        let safe = sanitize(task.title)
        let edir = episodeDir(task.title)
        try? FileManager.default.createDirectory(at: edir, withIntermediateDirectories: true)
        var parts = sortedEpisodeFiles(task)
        let fwdMerged = taskDir(task.id).appendingPathComponent("\(safe)_全\(task.episodes.count)集.mp4")
        if isPlayable(fwdMerged) { parts = [fwdMerged] }
        guard parts.count == 1 else {
            throw BridgeError("本机合并需 ffmpeg（v1 未内置）：多集请使用 NAS 合并产物")
        }
        let dst = edir.appendingPathComponent("\(safe).mp4")
        try? FileManager.default.removeItem(at: dst)
        try FileManager.default.copyItem(at: parts[0], to: dst)
        lock.lock()
        task.status = "done"
        task.percent = 100
        task.doneCount = task.totalCount
        task.detail = "已合并"
        task.output = dst.path
        lock.unlock()
        persist()
        return task.snapshot()
    }

    private func sortedEpisodeFiles(_ task: DlTask) -> [URL] {
        let edir = episodeDir(task.title)
        var out: [(Int, URL)] = []
        for entry in (try? FileManager.default.contentsOfDirectory(at: edir, includingPropertiesForKeys: [.fileSizeKey])) ?? [] {
            let name = entry.lastPathComponent
            guard fileSizeOf(entry) > 0,
                  name.range(of: "^第(\\d+)集(_\\d+)?\\.mp4$", options: .regularExpression) != nil else { continue }
            let no = Int(name.dropFirst().prefix(while: { $0.isNumber })) ?? 0
            out.append((no, entry))
        }
        return out.sorted { $0.0 < $1.0 }.map { $0.1 }
    }

    // MARK: - 本机下载主流程

    private func runDetached(_ task: DlTask) {
        lock.lock()
        task.workerTask = Task.detached(priority: .utility) { [weak self] in
            await self?.run(task)
        }
        lock.unlock()
    }

    /// DlTask.canceled 的加锁读取（与 persist 同一把锁，消除标志位竞态）
    private func isCanceled(_ task: DlTask) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return task.canceled
    }

    private func run(_ task: DlTask) async {
        await gate.enter()
        await runBody(task)
        await gate.leave()
        lock.lock()
        task.workerTask = nil
        lock.unlock()
    }

    private func runBody(_ task: DlTask) async {
        do {
            let dir = taskDir(task.id)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let n = task.episodes.count
            for i in 0..<n {
                if isCanceled(task) { return }
                let ep = task.episodes[i]
                let url = ep["url"] as? String ?? ""
                let keyHex = ep["key"] as? String ?? ""
                let out = dir.appendingPathComponent(String(format: "ep%03d.mp4", i + 1))
                if isPlayable(out) {   // 重试复用：非空分集直接跳过
                    lock.lock()
                    task.doneCount += 1
                    task.detail = "复用已下载分集 \(task.doneCount)/\(n)"
                    task.percent = min(90.0, 90.0 * Double(task.doneCount) / Double(max(1, n)))
                    lock.unlock()
                    continue
                }
                if isM3u8Url(url) {
                    try await downloadM3u8(task: task, url: url, keyHex: keyHex, out: out, epNo: i + 1, total: n)
                } else {
                    try await downloadPlain(url: url, to: out)
                }
                lock.lock()
                task.doneCount += 1
                task.detail = "下载中 \(task.doneCount)/\(n) 集完成"
                task.percent = min(90.0, 90.0 * Double(task.doneCount) / Double(max(1, n)))
                lock.unlock()
            }
            if isCanceled(task) { return }
            // 收尾：分集转正到剧集目录「第NN集.mp4」（真实集号取 ep.index）
            let edir = episodeDir(task.title)
            try FileManager.default.createDirectory(at: edir, withIntermediateDirectories: true)
            for (i, ep) in task.episodes.enumerated() {
                let realSeq = (ep["index"] as? Int) ?? (i + 1)
                let src = taskDir(task.id).appendingPathComponent(String(format: "ep%03d.mp4", i + 1))
                guard isPlayable(src) else { continue }
                let dst = edir.appendingPathComponent(episodeName(realSeq))
                try? FileManager.default.removeItem(at: dst)
                try FileManager.default.copyItem(at: src, to: dst)
            }
            lock.lock()
            task.status = "done"
            task.percent = 100
            task.doneCount = n
            task.detail = "已下载 \(n) 集（本机直下，未合并）"
            task.output = edir.path
            lock.unlock()
            persist()
        } catch {
            lock.lock()
            if !isCanceled(task) {
                task.status = "failed"
                let msg = (error as? BridgeError)?.message ?? error.localizedDescription
                task.error = task.error.isEmpty ? msg : task.error + "\n" + msg
                task.detail = "失败：" + String(msg.prefix(48))
            }
            lock.unlock()
        }
        // 清理：任务目录空了就删，避免一排空 dl_xxx
        let dir = taskDir(task.id)
        if task.status != "running",
           let kids = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil),
           kids.isEmpty {
            try? FileManager.default.removeItem(at: dir)
        }
        persist()
    }

    private func isM3u8Url(_ url: String) -> Bool {
        url.contains("/api/huangguo-proxy?") || url.contains(".m3u8") || url.contains("m3u8")
            || url.contains("video.225600.xyz")
    }

    /// 明文直下：URLSession 系统分块落盘（download(for:) 返回临时文件，不进内存、不逐字节迭代），
    /// 完成后挪到 .part 再原子转正（半截文件不会被复用）。
    /// 取消：Task 取消时 download(for:) 抛 CancellationError，自动中断。
    private func downloadPlain(url: String, to out: URL) async throws {
        guard let u = URL(string: curlSafe(url)) else { throw BridgeError("下载地址无效") }
        var req = URLRequest(url: u)
        req.setValue(Self.mediaUA, forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 60
        let (tmp, response) = try await URLSession.shared.download(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: tmp)
            throw BridgeError("下载失败 HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        let part = out.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: part)
        try? FileManager.default.removeItem(at: out)
        do {
            try FileManager.default.moveItem(at: tmp, to: part)
            try FileManager.default.moveItem(at: part, to: out)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            try? FileManager.default.removeItem(at: part)
            throw error
        }
    }

    // MARK: - 黄果 HLS：解析 → 并发分片 → CBC 解密 → 拼接

    private struct Playlist {
        var segs: [String] = []
        var ivs: [String] = []      // 每段显式 IV（hex 文本，可为空）
        var mediaSeq = 0
    }

    /// 递归展开 m3u8（等价 Android expandM3u8）：分片 / 显式 IV / 媒体序列号。
    /// key 不取播放列表的 KEY URI：按桥接契约用 episodes[].key（32hex）。
    private func expandM3u8(_ url: String, into pl: inout Playlist, depth: Int, entries: inout Int) async throws {
        if depth > 6 { throw BridgeError("m3u8 层级过深") }
        entries += 1
        if entries > 400 { throw BridgeError("m3u8 展开条目过多（>400），疑似变种列表循环") }
        let text = try await fetchText(url)
        var currentIV = ""
        var expectSub = false
        for raw in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-KEY") {
                if line.contains("METHOD=NONE") { currentIV = "" }
                else if let m = line.range(of: "IV=[0-9a-fA-Fx]+", options: .regularExpression) {
                    currentIV = String(line[m]).replacingOccurrences(of: "IV=", with: "")
                }
            } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE") {
                if let c = line.firstIndex(of: ":") {
                    let v = Int(line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)) ?? 0
                    if v > 0 { pl.mediaSeq = v }
                }
            } else if line.hasPrefix("#EXT-X-STREAM-INF") {
                expectSub = true
            } else if line.hasPrefix("#EXT-X-MEDIA") {
                expectSub = false
            } else if !line.isEmpty && !line.hasPrefix("#") {
                let uri = resolveUri(line, base: url)
                if expectSub {
                    let sub = (try? await fetchText(uri)) ?? ""
                    if sub.contains("#EXT") {
                        try await expandM3u8(uri, into: &pl, depth: depth + 1, entries: &entries)
                    } else {
                        pl.segs.append(uri); pl.ivs.append(currentIV)
                    }
                } else {
                    pl.segs.append(uri); pl.ivs.append(currentIV)
                }
                expectSub = false
            }
        }
    }

    private func resolveUri(_ line: String, base: String) -> String {
        if let u = URL(string: line), u.scheme != nil { return u.absoluteString }
        guard let b = URL(string: base) else { return line }
        return URL(string: line, relativeTo: b)?.absoluteString ?? line
    }

    /// 拉小文件（playlist/子流）：3 次退避重试 + 8MB 上限 + 无头 gzip 兜底。
    private func fetchText(_ url: String) async throws -> String {
        let data = try await fetchBytes(url)
        var text = String(data: data, encoding: .utf8) ?? ""
        if !text.contains("#EXT") && data.count > 2 && data.prefix(2) == Data([0x1f, 0x8b]) {
            text = String(data: (try? Self.gunzip(data)) ?? Data(), encoding: .utf8) ?? ""
        }
        return text
    }

    private func fetchBytes(_ url: String) async throws -> Data {
        guard let u = URL(string: curlSafe(url)) else { throw BridgeError("下载地址无效") }
        var req = URLRequest(url: u)
        req.setValue(Self.mediaUA, forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 25
        var last: Error = BridgeError("请求失败")
        for attempt in 0..<3 {
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard let http = resp as? HTTPURLResponse else { throw BridgeError("网络错误") }
                guard http.statusCode == 200 else { throw BridgeError("下载失败 HTTP \(http.statusCode)") }
                if data.count > 8 * 1024 * 1024 { throw BridgeError("响应体超限（>8MB），疑似非播放列表") }
                return data
            } catch {
                last = error
                if attempt < 2 {
                    let ms = UInt64(300_000_000 * (attempt + 1))
                    try? await Task.sleep(nanoseconds: ms)
                }
            }
        }
        throw last
    }

    /// 无 Content-Encoding 头的裸 gzip（黄果 master 常见）：剥 gzip 头/尾后
    /// 补 zlib 2 字节头走 Compression 一发解码（decoder 在 deflate 流结束处停，不校验 adler32）。
    static func gunzip(_ data: Data) throws -> Data {
        guard data.count > 18 else { throw BridgeError("gzip 数据过短") }
        var idx = data.startIndex + 10
        let flags = data[data.startIndex + 3]
        if flags & 0x04 != 0 { // FEXTRA
            let xlen = Int(data[idx]) | (Int(data[data.index(after: idx)]) << 8)
            idx = data.index(idx, offsetBy: 2 + xlen)
        }
        if flags & 0x08 != 0 { // FNAME
            while idx < data.endIndex, data[idx] != 0 { idx = data.index(after: idx) }
            idx = data.index(after: idx)
        }
        if flags & 0x10 != 0 { // FCOMMENT
            while idx < data.endIndex, data[idx] != 0 { idx = data.index(after: idx) }
            idx = data.index(after: idx)
        }
        if flags & 0x02 != 0 { idx = data.index(idx, offsetBy: 2) } // FHCRC
        let body = data[idx..<data.index(data.endIndex, offsetBy: -8)]
        return try Self.inflate(Data(body))
    }

    /// raw deflate：补 zlib 2 字节头（0x78 0x9c）后用 COMPRESSION_ZLIB 一发解码，
    /// decoder 在 deflate 流结束处停止（不校验缺失的 adler32 尾）。
    /// produced==cap 说明缓冲可能不够 → 扩容重试；0 = 解码失败。
    static func inflate(_ raw: Data) throws -> Data {
        let src = Data([0x78, 0x9c]) + raw
        var cap = 1 << 20
        while cap <= (64 << 20) {
            let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: cap)
            defer { dst.deallocate() }
            let produced = src.withUnsafeBytes { (p: UnsafeRawBufferPointer) -> Int in
                guard let base = p.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dst, cap, base, p.count, nil, COMPRESSION_ZLIB)
            }
            if produced == 0 { break }
            if produced < cap { return Data(bytes: dst, count: produced) }
            cap <<= 1
        }
        throw BridgeError("gzip 解压失败或超限")
    }

    /// 源站分片文件名可能含未编码的 ()[]{}，先补编码再请求。
    private func curlSafe(_ url: String) -> String {
        url.replacingOccurrences(of: "[", with: "%5B").replacingOccurrences(of: "]", with: "%5D")
            .replacingOccurrences(of: "(", with: "%28").replacingOccurrences(of: ")", with: "%29")
            .replacingOccurrences(of: "{", with: "%7B").replacingOccurrences(of: "}", with: "%7D")
    }

    private func downloadM3u8(task: DlTask, url: String, keyHex: String, out: URL, epNo: Int, total: Int) async throws {
        let work = out.deletingLastPathComponent().appendingPathComponent("m3u8-w\(epNo)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        // 仅成功路径清理 work（先删 seg-* 再删目录）；失败保留 —— 重试时 isPlayable(segFile) 跳过已完成分片
        var succeeded = false
        defer {
            if succeeded {
                if let kids = try? FileManager.default.contentsOfDirectory(at: work, includingPropertiesForKeys: nil) {
                    for kid in kids where kid.lastPathComponent.hasPrefix("seg-") {
                        try? FileManager.default.removeItem(at: kid)
                    }
                }
                try? FileManager.default.removeItem(at: work)
            }
        }

        var pl = Playlist()
        var entries = 0
        lock.lock(); task.detail = "解析 m3u8 播放列表…"; lock.unlock()
        try await expandM3u8(url, into: &pl, depth: 0, entries: &entries)
        guard !pl.segs.isEmpty else { throw BridgeError("m3u8 无分片") }
        lock.lock(); task.detail = "第 \(epNo) 集：共 \(pl.segs.count) 个分片，开始下载"; lock.unlock()

        let keyBytes = keyHex.count == 32 ? Self.hexToBytes(keyHex) : nil

        // 并发下载分片（.part + 原子改名，半截片不复用）
        let segN = pl.segs.count
        let segs = pl.segs
        let counter = NextIndex()
        try await withThrowingTaskGroup(of: Void.self) { group in
            let workers = min(segmentConcurrency, max(1, segN))
            for _ in 0..<workers {
                group.addTask { [weak self] in
                    guard let self else { return }
                    while !isCanceled(task) {
                        let idx = await counter.next()
                        if idx >= segN { break }
                        let segFile = work.appendingPathComponent(String(format: "seg-%04d.ts", idx))
                        if !self.isPlayable(segFile) {
                            try await self.downloadPlain(url: segs[idx], to: segFile)
                        }
                        self.noteSegmentDone(task: task, segIdx: idx, segN: segN, epNo: epNo, total: total)
                    }
                }
            }
            try await group.waitForAll()
        }
        if isCanceled(task) { return }

        // 逐段解密 + 追加写入单集 mp4
        let part = out.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: part)
        FileManager.default.createFile(atPath: part.path, contents: nil)
        let handle = try FileHandle(forWritingTo: part)
        defer { try? handle.close() }
        for i in 0..<segN {
            let segFile = work.appendingPathComponent(String(format: "seg-%04d.ts", i))
            guard let data = try? Data(contentsOf: segFile), !data.isEmpty else {
                throw BridgeError("分片文件无效（第 \(i + 1) 片缺失）")
            }
            var seg = data
            if let keyBytes {
                let iv = Self.ivFor(explicit: i < pl.ivs.count ? pl.ivs[i] : "", mediaSeq: pl.mediaSeq, index: i)
                seg = try Self.aesCBCDecrypt(seg, key: keyBytes, iv: iv)
                try Self.validateTS(seg)
                seg = Self.stripPkcs7IfTSAligned(seg)
            }
            try handle.write(contentsOf: seg)
        }
        try? handle.close()
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.moveItem(at: part, to: out)
        succeeded = true
    }

    private func noteSegmentDone(task: DlTask, segIdx: Int, segN: Int, epNo: Int, total: Int) {
        lock.lock()
        let frac = Double(segIdx + 1) / Double(max(1, segN))
        let overall = (Double(epNo - 1) + frac) / Double(max(1, total))
        task.percent = min(90.0, 90.0 * overall)
        task.detail = "第 \(epNo) 集：已完成 \(segIdx + 1)/\(segN) 片"
        lock.unlock()
    }

    // MARK: - AES-128-CBC（CommonCrypto）与 TS 校验

    static func hexToBytes(_ hex: String) -> [UInt8] {
        var out: [UInt8] = []
        var i = hex.startIndex
        while let next = hex.index(i, offsetBy: 2, limitedBy: hex.endIndex) {
            if let b = UInt8(hex[i..<next], radix: 16) { out.append(b) }
            i = next
        }
        return out
    }

    /// IV：显式 hex（可带 0x 前缀，按 128 位大端数右对齐到 16 字节）优先；
    /// 否则用 (mediaSeq + index) 的 64 位大端置于前 8 字节（等价 Android 默认 IV）。
    static func ivFor(explicit: String, mediaSeq: Int, index: Int) -> [UInt8] {
        var hex = explicit
        if hex.hasPrefix("0x") || hex.hasPrefix("0X") { hex = String(hex.dropFirst(2)) }
        let isHex = !hex.isEmpty && hex.allSatisfy { $0.isHexDigit }
        if isHex {
            if hex.count > 32 { hex = String(hex.suffix(32)) }
            while hex.count < 32 { hex = "0" + hex }
            let bytes = hexToBytes(hex)
            if bytes.count == 16 { return bytes }
        }
        let seq = UInt64(clamping: mediaSeq &+ index)
        var bytes = [UInt8](repeating: 0, count: 16)
        for shift in 0..<8 { bytes[shift] = UInt8((seq >> (56 - 8 * UInt64(shift))) & 0xff) }
        return bytes
    }

    static func aesCBCDecrypt(_ data: Data, key: [UInt8], iv: [UInt8]) throws -> Data {
        guard key.count == 16, iv.count == 16 else { throw BridgeError("密钥/IV 长度无效") }
        guard !data.isEmpty, data.count % 16 == 0 else { throw BridgeError("密文长度无效（非 16 字节对齐）") }
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let status = out.withUnsafeMutableBytes { (outP: UnsafeMutableRawBufferPointer) -> CCCryptorStatus in
            data.withUnsafeBytes { (inP: UnsafeRawBufferPointer) -> CCCryptorStatus in
                iv.withUnsafeBufferPointer { (ivP: UnsafeBufferPointer<UInt8>) -> CCCryptorStatus in
                    key.withUnsafeBufferPointer { (keyP: UnsafeBufferPointer<UInt8>) -> CCCryptorStatus in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0,
                                keyP.baseAddress, key.count, ivP.baseAddress,
                                inP.baseAddress, inP.count,
                                outP.baseAddress, outP.count, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess, moved > 0 else { throw BridgeError("AES 解密失败（code \(status)）") }
        return out.prefix(moved)
    }

    /// TS 校验：首字节 0x47；超过 188 字节时第 188 字节也须为 0x47（等价 Android）。
    static func validateTS(_ data: Data) throws {
        guard !data.isEmpty, data.first == 0x47 else { throw BridgeError("分片解密结果无效（TS 同步字节缺失）") }
        if data.count > 188, data[data.index(data.startIndex, offsetBy: 188)] != 0x47 {
            throw BridgeError("分片解密结果无效（TS 188 字节位同步缺失）")
        }
    }

    /// 仅当剥除后长度仍是 188 的整数倍才剥 PKCS7（等价 Android stripPkcs7Pad 规则）。
    static func stripPkcs7IfTSAligned(_ data: Data) -> Data {
        guard let pad = data.last, pad >= 1, pad <= 16, data.count > Int(pad) else { return data }
        let stripped = data.count - Int(pad)
        guard stripped % 188 == 0, data.suffix(Int(pad)).allSatisfy({ $0 == pad }) else { return data }
        return data.prefix(stripped)
    }

    // MARK: - NAS 下载动作（DispatchHub: nas-download-*）——后端 /api/download/* 透传

    /// nas-download-start：POST /api/download/tasks {source,title,seriesId,episodes,cover[,vids]}。
    func nasStart(_ args: [String: Any]) async throws -> [String: Any] {
        let source = args["source"] as? String ?? ""
        var body: [String: Any] = [
            "source": source,
            "title": args["title"] as? String ?? "",
            "seriesId": args["seriesId"] as? String ?? "",
            "cover": args["cover"] as? String ?? "",
        ]
        if let eps = args["episodes"] { body["episodes"] = eps }
        // 红果：客户端预解析官方 vid 直推 NAS（NAS 端 video_detail 常被风控）；失败容忍。
        if source == "hongguo", let seriesId = args["seriesId"] as? String, !seriesId.isEmpty {
            if let vids = try? await HongguoVidsFetcher.shared.fetch(seriesId), !vids.isEmpty {
                body["vids"] = vids
            }
        }
        let result = try await backend.request(.post, "/api/download/tasks", body: body)
        return (result as? [String: Any]) ?? ["ok": true]
    }

    /// nas-download-list：GET /api/download/tasks。
    func nasList() async throws -> [String: Any] {
        let result = try await backend.request(.get, "/api/download/tasks")
        return (result as? [String: Any]) ?? [:]
    }

    /// nas-download-episodes：GET /api/download/tasks/:id/episodes。
    func nasEpisodes(_ args: [String: Any]) async throws -> [String: Any] {
        let id = args["id"] as? String ?? ""
        let result = try await backend.request(.get, "/api/download/tasks/\(id)/episodes")
        return (result as? [String: Any]) ?? [:]
    }

    /// nas-download-cancel：DELETE /api/download/tasks/:id（后端同时删任务目录）。
    func nasCancel(_ args: [String: Any]) async throws -> [String: Any] {
        let id = args["id"] as? String ?? ""
        _ = try await backend.request(.delete, "/api/download/tasks/\(id)")
        return ["ok": true]
    }

    /// nas-download-merge：POST /api/download/merge {id}。
    func nasMerge(_ args: [String: Any]) async throws -> [String: Any] {
        let result = try await backend.request(.post, "/api/download/merge", body: ["id": args["id"] as? String ?? ""])
        return (result as? [String: Any]) ?? [:]
    }

    /// nas-download-retry-failed：POST /api/download/retry-failed {id}。
    func nasRetryFailed(_ args: [String: Any]) async throws -> [String: Any] {
        let result = try await backend.request(.post, "/api/download/retry-failed", body: ["id": args["id"] as? String ?? ""])
        return (result as? [String: Any]) ?? [:]
    }

    // MARK: - 设备下载列表（device-download-list / desktop-download-list 同一实现）

    func deviceList() async throws -> [String: Any] { try await crossDeviceList() }
    func desktopList() async throws -> [String: Any] { try await crossDeviceList() }

    private func crossDeviceList() async throws -> [String: Any] {
        guard account.isLoggedIn else { throw BridgeError("请先登录") }
        let result = try await backend.request(.get, "/api/devices")
        let devices = (result as? [String: Any])?["devices"] as? [[String: Any]] ?? []
        let selfId = localDeviceId()
        var out: [[String: Any]] = []
        for device in devices {
            let deviceId = device["id"] as? String ?? ""
            guard !deviceId.isEmpty, deviceId != selfId else { continue }     // 本机任务自己有一份
            guard (device["online"] as? Bool) == true else { continue }
            let platform = device["platform"] as? String ?? "android"
            let kind = platform == "desktop" ? "desktop" : platform == "tv" ? "tv" : "android"
            let lan = device["lan"] as? [String: Any] ?? [:]
            let base = lan["url"] as? String ?? ""
            let lanToken = lan["token"] as? String ?? ""
            for task in device["tasks"] as? [[String: Any]] ?? [] {
                let taskId = task["id"] as? String ?? ""
                guard !taskId.isEmpty else { continue }
                let merged = (task["merged"] as? Bool) ?? false
                let playable = merged && !base.isEmpty
                out.append([
                    "id": (kind == "desktop" ? "pc:" : "dev:") + deviceId + ":" + taskId,
                    "taskId": taskId, "deviceId": deviceId,
                    "deviceName": device["name"] as? String ?? "",
                    "platform": platform,
                    "title": task["title"] as? String ?? "未命名",
                    "cover": task["cover"] as? String ?? "",
                    "status": task["status"] as? String ?? "",
                    "percent": (task["percent"] as? Double) ?? 0,
                    "doneCount": (task["doneCount"] as? Int) ?? 0,
                    "totalCount": (task["totalCount"] as? Int) ?? 0,
                    "episodeCount": (task["episodeCount"] as? Int) ?? 0,
                    "merged": merged,
                    "url": playable ? "\(base)/file/\(taskId)/0?t=\(lanToken)" : "",
                    "kind": kind,
                ])
            }
        }
        return ["tasks": out]
    }

    /// 本机稳定设备标识：identifierForVendor 优先，KV("device-id") 持久兜底。
    private func localDeviceId() -> String {
        if let saved = store.string("device-id"), saved.count >= 8 { return saved }
        var id = UIDeviceID.current
        if id.count < 8 { id = "veyra" + UUID().uuidString.replacingOccurrences(of: "-", with: "") }
        if id.count > 48 { id = String(id.prefix(48)) }
        store.set(id, for: "device-id")
        return id
    }

    // MARK: - 转发模式（NAS 下载 → 本机逐集拉取）

    /// download-forward-prepare：建 pulling 任务等待 NAS 完成。
    func forwardPrepare(_ args: [String: Any]) async throws -> [String: Any] {
        let title = (args["title"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let indexes = args["episodes"] as? [Any] ?? []
        guard !title.isEmpty, !indexes.isEmpty else { throw BridgeError("参数无效") }
        var eps: [[String: Any]] = []
        for raw in indexes {
            var seq = 0
            if let v = raw as? Int { seq = v }
            else if let s = raw as? String { seq = Int(s) ?? 0 }
            else if let d = raw as? Double { seq = Int(d) }
            if seq > 0 { eps.append(["index": seq]) }
        }
        guard !eps.isEmpty else { throw BridgeError("参数无效") }
        let id = "fwd-" + String(Int(Date().timeIntervalSince1970 * 1000), radix: 16)
        let task = DlTask(id: id, source: "huangguo", title: title, episodes: eps)
        task.status = "pulling"
        task.detail = "等待 NAS 下载完成"
        task.percent = 3
        task.nasTaskId = args["nasTaskId"] as? String ?? ""
        lock.lock(); tasks.insert(task, at: 0); lock.unlock()
        persist()
        return task.snapshot()
    }

    /// download-forward-pull：流式拉取 NAS 单集 → dl_<id>/ep%03d.mp4，登记进度。
    func forwardPull(_ args: [String: Any]) async throws -> [String: Any] {
        let id = args["id"] as? String ?? ""
        let nasId = args["nasTaskId"] as? String ?? ""
        let batch = max(1, (args["index"] as? Int) ?? 1)
        let seq = (args["episode"] as? Int) ?? batch
        guard find(id) != nil else { throw BridgeError("任务不存在") }
        guard !nasId.isEmpty else { throw BridgeError("缺少 NAS 任务号") }
        let out = taskDir(id).appendingPathComponent(String(format: "ep%03d.mp4", batch))
        try FileManager.default.createDirectory(at: taskDir(id), withIntermediateDirectories: true)
        let written = try await backendDownloadFile(path: "/api/download/files/\(nasId)/\(seq)", to: out)
        return try forwardPulled(id: id, batch: batch, seq: seq, bytes: written)
    }

    /// download-forward-pull-merged：拉 NAS 合并产物，任务直接完成。
    func forwardPullMerged(_ args: [String: Any]) async throws -> [String: Any] {
        let id = args["id"] as? String ?? ""
        let nasId = args["nasTaskId"] as? String ?? ""
        guard let task = find(id) else { throw BridgeError("任务不存在") }
        guard !nasId.isEmpty else { throw BridgeError("缺少 NAS 任务号") }
        let dir = taskDir(id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = sanitize(task.title)
        let out = dir.appendingPathComponent("\(safe)_全\(task.episodes.count)集.mp4")
        let written = try await backendDownloadFile(path: "/api/download/files/\(nasId)/0", to: out)
        guard written > 0 else { throw BridgeError("拉取内容为空") }
        lock.lock()
        task.status = "done"
        task.percent = 100
        task.detail = "已从 NAS 拉取完整成品"
        task.output = out.path
        lock.unlock()
        persist()
        return task.snapshot()
    }

    /// download-forward-fail：NAS 侧失败/取消，本机任务同步置失败。
    func forwardFail(_ args: [String: Any]) async throws -> [String: Any] {
        let id = args["id"] as? String ?? ""
        guard let task = find(id) else { throw BridgeError("任务不存在") }
        lock.lock()
        if task.status == "pulling" {
            task.status = "failed"
            task.error = args["error"] as? String ?? "NAS 下载失败"
            task.detail = task.error
        }
        let snap = task.snapshot()
        lock.unlock()
        persist()
        return snap
    }

    /// download-forward-partial：缺集标 skip，置 ready（本机只保留已拉到的集）。
    func forwardPartial(_ args: [String: Any]) async throws -> [String: Any] {
        let id = args["id"] as? String ?? ""
        let missing = args["missing"] as? [Any] ?? []
        guard let task = find(id) else { throw BridgeError("任务不存在") }
        lock.lock()
        for raw in missing {
            var no = 0
            if let v = raw as? Int { no = v }
            else if let s = raw as? String { no = Int(s) ?? 0 }
            else if let d = raw as? Double { no = Int(d) }
            guard no > 0 else { continue }
            for i in 0..<task.episodes.count where (task.episodes[i]["index"] as? Int) == no {
                task.episodes[i]["skip"] = true
            }
        }
        task.status = "ready"
        task.percent = 90
        task.detail = "NAS 已收工（缺集已跳过），可合并"
        let snap = task.snapshot()
        lock.unlock()
        persist()
        return snap
    }

    private func forwardPulled(id: String, batch: Int, seq: Int, bytes: Int64) throws -> [String: Any] {
        guard let task = find(id) else { throw BridgeError("任务不存在") }
        guard bytes > 0 else { throw BridgeError("拉取内容为空") }
        lock.lock()
        let bi = max(0, batch - 1)
        if bi < task.episodes.count {
            task.episodes[bi]["pulled"] = true
            task.episodes[bi]["size"] = Int(bytes)
            if seq > 0 { task.episodes[bi]["index"] = seq }
        }
        let pulled = task.episodes.filter { ($0["pulled"] as? Bool) == true }.count
        let n = max(1, task.episodes.count)
        task.doneCount = pulled
        task.percent = 3.0 + (85.0 * Double(pulled) / Double(n))
        task.detail = "已从 NAS 拉取 \(pulled)/\(n) 集"
        if pulled == n {
            task.status = "ready"
            task.detail = "已拉取全部 \(n) 集，可合并"
            task.percent = 90
        }
        let snap = task.snapshot()
        lock.unlock()
        persist()
        return snap
    }

    /// 从后端认证下载文件到本地：URLSession 系统分块落盘（download(for:) 返回临时文件），
    /// attributesOfItem 取大小后挪 .part 再原子转正，返回总字节数。
    /// （旧实现逐字节 for-await 迭代，整集拉取时 CPU 空转且极慢，已废弃。）
    private func backendDownloadFile(path: String, to out: URL) async throws -> Int64 {
        let url = try backend.url(path)
        var req = URLRequest(url: url)
        if !backend.token.isEmpty {
            req.setValue("Bearer \(backend.token)", forHTTPHeaderField: "Authorization")
        }
        req.timeoutInterval = 300
        let (tmp, response) = try await URLSession.shared.download(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: tmp)
            throw BridgeError("拉取失败 HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        let total = ((try? FileManager.default.attributesOfItem(atPath: tmp.path))?[.size] as? Int64) ?? 0
        let part = out.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: part)
        try? FileManager.default.removeItem(at: out)
        do {
            try FileManager.default.moveItem(at: tmp, to: part)
            try FileManager.default.moveItem(at: part, to: out)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            try? FileManager.default.removeItem(at: part)
            throw error
        }
        return total
    }
}

// MARK: - 全局并发闸门（本机下载任务 ≤ 3）

private actor DownloadGate {
    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = limit }

    func enter() async {
        if running < limit { running += 1; return }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func leave() {
        guard running > 0 else { return }
        if let next = waiters.first {
            waiters.removeFirst()
            next.resume()
        } else {
            running -= 1
        }
    }
}

// MARK: - 分片序号分配（任务组内安全递增）

private actor NextIndex {
    private var value = 0
    func next() -> Int {
        defer { value += 1 }
        return value
    }
}

// MARK: - 红果官方 App 接口（vids 预解析，等价 Android HongguoAppApi.fetch）

/// 无签名 + 固定设备参数（hongguo-dl 同款）读 video_detail；失败返回 nil 由后端兜底。
private actor HongguoVidsFetcher {
    static let shared = HongguoVidsFetcher()
    private let base = "https://api5-normal-sinfonlineb.fqnovel.com"
    private let ua = "com.phoenix.read/71532 (Linux; U; Android 9; SM-N9860; "
        + "Build/PQ3A.190705.10241111;tt-ok/3.12.13.20)"
    private var cache: [String: [String]] = [:]

    func fetch(_ seriesId: String) async throws -> [String]? {
        guard seriesId.range(of: "^[0-9]{1,30}$", options: .regularExpression) != nil else { return nil }
        if let hit = cache[seriesId] { return hit }
        var params: [String: String] = [
            "klink_egdi": "AAI29o4dI-eMiO73_SRSbZ_0By1v3fUSriNeu8-L951MoXhWT88pzj5B",
            "iid": "3788260546453235", "device_id": "538083340353620",
            "ac": "wifi", "channel": "oppo_8662_64", "aid": "8662",
            "app_name": "novelread", "version_code": "71532",
            "version_name": "7.1.5.32", "device_platform": "android",
            "os": "android", "ssmix": "a", "device_type": "SM-N9860",
            "device_brand": "Samsung", "language": "zh", "os_api": "28",
            "os_version": "9", "manifest_version_code": "71532",
            "resolution": "900*1600", "dpi": "320", "update_version_code": "71532",
            "host_abi": "arm64-v8a", "dragon_device_type": "pad", "pv_player": "71532",
            "compliance_status": "0", "need_personal_recommend": "1",
            "player_so_load": "1", "is_android_pad_screen": "0",
            "rom_version": "PQ3A.190705.10241111+release-keys",
            "cdid": "b4f93387-5319-4134-aab9-2cd4e9279b8f",
        ]
        params["_rticket"] = String(Int(Date().timeIntervalSince1970 * 1000))
        let query = params.sorted { $0.key < $1.key }
            .map { "\(Self.goEscape($0.key))=\(Self.goEscape($0.value))" }
            .joined(separator: "&")
        guard let url = URL(string: base + "/novel/player/video_detail/v1/?" + query) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["series_id": seriesId])
        req.timeoutInterval = 20
        // 红果风控 = HTTP 200 空 body：非 2xx / 空 / 无 vid 一律 nil，交后端兜底。
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              !data.isEmpty,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let det = (json["data"] as? [String: Any])?["video_data"] as? [String: Any],
              let list = det["video_list"] as? [[String: Any]] else { return nil }
        let vids: [String] = list.compactMap { $0["vid"] }.map { String(describing: $0) }.filter { !$0.isEmpty }
        guard !vids.isEmpty else { return nil }
        cache[seriesId] = vids
        if cache.count > 256, let oldest = cache.keys.first { cache.removeValue(forKey: oldest) }
        return vids
    }

    /// Go url.Values.Encode() 兼容转义（空格→+，~ 保留，其余 %XX 大写）。
    private static func goEscape(_ s: String) -> String {
        var out = ""
        for b in s.utf8 {
            let c = Int(b)
            if (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57)
                || c == 45 || c == 95 || c == 46 || c == 126 {
                out.append(Character(UnicodeScalar(b)))
            } else if c == 32 {
                out.append("+")
            } else {
                out += String(format: "%%%02X", c)
            }
        }
        return out
    }
}

// MARK: - 设备标识

private enum UIDeviceID {
    /// identifierForVendor（去连字符）；不可用时为空串，由调用方兜底为持久化随机串。
    static var current: String {
        #if canImport(UIKit)
        return UIDevice.current.identifierForVendor?.uuidString.replacingOccurrences(of: "-", with: "") ?? ""
        #else
        return ""
        #endif
    }
}

/* ════════════════ v1 遗留说明 ════════════════
 * 1. 后台续传：v1 使用 URLSession.shared（前台可用）。后续可切换
 *    URLSession(configuration: .background(withIdentifier: "com.veyra.download")) +
 *    URLSessionDownloadDelegate（需 App 声明 background modes 并处理 didFinishDownloadingTo）。
 * 2. 本机合并：无 ffmpeg-kit，多集 merge 抛错；合并路径统一走 NAS
 *    （download-forward-pull-merged 直接落 <剧名>_全N集.mp4 成品）。
 * 3. keepRaw 调试模式：v1 忽略（不打包 TS/KEY）。
 * 4. list() 的内容模式过滤读 KeyValueStore("content-mode")；若 ContentService 使用
 *    其他键，需对齐（见结果报告遗留风险）。
 * 5. 裸 gzip 兜底用「补 zlib 头 + COMPRESSION_ZLIB 一发解码」：decoder 在 deflate
 *    流结束处即停，不校验尾部 adler32；个别源可能仍解不开（fetchText 会失败走重试，
 *    不阻塞主流程）。
 */

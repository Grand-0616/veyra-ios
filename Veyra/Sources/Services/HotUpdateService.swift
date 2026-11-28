import Foundation
import CryptoKit
import Compression

/// Web 资源热更新 —— 复刻 Android HotUpdateManager.java 的协议：
/// GitHub Releases envelope（payload + ECDSA-SHA256 签名）→ 验签 → 下载 zip →
/// 白名单解包（ui/、theme/、site.json、theme.json）→ 原子 staging → revision 目录 →
/// state.json 状态机（active/pending/trial/previous/blocked）。
///
/// 落地布局与 AssetSchemeHandler 约定对齐：revision 目录根下直接是
/// app.html / app.js / app.css（zip 的 ui/ 前缀剥掉），theme/ 条目保留
/// theme/ 前缀，envelope.json / site.json / theme.json 置于目录根。
///
/// 注意：HostServices 构造的实例与 AssetSchemeHandler 引用的 `HotUpdateService.shared`
/// 是两个对象，但全部状态（state.json / revision 目录）都落盘在同一个根目录下，
/// 会话启动去重用静态标志保证。
final class HotUpdateService {
    static let shared = HotUpdateService(bridge: nil, store: KeyValueStore.shared)

    // MARK: - 常量（照抄 Android HotUpdateManager）

    private static let indexURL = "https://github.com/gybeyond1/HuangguoAPP-HotUpdates/releases/latest/download/hot-update.json"
    private static let userAgent = "HuangGuo-HotUpdate/1"
    private static let bridgeVersion = 1
    /// 与 Android BUNDLED_UI_REVISION 对齐：revision < 999 视为「资源包需要更新应用版本」。
    private static let bundledUIRevision: Int = 999
    private static let maxIndexBytes = 256 * 1024
    private static let maxArchiveBytes = 12 * 1024 * 1024
    private static let maxExtractBytes = 25 * 1024 * 1024
    private static let maxEntries = 512
    private static let allowedExtensions: Set<String> = [
        "html", "css", "js", "svg", "png", "jpg", "jpeg", "webp", "gif",
        "json", "woff", "woff2", "txt",
    ]

    /// ECDSA P-256(SHA256) 验签公钥（SPKI/x963，来源：veyra-src/app/src/main/assets/hot-update-public.pem）。
    private static let publicKeyBase64 = """
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEhATsW4fXal1GOFzo1M2qH6v7Bbfd3+7L94ik67F8WCkvu8dh8KkHy6fpCmYVhYSiBH7HwjTlHG80BYylt1DByQ==
"""

    // MARK: - 状态

    private weak var bridge: BridgeCenter?
    private let store: KeyValueStore
    private let fm = FileManager.default
    private let root: URL

    /// 会话只启动一次（跨实例共享，static）。
    private static let sessionLock = NSLock()
    private static var sessionStarted = false
    /// 状态机互斥（磁盘读写 + staging 原子段，不含网络下载）。
    private static let engineLock = NSLock()

    init(bridge: BridgeCenter?, store: KeyValueStore) {
        self.bridge = bridge
        self.store = store
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        self.root = base.appendingPathComponent("HotUpdates", isDirectory: true)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    // MARK: - AssetSchemeHandler 契约

    /// 当前生效的热更新资源根目录；无热更新或目录缺失时返回 nil（回落 bundle）。
    func currentRoot() -> URL? {
        ensureSession()
        let state = readState()
        guard state.active > 0 else { return nil }
        let dir = revisionDir(state.active)
        guard fm.fileExists(atPath: dir.path) else { return nil }
        return dir
    }

    // MARK: - DispatchHub 动作

    /// hot-ready：前端启动完成，报告自己跑在哪个 revision 上；匹配则确认健康并修剪旧目录。
    func hotReady(_ args: [String: Any]) async throws -> Any? {
        ensureSession()
        let revision = Self.asInt(args["revision"]) ?? 0
        Self.engineLock.lock()
        defer { Self.engineLock.unlock() }
        var state = readState()
        guard state.active != 0, revision == state.active else { return false }
        if state.trial == state.active {
            state.trial = 0
            writeState(state)
        }
        prune(keeping: state)
        return true
    }

    /// hot-update-status：状态快照；enabledFlag 时附带 enabled:true。
    func status(enabledFlag: Bool) async throws -> Any? {
        ensureSession()
        var out: [String: Any] = statusSnapshot()
        if enabledFlag { out["enabled"] = true }
        return out
    }

    /// check-hot-update：手动检查。网络类故障静默降级（status + unavailable:true），
    /// 验签 / 格式 / 兼容性错误正常抛出。
    func check() async throws -> Any? {
        let state = readState()
        do {
            guard let indexURL = URL(string: Self.indexURL) else {
                throw BridgeError("热更新索引地址非法")
            }
            let indexData = try await Self.download(indexURL, maxBytes: Self.maxIndexBytes)
            let envelope = try Self.parseEnvelope(indexData)
            try Self.verifySignature(payload: envelope.payload, signature: envelope.signature)
            let meta = try Self.parseMeta(envelope)
            try Self.requireCompatible(meta)

            let ceiling = max(state.active, state.pending, state.blocked)
            if meta.revision <= ceiling {
                return statusSnapshot()
            }
            guard let archiveURL = URL(string: meta.url) else {
                throw BridgeError("资源包下载地址非法")
            }
            let archive = try await Self.download(archiveURL, maxBytes: Self.maxArchiveBytes)
            try stage(envelope: envelope, meta: meta, archive: archive)
            return statusSnapshot()
        } catch let error as URLError {
            var out = statusSnapshot()
            out["unavailable"] = true
            out["error"] = error.localizedDescription
            return out
        } catch let error as CocoaError {
            var out = statusSnapshot()
            out["unavailable"] = true
            out["error"] = error.localizedDescription
            return out
        }
    }

    /// apply-hot-update：把 pending 提升为 active（走 beginSession 的完整回退逻辑），然后重载页面。
    func apply() async throws -> Any? {
        ensureSession()
        Self.engineLock.lock()
        defer { Self.engineLock.unlock() }
        var state = readState()
        guard state.pending > 0, state.pending > state.active, state.pending != state.blocked else {
            return ["ok": false, "message": "当前没有待应用的热更新"]
        }
        beginSessionLocked(&state)
        writeState(state)
        bridge?.evaluate("location.reload()")
        return ["ok": true, "revision": state.active]
    }

    // MARK: - 会话 / 状态机（Android beginSession）

    private func ensureSession() {
        Self.sessionLock.lock()
        let started = Self.sessionStarted
        if !started { Self.sessionStarted = true }
        Self.sessionLock.unlock()
        guard !started else { return }
        Self.engineLock.lock()
        defer { Self.engineLock.unlock() }
        var state = readState()
        beginSessionLocked(&state)
        writeState(state)
    }

    /// 调用方必须已持有 engineLock。
    private func beginSessionLocked(_ state: inout HotUpdateState) {
        // 上一次 trial 未确认健康 → 先回滚到 previous。
        if state.trial != 0 {
            state.active = state.previous != 0 ? state.previous : 0
            state.trial = 0
        }
        // pending 提升尝试。
        if state.pending > state.active, state.pending != state.blocked {
            if loadIsValid(state.pending) {
                state.previous = state.active
                state.active = state.pending
                state.trial = state.pending
                state.pending = 0
            } else {
                state.blocked = state.pending
                state.pending = 0
            }
        }
        // active 目录损坏 → 回退 previous；再不行整体封锁回内置。
        if state.active != 0, !loadIsValid(state.active) {
            let bad = state.active
            if state.previous != 0, loadIsValid(state.previous) {
                state.active = state.previous
                state.previous = bad
            } else {
                state.blocked = bad
                state.active = 0
                state.previous = 0
            }
            state.trial = 0
        }
    }

    /// 完整校验一个 revision 目录：信封验签 + 兼容性 + site/theme JSON + 主题引用文件 + ui 入口。
    private func loadIsValid(_ revision: Int) -> Bool {
        do {
            let dir = revisionDir(revision)
            let envelopeURL = dir.appendingPathComponent("envelope.json")
            let envelopeData = try Data(contentsOf: envelopeURL)
            let envelope = try Self.parseEnvelope(envelopeData)
            try Self.verifySignature(payload: envelope.payload, signature: envelope.signature)
            let meta = try Self.parseMeta(envelope)
            try Self.requireCompatible(meta)
            // site.json / theme.json 必须是合法 JSON（深度校验由前端 / ContentService 域负责）。
            for name in ["site.json", "theme.json"] {
                let data = try Data(contentsOf: dir.appendingPathComponent(name))
                _ = try JSONSerialization.jsonObject(with: data)
            }
            try validateTheme(at: dir)
            for must in ["app.html", "app.js", "app.css"] {
                guard fm.fileExists(atPath: dir.appendingPathComponent(must).path) else {
                    throw BridgeError("资源包缺少 ui 入口文件 \(must)")
                }
            }
            return true
        } catch {
            return false
        }
    }

    /// Android validateTheme：startsAt/endsAt（存在时）须为合法 ISO8601 且 ends > starts；
    /// theme.css / background.asset / dock.icons 各项引用必须 theme/ 前缀且文件存在。
    private func validateTheme(at dir: URL) throws {
        let data = try Data(contentsOf: dir.appendingPathComponent("theme.json"))
        guard let theme = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BridgeError("theme.json 不是合法 JSON")
        }
        let formatter = ISO8601DateFormatter()
        var start: Date?
        var end: Date?
        if let text = theme["startsAt"] as? String, !text.isEmpty { start = formatter.date(from: text) }
        if let text = theme["endsAt"] as? String, !text.isEmpty { end = formatter.date(from: text) }
        if let start, let end, end <= start {
            throw BridgeError("主题有效期不合法（endsAt 早于 startsAt）")
        }
        func requireThemeFile(_ text: String, _ label: String) throws {
            guard text.hasPrefix("theme/") else { throw BridgeError("主题引用 \(label) 必须以 theme/ 开头") }
            guard fm.fileExists(atPath: dir.appendingPathComponent(text).path) else {
                throw BridgeError("主题文件缺失：\(text)")
            }
        }
        if let css = theme["theme.css"] as? String, !css.isEmpty { try requireThemeFile(css, "theme.css") }
        if let background = theme["background"] as? [String: Any],
           let asset = background["asset"] as? String, !asset.isEmpty {
            try requireThemeFile(asset, "background.asset")
        }
        if let dock = theme["dock"] as? [String: Any], let icons = dock["icons"] as? [Any] {
            for icon in icons {
                if let text = icon as? String, !text.isEmpty { try requireThemeFile(text, "dock.icons") }
            }
        }
    }

    // MARK: - staging（Android stage()）

    private func stage(envelope: HotUpdateEnvelope, meta: HotUpdateMeta, archive: Data) throws {
        Self.engineLock.lock()
        defer { Self.engineLock.unlock() }

        // sha256 + size 校验。
        let digest = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        guard digest == meta.sha256 else { throw BridgeError("资源包校验失败（sha256 不匹配）") }
        guard archive.count == meta.size else { throw BridgeError("资源包大小不匹配") }
        guard archive.count >= 1, archive.count <= Self.maxArchiveBytes else {
            throw BridgeError("资源包大小超出限制")
        }

        var state = readState()
        let staging = root.appendingPathComponent("\(meta.revision).staging", isDirectory: true)
        if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        let entries = try MiniZip.entries(archive)
        // 512 条目上限（maxEntries）：解析出 central directory 后立刻校验，写盘前拦截。
        guard entries.count <= Self.maxEntries else {
            throw BridgeError("资源包条目数超出限制（\(entries.count) > \(Self.maxEntries)）")
        }
        var seenNames = Set<String>()
        var totalBytes = 0
        var hasUi = false
        for entry in entries {
            // 目录条目（以 / 结尾）跳过而非报错：内容条目会自行 createDirectory。
            if entry.name.hasSuffix("/") { continue }
            guard Self.isAllowedEntry(entry.name) else {
                throw BridgeError("资源包包含不允许的条目：\(entry.name)")
            }
            guard !seenNames.contains(entry.name) else {
                throw BridgeError("资源包条目重名：\(entry.name)")
            }
            seenNames.insert(entry.name)
            let bytes = try MiniZip.extract(archive, entry: entry)
            guard totalBytes + bytes.count <= Self.maxExtractBytes else {
                throw BridgeError("解压总量超出限制")
            }
            totalBytes += bytes.count
            let mapped = entry.name.hasPrefix("ui/") ? String(entry.name.dropFirst(3)) : entry.name
            if entry.name.hasPrefix("ui/") { hasUi = true }
            guard Self.isSafeRelativePath(mapped) else {
                throw BridgeError("资源包路径非法：\(entry.name)")
            }
            let target = staging.appendingPathComponent(mapped)
            try fm.createDirectory(
                at: target.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try bytes.write(to: target)
        }

        // ui 缺失且未声明 resetUi 且已有 active → 从上一 active 目录沿用 ui（≤25MB）。
        let resetUi = meta.raw["resetUi"] as? Bool ?? false
        if !hasUi, !resetUi, state.active != 0 {
            let previousRoot = revisionDir(state.active)
            if fm.fileExists(atPath: previousRoot.path) {
                var copied = 0
                if let children = try? fm.contentsOfDirectory(at: previousRoot, includingPropertiesForKeys: [.isDirectoryKey]) {
                    for child in children {
                        let name = child.lastPathComponent
                        if name == "theme" || name == "envelope.json" || name == "site.json" || name == "theme.json" { continue }
                        let size = (try? fm.attributesOfItem(atPath: child.path)[.size] as? Int) ?? 0
                        guard totalBytes + copied + size <= Self.maxExtractBytes else {
                            throw BridgeError("沿用内置 ui 超出解压总量限制")
                        }
                        copied += size
                        try? fm.copyItem(at: child, to: staging.appendingPathComponent(name))
                        hasUi = true
                    }
                }
            }
        }
        guard hasUi else { throw BridgeError("资源包缺少 ui 目录") }
        for must in ["app.html", "app.js", "app.css"] {
            guard fm.fileExists(atPath: staging.appendingPathComponent(must).path) else {
                throw BridgeError("资源包缺少 ui 入口文件 \(must)")
            }
        }

        // 信封原样落盘，供 load 时重验签。
        try envelope.rawJSON.data(using: .utf8)?.write(to: staging.appendingPathComponent("envelope.json"))

        let final = revisionDir(meta.revision)
        if fm.fileExists(atPath: final.path) { try fm.removeItem(at: final) }
        try fm.moveItem(at: staging, to: final)

        state.pending = meta.revision
        writeState(state)
    }

    private func prune(keeping state: HotUpdateState) {
        let keep: Set<String> = Set([
            String(state.active), String(state.previous), String(state.pending),
        ].filter { $0 != "0" })
        guard let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for child in children {
            let name = child.lastPathComponent
            let base = name.hasSuffix(".staging") ? String(name.dropLast(".staging".count)) : name
            guard Int(base) != nil, !keep.contains(base) else { continue }
            try? fm.removeItem(at: child)
        }
    }

    // MARK: - 状态快照

    private func statusSnapshot() -> [String: Any] {
        let state = readState()
        var version = "内置"
        if state.active != 0 {
            if let data = try? Data(contentsOf: revisionDir(state.active).appendingPathComponent("envelope.json")),
               let envelope = try? Self.parseEnvelope(data),
               let meta = try? Self.parseMeta(envelope) {
                version = meta.version
            } else {
                version = "未知"
            }
        }
        return [
            "revision": state.active,
            "version": version,
            "pending": state.pending,
            "checking": false,
            "blocked": state.blocked,
            "bridgeVersion": Self.bridgeVersion,
        ]
    }

    // MARK: - state.json

    private struct HotUpdateState {
        var active = 0
        var pending = 0
        var trial = 0
        var previous = 0
        var blocked = 0
    }

    private func stateURL() -> URL { root.appendingPathComponent("state.json") }

    private func readState() -> HotUpdateState {
        guard let data = try? Data(contentsOf: stateURL()),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return HotUpdateState()
        }
        return HotUpdateState(
            active: Self.asInt(obj["active"]) ?? 0,
            pending: Self.asInt(obj["pending"]) ?? 0,
            trial: Self.asInt(obj["trial"]) ?? 0,
            previous: Self.asInt(obj["previous"]) ?? 0,
            blocked: Self.asInt(obj["blocked"]) ?? 0)
    }

    /// 原子写：tmp + 替换目标（消除 remove→move 之间目标缺失的空窗）。
    private func writeState(_ state: HotUpdateState) {
        let obj: [String: Any] = [
            "active": state.active, "pending": state.pending, "trial": state.trial,
            "previous": state.previous, "blocked": state.blocked,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        let tmp = root.appendingPathComponent("state.json.tmp")
        do {
            try data.write(to: tmp)
            if fm.fileExists(atPath: stateURL().path) {
                // 已有目标：replaceItemAt 原子替换（无先删后挪的空窗）。
                do {
                    _ = try fm.replaceItemAt(stateURL(), withItemAt: tmp)
                } catch {
                    // replaceItemAt 不可用时回退 remove+move；失败打日志，不静默吞错。
                    NSLog("[HotUpdate] state.json replaceItemAt 失败，回退 move：\(error)")
                    try fm.removeItem(at: stateURL())
                    try fm.moveItem(at: tmp, to: stateURL())
                }
            } else {
                try fm.moveItem(at: tmp, to: stateURL())
            }
        } catch {
            NSLog("[HotUpdate] state.json 写入失败：\(error)")
        }
    }

    private func revisionDir(_ revision: Int) -> URL {
        root.appendingPathComponent("\(revision)", isDirectory: true)
    }

    // MARK: - envelope / meta / 验签

    private struct HotUpdateEnvelope {
        let payload: Data          // base64 解码后的 meta JSON 字节
        let signature: Data        // base64 解码后的 DER ECDSA-SHA256
        let rawJSON: String        // 原始信封 JSON 文本
    }

    private struct HotUpdateMeta {
        let schema: Int
        let revision: Int
        let version: String
        let sha256: String
        let size: Int
        let url: String
        let raw: [String: Any]
    }

    private static func parseEnvelope(_ data: Data) throws -> HotUpdateEnvelope {
        guard let text = String(data: data, encoding: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payloadText = obj["payload"] as? String,
              let signatureText = obj["signature"] as? String,
              let payload = Data(base64Encoded: payloadText),
              let signature = Data(base64Encoded: signatureText) else {
            throw BridgeError("热更新信封格式非法")
        }
        return HotUpdateEnvelope(payload: payload, signature: signature, rawJSON: text)
    }

    private static func parseMeta(_ envelope: HotUpdateEnvelope) throws -> HotUpdateMeta {
        guard let obj = try? JSONSerialization.jsonObject(with: envelope.payload) as? [String: Any] else {
            throw BridgeError("热更新元数据解析失败")
        }
        let schema = asInt(obj["schema"]) ?? 0
        guard schema == 1 else { throw BridgeError("热更新信封格式不支持（schema=\(schema)）") }
        let revision = asInt(obj["revision"]) ?? 0
        guard revision >= 1 else { throw BridgeError("热更新 revision 非法") }
        let sha256 = (obj["sha256"] as? String ?? "").lowercased()
        guard sha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
            throw BridgeError("热更新 sha256 非法")
        }
        let size = asInt(obj["size"]) ?? 0
        guard size >= 1, size <= maxArchiveBytes else { throw BridgeError("热更新资源包大小非法") }
        let url = obj["url"] as? String ?? ""
        guard let URLValue = URL(string: url), URLValue.scheme?.lowercased() == "https" else {
            throw BridgeError("热更新下载地址非法")
        }
        return HotUpdateMeta(
            schema: schema, revision: revision,
            version: obj["version"] as? String ?? "",
            sha256: sha256, size: size, url: url, raw: obj)
    }

    /// P256(SHA256) 验签：公钥常量内嵌（来源 veyra-src assets/hot-update-public.pem）。
    private static func verifySignature(payload: Data, signature: Data) throws {
        guard let keyData = Data(base64Encoded: publicKeyBase64),
              let key = try? P256.Signing.PublicKey(x963Representation: keyData),
              let sig = try? P256.Signing.ECDSASignature(derRepresentation: signature),
              key.isValidSignature(sig, for: payload) else {
            throw BridgeError("热更新签名校验失败")
        }
    }

    private static func requireCompatible(_ meta: HotUpdateMeta) throws {
        guard meta.revision >= bundledUIRevision else { throw BridgeError("资源包需要更新应用版本") }
        let contentModeVersion = asInt(meta.raw["contentModeVersion"]) ?? 1
        guard contentModeVersion == 1 else { throw BridgeError("资源包内容模式不兼容，需要更新应用") }
        let deviceVersionCode = Int(
            Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1") ?? 1
        let minVersionCode = asInt(meta.raw["minVersionCode"]) ?? 1
        guard minVersionCode <= deviceVersionCode else { throw BridgeError("应用版本过低，无法使用该资源包") }
        let bridge = asInt(meta.raw["bridgeVersion"]) ?? 1
        guard bridge == bridgeVersion else { throw BridgeError("资源包协议版本不兼容，请更新应用") }
        let maxVersionCode = asInt(meta.raw["maxVersionCode"]) ?? Int.max
        guard maxVersionCode >= deviceVersionCode else { throw BridgeError("应用版本过新，该资源包不适用") }
    }

    // MARK: - 条目白名单

    private static func isAllowedEntry(_ name: String) -> Bool {
        let whitelisted = name == "site.json" || name == "theme.json"
            || name.hasPrefix("ui/") || name.hasPrefix("theme/")
        guard whitelisted else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        return allowedExtensions.contains(ext)
    }

    /// 拒绝空 / 绝对路径 / 含 \ / % / .. 的相对路径。
    private static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("\\") else { return false }
        guard !path.contains("\\"), !path.contains("%"), !path.contains("..") else { return false }
        return true
    }

    // MARK: - 下载

    /// 仅 https、手动跟随 ≤6 次 302、UA 照 Android。网络错误抛 URLError 由调用方降级。
    /// 下载前先用 `Range: bytes=0-0` 探测总长度（Content-Range 或 Content-Length），
    /// 超限直接拒绝，避免整包拉回内存后才做大小校验（data(for:) 无流式计量时的轻量方案）。
    private static func download(_ url: URL, maxBytes: Int) async throws -> Data {
        var probe = URLRequest(url: url)
        probe.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        probe.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        probe.timeoutInterval = 15
        if let (_, probeResponse) = try? await transferSession.data(for: probe),
           let probeHTTP = probeResponse as? HTTPURLResponse,
           (200..<300).contains(probeHTTP.statusCode) {
            var total = Int(probeHTTP.expectedContentLength)
            if total < 0,
               let range = probeHTTP.value(forHTTPHeaderField: "Content-Range"),
               let totalText = range.split(separator: "/").last,
               let parsed = Int(totalText) {
                // Content-Range 形如 "bytes 0-0/12345"。
                total = parsed
            }
            if total > maxBytes {
                throw BridgeError("下载内容超出大小限制（\(total) 字节）")
            }
        }
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15
        let (data, response) = try await Self.transferSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw CocoaError(.fileReadUnknown)
        }
        guard data.count <= maxBytes else { throw BridgeError("下载内容超出大小限制") }
        return data
    }

    private static let transferSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 60
        config.httpAdditionalHeaders = ["User-Agent": userAgent]
        return URLSession(configuration: config, delegate: RedirectLimiter.shared, delegateQueue: nil)
    }()

    /// 仅允许 https 且最多 6 次 302 跳转。
    private final class RedirectLimiter: NSObject, URLSessionTaskDelegate {
        static let shared = RedirectLimiter()
        private let lock = NSLock()
        private var hops: [Int: Int] = [:]  // taskIdentifier -> hop count

        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            lock.lock()
            let count = (hops[task.taskIdentifier] ?? 0) + 1
            hops[task.taskIdentifier] = count
            lock.unlock()
            if request.url?.scheme?.lowercased() == "https", count <= 6 {
                completionHandler(request)
            } else {
                completionHandler(nil)
            }
        }

        /// 任务结束（成功或失败）时清理 hops 记录，防止 taskIdentifier 复用后计数残留。
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            didCompleteWithError error: Error?) {
            lock.lock()
            hops.removeValue(forKey: task.taskIdentifier)
            lock.unlock()
        }
    }

    // MARK: - 工具

    private static func asInt(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let double = value as? Double { return Int(double) }
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }
}

// MARK: - 最小 ZIP 读取器（EOCD + central directory + stored/deflate）

/// 覆盖 Java ZipOutputStream 产物：EOCD 定位、central directory 遍历、
/// 本地头数据段定位、method 0（stored）直拷、method 8（deflate）用
/// Compression framework 的 COMPRESSION_ZLIB（raw DEFLATE, RFC1951）解压。
/// 不支持 zip64 / 加密 / 其他压缩方法。
enum MiniZip {
    struct Entry {
        let name: String
        let method: UInt16          // 0=stored, 8=deflate
        let compressedSize: Int
        let uncompressedSize: Int
        let dataOffset: Int
    }

    enum ZipError: Error {
        case corrupt(String)
    }

    static func entries(_ data: Data) throws -> [Entry] {
        let eocd = try findEOCD(data)
        let count = u16(data, eocd + 10) ?? 0
        var offset = u32(data, eocd + 16) ?? 0
        var out: [Entry] = []
        out.reserveCapacity(count)
        for _ in 0..<count {
            guard u32(data, offset) == 0x02014b50 else { throw ZipError.corrupt("central directory 签名错误") }
            let method = u16(data, offset + 10) ?? 0
            let compressedSize = u32(data, offset + 20) ?? 0
            let uncompressedSize = u32(data, offset + 24) ?? 0
            let nameLength = u16(data, offset + 28) ?? 0
            let extraLength = u16(data, offset + 30) ?? 0
            let commentLength = u16(data, offset + 32) ?? 0
            let localOffset = u32(data, offset + 42) ?? 0
            let nameStart = offset + 46
            guard nameStart + Int(nameLength) <= data.count else { throw ZipError.corrupt("条目名越界") }
            let nameData = data.subdata(in: nameStart..<(nameStart + Int(nameLength)))
            let name = String(data: nameData, encoding: .utf8) ?? ""
            // 本地头：跳过 name + extra 取数据段。
            guard u32(data, Int(localOffset)) == 0x04034b50 else { throw ZipError.corrupt("本地头签名错误") }
            let localNameLength = u16(data, Int(localOffset) + 26) ?? 0
            let localExtraLength = u16(data, Int(localOffset) + 28) ?? 0
            let dataOffset = Int(localOffset) + 30 + Int(localNameLength) + Int(localExtraLength)
            out.append(Entry(
                name: name, method: UInt16(method),
                compressedSize: Int(compressedSize),
                uncompressedSize: Int(uncompressedSize),
                dataOffset: dataOffset))
            let recordLength = 46 + Int(nameLength) + Int(extraLength) + Int(commentLength)
            offset += recordLength
        }
        return out
    }

    /// 单条目解压上限：与 HotUpdateService.maxExtractBytes（25MB）对齐。
    static let maxDecompressedBytes = 25 * 1024 * 1024

    static func extract(_ data: Data, entry: Entry) throws -> Data {
        let start = entry.dataOffset
        guard start + entry.compressedSize <= data.count else { throw ZipError.corrupt("条目数据越界") }
        // 分配前先按声明值校验：防御 zip 炸弹（声明大小超限时直接抛错，
        // 不按声明值预分配大块内存后才在解压阶段失败）。
        guard entry.uncompressedSize >= 0, entry.uncompressedSize <= maxDecompressedBytes else {
            throw ZipError.corrupt("条目解压大小超出限制（\(entry.uncompressedSize) 字节）")
        }
        let raw = data.subdata(in: start..<(start + entry.compressedSize))
        if entry.method == 0 { return raw }
        guard entry.method == 8 else { throw ZipError.corrupt("不支持的压缩方法 \(entry.method)") }
        return try inflate(raw, expected: entry.uncompressedSize)
    }

    /// Compression framework：COMPRESSION_ZLIB 即 raw DEFLATE（RFC1951）。
    static func inflate(_ source: Data, expected: Int) throws -> Data {
        // 声明值先校验再分配：expected 超限（或负数）直接拒绝，杜绝按声明值大块分配。
        guard expected >= 0, expected <= maxDecompressedBytes else {
            throw ZipError.corrupt("解压大小声明超出限制（\(expected) 字节）")
        }
        let capacity = expected > 0 ? expected : 262_144
        var destination = Data(count: capacity)
        let decoded = destination.withUnsafeMutableBytes { dstPtr -> Int in
            source.withUnsafeBytes { srcPtr -> Int in
                compression_decode_buffer(
                    dstPtr.bindMemory(to: UInt8.self).baseAddress!, capacity,
                    srcPtr.bindMemory(to: UInt8.self).baseAddress!, source.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard decoded > 0 else { throw ZipError.corrupt("deflate 解压失败") }
        if expected > 0, decoded != expected {
            throw ZipError.corrupt("解压大小不匹配（\(decoded) / \(expected)）")
        }
        return destination.subdata(in: 0..<decoded)
    }

    /// 从尾部扫描 EOCD（0x06054b50）。
    private static func findEOCD(_ data: Data) throws -> Int {
        let minTail = 22
        guard data.count >= minTail else { throw ZipError.corrupt("不是 zip 文件") }
        let scanStart = max(0, data.count - 66_000)
        var index = data.count - minTail
        while index >= scanStart {
            if u32(data, index) == 0x06054b50 { return index }
            index -= 1
        }
        throw ZipError.corrupt("EOCD 未找到")
    }

    private static func u16(_ data: Data, _ offset: Int) -> Int? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        let b0 = data[data.startIndex + offset]
        let b1 = data[data.startIndex + offset + 1]
        return Int(b0) | (Int(b1) << 8)
    }

    private static func u32(_ data: Data, _ offset: Int) -> Int? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        var value = 0
        for i in 0..<4 {
            value |= Int(data[data.startIndex + offset + i]) << (8 * i)
        }
        return value
    }
}

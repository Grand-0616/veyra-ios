import Foundation
import Security

// MARK: - Keychain 封装（Security framework 原生 API，无第三方库）

/// 敏感值存储：token / 远程存储密码。service 统一 "com.veyra.ios"，account 作键名。
enum KeychainStore {
    private static let service = "com.veyra.ios"

    static func read(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    static func write(_ value: String, account: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    @discardableResult
    static func delete(_ account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        return SecItemDelete(query as CFDictionary) == errSecSuccess
    }
}

/// 后端 REST 客户端：Bearer token + JSON。
/// 端点清单见 analysis/platform-misc.md（Express 后端）。
final class BackendClient {
    static let shared = BackendClient()
    private let store = KeyValueStore.shared

    /// Keychain account：认证 token（kSecClassGenericPassword / com.veyra.ios）。
    private static let tokenAccount = "auth-token"

    var base: String {
        get { store.string("server-base") ?? "" }
        set { store.set(newValue, for: "server-base") }
    }

    var token: String {
        get {
            // Keychain miss 时回读旧 UserDefaults 值（kv.auth-token）迁移到 Keychain，再清掉旧值。
            if let value = KeychainStore.read(Self.tokenAccount), !value.isEmpty { return value }
            if let legacy = store.string("auth-token"), !legacy.isEmpty {
                KeychainStore.write(legacy, account: Self.tokenAccount)
                store.set("", for: "auth-token")
                return legacy
            }
            return ""
        }
        set {
            KeychainStore.write(newValue, account: Self.tokenAccount)
            // 清掉历史遗留在 UserDefaults 的明文旧值（KeyValueStore 无删除 API，置空等价清除）。
            store.set("", for: "auth-token")
        }
    }

    /// 登出 / 失效：彻底移除 Keychain 条目与 UserDefaults 遗留值。
    func clearToken() {
        KeychainStore.delete(Self.tokenAccount)
        store.set("", for: "auth-token")
    }

    /// 局域网 IPv4 判定：10. / 192.168. / 172.16-31. / 127.（含 .local mDNS 主机名）。
    static func isPrivateLANHost(_ host: String) -> Bool {
        if host.hasSuffix(".local") { return true }
        let raw = host.split(separator: ".")
        guard raw.count == 4 else { return false }
        let parts = raw.compactMap { Int($0) }
        // 任一段非数字（compactMap 丢弃后 count<4）即不当作合法 IPv4。
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 192, parts[1] == 168 { return true }
        if parts[0] == 172, (16...31).contains(parts[1]) { return true }
        if parts[0] == 127 { return true }
        return false
    }

    func requireBase() throws -> String {
        let value = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw BridgeError("未配置后端地址") }
        // ATS 折中方案：Info.plist 保留 NSAllowsArbitraryLoads（用户可自填任意
        // http 后端地址，NSExceptionDomains 无法枚举覆盖自填地址），由应用层在此
        // 对外网地址强制 https 前缀，仅放行局域网段（10./192.168./172.16-31./127.）
        // 与 .local 的 http，兼顾自填能力与传输安全。
        let hasScheme = value.range(of: "^[a-zA-Z][a-zA-Z0-9+.-]*://", options: .regularExpression) != nil
        var candidate = value
        if !hasScheme {
            let hostPart = (URL(string: "scheme://\(value)")?.host) ?? value
            candidate = Self.isPrivateLANHost(hostPart) ? "http://\(value)" : "https://\(value)"
        }
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            throw BridgeError("后端地址无效")
        }
        if scheme == "http", !Self.isPrivateLANHost(host) {
            throw BridgeError("外网地址必须使用 https（局域网 10./192.168./172.16-31./127. 允许 http）")
        }
        return candidate
    }

    func url(_ path: String) throws -> URL {
        var text = try requireBase()
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text + path) else { throw BridgeError("后端地址无效") }
        return url
    }

    enum Method: String { case get = "GET", post = "POST", put = "PUT", delete = "DELETE" }

    func request(_ method: Method, _ path: String, body: [String: Any]? = nil, auth: Bool = true, timeout: TimeInterval = 30) async throws -> Any {
        var request = URLRequest(url: try url(path))
        request.httpMethod = method.rawValue
        request.timeoutInterval = timeout
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            guard let payload = SafeJSON.data(withJSONObject: body) else {
                throw BridgeError("请求体序列化失败")
            }
            request.httpBody = payload
        }
        if auth, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw BridgeError("网络错误") }
        let json = (SafeJSON.object(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(http.statusCode) else {
            throw BridgeError(json["error"] as? String ?? "请求失败(\(http.statusCode))")
        }
        return json.isEmpty ? true : json
    }

    func requestRaw(_ method: Method, _ path: String, auth: Bool = true, timeout: TimeInterval = 60) async throws -> Data {
        var request = URLRequest(url: try url(path))
        request.httpMethod = method.rawValue
        request.timeoutInterval = timeout
        if auth, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw BridgeError("请求失败")
        }
        return data
    }
}

/// 账号：登录 / 注册 / 资料 / 改密 / 片单同步 / 头像。
final class AccountService {
    private weak var bridge: BridgeCenter?
    private let store: KeyValueStore
    private let backend = BackendClient.shared
    private(set) var profile: [String: Any] = [:]

    init(bridge: BridgeCenter, store: KeyValueStore) {
        self.bridge = bridge
        self.store = store
        profile = loadProfile()
    }

    var isLoggedIn: Bool { (profile["loggedIn"] as? Bool) ?? false }
    var userId: String { profile["userId"] as? String ?? "" }
    var role: String { profile["role"] as? String ?? "" }
    var isPrivateUnlocked: Bool {
        // 与 Android 对齐：profile 里 unlocked 标志（服务端下发）
        (profile["privateUnlocked"] as? Bool) ?? false
    }

    func accountForeground() {
        guard isLoggedIn else { return }
        Task { try? await refreshProfileNow() }
    }

    private func loadProfile() -> [String: Any] {
        if let text = store.string("account-profile"),
           let data = text.data(using: .utf8),
           let obj = SafeJSON.object(with: data) as? [String: Any] {
            return obj
        }
        return ["userId": "", "username": "", "role": "", "loggedIn": false, "avatar": ""]
    }

    private func saveProfile() {
        if let data = SafeJSON.data(withJSONObject: profile),
           let text = String(data: data, encoding: .utf8) {
            store.set(text, for: "account-profile")
        }
    }

    func profileSnapshot() -> [String: Any] { profile }

    // MARK: dispatch actions

    func login(_ args: [String: Any]) async throws -> [String: Any] {
        try await authPost("/api/login", args)
    }

    func register(_ args: [String: Any]) async throws -> [String: Any] {
        try await authPost("/api/register", args)
    }

    private func authPost(_ path: String, _ args: [String: Any]) async throws -> [String: Any] {
        if let server = args["server"] as? String, !server.isEmpty {
            backend.base = server
        }
        let device: [String: Any] = [
            "name": UIDevice.current.modelName,
            "platform": "ios",
        ]
        var body: [String: Any] = [
            "username": args["username"] as? String ?? "",
            "password": args["password"] as? String ?? "",
            "device": device,
        ]
        if let code = args["code"], let codeText = code as? String, !codeText.isEmpty {
            body["code"] = codeText
        }
        let result = try await backend.request(.post, path, body: body) as? [String: Any] ?? [:]
        if let token = result["token"] as? String { backend.token = token }
        if let user = result["user"] as? [String: Any] {
            profile = user
            profile["loggedIn"] = true
        }
        await resolveAvatarIfNeeded()
        saveProfile()
        bridge?.evaluate("window.hgCloudSynced && window.hgCloudSynced()")
        Task { [weak self] in
            _ = try? await self?.refreshProfileNow()
            self?.bridge?.evaluate("window.hgAccountRefreshed && window.hgAccountRefreshed(\(JSON.stringify(self?.profile ?? [:]) ?? "{}"))")
        }
        return profile
    }

    func logout() async throws -> [String: Any] {
        // 登出时彻底删除 Keychain 中的 token（SecItemDelete），而非只置空。
        backend.clearToken()
        profile = ["userId": "", "username": "", "role": "", "loggedIn": false, "avatar": ""]
        saveProfile()
        return profile
    }

    @discardableResult
    func refreshProfile() async throws -> [String: Any] {
        guard isLoggedIn else { return profile }
        do {
            let user = try await backend.request(.get, "/api/me") as? [String: Any] ?? [:]
            // 单条件匹配：后端返回的 userId 与本地一致才覆盖，
            // 防止后端异常返回他人资料时覆盖本地登录态。
            if let userId = user["userId"] as? String, userId == self.userId {
                profile = user
                profile["loggedIn"] = true
                await resolveAvatarIfNeeded()
                saveProfile()
            }
        } catch {
            // 离线兜底：本地 profile 继续可用
        }
        return profile
    }

    func refreshProfileNow() async throws -> [String: Any] { try await refreshProfile() }

    /// 头像兜底（对齐安卓 AccountService.java:107-124）：
    /// 后端 /api/me 与 login 返回的 avatar 是相对路径（/api/avatar/xxx.jpg），
    /// 前端 app.js:198-201 需要可直接展示的 data URL —— 登录后立即下载转 base64 塞回 profile。
    private func resolveAvatarIfNeeded() async {
        guard let avatar = profile["avatar"] as? String,
              !avatar.isEmpty,
              !avatar.hasPrefix("data:"),
              avatar.hasPrefix("/") else { return }
        var base = backend.base.trimmingCharacters(in: .whitespaces)
        if base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: base + avatar) else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              !data.isEmpty,
              let mime = http.mimeType ?? Self.imageMime(data) else { return }
        profile["avatar"] = "data:\(mime);base64,\(data.base64EncodedString())"
    }

    private static func imageMime(_ data: Data) -> String? {
        guard data.count >= 4 else { return nil }
        let bytes = [UInt8](data.prefix(4))
        if bytes[0] == 0xFF, bytes[1] == 0xD8 { return "image/jpeg" }
        if bytes[0] == 0x89, bytes[1] == 0x50 { return "image/png" }
        if bytes[0] == 0x47, bytes[1] == 0x49 { return "image/gif" }
        if bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46 { return "image/webp" }
        return nil
    }

    func changePassword(_ args: [String: Any]) async throws -> [String: Any] {
        let body: [String: Any] = [
            "oldPassword": args["oldPassword"] as? String ?? "",
            "newPassword": args["newPassword"] as? String ?? "",
        ]
        return try await backend.request(.post, "/api/change-password", body: body) as? [String: Any] ?? [:]
    }

    func sync() async throws -> [String: Any] {
        guard isLoggedIn else { return ["ok": false] }
        let result = try await backend.request(.get, "/api/library?source=hongguo") as? [String: Any] ?? [:]
        return result
    }

    /// choose-avatar：系统图片选择器 → 上传 → hgAvatarUpdated / hgAvatarError。
    func chooseAvatar() async throws -> Bool {
        await withCheckedContinuation { cont in
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = UIApplication.shared.connectedScenes
                    .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else {
                    cont.resume(returning: false)
                    return
                }
                ImagePicker.pick(on: window) { [weak self] imageData in
                    guard let self, let imageData else {
                        self?.bridge?.evaluate("window.hgAvatarError && window.hgAvatarError(\"未选择图片\")")
                        cont.resume(returning: false)
                        return
                    }
                    Task {
                        do {
                            _ = try await self.uploadAvatar(imageData)
                            let refreshed = try await self.refreshProfile()
                            let text = JSON.stringify(refreshed) ?? "{}"
                            self.bridge?.evaluate("window.hgAvatarUpdated && window.hgAvatarUpdated(\(text))")
                            cont.resume(returning: true)
                        } catch {
                            self.bridge?.evaluate("window.hgAvatarError && window.hgAvatarError(\(error.localizedDescription.jsonLiteral))")
                            cont.resume(returning: false)
                        }
                    }
                }
            }
        }
    }

    private func uploadAvatar(_ data: Data) async throws -> Any {
        var request = URLRequest(url: try backend.url("/api/avatar"))
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("Bearer \(backend.token)", forHTTPHeaderField: "Authorization")
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        let (resp, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw BridgeError("头像上传失败")
        }
        return (SafeJSON.object(with: resp)) ?? true
    }

    /// download-targets：{devices:[],storages:[]} —— 设备列表来自后端 devices + 本机。
    func downloadTargets() async throws -> [String: Any] {
        var devices: [[String: Any]] = [[
            "id": "local",
            "name": "iPhone",
            "platform": "ios",
            "local": true,
        ]]
        if isLoggedIn {
            if let remote = try? await backend.request(.get, "/api/devices") as? [String: Any] {
                devices += (remote["devices"] as? [[String: Any]]) ?? []
            }
        }
        var storages: [[String: Any]] = []
        if isLoggedIn {
            if let remote = try? await backend.request(.get, "/api/storages") as? [String: Any] {
                storages = (remote["storages"] as? [[String: Any]]) ?? []
            }
        }
        return ["devices": devices, "storages": storages]
    }
}

/// PHPicker 封装：选择一张图片（JPEG 压缩后回调）。
import PhotosUI

final class ImagePicker: NSObject, PHPickerViewControllerDelegate {
    private var onComplete: ((Data?) -> Void)?
    private static var current: ImagePicker?

    static func pick(on window: UIWindow, complete: @escaping (Data?) -> Void) {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        let instance = ImagePicker()
        instance.onComplete = complete
        picker.delegate = instance
        current = instance
        window.rootViewController?.topMost.present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        defer { ImagePicker.current = nil }
        guard let provider = results.first?.itemProvider,
              provider.canLoadObject(ofClass: UIImage.self) else {
            onComplete?(nil)
            return
        }
        provider.loadObject(ofClass: UIImage.self) { [weak self] object, _ in
            guard let image = object as? UIImage, let jpeg = image.scaledAvatarData() else {
                self?.onComplete?(nil)
                return
            }
            self?.onComplete?(jpeg)
        }
    }
}

extension UIImage {
    func scaledAvatarData(maxSide: CGFloat = 512) -> Data? {
        let scale = min(1, maxSide / max(size.width, size.height))
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: target)
        let rendered = renderer.image { _ in draw(in: CGRect(origin: .zero, size: target)) }
        return rendered.jpegData(compressionQuality: 0.86)
    }
}

extension UIViewController {
    var topMost: UIViewController {
        var top = self
        while let presented = top.presentedViewController { top = presented }
        return top
    }
}

extension UIDevice {
    /// 系统机型（"iPhone15,2" → 展示名简化为 iPhone）。
    var modelName: String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let mirror = Mirror(reflecting: systemInfo.machine.0)
        return mirror.children.reduce(into: "") { result, element in
            guard let value = element.value as? Int8, value != 0 else { return }
            result.append(String(UnicodeScalar(UInt8(bitPattern: value))))
        }
    }
}

// MARK: - HostServices 转发（BridgeCenter 前台激活回调）

extension HostServices {
    func accountForeground() { account.accountForeground() }
}

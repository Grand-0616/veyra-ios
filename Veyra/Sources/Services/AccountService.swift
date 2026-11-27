import Foundation
import Security

/// 后端 REST 客户端：Bearer token + JSON。
/// 端点清单见 analysis/platform-misc.md（Express 后端）。
final class BackendClient {
    static let shared = BackendClient()
    private let store = KeyValueStore.shared

    var base: String {
        get { store.string("server-base") ?? "" }
        set { store.set(newValue, for: "server-base") }
    }

    var token: String {
        get { store.string("auth-token") ?? "" }
        set { store.set(newValue, for: "auth-token") }
    }

    func requireBase() throws -> String {
        let value = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw BridgeError("未配置后端地址") }
        return value.hasPrefix("http") ? value : "http://\(value)"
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
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        if auth, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw BridgeError("网络错误") }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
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
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }
        return ["userId": "", "username": "", "role": "", "loggedIn": false, "avatar": ""]
    }

    private func saveProfile() {
        if let data = try? JSONSerialization.data(withJSONObject: profile),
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
        saveProfile()
        bridge?.evaluate("window.hgCloudSynced && window.hgCloudSynced()")
        Task { [weak self] in
            _ = try? await self?.refreshProfileNow()
            self?.bridge?.evaluate("window.hgAccountRefreshed && window.hgAccountRefreshed(\(JSON.stringify(self?.profile ?? [:]) ?? "{}"))")
        }
        return profile
    }

    func logout() async throws -> [String: Any] {
        backend.token = ""
        profile = ["userId": "", "username": "", "role": "", "loggedIn": false, "avatar": ""]
        saveProfile()
        return profile
    }

    @discardableResult
    func refreshProfile() async throws -> [String: Any] {
        guard isLoggedIn else { return profile }
        do {
            let user = try await backend.request(.get, "/api/me") as? [String: Any] ?? [:]
            if let userId = user["userId"] as? String, userId == self.userId || userId.isEmpty == false {
                profile = user
                profile["loggedIn"] = true
                saveProfile()
            }
        } catch {
            // 离线兜底：本地 profile 继续可用
        }
        return profile
    }

    func refreshProfileNow() async throws -> [String: Any] { try await refreshProfile() }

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
        return (try? JSONSerialization.jsonObject(with: resp)) ?? true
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

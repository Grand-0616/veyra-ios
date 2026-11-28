import Foundation

/// App 版本检查 —— 复刻 Android UpdateManager.java 的动作形状。
/// iOS 端不能自装 ipa：check-update 只报告版本与说明（附 Release 页面链接），
/// download-update 明确抛「暂不支持自动安装」。
final class UpdateService {
    private weak var bridge: BridgeCenter?
    private let store = KeyValueStore.shared

    /// 与 Android RELEASE_API 同仓库（gybeyond1/Veyra）。
    private static let releaseAPI = "https://api.github.com/repos/gybeyond1/Veyra/releases/latest"
    private static let userAgent = "Veyra-iOS-Updater"

    /// 最近一次「有新版」的清单（Android available_manifest 等价），cached-update 用。
    private static let manifestKey = "update-manifest"

    init(bridge: BridgeCenter) {
        self.bridge = bridge
    }

    // MARK: - DispatchHub 入口（cached-update / check-update / download-update）

    func check(action: String, args: [String: Any]) async throws -> Any? {
        switch action {
        case "cached-update":
            return cachedManifest()
        case "check-update":
            return try await fetchStatus()
        case "download-update":
            // Android 走 UpdateManager 下载 apk 并触发安装；iOS 沙盒不允许自装。
            throw BridgeError("iOS 暂不支持自动安装更新，请前往 App Store 或 TestFlight 更新")
        default:
            throw BridgeError("未知请求: \(action)")
        }
    }

    // MARK: - 实现

    private func cachedManifest() -> [String: Any] {
        if let text = store.string(Self.manifestKey),
           let data = text.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }
        return ["status": "none"]
    }

    private func fetchStatus() async throws -> [String: Any] {
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        guard let apiURL = URL(string: Self.releaseAPI) else {
            throw BridgeError("更新检查地址非法")
        }
        var request = URLRequest(url: apiURL)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw BridgeError("GitHub 请求失败")
        }
        if http.statusCode == 404 {
            return ["status": "unpublished"]
        }
        guard (200..<300).contains(http.statusCode) else {
            throw BridgeError("GitHub 请求失败（\(http.statusCode)）")
        }
        guard let release = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BridgeError("GitHub 响应解析失败")
        }
        let tag = (release["tag_name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard !version.isEmpty else { return ["status": "none"] }
        guard Self.isNewer(version, than: current) else {
            store.set(nil, for: Self.manifestKey)
            return ["status": "current"]
        }
        let assets = (release["assets"] as? [Any]) ?? []
        var size = 0
        var downloadURL = ""
        for asset in assets {
            guard let asset = asset as? [String: Any], let name = asset["name"] as? String else { continue }
            if name.lowercased().hasSuffix(".ipa") {
                size = (asset["size"] as? Int) ?? 0
                downloadURL = asset["browser_download_url"] as? String ?? ""
                break
            }
        }
        let manifest: [String: Any] = [
            "status": "available",
            "version": version,
            "currentVersion": current,
            "notes": release["body"] as? String ?? "",
            "size": size,
            "url": release["html_url"] as? String ?? "",
            "downloadUrl": downloadURL,
        ]
        if let encoded = try? JSONSerialization.data(withJSONObject: manifest),
           let text = String(data: encoded, encoding: .utf8) {
            store.set(text, for: Self.manifestKey)
        }
        return manifest
    }

    /// 三段 semver 逐段数值比较（不足补 0）。
    private static func isNewer(_ candidate: String, than current: String) -> Bool {
        func segments(_ text: String) -> [Int] {
            text.split(separator: ".").map { Int($0) ?? 0 }
        }
        let a = segments(candidate)
        let b = segments(current)
        let n = max(a.count, b.count, 3)
        let x = a + Array(repeating: 0, count: max(0, n - a.count))
        let y = b + Array(repeating: 0, count: max(0, n - b.count))
        for (lhs, rhs) in zip(x, y) {
            if lhs != rhs { return lhs > rhs }
        }
        return false
    }
}

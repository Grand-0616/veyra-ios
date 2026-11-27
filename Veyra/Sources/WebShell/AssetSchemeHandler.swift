import Foundation
import WebKit

/// appassets://veyra.local/assets/... → 热更新缓存目录优先，其次 bundle 内置 Web 资源。
/// 等价于 Android 的 WebViewAssetLoader + HotUpdateManager(/assets/)。
final class AssetSchemeHandler: NSObject, WKURLSchemeHandler {
    private weak var bridge: BridgeCenter?
    private var pendingTasks = [Int: WKURLSchemeTask]()

    init(bridge: BridgeCenter) {
        self.bridge = bridge
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        pendingTasks[ObjectIdentifier(task).hashValue] = task
        Task.detached(priority: .userInitiated) { [weak self, weak task] in
            guard let self, let task else { return }
            let response = self.serve(url: task.request.url)
            await MainActor.run {
                guard let task, self.pendingTasks.removeValue(forKey: ObjectIdentifier(task).hashValue) != nil else { return }
                switch response {
                case .success(let (mime, data)):
                    guard let url = task.request.url else { return }
                    task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: Int64(data.count), textEncodingName: "utf-8"))
                    task.didReceive(data)
                    task.didFinish()
                case .failure(let message):
                    task.didFailWithError(NSError(domain: "Veyra.Assets", code: 404, userInfo: [NSLocalizedDescriptionKey: message]))
                }
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        pendingTasks.removeValue(forKey: ObjectIdentifier(urlSchemeTask).hashValue)
    }

    private enum ServeResult {
        case success(String, Data)
        case failure(String)
    }

    private func serve(url: URL?) -> ServeResult {
        guard let url else { return .failure("no url") }
        var path = url.path
        // appassets://veyra.local/assets/app.html → path = /assets/app.html
        if path.hasPrefix("/assets/") { path = String(path.dropFirst("/assets/".count)) }
        else if path.hasPrefix("/") { path = String(path.dropFirst()) }
        let name = path.replacingOccurrences(of: "/", with: "__")
        if path.isEmpty { return .failure("empty path") }

        // 1) 热更新缓存目录（HotUpdate 落地的 ui/theme 资源）
        if let hotRoot = HotUpdateService.shared.currentRoot() {
            let target = hotRoot.appendingPathComponent(path)
            if let data = try? Data(contentsOf: target) {
                return .success(mimeType(for: path), data)
            }
        }
        // 2) bundle 内置 Web 资源（folder reference，路径原样）
        if let url = Bundle.main.url(forResource: (name as NSString).deletingPathExtension, withExtension: (name as NSString).pathExtension) {
            if let data = try? Data(contentsOf: url) {
                return .success(mimeType(for: path), data)
            }
        }
        // folder reference 场景：按原始相对路径找
        if let webRoot = Bundle.main.url(forResource: "Web", withExtension: nil) {
            let target = webRoot.appendingPathComponent(path)
            if let data = try? Data(contentsOf: target) {
                return .success(mimeType(for: path), data)
            }
        }
        return .failure("not found: \(path)")
    }

    private func mimeType(for path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "html": return "text/html"
        case "css": return "text/css"
        case "js": return "application/javascript"
        case "json": return "application/json"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "mp4": return "video/mp4"
        case "pem": return "application/x-pem-file"
        default: return "application/octet-stream"
        }
    }
}

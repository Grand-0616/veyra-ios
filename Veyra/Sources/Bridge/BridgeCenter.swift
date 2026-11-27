import Foundation
import UIKit
import WebKit

/// 桥中枢：复刻 Android 端 Bridge 类的完整行为。
/// JS→Native：shim.js 把所有调用 post 到 messageHandlers.veyra；
/// Native→JS：NativeCallbacks.resolve/reject + window.hg*/veyra* 事件回调 + __VeyraSyncCache 同步缓存。
final class BridgeCenter: NSObject, WKScriptMessageHandler {
    weak var webView: WKWebView?
    private weak var host: ShellController?
    private(set) var dispatch: DispatchHub!

    init(host: ShellController) {
        self.host = host
        super.init()
        self.dispatch = DispatchHub(bridge: self)
    }

    // MARK: - UserContent

    func makeUserContentController() -> WKUserContentController {
        let ucc = WKUserContentController()
        ucc.add(self, name: "veyra")

        // __VeyraSyncCache 必须在任何页面脚本之前可用（deviceProfile 首帧同步返回）
        let cacheScript = "window.__VeyraSyncCache = \(syncCacheJSON());"
        ucc.addUserScript(WKUserScript(source: cacheScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))

        if let shimURL = Bundle.main.url(forResource: "shim", withExtension: "js"),
           let shim = try? String(contentsOf: shimURL, encoding: .utf8) {
            ucc.addUserScript(WKUserScript(source: shim, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        return ucc
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        guard let kind = body["kind"] as? String else { return }
        switch kind {
        case "request":
            let id = body["id"] as? String ?? ""
            let action = body["action"] as? String ?? ""
            let argsText = body["args"] as? String ?? "{}"
            dispatch.submit(requestId: id, action: action, argsText: argsText)
        case "toast":
            ToastCenter.shared.show(body["message"] as? String ?? "")
        case "qrScan":
            dispatch.services.qrScan { [weak self] ok, message in
                self?.evaluate("window.hgQrScan && window.hgQrScan(\(ok.jsonLiteral), \(message.jsonLiteral))")
            }
        case "startLoginHost":
            _ = dispatch.services.textRelay?.ensureStarted()
            pushSyncCache()
        case "bingeDrag":
            dispatch.services.bingeEngine?.drag(
                phase: body["phase"] as? String ?? "move",
                dy: body["dy"] as? Double ?? 0,
                velocity: body["velocity"] as? Double ?? 0)
        case "setDetailMode":
            host?.setDetailMode(body["enabled"] as? Bool ?? false)
        case "setBackEnabled":
            BackGestureCenter.shared.enabled = body["enabled"] as? Bool ?? true
        case "setTvTheme", "setTvCapture":
            break // 手机端 TV 专属，iOS 端 no-op
        case "inputEdit":
            break
        default:
            break
        }
    }

    // MARK: - 同步缓存与事件推送

    /// 组装 __VeyraSyncCache（deviceProfile / relayInfo / tvLoginInfo）。
    func syncCacheJSON() -> String {
        var cache: [String: String] = [:]
        let profile: [String: Any] = [
            "type": UIDevice.current.userInterfaceIdiom == .pad ? "tablet" : "phone",
            "tv": false,
            "tablet": UIDevice.current.userInterfaceIdiom == .pad,
            "model": UIDevice.current.modelName,
        ]
        cache["deviceProfile"] = JSON.stringify(profile)
        cache["relayInfo"] = JSON.stringify(dispatch.services.relayInfoSnapshot())
        cache["tvLoginInfo"] = JSON.stringify(["ready": false, "reason": "relay-offline"])
        return JSON.stringify(cache) ?? "{}"
    }

    /// 页面在跑时更新同步缓存（中继服务启动、登录码刷新后）。
    func pushSyncCache() {
        evaluate("window.__VeyraSyncCache = \(syncCacheJSON());")
    }

    /// Android publishWindowInsets 等价：状态栏/安全区 insets（dp）。
    func pushInsets() {
        guard let window = host?.view.window else { return }
        let safe = window.safeAreaInsets
        let scale = window.screen.scale
        let status = safe.top / scale
        let bottom = safe.bottom / scale
        let left = safe.left / scale
        evaluate("window.hgWindowInsets && window.hgWindowInsets(\(Double(status).decimal(2)))")
        evaluate("window.hgSafeInsets && window.hgSafeInsets && window.hgSafeInsets(\(Double(bottom).decimal(2)), \(Double(left).decimal(2)))")
    }

    func handleForeground() {
        evaluate("window.hgResume && window.hgResume()")
        dispatch.services.accountForeground()
    }

    func handleBackground() {}

    /// 安全线程模型：WKWebView evaluateJavaScript 只能主线程。
    func evaluate(_ script: String) {
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(script, completionHandler: nil)
        }
    }

    func resolve(requestId: String, result: Any?) {
        let data = JSON.encodeBridgeValue(result)
        evaluate("window.NativeCallbacks.resolve(\(requestId.jsonLiteral), \(data))")
    }

    func reject(requestId: String, message: String) {
        evaluate("window.NativeCallbacks.reject(\(requestId.jsonLiteral), \(message.jsonLiteral))")
    }
}

// MARK: - JSON 工具

enum JSON {
    static func stringify(_ value: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    /// dispatch 返回值 → NativeCallbacks.resolve 的第二个实参。
    /// JSONObject/Array → 原样；Boolean/Number → 字面量；String → JSON 引号；nil → null。
    static func encodeBridgeValue(_ value: Any?) -> String {
        switch value {
        case .none: return "null"
        case let bool as Bool: return bool ? "true" : "false"
        case let number as NSNumber: return number.stringValue
        case let string as String: return string.jsonLiteral
        default:
            return stringify(value) ?? "null"
        }
    }
}

extension String {
    var jsonLiteral: String {
        let data = (try? JSONSerialization.data(withJSONObject: self)) ?? Data("".utf8)
        return String(data: data, encoding: .utf8) ?? "\"\""
    }
}

extension Double {
    func decimal(_ places: Int) -> String {
        String(format: "%.\(places)f", self)
    }
}

extension Bool {
    var jsonLiteral: String { self ? "true" : "false" }
}

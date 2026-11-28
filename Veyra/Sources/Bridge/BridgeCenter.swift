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
        // 播放器关闭 → 恢复前端状态（修返回白屏）：
        // 刷剧形态下（全屏播放器关闭=没有画面垫底，海报会永久盖住首页）直接退出刷剧；
        // 普通播放则照常 hgResume（__bingeSync/刷新进度）。
        NotificationCenter.default.addObserver(
            forName: .veyraPlayerDidClose, object: nil, queue: .main
        ) { [weak self] _ in
            self?.evaluate("""
            (function () {
              var inBinge = document.body.classList.contains('binge')
                || (document.getElementById('app') || {classList:{contains:function(){return false}}}).classList.contains('binge');
              if (inBinge && typeof window.exitBingeMode === 'function') { window.exitBingeMode(); return; }
              if (typeof window.hgResume === 'function') window.hgResume();
            })();
            """)
        }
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
            // TODO: LanTextRelay 局域网扫码中继未实现（DeviceLinkService.textRelay 恒 nil）。
            // app.js:326 依赖 window.AndroidHost.startLoginHost() 同步返回 JSON，
            // 改异步 request 会破坏调用形状；当前 relay 为空实现，保持同步语义 + pushSyncCache。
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
        // safeAreaInsets 已是 point 单位（= dp），与安卓 dp 语义对齐；不做 scale 换算。
        let safe = window.safeAreaInsets
        let status = safe.top
        let bottom = safe.bottom
        let left = safe.left
        evaluate("window.hgWindowInsets && window.hgWindowInsets(\(Double(status).decimal(2)))")
        evaluate("window.hgSafeInsets && window.hgSafeInsets && window.hgSafeInsets(\(Double(bottom).decimal(2)), \(Double(left).decimal(2)))")
    }

    func handleForeground() {
        evaluate("window.hgResume && window.hgResume()")
        dispatch.services.accountForeground()
        dispatch.services.device.startHeartbeat()  // 首次前台才启动周期心跳（幂等）
    }

    /// Android MainActivity.java:564 等价：window.hgTheme(<dark 布尔>) 推送系统明暗。
    func pushTheme() {
        let dark = UITraitCollection.current.userInterfaceStyle == .dark
        evaluate("window.hgTheme && window.hgTheme(\\(dark.jsonLiteral))")
    }

    func handleBackground() {}

    /// 安全线程模型：WKWebView evaluateJavaScript 只能主线程。
    /// 已在主线程时同步直调，避免 async 双跳导致的时序偏移。
    func evaluate(_ script: String) {
        if Thread.isMainThread {
            webView?.evaluateJavaScript(script, completionHandler: nil)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.webView?.evaluateJavaScript(script, completionHandler: nil)
            }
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
              let data = SafeJSON.data(withJSONObject: value, options: [.sortedKeys]),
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
        // 根因修复：裸字符串是非法 JSON 顶层类型，NSJSONSerialization 会抛
        // NSException（try? 接不住 → abort）。必须加 .fragmentsAllowed，
        // 并走 SafeJSON 的 ObjC @try/@catch 护栏，失败再手动转义兜底。
        if let data = SafeJSON.data(withJSONObject: self, options: [.fragmentsAllowed]),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        let escaped = self
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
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

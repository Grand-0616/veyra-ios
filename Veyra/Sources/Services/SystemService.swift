import Foundation
import UIKit

/// 配置 / 状态类动作（对应 MainActivity dispatch 的系统段）。
final class SystemService {
    private weak var bridge: BridgeCenter?
    private let store: KeyValueStore

    init(bridge: BridgeCenter, store: KeyValueStore) {
        self.bridge = bridge
        self.store = store
    }

    // server-base：JSONObject（登录页预填用）。
    // Android ServerConfig.get() 形状：{"base": "..."} —— 见 bridge-contract.md 2.5。
    func serverBase() -> [String: Any] {
        ["base": store.string("server-base") ?? ""]
    }

    func isDark() -> Bool {
        let style = UITraitCollection.current.userInterfaceStyle
        return style == .dark
    }

    /// 屏幕物理圆角 dp（iPhone 主流 55px 左右；DPI 圆角盒取值与 CSS mask 对齐）。
    func screenCorners() -> [String: Any] {
        let radius = UIScreen.main.value(forKey: "displayCornerRadius") as? CGFloat ?? 0
        let dp = Double(radius / UIScreen.main.scale)
        return ["topLeft": dp, "topRight": dp, "bottomRight": dp, "bottomLeft": dp]
    }

    func statusInsetDp() -> Double {
        let window = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        guard let window else { return 20 }
        // safeAreaInsets 单位就是 point（= 安卓 dp），不做 scale 换算。
        return Double(window.safeAreaInsets.top)
    }

    /// [bottomDp, leftDp]
    func safeInsets() -> [Double] {
        let window = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        guard let window else { return [0, 0] }
        // safeAreaInsets 单位就是 point（= 安卓 dp），不做 scale 换算。
        return [
            Double(window.safeAreaInsets.bottom),
            Double(window.safeAreaInsets.left),
        ]
    }

    func appVersion() -> String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }

    func crashLog() -> String {
        // 崩溃日志：v1 无内置采集，返回空（页面会隐藏入口）
        ""
    }

    func quit() {
        DispatchQueue.main.async { exit(0) }
    }

    func openUrl(_ args: [String: Any]) throws -> [String: Any] {
        guard let raw = args["url"] as? String,
              let url = URL(string: raw),
              url.scheme == "http" || url.scheme == "https" else {
            return ["ok": false, "error": "不支持的链接"]
        }
        DispatchQueue.main.async { UIApplication.shared.open(url) }
        return ["ok": true]
    }

    func copyText(_ args: [String: Any]) -> Bool {
        guard let text = args["text"] as? String else { return false }
        UIPasteboard.general.string = text
        return true
    }
}

/// 代理配置（get-proxy / set-proxy / get-proxy-mode / set-proxy-mode / test-proxy）。
/// 端侧不实际代理流量（iOS 无全局 VPN 权限语义），仅保存配置供后端模式使用。
final class ProxyService {
    private weak var bridge: BridgeCenter?
    private let store: KeyValueStore

    init(bridge: BridgeCenter, store: KeyValueStore) {
        self.bridge = bridge
        self.store = store
    }

    func getProxy() -> String { store.string("proxy-value") ?? "" }

    func setProxy(_ args: [String: Any]) throws -> Bool {
        store.set(args["value"] as? String ?? "", for: "proxy-value")
        return true
    }

    func getMode() -> String { store.string("proxy-mode") ?? "" }

    func setMode(_ args: [String: Any]) throws -> Bool {
        store.set(args["value"] as? String ?? "", for: "proxy-mode")
        return true
    }

    /// 简单 TCP 连通性探测。
    func testProxy() async throws -> [String: Any] {
        let value = getProxy()
        guard let url = URL(string: value), let host = url.host, let port = url.port else {
            throw BridgeError("代理地址无效")
        }
        let start = Date()
        let ok = (try? await withCheckedThrowingContinuation { (cont: CheckedContinuation<Bool, Error>) in
            let queue = DispatchQueue(label: "veyra.proxytest")
            var client = NetworkServiceProxy.tcpTest(host: host, port: port, timeout: 6)
            client.onResult = { cont.resume(returning: $0) }
            client.start(queue)
        }) ?? false
        guard ok else { throw BridgeError("连接失败") }
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        return ["ok": true, "ms": ms]
    }
}

/// 系统代理探测的最小 TCP 客户端（Network.framework）。
import Network

final class NetworkServiceProxy {
    private let connection: NWConnection
    var onResult: ((Bool) -> Void)?
    private var timer: DispatchWorkItem?
    private let timeout: TimeInterval

    static func tcpTest(host: String, port: Int, timeout: TimeInterval) -> NetworkServiceProxy {
        NetworkServiceProxy(host: host, port: port, timeout: timeout)
    }

    private init(host: String, port: Int, timeout: TimeInterval) {
        self.timeout = timeout
        connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: UInt16(clamping: port)) ?? 80,
            using: .tcp)
    }

    func start(_ queue: DispatchQueue) {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.finish(true)
            case .failed, .cancelled:
                self.finish(false)
            default:
                break
            }
        }
        // 使用调用方传入的 timeout 参数（替换原硬编码 6s）。
        let work = DispatchWorkItem { [weak self] in self?.finish(false) }
        timer = work
        queue.asyncAfter(deadline: .now() + timeout, execute: work)
        connection.start(queue: queue)
    }

    private func finish(_ ok: Bool) {
        timer?.cancel()
        connection.cancel()
        onResult?(ok)
    }
}

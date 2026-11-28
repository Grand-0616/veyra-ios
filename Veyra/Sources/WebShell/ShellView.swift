import SwiftUI
import WebKit

/// 全屏 WebView 壳：加载 appassets://veyra.local/assets/app.html，
/// 注入 shim.js 复刻 AndroidHost 桥，接管返回手势与主题。
struct ShellView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> ShellController {
        ShellController()
    }

    func updateUIViewController(_ controller: ShellController, context: Context) {}
}

final class ShellController: UIViewController {
    var webView: WKWebView!
    var bridge: BridgeCenter!

    override var preferredStatusBarStyle: UIStatusBarStyle {
        // 跟随主题：由 bridge 更新 overrideUserInterfaceStyle 后系统自动适配
        .default
    }

    override var prefersStatusBarHidden: Bool { detailMode }
    override var prefersHomeIndicatorAutoHidden: Bool { detailMode }

    /// Android 端详情页沉浸模式等价：隐藏状态栏 + Home 指示条。
    private var detailMode = false
    func setDetailMode(_ enabled: Bool) {
        detailMode = enabled
        setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        bridge = BridgeCenter(host: self)

        let config = WKWebViewConfiguration()
        config.userContentController = bridge.makeUserContentController()
        config.setURLSchemeHandler(AssetSchemeHandler(bridge: bridge), forURLScheme: "appassets")
        config.allowsAirPlayForMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.suppressesIncrementalRendering = false
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .systemBackground
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bounces = false
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(webView)
        webView.frame = view.bounds
        self.webView = webView
        bridge.webView = webView

        // 与 Android UI_URL = https://appassets.androidplatform.net/assets/app.html 等价：
        // scheme handler 把 /assets/ 映射到 Web 资源根（优先热更新缓存目录，其次 bundle 内置）。
        webView.load(URLRequest(url: URL(string: "appassets://veyra.local/assets/app.html")!))

        navigationController?.setNavigationBarHidden(true, animated: false)

        // 返回手势：BackGestureCenter.enabled 由桥 setBackEnabled 控制。
        view.addGestureRecognizer(edgePanGesture)
        // 前后台切换推送（viewWillAppear 只覆盖导航返回，覆盖冷后台唤醒）。
        observeForeground()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        webView?.frame = view.bounds
        bridge?.pushInsets()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        bridge?.handleForeground()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        bridge?.handleBackground()
    }

    // MARK: - 前后台切换 / 主题

    private var foregroundObservers: [NSObjectProtocol] = []

    /// Android onRestart/onResume 等价：回前台时重新推送 insets 并触发 hgResume。
    private func observeForeground() {
        let center = NotificationCenter.default
        let handler: (Notification) -> Void = { [weak self] _ in
            guard let self else { return }
            self.bridge?.pushInsets()
            self.bridge?.handleForeground()
        }
        foregroundObservers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main, using: handler))
        foregroundObservers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main, using: handler))
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            bridge?.pushTheme()
        }
    }

    // MARK: - 返回手势（BackGestureCenter + edge pan → window.hgBack）

    private lazy var edgePanGesture: UIScreenEdgePanGestureRecognizer = {
        let gesture = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleEdgePan(_:)))
        gesture.edges = .left
        gesture.delegate = self
        return gesture
    }()

    @objc private func handleEdgePan(_ gesture: UIScreenEdgePanGestureRecognizer) {
        guard gesture.state == .ended else { return }
        // hgBack() 返回 true 表示页面自行消费了返回；false 时回退到原生 pop/dismiss。
        webView?.evaluateJavaScript("window.hgBack ? window.hgBack() : false") { [weak self] result, _ in
            guard let self, (result as? Bool) != true else { return }
            if let nav = self.navigationController, nav.viewControllers.count > 1 {
                nav.popViewController(animated: true)
            } else {
                self.dismiss(animated: true)
            }
        }
    }
}

extension ShellController: UIGestureRecognizerDelegate {
    /// 与 UIViewController 自定义过渡 / WebView 内部手势避让：仅当 BackGestureCenter 开启时识别。
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        false
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer === edgePanGesture ? BackGestureCenter.shared.enabled : true
    }
}

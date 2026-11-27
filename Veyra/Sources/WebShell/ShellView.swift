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
}

import SwiftUI
import UIKit

@main
struct VeyraApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            ShellView()
                .ignoresSafeArea(.container)
            // 状态栏交给 ShellController.prefersStatusBarHidden（跟 detailMode，
            // 全屏播放/详情时隐藏，其余显示）；这里不再强制常隐。
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    /// 锁定竖屏（iPhone），iPad 交给 Info.plist 的多方向配置。
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .pad
            ? .all
            : .portrait
    }
}

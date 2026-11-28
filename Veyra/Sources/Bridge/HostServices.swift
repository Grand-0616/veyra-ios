import Foundation
import UIKit

/// 服务聚合器：DispatchHub 的各模块入口。
/// ContentService / PlayerService / DownloadService 等由对应实现文件提供具体类型，
/// 这里只持有与装配。所有服务通过它互访（等价 Android 端 MainActivity 的字段）。
final class HostServices {
    let bridge: BridgeCenter
    let store: KeyValueStore
    let system: SystemService
    let account: AccountService
    let device: DeviceLinkService
    let content: ContentService
    let player: PlayerService
    let binge: BingeService
    let download: DownloadService
    let remote: RemoteStorageService
    let proxy: ProxyService
    let hotUpdate: HotUpdateService
    let update: UpdateService

    init(bridge: BridgeCenter) {
        self.bridge = bridge
        let store = KeyValueStore.shared
        self.store = store
        let account = AccountService(bridge: bridge, store: store)
        self.account = account
        self.system = SystemService(bridge: bridge, store: store)
        let device = DeviceLinkService(bridge: bridge, store: store, account: account)
        self.device = device
        let content = ContentService(bridge: bridge, store: store, account: account)
        self.content = content
        self.player = PlayerService(bridge: bridge, content: content, account: account)
        self.binge = BingeService(bridge: bridge, player: self.player)
        self.download = DownloadService(bridge: bridge, account: account, content: content)
        self.remote = RemoteStorageService(bridge: bridge)
        self.proxy = ProxyService(bridge: bridge, store: store)
        self.hotUpdate = HotUpdateService(bridge: bridge, store: store)
        self.update = UpdateService(bridge: bridge)
        content.attach(device: device)
        // 远程存储传输钩子：把下载任务的本地产物供给 WebDAV 上传。
        RemoteStorageService.payloadProvider = { [weak download] id in
            download?.transferPayload(id)
        }
    }
}

// MARK: - KeyValueStore（SharedPreferences / AppStore 等价）

/// Android 端：SharedPreferences("chengzi-settings"/"chengzi-auth"…) + AppStore 缓存。
/// iOS 端统一 UserDefaults(JSON) + Keychain(token)。
final class KeyValueStore {
    static let shared = KeyValueStore()
    private let defaults = UserDefaults.standard
    /// UserDefaults 读-改-写不是原子操作，串行队列保护 cachedWrite 避免并发丢写。
    private let ioQueue = DispatchQueue(label: "veyra.kvstore")

    func string(_ key: String) -> String? { defaults.string(forKey: "kv.\(key)") }
    func set(_ value: String?, for key: String) { defaults.set(value ?? "", forKey: "kv.\(key)") }

    func bool(_ key: String, default def: Bool = false) -> Bool {
        defaults.object(forKey: "kv.\(key)") == nil ? def : defaults.bool(forKey: "kv.\(key)")
    }
    func set(_ value: Bool, for key: String) { defaults.set(value, forKey: "kv.\(key)") }

    func double(_ key: String, default def: Double = 0) -> Double {
        defaults.object(forKey: "kv.\(key)") == nil ? def : defaults.double(forKey: "kv.\(key)")
    }
    func set(_ value: Double, for key: String) { defaults.set(value, forKey: "kv.\(key)") }

    func object(_ key: String) -> Any? { defaults.dictionary(forKey: "kv.\(key)") }
    func setObject(_ value: [String: Any], for key: String) { defaults.set(value, forKey: "kv.\(key)") }

    /// AppStore（cached 动作）：内容缓存字典，独立命名空间。
    func cachedRead(_ key: String) -> Any? {
        let cache = defaults.dictionary(forKey: "veyra.appstore") ?? [:]
        return (cache[key] as? String).flatMap { text in
            text.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) }
        }
    }
    func cachedWrite(_ key: String, value: String) {
        ioQueue.sync {
            var cache = defaults.dictionary(forKey: "veyra.appstore") ?? [:]
            cache[key] = value
            defaults.set(cache, forKey: "veyra.appstore")
        }
    }
    func cachedClear() { defaults.removeObject(forKey: "veyra.appstore") }
}

// MARK: - Toast

final class ToastCenter {
    static let shared = ToastCenter()
    private var toastView: UILabel?
    private var hideWorkItem: DispatchWorkItem?

    func show(_ message: String) {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = UIApplication.shared.connectedScenes
                .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else { return }
            if let existing = self.toastView { existing.removeFromSuperview() }
            self.hideWorkItem?.cancel()

            let label = UILabel()
            label.text = text
            label.textColor = .white
            label.backgroundColor = UIColor.black.withAlphaComponent(0.78)
            label.font = .systemFont(ofSize: 14, weight: .medium)
            label.textAlignment = .center
            label.numberOfLines = 0
            label.layer.cornerRadius = 10
            label.clipsToBounds = true
            let inset: CGFloat = 14
            label.frame.size = CGSize(width: min(window.bounds.width - 60, text.size(withAttributes: [.font: label.font!]).width + inset * 2), height: .greatestFiniteMagnitude)
            label.sizeToFit()
            label.frame.size.width += inset * 2
            label.frame.size.height += inset
            label.frame.origin = CGPoint(
                x: (window.bounds.width - label.bounds.width) / 2,
                y: window.bounds.height - label.bounds.height - window.safeAreaInsets.bottom - 90)
            window.addSubview(label)
            self.toastView = label

            let work = DispatchWorkItem { [weak self] in
                UIView.animate(withDuration: 0.25, animations: { label.alpha = 0 }, completion: { _ in
                    label.removeFromSuperview()
                    if self?.toastView === label { self?.toastView = nil }
                })
            }
            self.hideWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: work)
        }
    }
}

// MARK: - 返回手势（edge swipe → window.hgBack）

final class BackGestureCenter {
    static let shared = BackGestureCenter()
    var enabled = false
}

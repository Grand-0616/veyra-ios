import Foundation
import UIKit

/// 设备互联 —— 复刻 Android DeviceLink.java（后端中继部分）。
/// v1 范围：device-rename / device-revoke / download-dispatch 三个纯后端调用 + 心跳注册（heartbeat，由 startHeartbeat() 周期驱动）。
/// 裁剪：LanTextRelay 局域网 TCP 扫码登录（8765-8784）不做 —— startLoginHost 走 textRelay?（nil 安全）、
/// tvLoginInfo 在 BridgeCenter 里已固定 {ready:false, reason:"relay-offline"}；qrScan 直接回调失败。
final class DeviceLinkService {
    private weak var bridge: BridgeCenter?
    private let store: KeyValueStore
    private let account: AccountService

    /// 心跳间隔（Android 5 分钟）。heartbeat() 由 startHeartbeat() 周期循环调用。
    static let heartbeatInterval: TimeInterval = 300

    init(bridge: BridgeCenter?, store: KeyValueStore, account: AccountService) {
        self.bridge = bridge
        self.store = store
        self.account = account
        // 周期心跳延迟到启动完成后（错开冷启动窗口，避免与首屏加载争资源）。
        // startHeartbeat() 由 BridgeCenter 首次 handleForeground 时触发。
    }

    // MARK: - 周期心跳（Android 5 分钟一次的 device register）

    private var heartbeatTask: Task<Void, Never>?

    /// 周期注册循环：300s 间隔（heartbeatInterval），未登录时心跳内部自行跳过。
    func startHeartbeat() {
        guard heartbeatTask == nil else { return }
        heartbeatTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                _ = try? await self.heartbeat()
                try? await Task.sleep(nanoseconds: UInt64(Self.heartbeatInterval * 1_000_000_000))
            }
        }
    }

    // MARK: - DispatchHub 动作

    func rename(_ args: [String: Any]) async throws -> Any? {
        let id = args["id"] as? String ?? ""
        let name = args["name"] as? String ?? ""
        guard !id.isEmpty else { throw BridgeError("缺少设备 id") }
        return try await BackendClient.shared.request(
            .post, "/api/devices/rename", body: ["id": id, "name": name])
    }

    func revoke(_ args: [String: Any]) async throws -> Any? {
        let id = args["id"] as? String ?? ""
        let code = args["code"] as? String ?? ""
        guard !id.isEmpty else { throw BridgeError("缺少设备 id") }
        let digits = String(code.filter { $0.isNumber })
        guard digits.count == 6 else { throw BridgeError("请输入 6 位动态码") }
        return try await BackendClient.shared.request(
            .delete, "/api/devices/\(id)", body: ["code": digits])
    }

    /// Web / 电脑端「下载到手机」：dispatch 指令经后端中转，本机轮询收到后执行。
    /// 这里是发起侧（把别人的下载指令发给自己 / 其他设备），body 透传后端。
    func downloadDispatch(_ args: [String: Any]) async throws -> Any? {
        return try await BackendClient.shared.request(.post, "/api/download/dispatch", body: args)
    }

    // MARK: - 设备注册（心跳）

    /// 注册 / 心跳：POST /api/devices/register。
    /// body 照 Android DeviceLink.register：{id,name,model,brand,platform,android,appVersion,lan,tasks,remotes}。
    /// 后端会顺带 storages.syncDevice 把本机远程存储配置同步给同账号的其他端。
    /// v1 限制：tasks=[]（下载任务列表属 DownloadService 域，无互访通道）、lan 空壳（TCP 中继已裁）。
    /// 调用方：startHeartbeat() 的 300s 周期循环（构造时启动）。
    func heartbeat() async throws -> Any? {
        guard await MainActor.run(body: { account.isLoggedIn }) else { return nil }
        let device = await registerBody()
        return try await BackendClient.shared.request(.post, "/api/devices/register", body: device)
    }

    private func registerBody() async -> [String: Any] {
        let processInfo = ProcessInfo.processInfo
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        // UIDevice.current 属 MainActor 隔离对象：包 await MainActor.run 读取（heartbeat 异步上下文）。
        let deviceInfo = await MainActor.run {
            (
                name: UIDevice.current.name,
                model: UIDevice.current.modelName,
                vendor: UIDevice.current.identifierForVendor?.uuidString
            )
        }
        let deviceId = await deviceId()
        return [
            "id": deviceId,
            "name": deviceInfo.name,
            "model": deviceInfo.model,
            "brand": "Apple",
            "platform": "ios",
            "android": "\(processInfo.operatingSystemVersion.majorVersion).\(processInfo.operatingSystemVersion.minorVersion).\(processInfo.operatingSystemVersion.patchVersion)",
            "appVersion": version,
            "lan": ["url": "", "token": "", "port": 0],
            "tasks": [] as [[String: Any]],
            // 远程存储配置随心跳上报（publicView 之外还要含 type/host/port/share/path/user/pass，
            // 后端 normalize 需要完整字段；pass 留空时后端沿用旧值）。
            "remotes": RemoteStorageService.storedServers(),
        ]
    }

    /// 稳定设备 ID：identifierForVendor 去横线加前缀，存 KeyValueStore 兜底（换机/重装后不变的是 vendor id 语义）。
    func deviceId() async -> String {
        if let saved = store.string("device-id"),
           saved.range(of: "^[A-Za-z0-9_-]{8,64}$", options: .regularExpression) != nil {
            return saved
        }
        // UIDevice.current.identifierForVendor 主线程隔离：包 await MainActor.run 访问。
        let vendor = await MainActor.run {
            UIDevice.current.identifierForVendor?.uuidString.replacingOccurrences(of: "-", with: "") ?? ""
        }
        let id = "veyra" + (vendor.isEmpty ? Self.randomId(16) : vendor.lowercased())
        store.set(id, for: "device-id")
        return id
    }

    // MARK: - 局域网中继（v1 裁剪占位）

    /// LanTextRelay 存根：BridgeCenter 的 `services.textRelay?.ensureStarted()` 走 nil 安全路径。
    final class TextRelayStub {
        @discardableResult
        func ensureStarted() -> Bool { false }
    }

    private static func randomId(_ length: Int) -> String {
        let bytes = (0..<16).map { _ in UInt8.random(in: 0...255) }
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(length))
    }
}

// MARK: - BridgeCenter 引用的 HostServices 成员（设备互联域）
// BridgeCenter.userContentController / syncCacheJSON 需要 services.qrScan / services.textRelay / services.relayInfoSnapshot()。
// 全仓 grep 确认当前无其他 extension HostServices 声明这三个成员，不会冲突。
// accountForeground()（AccountService.swift:91）与 bingeEngine（BingeService 域）的扩展缺失归各自域负责人。

extension HostServices {
    /// 扫码（TV 扫码登录流程）：iOS v1 未实现相机扫码，直接回调失败，前端 hgQrScan(false, …) 收到提示。
    func qrScan(_ callback: @escaping (Bool, String) -> Void) {
        callback(false, "iOS 端暂未支持扫码")
    }

    /// 局域网文字中继：v1 裁剪，返回 nil（BridgeCenter startLoginHost 用可选链，安全）。
    var textRelay: DeviceLinkService.TextRelayStub? { nil }

    /// relayInfo 快照（syncCacheJSON 的 cache["relayInfo"]）：空壳结构。
    func relayInfoSnapshot() -> [String: Any] {
        ["url": "", "address": "", "port": 0, "bgUrl": ""]
    }
}

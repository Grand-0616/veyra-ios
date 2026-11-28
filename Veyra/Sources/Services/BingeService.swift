import Foundation

/// 刷剧模式：复刻安卓 BingeEngine 的核心编排（iOS v1 简化）。
/// 前端侧持有 localStorage 键 veyra.binge.v2 / veyra.binge.pool.v2 / veyra.binge.seen.v1
/// （恢复状态 / 随机池 / 已看过标记），原生只负责：
///  1. 随机剧单池（binge-random）与 append；
///  2. start 时把整池作为 queue 交给 PlayerService —— PlayerViewController 播完一部
///     所有集后自动换下一部（连播）；
///  3. next / prev 手动换剧、detail 暂停并回 hgBingeAction、full 进指定集；
///  4. 换剧时 evaluate window.hgBingeUpdate(...)（bridge-contract.md §三契约回调）。
/// iOS v1 不做 WebView 透明视频层叠 + 跟手拖拽（bingeDrag 由 drag() 接住但 no-op），
/// 直接全屏 PlayerViewController 呈现，交互语义一致。
final class BingeService {
    private weak var bridge: BridgeCenter?
    private let player: PlayerService
    private let store = KeyValueStore.shared

    /// 刷剧池（剧级 item 数组）与当前下标
    private var pool: [[String: Any]] = []
    private var index = 0
    private var active = false
    private var suspended = false

    init(bridge: BridgeCenter, player: PlayerService) {
        self.bridge = bridge
        self.player = player
    }

    /// ContentService 懒取（构造时 BridgeCenter.dispatch 尚未赋值，运行期调用时已就绪）
    private var contentService: ContentService? {
        bridge?.dispatch?.services.content
    }

    // MARK: - dispatch 动作（DispatchHub 路由表逐一对应）

    /// open-binge：payload 直通开播（手机端 true；等价安卓打开刷剧层）
    func openBinge(_ args: [String: Any]) async throws -> Bool {
        if let items = args["items"] as? [[String: Any]] {
            pool = items
        } else if let item = args["item"] as? [String: Any] {
            pool = [item]
        }
        index = (args["index"] as? Int) ?? 0
        active = true
        suspended = false
        let startArgs: [String: Any] = [
            "source": args["source"] ?? "hongguo",
            "item": args["item"] ?? [:],
            "detail": args["detail"] ?? [:],
            "episodes": args["episodes"] ?? [],
            "queue": pool,
            "index": index,
            "episode": (args["episode"] as? Int) ?? 1,
            "restart": (args["restart"] as? Bool) ?? false,
        ]
        try await player.openPlayer(startArgs)
        notifyUpdate()
        return true
    }

    /// binge-random：{count}（默认 300，钳 40–600）随机剧单。
    /// 数据源：本地片库（ContentService.library 的历史+收藏条目）随机抽取。
    func random(_ args: [String: Any]) async throws -> [[String: Any]] {
        let count = max(40, min(600, (args["count"] as? Int) ?? Int(args["count"] as? String ?? "") ?? 300))
        guard let service = contentService else { return [] }
        let raw: Any? = try await service.library()
        guard let dict = raw as? [String: Any] else { return [] }
        // library 形状兼容：{items:[…]} / {history:[…]} / 直接数组
        var candidates: [[String: Any]] = []
        if let items = dict["items"] as? [[String: Any]] { candidates = items }
        else if let history = dict["history"] as? [[String: Any]] { candidates = history }
        else if let list = raw as? [[String: Any]] { candidates = list }
        guard !candidates.isEmpty else { return [] }
        candidates.shuffle()
        let picked = Array(candidates.prefix(count))
        pool = picked
        store.setObject(["pool": picked, "updatedAt": Date().timeIntervalSince1970], for: "veyra.binge.pool.v2")
        return picked
    }

    /// binge-append：{items} 追加进池
    func append(_ args: [String: Any]) async throws -> Bool {
        let items = (args["items"] as? [[String: Any]]) ?? []
        pool.append(contentsOf: items)
        store.setObject(["pool": pool, "updatedAt": Date().timeIntervalSince1970], for: "veyra.binge.pool.v2")
        return true
    }

    /// binge-start：{items,index} 建引擎并开播
    func start(_ args: [String: Any]) async throws -> Bool {
        pool = (args["items"] as? [[String: Any]]) ?? []
        index = (args["index"] as? Int) ?? 0
        guard pool.indices.contains(index) else {
            throw BridgeError("刷剧池为空")
        }
        active = true
        suspended = false
        try await openBinge([
            "source": args["source"] ?? "hongguo",
            "item": pool[index],
            "episodes": pool[index]["episodes"] ?? [],
            "queue": pool,
            "index": index,
            "episode": (args["episode"] as? Int) ?? 1,
        ])
        return true
    }

    /// binge-exit：退出刷剧（关播放器层）
    func exit() async throws -> Bool {
        active = false
        suspended = false
        // 收口关闭播放器（PlayerService.dismissActivePlayer），并注销本会话伪 URL 注册表
        PlayerService.dismissActivePlayer()
        HeaderAssetLoader.close()
        bridge?.evaluate("window.hgBingeUpdate && window.hgBingeUpdate()")
        return true
    }

    /// binge-pause / binge-resume（挂起语义：暂停播放、保留状态）
    func pause() async throws -> Bool {
        suspended = true
        player.pausePlayback()
        return true
    }

    func resume() async throws -> Bool {
        suspended = false
        player.resumePlayback()
        return true
    }

    /// binge-next / binge-prev：换池中下一部 / 上一部
    func next() async throws -> Bool {
        let target = player.currentSeriesIndex + 1
        guard pool.indices.contains(target) else {
            bridge?.evaluate("window.hgBingeFailed && window.hgBingeFailed(\"已经刷到底了\")")
            return true
        }
        player.advanceSeries(to: target)
        index = target
        notifyUpdate()
        return true
    }

    func prev() async throws -> Bool {
        let target = max(0, player.currentSeriesIndex - 1)
        player.advanceSeries(to: target)
        index = target
        notifyUpdate()
        return true
    }

    /// binge-detail：{index,id} 暂停引擎并回调 hgBingeAction('detail', id, index)
    func detail(_ args: [String: Any]) async throws -> Bool {
        player.pausePlayback()
        let id = args["id"] as? String ?? ""
        let idx = (args["index"] as? Int) ?? Int(args["index"] as? String ?? "") ?? index
        let escaped = id.jsonLiteral
        bridge?.evaluate("window.hgBingeAction && window.hgBingeAction('detail', \(escaped), \(idx))")
        return true
    }

    /// binge-full：{episode} 当前剧进播放器指定集
    func full(_ args: [String: Any]) async throws -> Bool {
        let episode = (args["episode"] as? Int) ?? Int(args["episode"] as? String ?? "") ?? 1
        player.resumePlayback()
        // PlayerViewController 跳集（bridge 不直接暴露 VC，经 activeController 由 PlayerService 提供通道）
        player.jumpToEpisode(episode)
        return true
    }

    /// bingeDrag 接口（BridgeCenter messageHandlers "bingeDrag" 分支调用
    /// services.bingeEngine?.drag(phase:dy:velocity:)）。iOS v1 全屏播放器无跟手拖拽，no-op。
    func drag(phase: String, dy: Double, velocity: Double) {}

    // MARK: - 换剧通知

    private func notifyUpdate() {
        guard pool.indices.contains(index), let item = pool[index] as? [String: Any] else { return }
        let info: [String: Any] = [
            "title": (item["title"] as? String) ?? "",
            "description": (item["description"] as? String) ?? "",
            "cover": (item["cover"] as? String) ?? "",
            "id": (item["id"] as? String) ?? "",
            "index": index,
        ]
        guard let json = JSON.stringify(info) else { return }
        bridge?.evaluate("window.hgBingeUpdate && window.hgBingeUpdate(\(json))")
    }
}

// BridgeCenter messageHandlers "bingeDrag" 分支引用 dispatch.services.bingeEngine?
// （HostServices.swift 为既有文件不可改，扩展补计算属性指向 binge 服务即可）。
extension HostServices {
    var bingeEngine: BingeService? { binge }
}

import Foundation
import UIKit
import AVFoundation

/// 播放编排服务：open-player / open-local-player / open-nas-player / open-desktop-player。
/// 取流：ContentService.episode(id, n) → {source, mimeType, key(hex), headers}。
/// 分流：
///  - 红果 CENC（mp4 + key）：改走后端 {base}/api/web/hongguo/stream?series=&episode=&title=
///    （后端 ffmpeg 解密 + faststart + Range，AVPlayer 直接播明文）。
///  - 带 headers 的 mp4 / NAS Bearer 文件 / 带 headers 的 HLS：
///    改写为 veyra-load:// 自定义 scheme + HeaderAssetLoader（AVAssetResourceLoaderDelegate）注入请求头；
///    HLS 清单会做 m3u8 重写（分片/密钥 URI 一并走 loader）。
///  - 普通 HLS / 明文 mp4 / 本地文件：AVPlayer 直播。
/// 进度回写：本地 KeyValueStore（键 progress.<id>:<ep>，形状对齐安卓 AppStore），
/// 退出时 evaluate window.hgCloudSynced() 让前端刷新历史/片库（安卓语义：拉模式，无进度回调）。
final class PlayerService {
    private weak var bridge: BridgeCenter?
    private let content: ContentService
    private let account: AccountService
    private let store = KeyValueStore.shared
    private let backend = BackendClient.shared

    /// 当前活跃的播放控制器（用于刷剧 next/prev 换剧控制）
    private(set) weak var activeController: PlayerViewController?

    /// 预热缓存：集号 → 已解析的播放项（prewarm / 下一集预建）
    private var prewarmedItems: [String: PlayableEpisode] = [:]
    private let prewarmLock = NSLock()

    init(bridge: BridgeCenter, content: ContentService, account: AccountService) {
        self.bridge = bridge
        self.content = content
        self.account = account
        // 播放会话结束（HeaderAssetLoader.close）时清预热缓存：
        // 缓存里的伪 URL 已失效，留着会在下次播放时报「资源已失效」
        NotificationCenter.default.addObserver(
            forName: .veyraLoaderDidReset, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.prewarmLock.lock()
            self.prewarmedItems.removeAll()
            self.prewarmLock.unlock()
        }
    }

    // MARK: - open-player（payload 契约见 analysis/player-architecture.md §1.3）

    func openPlayer(_ args: [String: Any]) async throws -> Bool {
        let payload = PlayerPayload(args: args)
        guard let item = payload.item, let id = item["id"] as? String, !id.isEmpty else {
            throw BridgeError("缺少影片信息")
        }
        // 点击瞬间预取当前集取流：fire-and-forget（不阻塞 present，命中则首集秒播）
        Task { [weak self] in
            await self?.prewarmStream(id: id, episode: payload.episode, source: payload.source)
        }

        present { [weak self] in
            let vc = PlayerViewController(
                payload: payload,
                itemResolver: { [weak self] seriesId, episode, source, completion in
                    self?.resolvePlayable(seriesId: seriesId, episode: episode, source: source, completion: completion)
                },
                progressWriter: { [weak self] record in
                    self?.saveProgress(record)
                },
                seriesAdvanceHandler: { [weak self] index in
                    self?.notifySeriesChange(index: index)
                },
                resumeProvider: { [weak self] id, episode in
                    self?.resumePosition(id: id, episode: episode) ?? 0
                })
            self?.activeController = vc
            return vc
        }
        return true
    }

    // MARK: - open-local-player（{id}，扫 Documents 下载目录，合并文件优先）

    func openLocalPlayer(_ args: [String: Any]) async throws -> Bool {
        guard let id = (args["id"] as? String) ?? ((args["item"] as? [String: Any])?["id"] as? String),
              !id.isEmpty else { throw BridgeError("缺少影片 id") }
        let title = (args["title"] as? String)
            ?? ((args["item"] as? [String: Any])?["title"] as? String) ?? id

        let files = try localFiles(seriesId: id, title: title)
        guard !files.isEmpty else { throw BridgeError("本地未找到可播放文件") }

        present { [weak self] in
            let vc = PlayerViewController(
                payload: PlayerPayload(args: [:]).local(
                    id: id, title: title,
                    cover: (args["item"] as? [String: Any])?["cover"] as? String),
                itemResolver: { [weak self] _, episode, _, completion in
                    // 本地模式：直接从预解析文件表取
                    guard let self, let file = self.localFileTable[id]?.first(where: { $0.episode == episode })
                        ?? self.localFileTable[id]?.first else {
                        completion(nil)
                        return
                    }
                    completion(PlayableEpisode(number: file.episode, url: file.url, headers: [:],
                                                item: AVPlayerItem(url: file.url)))
                },
                progressWriter: { [weak self] record in
                    self?.saveProgress(record)
                },
                seriesAdvanceHandler: { [weak self] index in
                    self?.notifySeriesChange(index: index)
                })
            self?.localFileTable[id] = files
            self?.activeController = vc
            return vc
        }
        return true
    }

    /// 本地文件表（openLocalPlayer 解析结果，resolver 读取）
    private var localFileTable: [String: [(episode: Int, url: URL)]] = [:]

    // MARK: - open-nas-player（{id} → 后端 /api/download/files/:taskId/:index，Bearer 注头）

    func openNasPlayer(_ args: [String: Any]) async throws -> Bool {
        guard let id = args["id"] as? String, !id.isEmpty else { throw BridgeError("缺少任务 id") }
        // 解析 NAS 任务分集：{taskId,title,episodes:[{index,exists,done}]}
        let raw: Any? = try await backend.request(.get, "/api/download/tasks/\(id.urlEncoded)/episodes")
        guard let dict = raw as? [String: Any] else { throw BridgeError("NAS 任务不存在") }
        let title = dict["title"] as? String ?? id
        let episodes = (dict["episodes"] as? [[String: Any]] ?? [])
            .filter { (($0["exists"] as? Bool) ?? false) && (($0["done"] as? Bool) ?? false) }
            .compactMap { ($0["index"] as? Int) ?? Int($0["index"] as? String ?? "") }
            .sorted()

        let base = try backend.requireBase().trimmingCharacters(in: charSetSlash)
        let token = backend.token
        // index=0 = 合并产物（整包）；有合并优先整包，否则逐集
        if episodes.isEmpty {
            let merged = HeaderAssetLoader.register(
                url: URL(string: "\(base)/api/download/files/\(id.urlEncoded)/0")!,
                headers: token.isEmpty ? [:] : ["Authorization": "Bearer \(token)"])
            presentLocal(title: title, urls: [(0, merged)])
            return true
        }
        var entries: [(Int, URL)] = []
        // index=0 = 合并产物（整包）：仅真实存在（HEAD 200）才插入。
        // 修复：原实现无条件插入导致 resolver 的 `?? urls.first` 永远命中 0，
        // 逐集条目变成死代码（合并产物不存在时整包播放必然失败）。
        if await nasMergedFileExists(id: id, base: base, token: token) {
            let mergedURL = HeaderAssetLoader.register(
                url: URL(string: "\(base)/api/download/files/\(id.urlEncoded)/0")!,
                headers: token.isEmpty ? [:] : ["Authorization": "Bearer \(token)"])
            entries.append((0, mergedURL))
        }
        for ep in episodes {
            let u = HeaderAssetLoader.register(
                url: URL(string: "\(base)/api/download/files/\(id.urlEncoded)/\(ep)")!,
                headers: token.isEmpty ? [:] : ["Authorization": "Bearer \(token)"])
            entries.append((ep, u))
        }
        presentLocal(title: title, urls: entries)
        return true
    }

    /// 探测 NAS 合并产物（index 0）是否真实存在：HEAD 200/206。
    /// 探测失败（网络错误/超时）按不存在处理 → 逐集回退可播。
    private func nasMergedFileExists(id: String, base: String, token: String) async -> Bool {
        guard let url = URL(string: "\(base)/api/download/files/\(id.urlEncoded)/0") else { return false }
        var req = URLRequest(url: url)
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.httpMethod = "HEAD"
        req.timeoutInterval = 15
        guard let (_, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }

    private func presentLocal(title: String, urls: [(episode: Int, url: URL)]) {
        present { [weak self] in
            let payload = PlayerPayload(args: [:]).local(id: title, title: title, cover: nil)
            let vc = PlayerViewController(
                payload: payload,
                itemResolver: { _, episode, _, completion in
                    guard let entry = urls.first(where: { $0.episode == episode }) ?? urls.first else {
                        completion(nil)
                        return
                    }
                    completion(PlayableEpisode(number: entry.episode, url: entry.url, headers: [:],
                                                item: HeaderAssetLoader.makeItem(url: entry.url)))
                },
                progressWriter: { [weak self] record in
                    self?.saveProgress(record)
                },
                seriesAdvanceHandler: { [weak self] index in
                    self?.notifySeriesChange(index: index)
                })
            self?.activeController = vc
            return vc
        }
    }

    // MARK: - open-desktop-player（投屏，v1 不支持）

    func openDesktopPlayer(_ args: [String: Any]) async throws -> Bool {
        throw BridgeError("投屏暂未支持")
    }

    // MARK: - prewarm（预取下一集取流并建 AVPlayerItem）

    func prewarm(seriesId: String, episode: Int, source: String) async {
        await prewarmStream(id: seriesId, episode: episode, source: source)
    }

    /// 刷剧控制：换 queue 下标（BingeService.next/prev 转发）
    func advanceSeries(to index: Int) {
        activeController?.advanceSeries(to: index)
    }

    func pausePlayback() { activeController?.pausePlayback() }
    func resumePlayback() { activeController?.resumePlayback() }
    var currentSeriesIndex: Int { activeController?.currentSeriesIndex ?? 0 }
    /// BingeService.full 跳集通道
    func jumpToEpisode(_ episode: Int) { activeController?.jumpToEpisode(episode) }

    // MARK: - 取流与分流

    private func prewarmStream(id: String, episode: Int, source: String) async {
        let key = streamCacheKey(id: id, episode: episode)
        prewarmLock.lock()
        if prewarmedItems[key] != nil { prewarmLock.unlock(); return }
        prewarmLock.unlock()
        guard let playable = await fetchPlayable(id: id, episode: episode, source: source) else { return }
        prewarmLock.lock()
        prewarmedItems[key] = playable
        prewarmLock.unlock()
    }

    /// 播放项解析回调（PlayerViewController 每集调用）。
    private func resolvePlayable(seriesId: String, episode: Int, source: String,
                                 completion: @escaping (PlayableEpisode?) -> Void) {
        Task {
            // 预热命中直接秒播
            let key = streamCacheKey(id: seriesId, episode: episode)
            prewarmLock.lock()
            let warmed = prewarmedItems[key]
            prewarmedItems.removeValue(forKey: key)
            prewarmLock.unlock()
            if let warmed {
                completion(warmed)
                return
            }
            guard let playable = await fetchPlayable(id: seriesId, episode: episode, source: source) else {
                completion(nil)
                return
            }
            completion(playable)
        }
    }

    private func streamCacheKey(id: String, episode: Int) -> String { "\(id)#\(episode)" }

    /// 拉取一集取流信息并建 AVPlayerItem。红果 CENC 走后端 stream 端点。
    private func fetchPlayable(id: String, episode: Int, source: String) async -> PlayableEpisode? {
        // 兜底重试一次（取流偶发失败）
        for _ in 0..<2 {
            if let playable = try? await fetchPlayableOnce(id: id, episode: episode, source: source) {
                return playable
            }
        }
        return nil
    }

    private func fetchPlayableOnce(id: String, episode: Int, source: String) async throws -> PlayableEpisode? {
        let raw: Any? = try await content.episode(["id": id, "episode": episode, "source": source])
        guard let dict = raw as? [String: Any], let urlText = dict["source"] as? String,
              !urlText.isEmpty, let realURL = URL(string: urlText) else {
            return nil
        }
        let mimeType = (dict["mimeType"] as? String ?? "").lowercased()
        let key = dict["key"] as? String
        let headers = (dict["headers"] as? [String: String]) ?? [:]
        let title = dict["title"] as? String ?? id

        let isMp4 = mimeType.contains("mp4")
        let playURL: URL
        var playHeaders: [String: String] = [:]
        if isMp4, let key, !key.isEmpty {
            // 红果 CENC：端上解不了，走后端 ffmpeg 解密中继
            // GET {base}/api/web/hongguo/stream?series=<id>&episode=<n>&title=<t>
            let base = try backend.requireBase().trimmingCharacters(in: charSetSlash)
            let query = "series=\(id.urlEncoded)&episode=\(episode)&title=\(title.urlEncoded)"
            playURL = URL(string: "\(base)/api/web/hongguo/stream?\(query)") ?? realURL
        } else if headers.isEmpty {
            playURL = realURL
        } else {
            // 带 Referer/UA/Bearer 的流：自定义 scheme + AVAssetResourceLoaderDelegate
            playURL = HeaderAssetLoader.register(url: realURL, headers: headers)
            playHeaders = headers
        }
        return PlayableEpisode(number: episode, url: playURL, headers: playHeaders,
                               item: Self.makeItem(url: playURL, headers: playHeaders))
    }

    static func makeItem(url: URL, headers: [String: String]) -> AVPlayerItem {
        if url.scheme == HeaderAssetLoader.scheme {
            return HeaderAssetLoader.makeItem(url: url)
        }
        return AVPlayerItem(url: url)
    }

    // MARK: - 进度回写（本地 AppStore 等价；安卓 PlayerActivity.saveProgress 形状）

    private func saveProgress(_ record: ProgressRecord) {
        store.setObject(record.dictionary, for: "progress.\(record.id):\(record.episode)")
        // 聚合索引（library/latest-progress 读侧用）
        var index = store.object("veyra.progress.index") as? [String: Any] ?? [:]
        index[record.id] = [
            "episode": record.episode,
            "updatedAt": Int(Date().timeIntervalSince1970 * 1000),
        ]
        store.setObject(index, for: "veyra.progress.index")
        if record.completed {
            // 已看完：latest-progress 语义上推进到"下一集待播"
            var next = store.object("veyra.progress.next") as? [String: Any] ?? [:]
            next[record.id] = record.episode + 1
            store.setObject(next, for: "veyra.progress.next")
        }
    }

    /// 读取续播位置（毫秒）。本地记录优先，ContentService.get-progress 为后续对接点。
    func resumePosition(id: String, episode: Int) -> Double {
        let record = store.object("progress.\(id):\(episode)") as? [String: Any]
        if let pos = record?["position"] as? Double,
           let dur = record?["duration"] as? Double, dur > 0, pos < dur * 0.95, pos > 5000 {
            return pos
        }
        return 0
    }

    private func notifySeriesChange(index: Int) {
        // 播完一部换下一部（刷剧池）时通知前端刷新卡片
        bridge?.evaluate("window.hgBingeUpdate && window.hgBingeUpdate()")
    }

    // MARK: - 本地文件查找（Documents/Veyra/<目录>，合并 mp4 优先）

    private func localFiles(seriesId: String, title: String) throws -> [(episode: Int, url: URL)] {
        let fm = FileManager.default
        let roots = [fm.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("Veyra"),
                     fm.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("Downloads/Veyra")]
        for root in roots.compactMap({ $0 }) {
            guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { continue }
            for dir in entries where dir.hasDirectoryPath {
                let name = dir.lastPathComponent
                if name.contains(seriesId) || name.contains(title) || seriesId.contains(name) {
                    return localEpisodeFiles(in: dir)
                }
            }
            // 目录名不匹配时扫根下的散文件（下载服务若平铺存放）
            let files = entries.filter { !$0.hasDirectoryPath && $0.pathExtension.lowercased() == "mp4" }
            if !files.isEmpty {
                return localEpisodeFiles(fromFiles: files)
            }
        }
        return []
    }

    private func localEpisodeFiles(in dir: URL) -> [(episode: Int, url: URL)] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        return localEpisodeFiles(fromFiles: files.filter { $0.pathExtension.lowercased() == "mp4" })
    }

    private func localEpisodeFiles(fromFiles files: [URL]) -> [(episode: Int, url: URL)] {
        var result: [(episode: Int, url: URL)] = []
        var merged: URL?
        for f in files {
            let name = f.lastPathComponent
            if let ep = episodeNumber(from: name) {
                result.append((ep, f))
            } else {
                merged = merged ?? f // 目录里唯一非"第N集"mp4 = 合并产物
            }
        }
        result.sort { $0.episode < $1.episode }
        if result.isEmpty, let merged { return [(0, merged)] } // 0 = 整包
        return result
    }

    private func episodeNumber(from name: String) -> Int? {
        // 「第16集.mp4」「第16集_1793285687971.mp4」「E16.mp4」「16.mp4」
        for pattern in ["第(\\d+)集", "E(\\d+)", "^\\D*(\\d+)"] {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let m = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
               let range = Range(m.range(at: 1), in: name), let n = Int(name[range]) {
                return n
            }
        }
        return nil
    }

    // MARK: - 全屏呈现（主线程）

    /// 收口：关闭仍在展示的播放器（present 防叠加、BingeService.exit 共用）。
    /// activeController 是共享状态，BingeService 与本服务都可能触发关闭，统一走这里。
    static func dismissActivePlayer(animated: Bool = true) {
        let dismiss = {
            if let top = topMostViewController() as? PlayerViewController {
                top.dismiss(animated: animated) {
                    // 刷剧 exit / 防叠加收口路径同样要恢复前端状态（与 close() 对齐）
                    NotificationCenter.default.post(name: .veyraPlayerDidClose, object: nil)
                }
            }
        }
        if Thread.isMainThread { dismiss() } else { DispatchQueue.main.async(execute: dismiss) }
    }

    private static func topMostViewController() -> UIViewController? {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first,
              let root = window.rootViewController else { return nil }
        var top: UIViewController = root
        while let presented = top.presentedViewController { top = presented }
        return top
    }

    private func present(_ make: @escaping () -> PlayerViewController) {
        DispatchQueue.main.async { [weak self] in
            // 防叠加：已有播放器在展示（刷剧换开/重复 open）先收掉旧的再开新的
            PlayerService.dismissActivePlayer(animated: false)
            guard let top = PlayerService.topMostViewController() else { return }
            let vc = make()
            vc.modalPresentationStyle = .fullScreen
            vc.modalTransitionStyle = .crossDissolve
            top.present(vc, animated: true)
            self?.bridge?.evaluate("window.hgPlayerOpened && window.hgPlayerOpened()")
        }
    }
}

// MARK: - 支撑类型

let charSetSlash = CharacterSet(charactersIn: "/")

extension String {
    var urlEncoded: String { addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? self }
}

/// 一集的可播放描述
struct PlayableEpisode {
    let number: Int
    let url: URL
    let headers: [String: String]
    let item: AVPlayerItem
}

/// 进度记录（对齐安卓 AppStore 形状）
struct ProgressRecord {
    let id: String
    let episode: Int
    let episodeCount: Int
    let title: String
    let cover: String
    let position: Double   // 秒（内部）
    let duration: Double   // 秒
    let completed: Bool

    var dictionary: [String: Any] {
        [
            "id": id, "episode": episode, "episodeCount": episodeCount,
            "title": title, "cover": cover,
            "position": position * 1000,   // 毫秒（对齐安卓）
            "duration": duration * 1000,
            "completed": completed,
            "updatedAt": Int(Date().timeIntervalSince1970 * 1000),
        ]
    }
}

/// open-player payload（契约：analysis/player-architecture.md §1.3）
struct PlayerPayload {
    let source: String
    let item: [String: Any]?
    let group: String?
    let queue: [[String: Any]]
    let index: Int
    let episodes: [Int]           // 集号序列（从 episodes 数组提取，空则按 episodeCount 展开）
    let episodeCount: Int
    let episode: Int              // 起始集
    let restart: Bool
    let position: Double          // 起始位置（毫秒，仅第一集）

    init(args: [String: Any]) {
        source = args["source"] as? String ?? "hongguo"
        item = args["item"] as? [String: Any]
        group = args["group"] as? String
        queue = (args["queue"] as? [[String: Any]]) ?? []
        index = (args["index"] as? Int) ?? Int(args["index"] as? String ?? "0") ?? 0
        if let list = args["episodes"] as? [[String: Any]] {
            episodes = list.compactMap { ep in
                (ep["index"] as? Int) ?? (ep["episode"] as? Int)
                    ?? Int((ep["index"] as? String) ?? (ep["episode"] as? String) ?? "")
            }
        } else if let list = args["episodes"] as? [Any] {
            episodes = list.compactMap { value in
                if let n = value as? Int { return n }
                if let dict = value as? [String: Any] {
                    return (dict["index"] as? Int) ?? (dict["episode"] as? Int)
                }
                if let s = value as? String { return Int(s) }
                return nil
            }
        } else if let detail = args["detail"] as? [String: Any],
                  let list = detail["episodes"] as? [[String: Any]] {
            episodes = list.compactMap { ($0["index"] as? Int) ?? ($0["episode"] as? Int) }
        } else {
            episodes = []
        }
        let detail = args["detail"] as? [String: Any]
        episodeCount = (detail?["episodeCount"] as? Int)
            ?? (item?["episodeCount"] as? Int)
            ?? (args["episodeCount"] as? Int)
            ?? episodes.count
        episode = (args["episode"] as? Int) ?? Int(args["episode"] as? String ?? "") ?? 1
        restart = (args["restart"] as? Bool) ?? false
        position = (args["position"] as? Double) ?? Double(args["position"] as? Int ?? 0)
    }

    /// 本地 / NAS 播放构造（无 payload 字段）
    func local(id: String, title: String, cover: String?) -> PlayerPayload {
        var args: [String: Any] = ["item": ["id": id, "title": title], "episode": 1]
        if let cover { args["item"] = ["id": id, "title": title, "cover": cover] }
        return PlayerPayload(args: args)
    }

    var itemId: String { (item?["id"] as? String) ?? "" }
    var itemTitle: String { (item?["title"] as? String) ?? (item?["id"] as? String) ?? "" }
    var itemCover: String { (item?["cover"] as? String) ?? "" }

    /// 有效集序列（去重升序；无 episodes 时按 1...episodeCount）
    var effectiveEpisodes: [Int] {
        var list = episodes.filter { $0 > 0 }
        if list.isEmpty {
            let count = max(episodeCount, 1)
            list = Array(1...count)
        }
        return Array(Set(list)).sorted()
    }
}

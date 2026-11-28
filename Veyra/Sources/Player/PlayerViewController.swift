import UIKit
import AVFoundation
import AVKit

// MARK: - HeaderAssetLoader（自定义 scheme veyra-load:// + AVAssetResourceLoaderDelegate）

extension Notification.Name {
    /// HeaderAssetLoader 注册表被整体重置（本会话伪 URL 全部失效）
    static let veyraLoaderDidReset = Notification.Name("veyraLoaderDidReset")
    /// 全屏播放器被用户关闭（close）：前端需要 hgResume 恢复 binge/首页状态（修白屏）
    static let veyraPlayerDidClose = Notification.Name("veyraPlayerDidClose")
}

/// 带 Referer/UA/Authorization 头的 URL 播放方案：
/// 1. 把真实 URL+headers 注册进静态表，得到 veyra-load://<token> 伪 URL；
/// 2. AVAssetResourceLoaderDelegate 拦截所有加载请求（manifest/分片/密钥/Range 数据），
///    用 URLSession 带头转发；
/// 3. m3u8 清单命中时做重写：分片/子清单/#EXT-X-KEY/#EXT-X-MAP 的 URI 全部改写成
///    veyra-load:// 伪地址，保证后续请求继续走 loader（对齐安卓 LocalPlaybackGateway 的职责）。
enum HeaderAssetLoader {
    static let scheme = "veyra-load"
    private static var registry: [String: (url: URL, headers: [String: String])] = [:]
    private static let lock = NSLock()
    /// 首请求后的清单内容缓存（重写过的 m3u8 直接复用）
    private static var manifestCache: [String: Data] = [:]
    /// 序列号；防 token 猜测
    private static var counter = 0
    /// 本播放会话注册过的 token（close() 时批量注销，防注册表无界增长）
    private static var sessionTokens: Set<String> = []

    /// 注册真实 URL 与请求头，返回可交给 AVPlayer 的伪 URL。
    static func register(url: URL, headers: [String: String]) -> URL {
        lock.lock()
        counter += 1
        let token = "\(counter)-\(UUID().uuidString.prefix(8))"
        registry[token] = (url, headers)
        sessionTokens.insert(token)
        lock.unlock()
        return URL(string: "\(scheme)://\(token)")!
    }

    /// 播放会话结束：批量注销本会话注册的全部伪 URL 与清单缓存。
    /// 广播 veyraLoaderDidReset，让 PlayerService 清掉引用了伪 URL 的预热缓存。
    static func close() {
        lock.lock()
        let tokens = sessionTokens
        sessionTokens.removeAll()
        for token in tokens {
            registry.removeValue(forKey: token)
            manifestCache.removeValue(forKey: token)
        }
        lock.unlock()
        NotificationCenter.default.post(name: .veyraLoaderDidReset, object: nil)
    }

    static func lookup(_ token: String) -> (url: URL, headers: [String: String])? {
        lock.lock()
        defer { lock.unlock() }
        return registry[token]
    }

    static func cacheManifest(token: String, data: Data) {
        lock.lock()
        manifestCache[token] = data
        lock.unlock()
    }

    static func cachedManifest(token: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return manifestCache[token]
    }

    /// 建带 loader 的 AVPlayerItem（asset 绑定 delegate）。
    static func makeItem(url: URL) -> AVPlayerItem {
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(Loader.shared, queue: Loader.queue)
        return AVPlayerItem(asset: asset)
    }

    /// ResourceLoader delegate 单例
    final class Loader: NSObject, AVAssetResourceLoaderDelegate {
        static let shared = Loader()
        static let queue = DispatchQueue(label: "veyra.resource-loader")
        /// 在途请求表：loadingRequest → LoaderTask（didCancel 时取消底层网络任务）
        private let inflightLock = NSLock()
        private var inflight: [ObjectIdentifier: LoaderTask] = [:]

        func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                            shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
            guard let url = loadingRequest.request.url,
                  url.scheme == HeaderAssetLoader.scheme else { return false }
            let token = url.host ?? ""
            guard let entry = HeaderAssetLoader.lookup(token) else {
                loadingRequest.finishLoading(with: BridgeError("资源已失效"))
                return true
            }
            // 清单缓存命中（seek 后 AVPlayer 会重新要 manifest）
            if let cached = HeaderAssetLoader.cachedManifest(token: token),
               (loadingRequest.contentInformationRequest == nil || cachedManifestReusable) {
                loadingRequest.dataRequest?.respond(with: cached)
                loadingRequest.finishLoading()
                return true
            }
            let task = LoaderTask(entry: entry, token: token, request: loadingRequest)
            inflightLock.lock()
            inflight[ObjectIdentifier(loadingRequest)] = task
            inflightLock.unlock()
            task.start()
            return true
        }

        /// 只对 m3u8 重写缓存启用（避免 mp4 数据块复用错位）
        private var cachedManifestReusable: Bool { true }

        func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                            didCancel loadingRequest: AVAssetResourceLoadingRequest) {
            // 播放器放弃的请求：取消底层 URLSession 任务并结束 loadingRequest，防止悬挂占用
            inflightLock.lock()
            let task = inflight.removeValue(forKey: ObjectIdentifier(loadingRequest))
            inflightLock.unlock()
            task?.cancel()
        }

        /// 请求正常完成后移出在途表（回调路径调用）
        func untrack(_ loadingRequest: AVAssetResourceLoadingRequest) {
            inflightLock.lock()
            inflight.removeValue(forKey: ObjectIdentifier(loadingRequest))
            inflightLock.unlock()
        }
    }

    /// 单个加载请求的处理：带头发 Range/GET，mp4 直转 dataRequest，m3u8 先重写。
    final class LoaderTask {
        let entry: (url: URL, headers: [String: String])
        let token: String
        let request: AVAssetResourceLoadingRequest
        private var urlTask: URLSessionDataTask?
        /// 请求是否已结束（防 didCancel 与网络回调双 finishLoading）
        private var finished = false
        private let stateLock = NSLock()

        init(entry: (url: URL, headers: [String: String]), token: String,
             request: AVAssetResourceLoadingRequest) {
            self.entry = entry
            self.token = token
            self.request = request
        }

        /// 播放器放弃该请求（didCancel）：取消网络任务并结束 loadingRequest。
        func cancel() {
            urlTask?.cancel()
            stateLock.lock()
            let already = finished
            finished = true
            stateLock.unlock()
            if !already { request.finishLoading() }
        }

        /// 解析 Content-Range（"bytes a-b/total"）取真实总长；非法返回 nil。
        static func totalBytesFromContentRange(_ value: String) -> Int64? {
            guard let slash = value.lastIndex(of: "/") else { return nil }
            let total = value[value.index(after: slash)...].trimmingCharacters(in: .whitespaces)
            return Int64(total)
        }

        func start() {
            var req = URLRequest(url: entry.url)
            req.timeoutInterval = 20
            for (k, v) in entry.headers { req.setValue(v, forHTTPHeaderField: k) }
            if let dataRequest = request.dataRequest {
                // AVPlayer 对自定义 scheme 默认无 Range 概念：把请求区间翻译成 Range 头
                let offset = dataRequest.requestedOffset
                let length = dataRequest.requestedLength
                if length > 0 && length < Int64.max / 2 {
                    req.setValue("bytes=\(offset)-\(offset + Int64(length) - 1)", forHTTPHeaderField: "Range")
                } else if offset > 0 {
                    req.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
                }
            }
            urlTask = URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
                guard let self else { return }
                Loader.shared.untrack(self.request)
                self.stateLock.lock()
                if self.finished {
                    self.stateLock.unlock()
                    return
                }
                self.finished = true
                self.stateLock.unlock()
                if let error {
                    self.request.finishLoading(with: error)
                    return
                }
                guard let http = response as? HTTPURLResponse, let data else {
                    self.request.finishLoading(with: BridgeError("加载失败"))
                    return
                }
                let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                if contentType.contains("mpegurl") || contentType.contains("m3u8")
                    || self.entry.url.pathExtension.lowercased() == "m3u8" {
                    // HLS 清单：重写 URI 后回填 + 缓存
                    let rewritten = HeaderAssetLoader.rewriteManifest(data: data, token: self.token)
                    HeaderAssetLoader.cacheManifest(token: self.token, data: rewritten)
                    if let info = self.request.contentInformationRequest {
                        info.contentType = "application/vnd.apple.mpegurl"
                        info.contentLength = Int64(rewritten.count)
                        info.isByteRangeAccessSupported = false
                    }
                    self.request.dataRequest?.respond(with: rewritten)
                    self.request.finishLoading()
                    return
                }
                // mp4 / 分片 / 密钥：直接回填数据
                if let info = self.request.contentInformationRequest {
                    info.contentType = AVFileType.mp4.rawValue
                    if http.statusCode == 206 {
                        // 206：Content-Range "bytes a-b/total" 才是真总长（expectedContentLength 只是区间长度）
                        if let rangeHeader = http.value(forHTTPHeaderField: "Content-Range"),
                           let total = Self.totalBytesFromContentRange(rangeHeader) {
                            info.contentLength = total
                            info.isByteRangeAccessSupported = true
                        } else {
                            info.contentLength = Int64(data.count)
                            info.isByteRangeAccessSupported = false
                        }
                    } else {
                        info.contentLength = http.expectedContentLength > 0 ? http.expectedContentLength : Int64(data.count)
                        info.isByteRangeAccessSupported = false
                    }
                }
                // 200 且带 Range：可能整段回来了，按 offset 裁剪
                var payload = data
                if let dataRequest = self.request.dataRequest, dataRequest.requestedOffset > 0,
                   http.statusCode == 200, data.count > Int(dataRequest.requestedOffset) {
                    payload = data.subdata(in: Int(dataRequest.requestedOffset)..<data.count)
                }
                self.request.dataRequest?.respond(with: payload)
                self.request.finishLoading()
            }
            urlTask?.resume()
        }
    }

    /// m3u8 重写：行级 URI 与 URI="..." 属性替换为 veyra-load://<token>/<seq> 伪地址。
    static func rewriteManifest(data: Data, token: String) -> Data {
        guard let text = String(data: data, encoding: .utf8) else { return data }
        var lineNo = 0
        var lines: [String] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : String(rawLine)
            lineNo += 1
            if line.isEmpty || line.hasPrefix("#") {
                // #EXT-X-KEY:...URI="..." / #EXT-X-MAP:URI="..."
                if line.contains("URI=\"") {
                    let replaced = replaceURIAttribute(line: line, token: token, lineNo: lineNo)
                    lines.append(replaced)
                } else {
                    lines.append(line)
                }
            } else {
                // 分片 / 子清单地址
                let rewritten = childURL(for: line, base: lookup(token)?.url, token: token, lineNo: lineNo)
                lines.append(rewritten)
            }
        }
        return lines.joined(separator: "\n").data(using: .utf8) ?? data
    }

    private static func replaceURIAttribute(line: String, token: String, lineNo: Int) -> String {
        guard let regex = try? NSRegularExpression(pattern: "URI=\"([^\"]+)\"") else { return line }
        var result = line
        let matches = regex.matches(in: line, range: NSRange(line.startIndex..., in: line))
        for m in matches.reversed() {
            guard let full = Range(m.range, in: line), let value = Range(m.range(at: 1), in: line) else { continue }
            let rewritten = childURL(for: String(line[value]), base: lookup(token)?.url, token: token, lineNo: lineNo)
            result = result.replacingCharacters(in: full, with: "URI=\"\(rewritten)\"")
        }
        return result
    }

    /// 子资源地址：绝对/相对 → 伪 URL（token-line 命名空间，loader 直接从注册表取父 URL 拼相对路径）
    static func childURL(for uri: String, base: URL?, token: String, lineNo: Int) -> String {
        guard let base else { return uri }
        let absolute: URL
        if uri.hasPrefix("http://") || uri.hasPrefix("https://") {
            absolute = URL(string: uri) ?? base
        } else if uri.hasPrefix("/") {
            absolute = URL(string: "\(base.scheme ?? "https")://\(base.host ?? "")\(uri)") ?? base
        } else {
            // 相对路径：按 RFC 3986 相对解析（appendingPathComponent 会错误编码 query/特殊字符）
            absolute = URL(string: uri, relativeTo: base) ?? base
        }
        // 子资源单独注册（带上与父一致的 headers）
        let headers = lookup(token)?.headers ?? [:]
        let childToken = register(url: absolute, headers: headers)
        return childToken.absoluteString
    }
}

// MARK: - PlayerViewController（全屏播放器，UIKit）

/// 全屏播放：AVQueuePlayer 逐集取流 append（等价安卓秒播 PlayerKeeper 的 iOS 简化版）。
/// UI：顶部标题+集数；底部播放/暂停、进度条、上/下集、倍速（0.5–3x）、关闭。
/// 手势：单击显隐控制层；双击左右 ±10s。竖屏 aspectFit 黑边。
final class PlayerViewController: UIViewController {

    typealias ItemResolver = (String, Int, String, @escaping (PlayableEpisode?) -> Void) -> Void
    typealias ProgressWriter = (ProgressRecord) -> Void
    typealias SeriesAdvanceHandler = (Int) -> Void
    typealias ResumeProvider = (String, Int) -> Double

    let payload: PlayerPayload
    private let itemResolver: ItemResolver
    private let progressWriter: ProgressWriter
    private let seriesAdvanceHandler: SeriesAdvanceHandler
    private let resumeProvider: ResumeProvider

    private var player: AVQueuePlayer!
    private var timeObserver: Any?
    private var statusObservers: [NSKeyValueObservation] = []

    // 剧集状态
    private var episodes: [Int] = []          // 本片的集号序列
    private var currentIndex = 0              // episodes 下标
    private var pendingItems: [Int: PlayableEpisode] = [:]  // 已建好的后续集
    private var itemLoaded = false
    private var nextSeriesIndex: Int          // queue 中的片下标（刷剧换片用）
    /// 换集代数：自增作废在途的 resolver 异步回调（换集竞态保护）
    private var currentGeneration = 0

    // 进度
    private var lastSaveTime: Double = 0
    private var seekOnReady: Double = 0       // 起播续播位置（秒）
    private var didApplySeek = false

    // UI
    private let containerView = UIView()
    private let playerLayer = AVPlayerLayer()
    private let controlsView = UIView()
    private let titleLabel = UILabel()
    private let episodeLabel = UILabel()
    private let playButton = UIButton(type: .system)
    private let slider = UISlider()
    private let currentTimeLabel = UILabel()
    private let durationLabel = UILabel()
    private let prevButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    private let rewindButton = UIButton(type: .system)
    private let forwardButton = UIButton(type: .system)
    private let rateButton = UIButton(type: .system)
    private let closeButton = UIButton(type: .system)
    private let episodeButton = UIButton(type: .system)
    /// 选集面板（懒建）：底部浮层 + 横向滚动集号按钮
    private var episodePanel: UIView?
    /// 长按快进前的原始倍速
    private var rateBeforeHold: Float?
    private let loadingIndicator = UIActivityIndicatorView(style: .large)
    private let errorLabel = UILabel()
    private var controlsHidden = false
    private var hideWork: DispatchWorkItem?
    private let rateOptions: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]
    private var currentRate: Float = 1.0

    init(payload: PlayerPayload, itemResolver: @escaping ItemResolver,
         progressWriter: @escaping ProgressWriter, seriesAdvanceHandler: @escaping SeriesAdvanceHandler,
         resumeProvider: @escaping ResumeProvider = { _, _ in 0 }) {
        self.payload = payload
        self.itemResolver = itemResolver
        self.progressWriter = progressWriter
        self.seriesAdvanceHandler = seriesAdvanceHandler
        self.resumeProvider = resumeProvider
        self.episodes = payload.effectiveEpisodes
        self.currentIndex = max(0, episodes.firstIndex(of: payload.episode) ?? 0)
        self.nextSeriesIndex = payload.index
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未支持") }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    // iPhone 竖屏为主；iPad（project.yml 已放开四方向）跟随设备旋转
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .allButUpsideDown }

    // MARK: 生命周期

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        configureAudioSession()
        buildPlayer()
        buildUI()
        installGestures()
        loadCurrentEpisode()
        startAutoHide()
    }

    /// 后台音频 + 中断恢复（project.yml UIBackgroundModes: audio）：
    /// 播放前激活 .playback 会话；来电/闹钟等中断结束且可恢复时继续播放。
    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
        NotificationCenter.default.addObserver(
            self, selector: #selector(audioSessionInterrupted(_:)),
            name: AVAudioSession.interruptionNotification, object: nil)
    }

    @objc private func audioSessionInterrupted(_ note: Notification) {
        guard let info = note.userInfo,
              let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              AVAudioSession.InterruptionType(rawValue: typeRaw) == .ended,
              let optRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt,
              AVAudioSession.InterruptionOptions(rawValue: optRaw).contains(.shouldResume) else { return }
        player?.play()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        player.play()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        saveProgressNow(completed: false)
    }

    deinit {
        if let observer = timeObserver { player?.removeTimeObserver(observer) }
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: 对外控制（BingeService 转发）

    /// 换集统一收口：失效旧 item 的 KVO 观察（防 statusObservers 泄漏）、
    /// 作废在途回调（generation 自增）、清进度保存节流（跨集秒数错位）。
    private func beginEpisodeSwitch() {
        currentGeneration += 1
        statusObservers.forEach { $0.invalidate() }
        statusObservers.removeAll()
        lastSaveTime = 0
    }

    /// 当前 queue 片下标
    var currentSeriesIndex: Int { nextSeriesIndex }

    /// 换 queue 下标（刷剧 next/prev）
    func advanceSeries(to index: Int) {
        guard payload.queue.indices.contains(index) else { return }
        beginEpisodeSwitch()
        nextSeriesIndex = index
        let item = payload.queue[index]
        let newPayload = PlayerPayload(args: [
            "source": payload.source, "item": item, "queue": payload.queue,
            "index": index, "episode": 1,
            "episodes": payload.queue.count > 1 ? [] : (payload.item?["episodes"] ?? []),
        ])
        episodes = newPayload.effectiveEpisodes.isEmpty ? [1] : newPayload.effectiveEpisodes
        currentIndex = 0
        didApplySeek = false
        seekOnReady = 0
        itemLoaded = false
        pendingItems.removeAll()
        updateHeader()
        loadCurrentEpisode()
        seriesAdvanceHandler(index)
    }

    func pausePlayback() { player.pause() }
    func resumePlayback() { player.play() }

    /// binge-full：当前剧从指定集开播
    func jumpToEpisode(_ episode: Int) {
        if let idx = episodes.firstIndex(of: episode) {
            beginEpisodeSwitch()
            currentIndex = idx
            didApplySeek = false
            seekOnReady = 0
            itemLoaded = false
            loadCurrentEpisode()
        }
    }

    // MARK: 播放编排

    private func buildPlayer() {
        player = AVQueuePlayer()
        player.automaticallyWaitsToMinimizeStalling = true
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspect
        playerLayer.frame = view.bounds
        containerView.frame = view.bounds
        containerView.backgroundColor = .black
        containerView.layer.addSublayer(playerLayer)
        view.addSubview(containerView)

        // 保险：一进入实际播放就撤转圈（覆盖所有入队路径，含秒播/换集）
        statusObservers.append(player.observe(\.timeControlStatus) { [weak self] p, _ in
            DispatchQueue.main.async {
                if p.timeControlStatus == .playing {
                    self?.loadingIndicator.stopAnimating()
                }
            }
        })

        NotificationCenter.default.addObserver(
            self, selector: #selector(itemDidPlayToEnd),
            name: .AVPlayerItemDidPlayToEndTime, object: nil)

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 2), queue: .main) { [weak self] time in
                self?.tick(time: time)
            }
    }

    /// 加载当前集：resolver 取流 → 入队播放 + 预建下一集
    private func loadCurrentEpisode() {
        beginEpisodeSwitch()
        let generation = currentGeneration
        let episodeNumber = episodes.indices.contains(currentIndex) ? episodes[currentIndex] : 1
        let seriesId = payload.itemId.isEmpty ? payload.itemTitle : payload.itemId
        let source = payload.source
        loadingIndicator.startAnimating()
        errorLabel.isHidden = true
        let positionOverride = payload.position / 1000
        itemResolver(seriesId, episodeNumber, source) { [weak self] playable in
            DispatchQueue.main.async {
                guard let self, generation == self.currentGeneration else { return }
                self.loadingIndicator.stopAnimating()
                guard let playable else {
                    self.showError("第 \(episodeNumber) 集取流失败，请重试或换集")
                    return
                }
                // 续播位置：restart 跳过；payload.position（投屏带入）优先
                if !self.didApplySeek {
                    if positionOverride > 0 {
                        self.seekOnReady = positionOverride
                    } else if !self.payload.restart {
                        self.seekOnReady = self.resumePositionLocal(episode: episodeNumber)
                    }
                }
                self.enqueue(playable: playable)
                self.observe(item: playable.item)
                self.player.play()
                self.itemLoaded = true
                self.updateHeader()
                self.prewarmNext()
            }
        }
    }

    private func enqueue(playable: PlayableEpisode) {
        player.removeAllItems()
        player.insert(playable.item, after: nil)
        if playable.item.status == .readyToPlay, seekOnReady > 0, !didApplySeek {
            applyResumeSeek()
        } else {
            // 等状态就绪再 seek（KVO 回调里处理）
            statusObservers.append(playable.item.observe(\.status) { [weak self] item, _ in
                DispatchQueue.main.async {
                    guard let self, item.status == .readyToPlay, self.seekOnReady > 0, !self.didApplySeek else { return }
                    self.applyResumeSeek()
                }
            })
        }
    }

    private func applyResumeSeek() {
        didApplySeek = true
        let target = CMTime(seconds: seekOnReady, preferredTimescale: 600)
        // 续播必须精确落点：toleranceAfter 会造成最多 0.5s 的续播位置偏移
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        seekOnReady = 0
    }

    private func observe(item: AVPlayerItem) {
        statusObservers.append(item.observe(\.status) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                if item.status == .failed {
                    self.showError("播放失败：\(item.error?.localizedDescription ?? "未知错误")")
                }
            }
        })
    }

    /// 预建下一集（等价安卓 standby 播放器的 iOS 简化）
    private func prewarmNext() {
        let nextIndex = currentIndex + 1
        guard episodes.indices.contains(nextIndex) else { return }
        let episodeNumber = episodes[nextIndex]
        let seriesId = payload.itemId.isEmpty ? payload.itemTitle : payload.itemId
        guard pendingItems[episodeNumber] == nil else { return }
        itemResolver(seriesId, episodeNumber, payload.source) { [weak self] playable in
            DispatchQueue.main.async {
                guard let self, let playable else { return }
                self.pendingItems[episodeNumber] = playable
            }
        }
    }

    @objc private func itemDidPlayToEnd(_ note: Notification) {
        guard let finished = note.object as? AVPlayerItem,
              finished === player.currentItem else { return }
        saveProgressNow(completed: true)
        goNextEpisode()
    }

    private func goNextEpisode() {
        let nextIndex = currentIndex + 1
        if episodes.indices.contains(nextIndex) {
            beginEpisodeSwitch()
            currentIndex = nextIndex
            didApplySeek = false
            seekOnReady = 0
            itemLoaded = false
            loadingIndicator.startAnimating()
            let episodeNumber = episodes[currentIndex]
            if let warmed = pendingItems.removeValue(forKey: episodeNumber) {
                // 秒播：预建 item 直接入队
                enqueue(playable: warmed)
                observe(item: warmed.item)
                player.play()
                loadingIndicator.stopAnimating()
                itemLoaded = true
                updateHeader()
                prewarmNext()
            } else {
                loadCurrentEpisode()
            }
            return
        }
        // 本片集全部播完：queue 有下一部（刷剧池）→ 自动换片；否则退出
        let nextSeries = nextSeriesIndex + 1
        if payload.queue.indices.contains(nextSeries) {
            advanceSeries(to: nextSeries)
        } else {
            close(nil)
        }
    }

    private func goPrevEpisode() {
        guard currentIndex > 0 else { return }
        beginEpisodeSwitch()
        currentIndex -= 1
        didApplySeek = false
        seekOnReady = 0
        itemLoaded = false
        loadCurrentEpisode()
    }

    /// 续播位置：本地记录（PlayerService.resumeProvider 读取 progress.<id>:<ep>）
    private func resumePositionLocal(episode: Int) -> Double {
        let seriesId = payload.itemId.isEmpty ? payload.itemTitle : payload.itemId
        return resumeProvider(seriesId, episode)
    }

    // MARK: 进度回写

    private func tick(time: CMTime) {
        let seconds = time.seconds
        guard seconds.isFinite, seconds >= 0 else { return }
        let duration = player.currentItem?.duration.seconds ?? 0
        if duration.isFinite, duration > 0 {
            if !slider.isTracking {
                slider.value = Float(seconds / duration)
                currentTimeLabel.text = format(seconds)
                durationLabel.text = format(duration)
            }
            if seconds - lastSaveTime >= 5 {
                lastSaveTime = seconds
                saveProgressNow(completed: false)
            }
        }
    }

    private func saveProgressNow(completed: Bool) {
        guard itemLoaded, episodes.indices.contains(currentIndex) else { return }
        let position = player.currentTime().seconds
        let duration = player.currentItem?.duration.seconds ?? 0
        guard position.isFinite, duration.isFinite, duration > 0 else { return }
        // 播完置 completed；接近结尾（>95%）也视为完成
        let isDone = completed || position > duration * 0.95
        let record = ProgressRecord(
            id: payload.itemId.isEmpty ? payload.itemTitle : payload.itemId,
            episode: episodes[currentIndex],
            episodeCount: episodes.count,
            title: payload.itemTitle,
            cover: payload.itemCover,
            position: min(position, duration),
            duration: duration,
            completed: isDone)
        progressWriter(record)
    }

    // MARK: UI

    private func buildUI() {
        containerView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        playerLayer.frame = view.bounds

        loadingIndicator.color = .white
        loadingIndicator.center = view.center
        loadingIndicator.startAnimating()
        view.addSubview(loadingIndicator)

        errorLabel.textColor = .white
        errorLabel.font = .systemFont(ofSize: 15)
        errorLabel.numberOfLines = 0
        errorLabel.textAlignment = .center
        errorLabel.isHidden = true
        errorLabel.frame = CGRect(x: 30, y: view.bounds.midY - 40, width: view.bounds.width - 60, height: 80)
        errorLabel.autoresizingMask = [.flexibleWidth, .flexibleLeftMargin, .flexibleRightMargin]
        view.addSubview(errorLabel)

        controlsView.frame = view.bounds
        controlsView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        controlsView.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        view.addSubview(controlsView)

        let safe = view.safeAreaInsets
        // 顶部：关闭 + 标题 + 集数
        closeButton.setTitle("✕", for: .normal)
        closeButton.tintColor = .white
        closeButton.titleLabel?.font = .systemFont(ofSize: 18, weight: .bold)
        styleRound(closeButton)
        closeButton.frame = CGRect(x: 16, y: safe.top + 8, width: 40, height: 40)
        closeButton.addTarget(self, action: #selector(close(_:)), for: .touchUpInside)
        controlsView.addSubview(closeButton)

        titleLabel.text = payload.itemTitle
        titleLabel.textColor = .white
        titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        titleLabel.frame = CGRect(x: 64, y: safe.top + 10, width: view.bounds.width - 128, height: 22)
        titleLabel.autoresizingMask = [.flexibleWidth]
        controlsView.addSubview(titleLabel)

        episodeLabel.textColor = UIColor(white: 1, alpha: 0.75)
        episodeLabel.font = .systemFont(ofSize: 12)
        episodeLabel.frame = CGRect(x: 64, y: safe.top + 32, width: view.bounds.width - 128, height: 16)
        episodeLabel.autoresizingMask = [.flexibleWidth]
        controlsView.addSubview(episodeLabel)

        // 底部控制条
        let bottomY = view.bounds.height - safe.bottom - 150
        var y = bottomY
        slider.minimumValue = 0
        slider.maximumValue = 1
        slider.tintColor = .white
        slider.frame = CGRect(x: 20, y: y, width: view.bounds.width - 40, height: 30)
        slider.autoresizingMask = [.flexibleWidth]
        slider.addTarget(self, action: #selector(sliderChanged(_:)), for: .valueChanged)
        slider.addTarget(self, action: #selector(sliderFinished(_:)), for: [.touchUpInside, .touchUpOutside])
        controlsView.addSubview(slider)

        y += 36
        currentTimeLabel.textColor = UIColor(white: 1, alpha: 0.8)
        currentTimeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        currentTimeLabel.text = "00:00"
        currentTimeLabel.frame = CGRect(x: 20, y: y, width: 60, height: 16)
        controlsView.addSubview(currentTimeLabel)

        durationLabel.textColor = UIColor(white: 1, alpha: 0.8)
        durationLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        durationLabel.text = "00:00"
        durationLabel.frame = CGRect(x: view.bounds.width - 80, y: y, width: 60, height: 16)
        durationLabel.autoresizingMask = [.flexibleLeftMargin]
        durationLabel.textAlignment = .right
        controlsView.addSubview(durationLabel)

        y += 24
        // 主控制行：[⏮上一集] [⏪10] [播放] [10⏩] [下一集⏭] — 均分对称
        let w = view.bounds.width
        let rowH: CGFloat = 44
        let btnW: CGFloat = 76
        let playW: CGFloat = 64
        let total = btnW * 2 + playW + btnW * 2 + 8 * 4
        let startX = max(8, (w - total) / 2)

        prevButton.setTitle("⏮\n上一集", for: .normal)
        styleControl(prevButton)
        prevButton.titleLabel?.numberOfLines = 2
        prevButton.titleLabel?.textAlignment = .center
        prevButton.titleLabel?.font = .systemFont(ofSize: 12, weight: .medium)
        prevButton.frame = CGRect(x: startX, y: y, width: btnW, height: rowH)
        prevButton.addTarget(self, action: #selector(prevEpisode(_:)), for: .touchUpInside)
        controlsView.addSubview(prevButton)

        rewindButton.setTitle("⏪\n10秒", for: .normal)
        styleControl(rewindButton)
        rewindButton.titleLabel?.numberOfLines = 2
        rewindButton.titleLabel?.textAlignment = .center
        rewindButton.titleLabel?.font = .systemFont(ofSize: 12, weight: .medium)
        rewindButton.frame = CGRect(x: startX + btnW + 8, y: y, width: btnW, height: rowH)
        rewindButton.addTarget(self, action: #selector(rewind10(_:)), for: .touchUpInside)
        controlsView.addSubview(rewindButton)

        playButton.setTitle("⏸", for: .normal)
        styleControl(playButton)
        playButton.setTitle("▶︎", for: .selected)
        playButton.titleLabel?.font = .systemFont(ofSize: 22, weight: .bold)
        playButton.frame = CGRect(x: startX + (btnW + 8) * 2, y: y, width: playW, height: rowH)
        playButton.addTarget(self, action: #selector(togglePlay(_:)), for: .touchUpInside)
        controlsView.addSubview(playButton)

        forwardButton.setTitle("10秒\n⏩", for: .normal)
        styleControl(forwardButton)
        forwardButton.titleLabel?.numberOfLines = 2
        forwardButton.titleLabel?.textAlignment = .center
        forwardButton.titleLabel?.font = .systemFont(ofSize: 12, weight: .medium)
        forwardButton.frame = CGRect(x: startX + (btnW + 8) * 2 + playW + 8, y: y, width: btnW, height: rowH)
        forwardButton.addTarget(self, action: #selector(forward10(_:)), for: .touchUpInside)
        controlsView.addSubview(forwardButton)

        nextButton.setTitle("下一集\n⏭", for: .normal)
        styleControl(nextButton)
        nextButton.titleLabel?.numberOfLines = 2
        nextButton.titleLabel?.textAlignment = .center
        nextButton.titleLabel?.font = .systemFont(ofSize: 12, weight: .medium)
        nextButton.frame = CGRect(x: startX + (btnW + 8) * 2 + playW + 8 + btnW + 8, y: y, width: btnW, height: rowH)
        nextButton.addTarget(self, action: #selector(nextEpisode(_:)), for: .touchUpInside)
        controlsView.addSubview(nextButton)

        // 副控制行：倍速 | 选集 居中
        let subY = y + rowH + 10
        let subW: CGFloat = 120
        rateButton.setTitle("倍速 1.0x", for: .normal)
        styleControl(rateButton)
        rateButton.frame = CGRect(x: (w - subW * 2 - 10) / 2, y: subY, width: subW, height: 36)
        rateButton.addTarget(self, action: #selector(cycleRate(_:)), for: .touchUpInside)
        controlsView.addSubview(rateButton)

        episodeButton.setTitle("选集", for: .normal)
        styleControl(episodeButton)
        episodeButton.frame = CGRect(x: (w - subW * 2 - 10) / 2 + subW + 10, y: subY, width: subW, height: 36)
        episodeButton.addTarget(self, action: #selector(toggleEpisodePanel(_:)), for: .touchUpInside)
        controlsView.addSubview(episodeButton)

        updateHeader()
    }

    private func styleControl(_ button: UIButton) {
        button.tintColor = .white
        button.setTitleColor(.white, for: .normal)
        button.setTitleColor(UIColor(white: 1, alpha: 0.55), for: .highlighted)
        button.titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
        // 胶囊底：半透玻璃感
        button.backgroundColor = UIColor(white: 1, alpha: 0.14)
        button.layer.cornerRadius = 10
        button.clipsToBounds = true
    }

    /// 顶栏小按钮（关闭）的圆形底
    private func styleRound(_ button: UIButton) {
        button.backgroundColor = UIColor(white: 1, alpha: 0.16)
        button.layer.cornerRadius = 20
        button.clipsToBounds = true
    }

    private func updateHeader() {
        let episodeNumber = episodes.indices.contains(currentIndex) ? episodes[currentIndex] : 1
        var label = "第 \(episodeNumber) 集 / 共 \(episodes.count) 集"
        if payload.queue.count > 1 {
            label += " · 剧单 \(nextSeriesIndex + 1)/\(payload.queue.count)"
        }
        episodeLabel.text = label
        playButton.isSelected = false
    }

    private func installGestures() {
        // 手势挂根视图：controlsView 全屏遮罩会拦截 containerView 的点击
        let single = UITapGestureRecognizer(target: self, action: #selector(toggleControls(_:)))
        single.numberOfTapsRequired = 1
        single.delegate = self
        view.addGestureRecognizer(single)

        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        double.numberOfTapsRequired = 2
        double.delegate = self
        view.addGestureRecognizer(double)
        single.require(toFail: double)

        // 按住加速：按住视频区域 2.5x，松开恢复（对齐主流播放器手感）
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(holdFastForward(_:)))
        hold.minimumPressDuration = 0.35
        hold.delegate = self
        view.addGestureRecognizer(hold)
    }

    @objc private func holdFastForward(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            guard player.timeControlStatus == .playing else { return }
            rateBeforeHold = currentRate
            currentRate = 2.5
            player.rate = 2.5
            showHoldHint()
        case .ended, .cancelled, .failed:
            guard let restore = rateBeforeHold else { return }
            rateBeforeHold = nil
            currentRate = restore
            player.rate = restore
            hideHoldHint()
        default:
            break
        }
    }

    private var holdHintLabel: UILabel?

    private func showHoldHint() {
        if holdHintLabel == nil {
            let label = UILabel()
            label.textColor = .white
            label.font = .systemFont(ofSize: 15, weight: .bold)
            label.textAlignment = .center
            label.backgroundColor = UIColor.black.withAlphaComponent(0.45)
            label.layer.cornerRadius = 8
            label.clipsToBounds = true
            view.addSubview(label)
            holdHintLabel = label
        }
        guard let hint = holdHintLabel else { return }
        hint.text = "  ⏩ \(trimRate(player.rate))x 快进中  "
        hint.sizeToFit()
        hint.center = CGPoint(x: view.bounds.midX, y: view.bounds.maxY - 140)
        hint.alpha = 1
        UIView.animate(withDuration: 0.4, delay: 1.2, options: [.allowUserInteraction], animations: { hint.alpha = 0.25 })
    }

    private func hideHoldHint() {
        holdHintLabel?.removeFromSuperview()
        holdHintLabel = nil
    }

    // MARK: 选集面板

    @objc private func toggleEpisodePanel(_ sender: UIButton) {
        if episodePanel != nil {
            closeEpisodePanel()
            startAutoHide()
        } else {
            openEpisodePanel()
        }
    }

    private func openEpisodePanel() {
        let panel = UIView(frame: CGRect(x: 0, y: view.bounds.height, width: view.bounds.width, height: 200))
        panel.backgroundColor = UIColor.black.withAlphaComponent(0.72)
        panel.layer.cornerRadius = 16
        panel.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        panel.clipsToBounds = true

        let title = UILabel()
        title.text = "选集 · 共 \(episodes.count) 集"
        title.textColor = UIColor(white: 1, alpha: 0.85)
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.frame = CGRect(x: 16, y: 12, width: view.bounds.width - 120, height: 20)
        panel.addSubview(title)

        let done = UIButton(type: .system)
        done.setTitle("收起", for: .normal)
        done.setTitleColor(UIColor(white: 1, alpha: 0.7), for: .normal)
        done.titleLabel?.font = .systemFont(ofSize: 14, weight: .medium)
        done.frame = CGRect(x: view.bounds.width - 72, y: 8, width: 56, height: 28)
        done.addTarget(self, action: #selector(closeEpisodePanel), for: .touchUpInside)
        panel.addSubview(done)

        let scroll = UIScrollView(frame: CGRect(x: 0, y: 44, width: view.bounds.width, height: 200 - 44))
        scroll.showsHorizontalScrollIndicator = false
        // 手动排版：UIStackView 初始宽 0 时 sizeToFit 不生效
        let btnW: CGFloat = 48, btnH: CGFloat = 34, gap: CGFloat = 8
        for (idx, ep) in episodes.enumerated() {
            let btn = UIButton(type: .system)
            let isCurrent = idx == currentIndex
            btn.setTitle("\(ep)", for: .normal)
            btn.setTitleColor(isCurrent ? .black : UIColor(white: 1, alpha: 0.9), for: .normal)
            btn.titleLabel?.font = .systemFont(ofSize: 14, weight: isCurrent ? .bold : .medium)
            btn.backgroundColor = isCurrent ? UIColor(white: 1, alpha: 0.92) : UIColor(white: 1, alpha: 0.14)
            btn.layer.cornerRadius = btnH / 2   // 胶囊形，与控制栏一致
            btn.frame = CGRect(x: 16 + CGFloat(idx) * (btnW + gap), y: 8, width: btnW, height: btnH)
            btn.tag = idx
            btn.addTarget(self, action: #selector(pickEpisode(_:)), for: .touchUpInside)
            scroll.addSubview(btn)
        }
        scroll.contentSize = CGSize(width: 16 + CGFloat(episodes.count) * (btnW + gap) - gap + 16, height: 200 - 44)
        if currentIndex > 3 {
            let x = CGFloat(currentIndex - 3) * (btnW + gap)
            scroll.setContentOffset(CGPoint(x: x, y: 0), animated: false)
        }
        panel.addSubview(scroll)
        view.addSubview(panel)
        episodePanel = panel
        UIView.animate(withDuration: 0.25) {
            panel.frame.origin.y = self.view.bounds.height - 200
        }
    }

    @objc private func closeEpisodePanel() {
        guard let panel = episodePanel else { return }
        episodePanel = nil
        UIView.animate(withDuration: 0.22, animations: {
            panel.frame.origin.y = self.view.bounds.height
        }, completion: { _ in panel.removeFromSuperview() })
    }

    @objc private func pickEpisode(_ sender: UIButton) {
        let idx = sender.tag
        guard episodes.indices.contains(idx), idx != currentIndex else { closeEpisodePanel(); return }
        let ep = episodes[idx]
        closeEpisodePanel()
        jumpToEpisode(ep)
        updateHeader()
        flashHint("第 \(ep) 集")
    }

    // MARK: 控件事件

    @objc private func togglePlay(_ sender: UIButton) {
        if player.timeControlStatus == .playing {
            player.pause()
            saveProgressNow(completed: false)
            sender.isSelected = true
        } else {
            player.play()
            sender.isSelected = false
        }
        startAutoHide()
    }

    @objc private func sliderChanged(_ sender: UISlider) {
        let duration = player.currentItem?.duration.seconds ?? 0
        guard duration.isFinite, duration > 0 else { return }
        currentTimeLabel.text = format(Double(sender.value) * duration)
    }

    @objc private func sliderFinished(_ sender: UISlider) {
        let duration = player.currentItem?.duration.seconds ?? 0
        guard duration.isFinite, duration > 0 else { return }
        let target = CMTime(seconds: Double(sender.value) * duration, preferredTimescale: 600)
        // 手动拖动进度条落点要精确
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        didApplySeek = true
        startAutoHide()
    }

    @objc private func prevEpisode(_ sender: UIButton) { goPrevEpisode(); startAutoHide() }
    @objc private func nextEpisode(_ sender: UIButton) { goNextEpisode(); startAutoHide() }
    @objc private func rewind10(_ sender: UIButton) { seekBy(-10); flashHint("« 10s"); startAutoHide() }
    @objc private func forward10(_ sender: UIButton) { seekBy(10); flashHint("10s »"); startAutoHide() }

    @objc private func cycleRate(_ sender: UIButton) {
        guard let idx = rateOptions.firstIndex(of: currentRate) else { return }
        let next = rateOptions[(idx + 1) % rateOptions.count]
        currentRate = next
        player.rate = next
        sender.setTitle("倍速 \(trimRate(next))x", for: .normal)
        startAutoHide()
    }

    private func trimRate(_ rate: Float) -> String {
        rate == rate.rounded() ? String(Int(rate)) : String(format: "%.2f", rate).replacingOccurrences(of: "0*$", with: "").replacingOccurrences(of: "\\.$", with: "")
    }

    @objc private func close(_ sender: UIButton?) {
        saveProgressNow(completed: false)
        beginEpisodeSwitch()
        HeaderAssetLoader.close()
        player.pause()
        player.removeAllItems()
        dismiss(animated: true) { [weak self] in
            _ = self
            // 对齐安卓：播放器关闭后回 WebView 需触发 hgResume → __bingeSync，
            // 前端自己恢复首页/刷剧层（iOS 未触发会白屏）。
            NotificationCenter.default.post(name: .veyraPlayerDidClose, object: nil)
        }
    }

    // MARK: 手势

    @objc private func toggleControls(_ sender: UITapGestureRecognizer) {
        controlsHidden.toggle()
        if controlsHidden {
            UIView.animate(withDuration: 0.22, animations: { self.controlsView.alpha = 0 }
                , completion: { _ in self.controlsView.isHidden = true })
        } else {
            controlsView.isHidden = false
            UIView.animate(withDuration: 0.22) { self.controlsView.alpha = 1 }
        }
        if !controlsHidden { startAutoHide() }
    }

    @objc private func doubleTapped(_ sender: UITapGestureRecognizer) {
        let x = sender.location(in: containerView).x
        if x < containerView.bounds.midX {
            seekBy(-10)
            flashHint("« 10s")
        } else {
            seekBy(10)
            flashHint("10s »")
        }
    }

    private var hintLabel: UILabel?

    private func flashHint(_ text: String) {
        if hintLabel == nil {
            let label = UILabel()
            label.textColor = .white
            label.font = .systemFont(ofSize: 14, weight: .semibold)
            label.textAlignment = .center
            view.addSubview(label)
            hintLabel = label
        }
        guard let hint = hintLabel else { return }
        hint.text = text
        hint.sizeToFit()
        hint.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        hint.alpha = 1
        UIView.animate(withDuration: 0.5, delay: 0.5, options: [], animations: { hint.alpha = 0 })
    }

    private func seekBy(_ delta: Double) {
        let duration = player.currentTime().seconds + delta
        guard duration.isFinite else { return }
        let clamped = max(0, min(duration, (player.currentItem?.duration.seconds ?? duration)))
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: CMTime(value: 1, timescale: 2))
        didApplySeek = true
    }

    private func startAutoHide() {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.player.timeControlStatus == .playing else { return }
            self.controlsHidden = true
            UIView.animate(withDuration: 0.22, animations: { self.controlsView.alpha = 0 }
                , completion: { _ in self.controlsView.isHidden = true })
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: work)
    }

    private func showError(_ message: String) {
        loadingIndicator.stopAnimating()
        errorLabel.text = message
        errorLabel.isHidden = false
        controlsView.alpha = 1
    }

    private func format(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    // 布局变化（旋转防护；本 app 锁竖屏，仍处理安全区变化）
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        containerView.frame = view.bounds
        playerLayer.frame = containerView.bounds
        let safe = view.safeAreaInsets
        closeButton.frame.origin.y = safe.top + 8
        titleLabel.frame.origin.y = safe.top + 10
        episodeLabel.frame.origin.y = safe.top + 32
        let bottom = view.bounds.height - safe.bottom - 150
        slider.frame.origin.y = bottom
        let row = bottom + 36
        currentTimeLabel.frame.origin.y = row
        durationLabel.frame.origin.y = row
        let row2 = row + 24
        prevButton.frame.origin.y = row2
        rewindButton.frame.origin.y = row2
        playButton.frame.origin.y = row2
        forwardButton.frame.origin.y = row2
        nextButton.frame.origin.y = row2
        rateButton.frame.origin.y = row2 + rowH + 10
        episodeButton.frame.origin.y = row2 + rowH + 10
    }
    private var rowH: CGFloat { 44 }
}

extension PlayerViewController: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // 两个双击手势（左右）需要共存判定位移方向
        true
    }

    // 点在按钮/滑杆等控件上时不触发显隐菜单，避免误触
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldReceive touch: UITouch) -> Bool {
        !(touch.view is UIControl)
    }
}

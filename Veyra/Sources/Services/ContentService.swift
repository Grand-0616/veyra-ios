import Foundation

/// 内容仓库层：复刻安卓端 DualContentRepository / ContentMode / AppStore 的桥动作。
/// 薄客户端策略：全部源解析走 NAS 后端（BackendClient.shared），
/// 红果 → /api/web/hongguo/*，私密源 → /api/sources/{site}/*。
/// 后端不可达时直接抛 BridgeError（不直连源站），仅已缓存的 detail 走磁盘缓存兜底。
///
/// 存储约定（与 PlayerService 对齐，勿改）：
/// - 进度：`progress.{id}:{ep}`（毫秒形状，对齐安卓 AppStore）+ `veyra.progress.index` 聚合索引
/// - 书签：`veyra.bookmarks`（key 为 "{source}:{id}"，避免红果/黄果数字 id 撞库）
/// - 云合并：登录后 GET /api/library 下行 + PUT /api/library 上行，按 source 分 payload
final class ContentService {
    private weak var bridge: BridgeCenter?
    private let store: KeyValueStore
    private let account: AccountService
    private let backend = BackendClient.shared
    private weak var device: DeviceLinkService?

    // MARK: - 常量

    private static let publicSource = "hongguo"
    /// 公开源四个热播榜 id（前端「剧场/漫剧」tab 的 categoryIds；后端 /rank/<board> 页面）
    private static let rankBoards: Set<String> = ["hot-drama", "hot-real-drama", "hot-comic-drama", "hot-ai-drama"]
    private static let privateSource = "huangguo"
    /// 与安卓 SP("content-access") 对齐
    private static let adultKey = "content-access.adult-confirmed"
    /// 与安卓 SP("veyra-private-site") 对齐
    private static let siteIdKey = "veyra-private-site-id"
    private static let siteNameKey = "veyra-private-site-name"

    private static let bookmarksKey = "veyra.bookmarks"
    private static let bookmarkDeletedKey = "veyra.bookmarks.deleted"
    private static let historyDeletedKey = "veyra.history.deleted"
    private static let progressIndexKey = "veyra.progress.index"
    private static let progressNextKey = "veyra.progress.next"
    private static let historyLimit = 50

    /// 内置私密源目录（后端 GET /api/sources 可用时的超集补齐）
    private static let builtinSites: [[String: Any]] = [
        ["id": "huangguo", "name": "黄果", "description": "默认私密源", "content": ""],
    ]

    // MARK: - 并发状态

    private let stateLock = NSLock()
    /// 当前内容源：hongguo / huangguo（内存态，进程重启回红果，与安卓一致）
    private var activeSource = ContentService.publicSource
    /// 私密解锁的内存标记（进程级，与安卓 unlockedMemory 一致）
    private var unlockedMemory = false
    /// 本会话是否已做过片单云同步
    private var librarySynced = false
    private var syncInFlight = false

    /// detail 结果的内存缓存：id → {vids, album, title, cover}（episode 取流直接用）
    private let detailLock = NSLock()
    private var detailMemory: [String: [String: Any]] = [:]
    /// 私密源取流结果的短期内存缓存（token 10 分钟有效，缓存 5 分钟）
    private var episodeMemory: [String: (at: Date, value: [String: Any])] = [:]
    /// 封面 data URL 的内存缓存
    private var coverMemory: [String: String] = [:]

    /// 磁盘 JSON 缓存（detail 离线兜底）—— actor 保证线程安全
    private let diskCache = ContentDiskCache()

    // MARK: - 装配

    init(bridge: BridgeCenter, store: KeyValueStore, account: AccountService) {
        self.bridge = bridge
        self.store = store
        self.account = account
    }

    func attach(device: DeviceLinkService) {
        self.device = device
    }

    // MARK: - 工具

    private func stringArg(_ args: [String: Any], _ key: String) -> String? {
        if let s = args[key] as? String { return s }
        if let n = args[key] as? NSNumber { return n.stringValue }
        return nil
    }

    private func intArg(_ args: [String: Any], _ key: String, default def: Int = 0) -> Int {
        if let n = args[key] as? Int { return n }
        if let n = args[key] as? Int64 { return Int(n) }
        if let d = args[key] as? Double { return Int(d) }
        if let n = args[key] as? NSNumber { return n.intValue }
        if let s = args[key] as? String { return Int(s) ?? def }
        return def
    }

    private func boolArg(_ args: [String: Any], _ key: String) -> Bool {
        if let b = args[key] as? Bool { return b }
        if let n = args[key] as? NSNumber { return n.boolValue }
        if let s = args[key] as? String { return s == "1" || s == "true" }
        return false
    }

    /// 安卓桥契约：JS 固定注入 args.source；与当前模式不一致时拒绝
    private func requireSource(_ args: [String: Any]) throws {
        guard let source = stringArg(args, "source"), !source.isEmpty else { return }
        if source != currentSource() {
            throw BridgeError("内容已切换，请重新打开")
        }
    }

    private func currentSource() -> String {
        stateLock.lock(); defer { stateLock.unlock() }
        return activeSource
    }

    private func setCurrentSource(_ value: String) {
        stateLock.lock(); defer { stateLock.unlock() }
        activeSource = value
    }

    private var adultConfirmed: Bool {
        get { store.bool(Self.adultKey) }
        set { store.set(newValue, for: Self.adultKey) }
    }

    private var unlocked: Bool {
        unlockedMemory || account.isPrivateUnlocked || account.role == "admin" || account.role == "vip"
    }

    private func statusDict() -> [String: Any] {
        [
            "source": currentSource(),
            "unlocked": unlocked,
            "needsAgeConfirmation": unlocked && !adultConfirmed,
        ]
    }

    /// 当前私密源站点 id / 展示名
    private func siteId() -> String {
        let value = store.string(Self.siteIdKey) ?? ""
        return value.isEmpty ? Self.privateSource : value
    }

    private func siteName() -> String {
        let stored = store.string(Self.siteNameKey) ?? ""
        if !stored.isEmpty { return stored }
        let id = siteId()
        for site in Self.builtinSites where (site["id"] as? String) == id {
            return (site["name"] as? String) ?? id
        }
        return id
    }

    // MARK: - 后端请求

    private func fetchJSON(_ path: String, timeout: TimeInterval = 30) async throws -> [String: Any] {
        let result = try await backend.request(.get, path, timeout: timeout)
        return result as? [String: Any] ?? [:]
    }

    /// 写前端可见缓存（"cached" 动作读取，veyra.appstore 命名空间）
    private func saveCache(_ key: String, _ value: [String: Any]) {
        if let data = SafeJSON.data(withJSONObject: value),
           let text = String(data: data, encoding: .utf8) {
            store.cachedWrite(key, value: text)
        }
    }

    /// 读前端可见缓存
    private func cachedValue(_ key: String) -> [String: Any]? {
        store.cachedRead(key) as? [String: Any]
    }

    /// 红果列表条目补齐安卓卡片字段（badge→episodeLabel 等），只补不删
    private func fillCardFields(_ rawItems: [Any]) -> [[String: Any]] {
        rawItems.compactMap { $0 as? [String: Any] }.map { item in
            var card = item
            if card["score"] == nil { card["score"] = "" }
            if card["episodeLabel"] == nil {
                if let count = card["episodeCount"] as? NSNumber, count.intValue > 0 {
                    card["episodeLabel"] = "共 \(count.intValue) 集"
                } else {
                    card["episodeLabel"] = (card["badge"] as? String) ?? ""
                }
            }
            if card["category"] == nil { card["category"] = card["type"] ?? "" }
            if card["tags"] == nil { card["tags"] = [] }
            return card
        }
    }

    private func fillCards(in dict: [String: Any], keys: [String]) -> [String: Any] {
        var result = dict
        for key in keys {
            if let list = result[key] as? [Any] {
                result[key] = fillCardFields(list)
            }
        }
        return result
    }

    /// 后端失败时回退到前端可见缓存（离线兜底）
    private func withCacheFallback(key: String, fallbackKey: (() -> String?)? = nil,
                                   _ fetch: () async throws -> [String: Any]) async throws -> [String: Any] {
        do {
            let data = try await fetch()
            saveCache(key, data)
            return data
        } catch {
            if let cached = cachedValue(key) { return cached }
            if let alt = fallbackKey?(), let cached = cachedValue(alt) { return cached }
            throw error
        }
    }

    // MARK: - 内容模式 / 私密源动作

    func contentStatus() async throws -> [String: Any] {
        // 前端启动即调；顺带触发一次片单云合并（登录态才生效）
        syncIfNeeded()
        _ = try? await account.refreshProfileNow()
        return statusDict()
    }

    func enterPrivate(_ args: [String: Any]) async throws -> [String: Any] {
        let password = stringArg(args, "password") ?? ""
        let forceOtp = boolArg(args, "forceOtp")
        _ = try? await account.refreshProfileNow()
        let privileged = account.role == "admin" || account.role == "vip"
        if forceOtp || (!account.isPrivateUnlocked && !privileged) {
            // 登录态验证：通过后服务端置永久解锁
            _ = try await backend.request(.post, "/api/otp/verify", body: ["code": password])
            _ = try? await account.refreshProfileNow()
        }
        stateLock.lock()
        unlockedMemory = true
        stateLock.unlock()
        // 与安卓 enterPrivateVerified 一致：未做年龄确认时只解锁、不切换
        if adultConfirmed {
            setCurrentSource(Self.privateSource)
        }
        return statusDict()
    }

    func verifyOtpPublic(_ args: [String: Any]) async throws -> [String: Any] {
        let code = stringArg(args, "code") ?? ""
        if let server = stringArg(args, "server"), !server.isEmpty {
            backend.base = server
        }
        _ = try await backend.request(.post, "/api/otp/verify", body: ["code": code], auth: false)
        return ["ok": true]
    }

    func confirmPrivateAge() async throws -> [String: Any] {
        adultConfirmed = true
        if unlocked {
            setCurrentSource(Self.privateSource)
        }
        return statusDict()
    }

    func leavePrivate() async throws -> [String: Any] {
        setCurrentSource(Self.publicSource)
        // unlockedMemory 保持 true（与安卓一致：切回公开不算重新上锁）
        return statusDict()
    }

    func ageStatus() async throws -> Bool {
        currentSource() == Self.publicSource || adultConfirmed
    }

    func confirmAge() async throws -> Bool {
        adultConfirmed = true
        return true
    }

    func privateSites() async throws -> [String: Any] {
        var merged: [[String: Any]] = []
        var seen = Set<String>()
        func append(_ list: [[String: Any]], local: Bool) {
            for site in list {
                guard let id = site["id"] as? String, !id.isEmpty, !seen.contains(id) else { continue }
                seen.insert(id)
                var entry = site
                entry["local"] = local
                merged.append(entry)
            }
        }
        append(Self.builtinSites, local: true)
        if let remote = try? await backend.request(.get, "/api/sources") as? [String: Any],
           let sources = remote["sources"] as? [[String: Any]] {
            append(sources, local: true)
        }
        return ["sources": merged]
    }

    func privateSite(_ args: [String: Any]) async throws -> [String: Any] {
        if let id = stringArg(args, "id"), !id.isEmpty {
            let name = stringArg(args, "name") ?? ""
            store.set(id, for: Self.siteIdKey)
            store.set(name, for: Self.siteNameKey)
            // 切源即清内容缓存（私密源缓存按站点区分，简单起见全清）
            store.cachedClear()
            await diskCache.clear()
            clearEpisodeMemory()
        }
        return ["id": siteId(), "name": siteName()]
    }

    // MARK: - 内容动作（红果 / 私密源分流）

    func home(_ args: [String: Any]) async throws -> [String: Any] {
        try requireSource(args)
        if currentSource() == Self.publicSource {
            return try await withCacheFallback(key: "hongguo:home") {
                var data = try await self.fetchJSON("/api/web/hongguo/home")
                // 后端形状 → 安卓前端形状（featured/recommend/newest）
                let items = data["items"] as? [Any] ?? []
                if data["featured"] == nil {
                    data["featured"] = (data["slides"] as? [Any]) ?? Array(items.prefix(5))
                }
                data = self.fillCards(in: data, keys: ["items", "featured", "slides", "homepageRecommend", "homepageNewest"])
                if let rec = data["recommend"] as? [String: Any] {
                    data["recommend"] = self.fillCards(in: rec, keys: ["items"])
                }
                if let newest = data["newest"] as? [String: Any] {
                    data["newest"] = self.fillCards(in: newest, keys: ["items"])
                }
                return data
            }
        }
        let site = siteId()
        return try await withCacheFallback(key: "huangguo:home") {
            try await self.fetchJSON("/api/sources/\(site)/home")
        }
    }

    func category(_ args: [String: Any]) async throws -> [String: Any] {
        try requireSource(args)
        let id = stringArg(args, "id") ?? stringArg(args, "slug") ?? ""
        let page = max(1, intArg(args, "page", default: 1))
        guard !id.isEmpty else { throw BridgeError("缺少分类") }
        if currentSource() == Self.publicSource {
            let key = "hongguo:category:\(id):\(page)"
            return try await withCacheFallback(key: key) {
                // short/comic 走 type；四个热播榜（剧场/漫剧 tab）走 id=/rank/<board>；
                // 其余按题材 slug
                let typeParam: String
                if Self.rankBoards.contains(id) {
                    typeParam = "id=\(id)"
                } else if id == "short" || id == "comic" {
                    typeParam = "type=\(id)"
                } else {
                    typeParam = "slug=\(id.urlEncoded)"
                }
                var data = try await self.fetchJSON("/api/web/hongguo/category?\(typeParam)&page=\(page)")
                data = self.fillCards(in: data, keys: ["items"])
                return data
            }
        }
        let site = siteId()
        let key = "huangguo:category:\(id):\(page)"
        return try await withCacheFallback(key: key) {
            try await self.fetchJSON("/api/sources/\(site)/category?slug=\(id.urlEncoded)&page=\(page)")
        }
    }

    func tags() async throws -> [String: Any] {
        if currentSource() == Self.publicSource {
            return try await withCacheFallback(key: "hongguo:tags") {
                try await self.fetchJSON("/api/web/hongguo/tags")
            }
        }
        let site = siteId()
        return try await withCacheFallback(key: "huangguo:tags") {
            try await self.fetchJSON("/api/sources/\(site)/categories")
        }
    }

    func tagList(_ args: [String: Any]) async throws -> [String: Any] {
        try requireSource(args)
        let slug = stringArg(args, "slug") ?? stringArg(args, "id") ?? ""
        let page = max(1, intArg(args, "page", default: 1))
        guard !slug.isEmpty else { throw BridgeError("缺少标签") }
        if currentSource() == Self.publicSource {
            let key = "hongguo:tag:\(slug):\(page)"
            return try await withCacheFallback(key: key) {
                var data = try await self.fetchJSON("/api/web/hongguo/category?slug=\(slug.urlEncoded)&page=\(page)")
                data = self.fillCards(in: data, keys: ["items"])
                return data
            }
        }
        let site = siteId()
        let key = "huangguo:tag:\(slug):\(page)"
        return try await withCacheFallback(key: key) {
            try await self.fetchJSON("/api/sources/\(site)/category?slug=\(slug.urlEncoded)&page=\(page)")
        }
    }

    func recommend(_ args: [String: Any]) async throws -> [String: Any] {
        try requireSource(args)
        let page = max(1, intArg(args, "page", default: 1))
        let comics = boolArg(args, "comics") || stringArg(args, "id") == "comic"
        if currentSource() == Self.publicSource {
            let key = "hongguo:recommend:\(page)"
            return try await withCacheFallback(key: key) {
                var data = try await self.fetchJSON("/api/web/hongguo/category?type=\(comics ? "comic" : "short")&page=\(page)")
                data = self.fillCards(in: data, keys: ["items"])
                return data
            }
        }
        let site = siteId()
        return try await withCacheFallback(key: "huangguo:recommend") {
            let home = try await self.fetchJSON("/api/sources/\(site)/home")
            let items = (home["homepageRecommend"] as? [Any]) ?? (home["items"] as? [Any]) ?? (home["featured"] as? [Any]) ?? []
            return ["items": items, "nextPage": NSNull()]
        }
    }

    func newest(_ args: [String: Any]) async throws -> [String: Any] {
        try requireSource(args)
        let page = max(1, intArg(args, "page", default: 1))
        let comics = boolArg(args, "comics") || stringArg(args, "id") == "comic"
        if currentSource() == Self.publicSource {
            let key = "hongguo:newest:\(page)"
            return try await withCacheFallback(key: key) {
                var data = try await self.fetchJSON("/api/web/hongguo/category?type=\(comics ? "comic" : "short")&page=\(page)")
                data = self.fillCards(in: data, keys: ["items"])
                return data
            }
        }
        let site = siteId()
        return try await withCacheFallback(key: "huangguo:newest") {
            let home = try await self.fetchJSON("/api/sources/\(site)/home")
            let items = (home["homepageNewest"] as? [Any]) ?? (home["items"] as? [Any]) ?? []
            return ["items": items, "nextPage": NSNull()]
        }
    }

    func search(_ args: [String: Any]) async throws -> [String: Any] {
        try requireSource(args)
        let term = stringArg(args, "q") ?? stringArg(args, "term") ?? stringArg(args, "keyword") ?? ""
        guard !term.isEmpty else { throw BridgeError("缺少搜索词") }
        let page = max(1, intArg(args, "page", default: 1))
        if currentSource() == Self.publicSource {
            let key = "hongguo:search:\(term)"
            return try await withCacheFallback(key: key) {
                var data = try await self.fetchJSON("/api/web/hongguo/search?q=\(term.urlEncoded)")
                data = self.fillCards(in: data, keys: ["items"])
                return data
            }
        }
        let site = siteId()
        let key = "huangguo:search:\(term)"
        return try await withCacheFallback(key: key) {
            try await self.fetchJSON("/api/sources/\(site)/search?q=\(term.urlEncoded)&page=\(page)")
        }
    }

    func detail(_ args: [String: Any]) async throws -> [String: Any] {
        try requireSource(args)
        let id = stringArg(args, "id") ?? ""
        guard !id.isEmpty else { throw BridgeError("缺少影片 id") }
        let source = currentSource()
        if source == Self.publicSource {
            let cacheKey = "hongguo:detail:\(id)"
            let diskKey = "detail:hongguo:\(id)"
            do {
                let raw = try await fetchJSON("/api/web/hongguo/detail?id=\(id.urlEncoded)")
                var data = hongguoDetail(id, raw)
                data["source"] = source
                saveCache(cacheKey, data)
                await diskCache.set(diskKey, data)
                return data
            } catch {
                // 后端不可达：已缓存详情兜底（磁盘 → 前端可见缓存）
                if let cached = await diskCache.get(diskKey) { return cached }
                if let cached = cachedValue(cacheKey) { return cached }
                throw error
            }
        }
        let site = siteId()
        let cacheKey = "huangguo:detail:\(id)"
        let diskKey = "detail:huangguo:\(id)"
        do {
            var data = try await fetchJSON("/api/sources/\(site)/detail?id=\(id.urlEncoded)")
            data["source"] = source
            rememberPrivateDetail(id, data)
            saveCache(cacheKey, data)
            await diskCache.set(diskKey, data)
            return data
        } catch {
            if let cached = await diskCache.get(diskKey) { return cached }
            if let cached = cachedValue(cacheKey) { return cached }
            throw error
        }
    }

    /// 后端 detail {raw, vids, album} → 安卓前端 detail 形状
    private func hongguoDetail(_ id: String, _ json: [String: Any]) -> [String: Any] {
        let raw = json["raw"] as? [String: Any] ?? [:]
        let page = raw["detail_page"] as? [String: Any] ?? [:]
        let meta = page["seriesDetail"] as? [String: Any] ?? [:]
        let vids = (json["vids"] as? [Any])?.compactMap { $0 as? String } ?? []
        let album = (json["album"] as? Bool) ?? false
        let unavailable = (json["unavailable"] as? Bool) ?? false
        let title = (meta["series_name"] as? String) ?? ""
        let cover = (meta["series_cover"] as? String) ?? ""

        var episodes: [[String: Any]] = []
        for (index, vid) in vids.enumerated() {
            episodes.append(["number": index + 1, "videoId": vid])
        }
        let label = (json["label"] as? String) ?? ""
        var result: [String: Any] = [
            "id": id,
            "title": title.isEmpty ? "剧集 \(id)" : title,
            "cover": cover,
            "description": (meta["series_intro"] as? String) ?? "",
            "score": "",
            "episodeLabel": vids.isEmpty ? (label.isEmpty ? "暂无剧集" : label) : "共 \(vids.count) 集",
            "category": "",
            "tags": [],
            "episodes": episodes,
            "episodeCount": vids.count,
        ]
        if unavailable { result["unavailable"] = true }
        if album { result["album"] = true }

        // 记录 vid 表：episode() 取流直接带 vid，命中后端 vid→episode_id 缓存
        detailLock.lock()
        detailMemory[id] = ["vids": vids, "album": album, "title": result["title"] ?? "", "cover": cover]
        detailLock.unlock()
        return result
    }

    /// 私密源 detail：记录分集表（net=3 时 episodes 无 url，只有 number）
    private func rememberPrivateDetail(_ id: String, _ data: [String: Any]) {
        let episodes = (data["episodes"] as? [Any]) ?? []
        let count = episodes.count
        detailLock.lock()
        detailMemory["\(siteId()):\(id)"] = [
            "vids": [],
            "album": false,
            "title": (data["title"] as? String) ?? "",
            "cover": (data["cover"] as? String) ?? "",
            "episodeCount": count,
        ]
        detailLock.unlock()
    }

    /// 取一集播放信息 → {source, mimeType, key(hex|null), headers}（PlayerService 消费）
    func episode(_ args: [String: Any]) async throws -> [String: Any] {
        try requireSource(args)
        let id = stringArg(args, "id") ?? ""
        guard !id.isEmpty else { throw BridgeError("缺少影片 id") }
        let episode = max(1, intArg(args, "episode", default: 1))
        let source = currentSource()

        if source == Self.publicSource {
            // 红果：后端 ffmpeg 解密转封装后的明文 MP4，key 由后端处理（端上恒空）
            let base = try backend.requireBase().trimmingCharacters(in: charSetSlash)
            detailLock.lock()
            let memory = detailMemory[id]
            detailLock.unlock()
            let vids = (memory?["vids"] as? [String]) ?? []
            let album = (memory?["album"] as? Bool) ?? false
            let title = (memory?["title"] as? String) ?? ""
            var query = "series=\(id.urlEncoded)&episode=\(episode)"
            if episode <= vids.count, !vids.isEmpty {
                query += "&vid=\(vids[episode - 1].urlEncoded)"
            }
            if !title.isEmpty { query += "&title=\(title.urlEncoded)" }
            if album { query += "&album=1" }
            let url = "\(base)/api/web/hongguo/stream?\(query)"
            var result: [String: Any] = [
                "id": id,
                "episode": episode,
                "source": url,
                "mimeType": "video/mp4",
                "headers": [String: String](),
                "title": title.isEmpty ? id : title,
                "cover": (memory?["cover"] as? String) ?? "",
            ]
            result["key"] = NSNull()
            return result
        }

        // 私密源：后端网关（net=3 默认，token 承载鉴权），短期内存缓存 5 分钟
        let site = siteId()
        let memoryKey = "\(site):\(id):\(episode)"
        detailLock.lock()
        let cached = episodeMemory[memoryKey]
        detailLock.unlock()
        if let cached, Date().timeIntervalSince(cached.at) < 5 * 60 {
            return cached.value
        }
        var data = try await fetchJSON("/api/sources/\(site)/episode?id=\(id.urlEncoded)&episode=\(episode)")
        let sourceUrl = (data["source"] as? String) ?? ""
        guard !sourceUrl.isEmpty else { throw BridgeError("播放地址解析失败") }
        if data["mimeType"] == nil {
            data["mimeType"] = sourceUrl.lowercased().contains(".mp4") ? "video/mp4" : "application/vnd.apple.mpegurl"
        }
        if data["headers"] == nil { data["headers"] = [String: String]() }
        if data["title"] == nil {
            detailLock.lock()
            let memory = detailMemory[memoryKey] ?? detailMemory["\(site):\(id)"]
            detailLock.unlock()
            data["title"] = (memory?["title"] as? String) ?? id
        }
        detailLock.lock()
        episodeMemory[memoryKey] = (Date(), data)
        trimEpisodeMemory()
        detailLock.unlock()
        return data
    }

    /// 预热取流（前端详情页调用）：静默失败，返回 true
    func prewarm(_ args: [String: Any]) async throws -> Bool {
        _ = try? await episode(args)
        return true
    }

    /// 封面 → data URL（私密源封面走后端代理；红果 CDN 图直接取）
    func cover(_ args: [String: Any]) async throws -> String {
        let url = stringArg(args, "url") ?? ""
        guard !url.isEmpty else { throw BridgeError("缺少封面地址") }
        // w 宽度压缩暂不支持（遗留：data URL 为原图，注意流量）
        detailLock.lock()
        let cached = coverMemory[url]
        detailLock.unlock()
        if let cached { return cached }

        let data: Data
        if currentSource() == Self.publicSource {
            guard let target = URL(string: url) else { throw BridgeError("无效封面地址") }
            let (raw, resp) = try await URLSession.shared.data(from: target)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw BridgeError("封面下载失败")
            }
            data = raw
        } else {
            let site = siteId()
            data = try await backend.requestRaw(.get, "/api/sources/\(site)/cover?url=\(url.urlEncoded)", timeout: 20)
        }
        let mime = Self.sniffImageMime(data)
        let result = "data:\(mime);base64,\(data.base64EncodedString())"
        detailLock.lock()
        coverMemory[url] = result
        if coverMemory.count > 120 { coverMemory.removeAll(keepingCapacity: true) }
        detailLock.unlock()
        return result
    }

    private static func sniffImageMime(_ data: Data) -> String {
        if data.count >= 4, data[0] == 0x89, data[1] == 0x50, data[2] == 0x4E, data[3] == 0x47 {
            return "image/png"
        }
        if data.count >= 12, data[0] == 0x52, data[1] == 0x49, data[2] == 0x46, data[3] == 0x46,
           data[8] == 0x57, data[9] == 0x45, data[10] == 0x42, data[11] == 0x50 {
            return "image/webp"
        }
        if data.count >= 3, data[0] == 0x47, data[1] == 0x49, data[2] == 0x46 {
            return "image/gif"
        }
        return "image/jpeg"
    }

    private func clearEpisodeMemory() {
        detailLock.lock()
        episodeMemory.removeAll()
        coverMemory.removeAll()
        detailLock.unlock()
    }

    private func trimEpisodeMemory() {
        // 简单上限：32 条，超出按插入序淘汰
        if episodeMemory.count > 32 {
            let sorted = episodeMemory.sorted { $0.value.at < $1.value.at }
            for (key, _) in sorted.prefix(episodeMemory.count - 32) {
                episodeMemory.removeValue(forKey: key)
            }
        }
    }

    // MARK: - 后端无对应端点的动作（安卓端侧 HongguoApi 签名实现，iOS 薄客户端不支持）

    func related(_ args: [String: Any]) async throws -> [String: Any] {
        throw BridgeError("该源暂不支持相关推荐")
    }

    func producer(_ args: [String: Any]) async throws -> [String: Any] {
        throw BridgeError("该源暂不支持制片方信息")
    }

    func producerWorks(_ args: [String: Any]) async throws -> [String: Any] {
        throw BridgeError("该源暂不支持制片方作品")
    }

    func comments(_ args: [String: Any]) async throws -> [String: Any] {
        throw BridgeError("该源暂不支持评论")
    }

    func danmaku(_ args: [String: Any]) async throws -> [String: Any] {
        throw BridgeError("该源暂不支持弹幕")
    }

    // MARK: - 片单 / 进度（本地 KeyValueStore + 云合并）

    /// library → {bookmarks, progress}（进度每剧取最新，倒序）
    func library() async throws -> [String: Any] {
        syncIfNeeded()
        let bookmarks = bookmarkList().sorted { tsOf($0) > tsOf($1) }
        let progress = progressList()
        return ["bookmarks": bookmarks, "progress": progress]
    }

    private func tsOf(_ item: [String: Any]) -> Int {
        (item["addedAt"] as? Int) ?? (item["updatedAt"] as? Int) ?? 0
    }

    private func bookmarkList() -> [[String: Any]] {
        let dict = store.object(Self.bookmarksKey) as? [String: Any] ?? [:]
        return dict.values.compactMap { $0 as? [String: Any] }
    }

    /// 可展示的进度列表：completed 或 position>5000，每 id 取最新，按 updatedAt 倒序
    private func progressList() -> [[String: Any]] {
        let index = store.object(Self.progressIndexKey) as? [String: Any] ?? [:]
        var result: [[String: Any]] = []
        for (id, entry) in index {
            guard let info = entry as? [String: Any],
                  let episode = (info["episode"] as? NSNumber)?.intValue ?? (info["episode"] as? Int) else { continue }
            if let record = progressRecord(id, episode) {
                let completed = (record["completed"] as? Bool) ?? false
                let position = (record["position"] as? Double) ?? 0
                if completed || position > 5000 { result.append(record) }
            }
        }
        return result.sorted { tsOf($0) > tsOf($1) }
    }

    /// 进度记录读取：空字典（clearHistory 写入的墓碑）视为无记录
    private func progressRecord(_ id: String, _ episode: Int) -> [String: Any]? {
        guard let dict = store.object("progress.\(id):\(episode)") as? [String: Any],
              dict["id"] != nil, !dict.isEmpty else { return nil }
        return dict
    }

    private func latestRecord(_ id: String) -> [String: Any]? {
        let index = store.object(Self.progressIndexKey) as? [String: Any] ?? [:]
        guard let info = index[id] as? [String: Any],
              let episode = (info["episode"] as? NSNumber)?.intValue ?? (info["episode"] as? Int) else { return nil }
        return progressRecord(id, episode)
    }

    /// bookmark：toggle，返回切换后的收藏状态
    func bookmark(_ args: [String: Any]) async throws -> Bool {
        let item = (args["item"] as? [String: Any]) ?? args
        let id = stringArg(item, "id") ?? ""
        let source = stringArg(args, "source") ?? currentSource()
        guard !id.isEmpty else { throw BridgeError("缺少影片信息") }
        if source == Self.publicSource, id.range(of: "^\\d+$", options: .regularExpression) == nil {
            throw BridgeError("无效剧集")
        }
        let key = "\(source):\(id)"
        var bookmarks = store.object(Self.bookmarksKey) as? [String: Any] ?? [:]
        let deleted = store.object(Self.bookmarkDeletedKey) as? [String: Any] ?? [:]
        let now = Int(Date().timeIntervalSince1970 * 1000)
        var nowBookmarks: [String: Any] = [:]
        var nowDeleted: [String: Any] = deleted

        if bookmarks[key] != nil {
            // 已收藏 → 取消并记删除时间戳
            nowDeleted[key] = now
            nowBookmarks = bookmarks
            nowBookmarks.removeValue(forKey: key)
        } else {
            var entry: [String: Any] = [
                "id": id,
                "title": stringArg(item, "title") ?? "",
                "cover": stringArg(item, "cover") ?? "",
                "addedAt": now,
            ]
            entry["source"] = source
            nowBookmarks = bookmarks
            nowBookmarks[key] = entry
            nowDeleted.removeValue(forKey: key)
        }
        store.setObject(nowBookmarks, for: Self.bookmarksKey)
        store.setObject(nowDeleted, for: Self.bookmarkDeletedKey)
        syncDirty()
        return nowBookmarks[key] != nil
    }

    func bookmarkState(_ args: [String: Any]) async throws -> Bool {
        let id = stringArg(args, "id") ?? ""
        guard !id.isEmpty else { throw BridgeError("缺少影片 id") }
        let source = stringArg(args, "source") ?? currentSource()
        let bookmarks = store.object(Self.bookmarksKey) as? [String: Any] ?? [:]
        return bookmarks["\(source):\(id)"] != nil
    }

    func getProgress(_ args: [String: Any]) async throws -> [String: Any]? {
        let id = stringArg(args, "id") ?? ""
        guard !id.isEmpty else { throw BridgeError("缺少影片 id") }
        let episode = max(1, intArg(args, "episode", default: 1))
        return progressRecord(id, episode)
    }

    func latestProgress(_ args: [String: Any]) async throws -> [String: Any]? {
        let id = stringArg(args, "id") ?? ""
        guard !id.isEmpty else { throw BridgeError("缺少影片 id") }
        return latestRecord(id)
    }

    func clearHistory() async throws -> Bool {
        let index = store.object(Self.progressIndexKey) as? [String: Any] ?? [:]
        let now = Int(Date().timeIntervalSince1970 * 1000)
        var deleted = store.object(Self.historyDeletedKey) as? [String: Any] ?? [:]
        for (id, entry) in index {
            if let info = entry as? [String: Any],
               let episode = (info["episode"] as? NSNumber)?.intValue ?? (info["episode"] as? Int) {
                // KeyValueStore 无删键 API：写空字典作墓碑，读取侧 progressRecord 将其视为无记录
                store.setObject([:], for: "progress.\(id):\(episode)")
            }
            deleted[id] = now
        }
        store.setObject(deleted, for: Self.historyDeletedKey)
        store.setObject([String: Any](), for: Self.progressIndexKey)
        store.setObject([String: Any](), for: Self.progressNextKey)
        syncDirty()
        return true
    }

    func clearBookmarks() async throws -> Bool {
        let now = Int(Date().timeIntervalSince1970 * 1000)
        let bookmarks = store.object(Self.bookmarksKey) as? [String: Any] ?? [:]
        var deleted = store.object(Self.bookmarkDeletedKey) as? [String: Any] ?? [:]
        for key in bookmarks.keys { deleted[key] = now }
        store.setObject(deleted, for: Self.bookmarkDeletedKey)
        store.setObject([String: Any](), for: Self.bookmarksKey)
        syncDirty()
        return true
    }

    func clearContentCache() async throws -> Bool {
        store.cachedClear()
        await diskCache.clear()
        clearEpisodeMemory()
        return true
    }

    // MARK: - 云合并（登录后 /api/library 双向）

    /// 空闲时同步一次（每会话一次）
    private func syncIfNeeded() {
        stateLock.lock()
        let already = librarySynced || !account.isLoggedIn
        librarySynced = librarySynced || account.isLoggedIn
        stateLock.unlock()
        guard !already else { return }
        Task { [weak self] in _ = try? await self?.syncLibrary() }
    }

    /// 数据变更后触发同步（收藏切换 / 清空）
    private func syncDirty() {
        guard account.isLoggedIn else { return }
        Task { [weak self] in _ = try? await self?.syncLibrary() }
    }

    /// GET 下行合并 + PUT 上行合并，红果 / 黄果两个 source 各做一轮
    private func syncLibrary() async throws {
        stateLock.lock()
        if syncInFlight {
            stateLock.unlock()
            return
        }
        syncInFlight = true
        stateLock.unlock()
        defer {
            stateLock.lock()
            syncInFlight = false
            stateLock.unlock()
        }
        guard account.isLoggedIn else { return }
        for source in [Self.publicSource, Self.privateSource] {
            let local = cloudPayload(source)
            var remote: [String: Any] = [:]
            if let resp = try? await backend.request(.get, "/api/library?source=\(source)") as? [String: Any],
               let payload = resp["payload"] as? [String: Any] {
                remote = payload
            }
            let merged = mergePayload(local: local, remote: remote)
            applyCloud(merged, source: source)
            // PUT 失败不阻断（下次再推）
            _ = try? await backend.request(.put, "/api/library", body: ["source": source, "payload": merged])
        }
    }

    /// 拼本地快照：{bookmarks, history, bookmarkDeleted, historyDeleted}
    private func cloudPayload(_ source: String) -> [String: Any] {
        let bookmarks = store.object(Self.bookmarksKey) as? [String: Any] ?? [:]
        var outBookmarks: [String: Any] = [:]
        for (key, value) in bookmarks {
            if key.hasPrefix("\(source):") {
                if let item = value as? [String: Any] {
                    outBookmarks[String(key.dropFirst(source.count + 1))] = item
                }
            }
        }
        let deleted = store.object(Self.bookmarkDeletedKey) as? [String: Any] ?? [:]
        var outDeleted: [String: Any] = [:]
        for (key, value) in deleted where key.hasPrefix("\(source):") {
            outDeleted[String(key.dropFirst(source.count + 1))] = value
        }
        // 历史：按 id 归属 source（数字 id 归红果，其余归黄果——与 PlayerService 无源键的折中）
        let index = store.object(Self.progressIndexKey) as? [String: Any] ?? [:]
        var history: [String: Any] = [:]
        var historyDeleted: [String: Any] = [:]
        let allDeleted = store.object(Self.historyDeletedKey) as? [String: Any] ?? [:]
        for (id, entry) in index {
            let belongs = id.range(of: "^\\d+$", options: .regularExpression) != nil
                ? Self.publicSource : Self.privateSource
            guard belongs == source else { continue }
            if let info = entry as? [String: Any],
               let episode = (info["episode"] as? NSNumber)?.intValue ?? (info["episode"] as? Int),
               let record = progressRecord(id, episode) {
                history[id] = record
            }
        }
        for (id, ts) in allDeleted {
            let belongs = id.range(of: "^\\d+$", options: .regularExpression) != nil
                ? Self.publicSource : Self.privateSource
            if belongs == source { historyDeleted[id] = ts }
        }
        return [
            "bookmarks": outBookmarks,
            "history": history,
            "bookmarkDeleted": outDeleted,
            "historyDeleted": historyDeleted,
        ]
    }

    /// 合并策略：按 source+id（书签）/ id+集号（进度）取 updatedAt 较新者，集号冲突取较大
    private func mergePayload(local: [String: Any], remote: [String: Any]) -> [String: Any] {
        let localBookmarks = local["bookmarks"] as? [String: Any] ?? [:]
        let remoteBookmarks = remote["bookmarks"] as? [String: Any] ?? [:]
        let localBookmarkDeleted = local["bookmarkDeleted"] as? [String: Any] ?? [:]
        let remoteBookmarkDeleted = remote["bookmarkDeleted"] as? [String: Any] ?? [:]
        let localHistory = local["history"] as? [String: Any] ?? [:]
        let remoteHistory = remote["history"] as? [String: Any] ?? [:]
        let localHistoryDeleted = local["historyDeleted"] as? [String: Any] ?? [:]
        let remoteHistoryDeleted = remote["historyDeleted"] as? [String: Any] ?? [:]

        func num(_ dict: [String: Any], _ key: String) -> Int {
            (dict[key] as? NSNumber)?.intValue ?? 0
        }
        func latest(_ a: [String: Any]?, _ b: [String: Any]?, timeKey: String, episodeTiebreak: Bool) -> [String: Any]? {
            switch (a, b) {
            case (nil, nil): return nil
            case (let x?, nil): return x
            case (nil, let y?): return y
            case (let x?, let y?):
                let ta = num(x, timeKey), tb = num(y, timeKey)
                if ta != tb { return ta > tb ? x : y }
                if episodeTiebreak {
                    return num(x, "episode") >= num(y, "episode") ? x : y
                }
                return x
            }
        }

        // 书签：取 addedAt 较新；删除时间戳 >= addedAt 的丢弃
        var bookmarks = remoteBookmarks
        for (id, item) in localBookmarks {
            let winner = latest(item as? [String: Any], bookmarks[id] as? [String: Any], timeKey: "addedAt", episodeTiebreak: false)
            if let winner { bookmarks[id] = winner }
        }
        var bookmarkDeleted = remoteBookmarkDeleted
        for (id, ts) in localBookmarkDeleted {
            let current = (bookmarkDeleted[id] as? NSNumber)?.intValue ?? 0
            let mine = (ts as? NSNumber)?.intValue ?? 0
            if mine > current { bookmarkDeleted[id] = ts }
        }
        for (id, _) in bookmarks {
            let deletedAt = max((bookmarkDeleted[id] as? NSNumber)?.intValue ?? 0,
                                (localBookmarkDeleted[id] as? NSNumber)?.intValue ?? 0)
            if let item = bookmarks[id] as? [String: Any], deletedAt >= num(item, "addedAt") {
                bookmarks.removeValue(forKey: id)
            }
        }

        // 历史：每 id 取 updatedAt 较新（同刻取集号大者）
        var history = remoteHistory
        for (id, item) in localHistory {
            let winner = latest(item as? [String: Any], history[id] as? [String: Any], timeKey: "updatedAt", episodeTiebreak: true)
            if let winner { history[id] = winner }
        }
        var historyDeleted = remoteHistoryDeleted
        for (id, ts) in localHistoryDeleted {
            let current = (historyDeleted[id] as? NSNumber)?.intValue ?? 0
            let mine = (ts as? NSNumber)?.intValue ?? 0
            if mine > current { historyDeleted[id] = ts }
        }
        for (id, _) in history {
            let deletedAt = max((historyDeleted[id] as? NSNumber)?.intValue ?? 0,
                                (localHistoryDeleted[id] as? NSNumber)?.intValue ?? 0)
            if let item = history[id] as? [String: Any], deletedAt >= num(item, "updatedAt") {
                history.removeValue(forKey: id)
            }
        }
        // 上限 50 部：被裁的记删除时间戳，防止云端回灌
        if history.count > Self.historyLimit {
            let sorted = history.values.compactMap { $0 as? [String: Any] }.sorted { num($0, "updatedAt") > num($1, "updatedAt") }
            let keep = Set(sorted.prefix(Self.historyLimit).compactMap { $0["id"] as? String })
            let now = Int(Date().timeIntervalSince1970 * 1000)
            for (id, item) in history {
                if let itemId = (item as? [String: Any])?["id"] as? String, !keep.contains(itemId) {
                    history.removeValue(forKey: id)
                    historyDeleted[id] = now
                }
            }
        }
        return [
            "bookmarks": bookmarks,
            "history": history,
            "bookmarkDeleted": bookmarkDeleted,
            "historyDeleted": historyDeleted,
        ]
    }

    /// 云端合并结果写回本地（进度按集号覆盖、更新索引；书签整体替换）
    private func applyCloud(_ payload: [String: Any], source: String) {
        let history = payload["history"] as? [String: Any] ?? [:]
        var index = store.object(Self.progressIndexKey) as? [String: Any] ?? [:]
        for (id, value) in history {
            guard let item = value as? [String: Any],
                  let episode = (item["episode"] as? NSNumber)?.intValue ?? (item["episode"] as? Int) else { continue }
            let updatedAt = (item["updatedAt"] as? NSNumber)?.intValue ?? 0
            let key = "progress.\(id):\(episode)"
            let existing = progressRecord(id, episode)
            let existingAt = (existing?["updatedAt"] as? NSNumber)?.intValue ?? 0
            if existing == nil || updatedAt >= existingAt {
                store.setObject(item, for: key)
                if let info = index[id] as? [String: Any] {
                    let indexAt = (info["updatedAt"] as? NSNumber)?.intValue ?? 0
                    if updatedAt >= indexAt {
                        index[id] = ["episode": episode, "updatedAt": updatedAt]
                    }
                } else {
                    index[id] = ["episode": episode, "updatedAt": updatedAt]
                }
            }
        }
        store.setObject(index, for: Self.progressIndexKey)

        // 书签：云端合并结果整体替换本地该 source 的条目
        let bookmarks = payload["bookmarks"] as? [String: Any] ?? [:]
        let deleted = payload["bookmarkDeleted"] as? [String: Any] ?? [:]
        var localBookmarks = store.object(Self.bookmarksKey) as? [String: Any] ?? [:]
        var localDeleted = store.object(Self.bookmarkDeletedKey) as? [String: Any] ?? [:]
        for key in localBookmarks.keys where key.hasPrefix("\(source):") {
            localBookmarks.removeValue(forKey: key)
        }
        for key in localDeleted.keys where key.hasPrefix("\(source):") {
            localDeleted.removeValue(forKey: key)
        }
        for (id, value) in bookmarks {
            var entry = (value as? [String: Any]) ?? [:]
            entry["source"] = source
            localBookmarks["\(source):\(id)"] = entry
        }
        for (id, ts) in deleted {
            localDeleted["\(source):\(id)"] = ts
        }
        store.setObject(localBookmarks, for: Self.bookmarksKey)
        store.setObject(localDeleted, for: Self.bookmarkDeletedKey)
    }
}

// MARK: - 磁盘 JSON 缓存（detail 离线兜底）

actor ContentDiskCache {
    private var memory: [String: [String: Any]] = [:]
    private let directory: URL? = {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        let dir = base?.appendingPathComponent("ContentCache", isDirectory: true)
        if let dir {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }()

    private static func safeKey(_ key: String) -> String {
        key.replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "/", with: "_")
    }

    func set(_ key: String, _ value: [String: Any]) {
        memory[key] = value
        guard let dir = directory,
              let data = SafeJSON.data(withJSONObject: value) else { return }
        let url = dir.appendingPathComponent(Self.safeKey(key) + ".json")
        try? data.write(to: url, options: .atomic)
        // 上限 64 个磁盘条目：按文件名简单轮转
        if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil),
           files.count > 64 {
            for stale in files.prefix(files.count - 64) {
                try? FileManager.default.removeItem(at: stale)
            }
        }
    }

    func get(_ key: String) -> [String: Any]? {
        if let hit = memory[key] { return hit }
        guard let dir = directory,
              let data = try? Data(contentsOf: dir.appendingPathComponent(Self.safeKey(key) + ".json")),
              let obj = SafeJSON.object(with: data) as? [String: Any] else { return nil }
        memory[key] = obj
        return obj
    }

    func clear() {
        memory.removeAll()
        guard let dir = directory,
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for file in files { try? FileManager.default.removeItem(at: file) }
    }
}

import Foundation
import WebKit

/// dispatch(action, args) 路由中枢 —— 复刻 MainActivity.dispatch 的动作表。
/// 已知动作路由到对应服务；未知动作 reject("未知请求: xxx")。
final class DispatchHub {
    private unowned let bridge: BridgeCenter
    let services: HostServices
    /// 安卓线程池背压等价：最多 8 个并发请求，超出的排队等待。
    private let gate = DispatchGate(maxConcurrent: 8)

    init(bridge: BridgeCenter) {
        self.bridge = bridge
        self.services = HostServices(bridge: bridge)
    }

    func submit(requestId: String, action: String, argsText: String) {
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.gate.acquire()
            defer { self.gate.release() }
            do {
                guard let data = argsText.data(using: .utf8),
                      let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw BridgeError("参数解析失败")
                }
                let result = try await self.handle(action: action, args: obj)
                self.bridge.resolve(requestId: requestId, result: result)
            } catch let error as BridgeError {
                self.bridge.reject(requestId: requestId, message: error.message)
            } catch {
                self.bridge.reject(requestId: requestId, message: error.localizedDescription)
            }
        }
    }

    // MARK: - 路由表

    private func handle(action: String, args: [String: Any]) async throws -> Any? {
        let s = services
        switch action {
        // —— 配置 / 状态 ——
        case "server-base": return s.system.serverBase()
        case "theme": return s.system.isDark()
        case "screen-corners": return s.system.screenCorners()
        case "window-insets": return s.system.statusInsetDp()
        case "window-safe-insets": return s.system.safeInsets()
        case "app-version": return s.system.appVersion()
        case "crash-log": return ["log": s.system.crashLog()]
        case "quit": s.system.quit(); return true
        case "input-edit": return ["ok": true]
        case "open-url": return try s.system.openUrl(args)
        case "copy-text": return s.system.copyText(args)
        case "cached": return s.store.cachedRead(args["key"] as? String ?? "")
        case "cached-update", "check-update", "download-update": return try await s.update.check(action: action, args: args)
        case "hot-ready": return try await s.hotUpdate.hotReady(args)
        case "hot-update-status": return try await s.hotUpdate.status(enabledFlag: true)
        case "check-hot-update": return try await s.hotUpdate.check()
        case "apply-hot-update": return try await s.hotUpdate.apply()

        // —— 内容模式 / 私密源 ——
        case "content-status": return try await s.content.contentStatus()
        case "enter-private": return try await s.content.enterPrivate(args)
        case "verify-otp-public": return try await s.content.verifyOtpPublic(args)
        case "confirm-private-age": return try await s.content.confirmPrivateAge()
        case "leave-private": return try await s.content.leavePrivate()
        case "age-status": return try await s.content.ageStatus()
        case "confirm-age": return try await s.content.confirmAge()
        case "private-sites": return try await s.content.privateSites()
        case "private-site": return try await s.content.privateSite(args)

        // —— 代理 ——
        case "get-proxy": return s.proxy.getProxy()
        case "set-proxy": return try s.proxy.setProxy(args)
        case "get-proxy-mode": return s.proxy.getMode()
        case "set-proxy-mode": return try s.proxy.setMode(args)
        case "test-proxy": return try await s.proxy.testProxy()

        // —— 账号 / 设备 ——
        case "account": return s.account.profileSnapshot()
        case "login": return try await s.account.login(args)
        case "register": return try await s.account.register(args)
        case "logout": return try await s.account.logout()
        case "change-password": return try await s.account.changePassword(args)
        case "refresh-account": return try await s.account.refreshProfile()
        case "sync": return try await s.account.sync()
        case "choose-avatar": return try await s.account.chooseAvatar()
        case "download-targets": return try await s.account.downloadTargets()
        case "device-rename": return try await s.device.rename(args)
        case "device-revoke": return try await s.device.revoke(args)
        case "download-dispatch": return try await s.device.downloadDispatch(args)

        // —— 内容仓库 ——
        case "home": return try await s.content.home(args)
        case "category": return try await s.content.category(args)
        case "tags": return try await s.content.tags()
        case "tag-list": return try await s.content.tagList(args)
        case "recommend": return try await s.content.recommend(args)
        case "newest": return try await s.content.newest(args)
        case "search": return try await s.content.search(args)
        case "detail": return try await s.content.detail(args)
        case "related": return try await s.content.related(args)
        case "producer": return try await s.content.producer(args)
        case "producer-works": return try await s.content.producerWorks(args)
        case "comments": return try await s.content.comments(args)
        case "danmaku": return try await s.content.danmaku(args)
        case "episode": return try await s.content.episode(args)
        case "prewarm": return try await s.content.prewarm(args)
        case "cover": return try await s.content.cover(args)
        case "library": return try await s.content.library()
        case "bookmark": return try await s.content.bookmark(args)
        case "bookmark-state": return try await s.content.bookmarkState(args)
        case "get-progress": return try await s.content.getProgress(args)
        case "latest-progress": return try await s.content.latestProgress(args)
        case "clear-history": return try await s.content.clearHistory()
        case "clear-bookmarks": return try await s.content.clearBookmarks()
        case "clear-content-cache": return try await s.content.clearContentCache()

        // —— 播放 / 刷剧 ——
        case "open-player": return try await s.player.openPlayer(args)
        case "open-binge": return try await s.binge.openBinge(args)
        case "open-local-player": return try await s.player.openLocalPlayer(args)
        case "open-desktop-player": return try await s.player.openDesktopPlayer(args)
        case "open-nas-player": return try await s.player.openNasPlayer(args)
        case "binge-random": return try await s.binge.random(args)
        case "binge-append": return try await s.binge.append(args)
        case "binge-start": return try await s.binge.start(args)
        case "binge-exit": return try await s.binge.exit()
        case "binge-pause": return try await s.binge.pause()
        case "binge-resume": return try await s.binge.resume()
        case "binge-next": return try await s.binge.next()
        case "binge-prev": return try await s.binge.prev()
        case "binge-detail": return try await s.binge.detail(args)
        case "binge-full": return try await s.binge.full(args)

        // —— 下载（本机）——
        case "download-start": return try await s.download.start(args)
        case "download-list": return try await s.download.list()
        case "download-files": return try await s.download.files(args)
        case "download-cancel": return try await s.download.cancel(args)
        case "download-delete": return try await s.download.delete(args)
        case "download-discard": return try await s.download.discard(args)
        case "download-retry": return try await s.download.retry(args)
        case "download-merge": return try await s.download.merge(args)

        // —— 下载（NAS / 其他设备）——
        case "nas-download-start": return try await s.download.nasStart(args)
        case "nas-download-list": return try await s.download.nasList()
        case "nas-download-episodes": return try await s.download.nasEpisodes(args)
        case "nas-download-cancel": return try await s.download.nasCancel(args)
        case "nas-download-merge": return try await s.download.nasMerge(args)
        case "nas-download-retry-failed": return try await s.download.nasRetryFailed(args)
        case "device-download-list": return try await s.download.deviceList()
        case "desktop-download-list": return try await s.download.desktopList()
        case "download-forward-prepare": return try await s.download.forwardPrepare(args)
        case "download-forward-pull": return try await s.download.forwardPull(args)
        case "download-forward-pull-merged": return try await s.download.forwardPullMerged(args)
        case "download-forward-fail": return try await s.download.forwardFail(args)
        case "download-forward-partial": return try await s.download.forwardPartial(args)

        // —— 远程存储 ——
        case "remote-list": return try await s.remote.list()
        case "remote-save": return try await s.remote.save(args)
        case "remote-delete": return try await s.remote.delete(args)
        case "remote-test": return try await s.remote.test(args)
        case "link-diagnose": return try await s.remote.linkDiagnose(args)
        case "remote-transfer-start": return try await s.remote.transferStart(args)
        case "remote-transfer-list": return try await s.remote.transferList()
        case "remote-transfer-cancel": return try await s.remote.transferCancel(args)

        default:
            throw BridgeError("未知请求: \(action)")
        }
    }
}

struct BridgeError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// 异步计数信号量：模拟安卓固定线程池的并发上限 + FIFO 排队。
final class DispatchGate {
    private let max: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let lock = NSLock()

    init(maxConcurrent: Int) { self.max = Swift.max(1, maxConcurrent) }

    func acquire() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if running < max {
                running += 1
                lock.unlock()
                cont.resume()
            } else {
                waiters.append(cont)
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume() // 配额原封不动传给下一个等待者
        } else {
            running -= 1
            lock.unlock()
        }
    }
}

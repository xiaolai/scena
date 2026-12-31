import AppKit
import Foundation
import Observation
import os
import ScenaDesignSystem
import SwiftUI
import WebChannelCore
import WebKit

private let webChannelLogger = Logger(subsystem: "com.scenaplayer.app", category: "WebChannel")

@MainActor
@Observable
public final class WebChannelSessionState {
    public var currentURL: URL?
    public var pageTitle: String = ""
    public var isLoading: Bool = false
    public var hasCommittedNavigation: Bool = false
    public var estimatedProgress: Double = 0
    public var canGoBack: Bool = false
    public var canGoForward: Bool = false
    public var activeRegionID: String?
    public var lastError: String?
    public var lastBlockedHost: String?
    public var lastBlockedURL: URL?
    public var pageZoom: Double = 1.0
    public var isFindBarVisible: Bool = false
    public var findQuery: String = ""
    public var findDidMiss: Bool = false
    public var lastHTTPStatusCode: Int?
    public var webContentCrashCount: Int = 0
    public var statusNotice: String?
    public var savedScrollY: Double?
    public var pendingRestoreScrollY: Double?
    public var needsReloadOnActivation: Bool = false
    public var nowPlayingTitle: String?
    public var nowPlayingArtist: String?
    public var nowPlayingArtworkURL: String?
    public var mediaCurrentTime: Double = 0
    public var mediaDuration: Double = 0
    public var mediaIdentity: WebChannelMediaIdentity?

    public init(activeRegionID: String? = nil) {
        self.activeRegionID = activeRegionID
    }
}

@MainActor
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var pool: WebChannelSessionPool?
    private let channelID: String

    init(pool: WebChannelSessionPool, channelID: String) {
        self.pool = pool
        self.channelID = channelID
        super.init()
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == WebChannelSessionPool.mediaScriptMessageName else { return }
        pool?.handleMediaScriptMessage(
            message.body,
            for: channelID,
            isMainFrame: message.frameInfo.isMainFrame
        )
    }
}

@MainActor
private final class CachedWebChannelSession {
    var descriptor: WebChannelDescriptor
    var pluginDirectoryURL: URL?
    let effectiveDataStoreID: UUID
    let webView: WKWebView
    let coordinator: WebChannelCoordinator
    let state: WebChannelSessionState
    var observations: [NSKeyValueObservation] = []
    var playbackRevision: UInt64 = 0
    var playingFrames: [String: WebChannelSessionPool.MediaActivity] = [:]
    var lastActivatedAt: Date
    var lastMediaIdentityProbe: (key: String, timestamp: Date)?

    init(
        descriptor: WebChannelDescriptor,
        pluginDirectoryURL: URL?,
        effectiveDataStoreID: UUID,
        webView: WKWebView,
        coordinator: WebChannelCoordinator,
        state: WebChannelSessionState,
        lastActivatedAt: Date = Date()
    ) {
        self.descriptor = descriptor
        self.pluginDirectoryURL = pluginDirectoryURL
        self.effectiveDataStoreID = effectiveDataStoreID
        self.webView = webView
        self.coordinator = coordinator
        self.state = state
        self.lastActivatedAt = lastActivatedAt
    }
}

/// Manages persistent, lazily created `WKWebView` instances isolated per streaming channel.
/// Caps live `WKWebView` count with LRU eviction while preserving cookies and `{url, scrollY}` snapshots.
@MainActor
@Observable
public final class WebChannelSessionPool {
    private static let maxInjectedAssetBytes = 512 * 1024
    static let mediaScriptMessageName = "scenaMedia"
    static let preconnectCooldownSeconds: TimeInterval = 60

    public static var defaultMaxLiveWebViews: Int {
        maxLiveWebViews(forPhysicalMemoryBytes: ProcessInfo.processInfo.physicalMemory)
    }

    public static func maxLiveWebViews(forPhysicalMemoryBytes bytes: UInt64) -> Int {
        let gib = Double(bytes) / 1_073_741_824.0
        return gib <= 16.5 ? 3 : 4
    }

    /// Exempts actively playing audio channels using descriptor metadata (never hardcoded plugin IDs).
    static func isAudioPlaybackChannel(_ descriptor: WebChannelDescriptor?) -> Bool {
        guard let descriptor else { return false }
        switch descriptor.resolvedRecentlyEnjoyed.mediaKind {
        case .music, .podcast, .audiobook:
            return true
        case .movieOrTV, .video, .book:
            return descriptor.resolvedCategory == .music
        }
    }

    struct CarriedCoverEntry: Equatable, Sendable {
        let artworkURL: String
        let title: String?
        let strategy: String
    }

    struct RouteCoverLRUCache {
        static let maxEntriesPerChannel = 32
        private var entriesByChannel: [String: [String: CarriedCoverEntry]] = [:]
        private var orderByChannel: [String: [String]] = [:]

        mutating func record(channelID: String, routeKey: String?, artworkURL: String, title: String?, strategy: String) {
            guard WebChannelNavigationPolicy.validatedHTTPSURL(artworkURL) != nil,
                  let routeKey, !routeKey.isEmpty else {
                return
            }
            let entry = CarriedCoverEntry(artworkURL: artworkURL, title: title, strategy: strategy)
            var map = entriesByChannel[channelID] ?? [:]
            var order = orderByChannel[channelID] ?? []
            map[routeKey] = entry
            order.removeAll { $0 == routeKey }
            order.append(routeKey)
            while order.count > Self.maxEntriesPerChannel {
                let evicted = order.removeFirst()
                map.removeValue(forKey: evicted)
            }
            entriesByChannel[channelID] = map
            orderByChannel[channelID] = order
        }

        mutating func lookup(channelID: String, routeKey: String?) -> CarriedCoverEntry? {
            guard let routeKey, !routeKey.isEmpty,
                  let entry = entriesByChannel[channelID]?[routeKey] else {
                return nil
            }
            var order = orderByChannel[channelID] ?? []
            order.removeAll { $0 == routeKey }
            order.append(routeKey)
            orderByChannel[channelID] = order
            return entry
        }

        mutating func clear(channelID: String) {
            entriesByChannel.removeValue(forKey: channelID)
            orderByChannel.removeValue(forKey: channelID)
        }

        func count(for channelID: String) -> Int {
            entriesByChannel[channelID]?.count ?? 0
        }
    }

    static func routeCoverKey(for url: URL) -> String? {
        if let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
           let asin = queryItems.first(where: { $0.name.lowercased() == "asin" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
           !asin.isEmpty {
            return "asin:\(asin.uppercased())"
        }
        let segments = url.path.split(separator: "/").map(String.init)
        guard let last = segments.last, !last.isEmpty else { return nil }
        let lower = last.lowercased()
        if ["home", "browse", "shelf", "bookshelf", "web", "reader", "bookdetail"].contains(lower) {
            return nil
        }
        return "id:\(last)"
    }

    /// Returns `true` for FairPlay/Widevine DRM cinema hosts where `WKWebView.takeSnapshot`
    /// captures gray checkerboards or solid-black frames instead of video content.
    nonisolated public static func isFairPlayDRMCinemaHost(_ url: URL) -> Bool {
        WebChannelCoverResolver.isKnownDRMHost(url)
    }
    static let idlePollBackoffThresholdSeconds: TimeInterval = 10
    static let idlePollBackoffInterval: Duration = .seconds(10)

    public let preferencesStore: WebChannelPreferencesStore
    public let maxLiveWebViews: Int
    public private(set) var activeChannelID: String?
    public private(set) var isAnyChannelPlaying: Bool = false
    public private(set) var isAnyAudibleChannelPlaying: Bool = false
    public private(set) var playingChannelIDs: Set<String> = []
    private var videoPlayingByChannel: [String: Bool] = [:]

    /// Nil for idle or catalog previews, true for audio alone, false for any playing video.
    public var playingChannelsAreAudioOnly: Bool? {
        var hasAudio = false
        for id in playingChannelIDs {
            if id == WebChannelCatalog.netflixID, !pipOrExternalPlaybackChannelIDs.contains(id),
               let url = statesByID[id]?.currentURL, !WebChannelWatchURLParser.matchesWatchURL(url, descriptor: WebChannelCatalog.netflix) {
                continue
            }
            // Fall back to the channel category only when WebKit cannot inspect the player.
            let descriptor = descriptorsByID[id]
            let audioChannel = Self.isAudioPlaybackChannel(descriptor) || descriptor?.resolvedCategory == .reading
            if videoPlayingByChannel[id] ?? !audioChannel { return false }
            hasAudio = true
        }
        return hasAudio ? true : nil
    }
    public private(set) var audiblePlayingChannelIDs: Set<String> = []
    public private(set) var mutedChannelIDs: Set<String> = []
    public private(set) var pipOrExternalPlaybackChannelIDs: Set<String> = []
    public var pendingClearSessionChannelID: String?
    public var onWatchHistoryEvent: (@MainActor (ParsedWebChannelWatchItem) -> Void)?
    public var onWatchHistorySnapshotRequest: (@MainActor (ParsedWebChannelWatchItem, CGRect?, WKWebView) -> Void)?
    public var onMediaIdentityChanged: (@MainActor (String, WebChannelMediaIdentity?) -> Void)?
    public var onChannelStartedPlaying: (@MainActor (String) -> Void)?
    public var onRouteExternalURL: (@MainActor (_ url: URL, _ sourceChannelID: String) -> String?)?
    public var onOpenAuthPopupWindow: (@MainActor (UUID) -> Void)?
    public var onClearChannelExternalState: (@MainActor (String) -> Void)?
    public var isChannelSecretProvider: @MainActor (String) -> Bool = { _ in false }
    public var hasActiveForegroundNonWebAudio: @MainActor () -> Bool = { false }
    public var preferredIsDarkProvider: @MainActor () -> Bool = { true }

    public func clearActiveChannel() {
        activeChannelID = nil
    }

    public var preferDarkThemeOnWebChannels: Bool {
        get { preferencesStore.preferDarkThemeOnWebChannels }
        set { applyDarkThemePreference(newValue) }
    }

    public var liveWebViewCount: Int { sessionsByID.count }
    public var liveWebViewIDs: [String] { Array(sessionsByID.keys) }

    @ObservationIgnored
    private var statesByID: [String: WebChannelSessionState] = [:]
    @ObservationIgnored
    private var sessionsByID: [String: CachedWebChannelSession] = [:]
    @ObservationIgnored
    private var descriptorsByID: [String: WebChannelDescriptor] = [:]
    @ObservationIgnored
    private var pendingLaunchURLByID: [String: URL] = [:]
    @ObservationIgnored
    private var authPopupsByID: [UUID: WebChannelAuthPopup] = [:]
    @ObservationIgnored
    private var authPopupIDsByChannel: [String: Set<UUID>] = [:]
    @ObservationIgnored
    private var statusClearTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored
    private var darkThemeApplyGeneration: UInt64 = 0
    @ObservationIgnored
    private var darkThemeCookieTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored
    var darkThemeScriptEvaluator: @MainActor (WKWebView, String) -> Void = { webView, script in
        webView.evaluateJavaScript(script, completionHandler: nil)
    }
    @ObservationIgnored
    var darkThemeCookieFetch: @MainActor (WKHTTPCookieStore) async -> [HTTPCookie] = { store in
        await withCheckedContinuation { continuation in
            store.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }
    @ObservationIgnored
    var darkThemeCookieApply: @MainActor (WKHTTPCookieStore, [DarkThemeCookieMutation]) async -> Void = { store, mutations in
        for mutation in mutations {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                switch mutation.action {
                case .set:
                    store.setCookie(mutation.cookie) {
                        continuation.resume()
                    }
                case .delete:
                    store.delete(mutation.cookie) {
                        continuation.resume()
                    }
                }
            }
        }
    }
    @ObservationIgnored
    private var playbackPollTask: Task<Void, Never>?
    @ObservationIgnored
    private var playbackPollToken: UUID?
    @ObservationIgnored
    private var lastHistoryProbeByChannel: [String: (url: String, timestamp: Date)] = [:]
    @ObservationIgnored
    var routeCoverCache = RouteCoverLRUCache()
    @ObservationIgnored
    private var reprobedURLByChannel: [String: String] = [:]
    @ObservationIgnored
    private var delayedHistoryReprobeTasks: [String: Task<Void, Never>] = [:]
    private static let mediaIdentityReprobeDelaysMs: [Int] = [1500, 3000, 5000]
    @ObservationIgnored
    private var mediaIdentityReprobeStateByChannel: [String: (url: String, attempt: Int)] = [:]
    @ObservationIgnored
    private var delayedMediaIdentityReprobeTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored
    private var inFlightProbeTasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored
    private var lastInteractionAt: Date = Date()
    @ObservationIgnored
    private var isAppHidden: Bool = false
    @ObservationIgnored
    private var isScreenSleeping: Bool = false
    @ObservationIgnored
    private var isSessionInactive: Bool = false
    @ObservationIgnored
    private var lifecycleObservers: [NSObjectProtocol] = []
    @ObservationIgnored
    private var workspaceObservers: [NSObjectProtocol] = []
    @ObservationIgnored
    private var memoryPressureSource: (any DispatchSourceMemoryPressure)?
    @ObservationIgnored
    private var idleEvictionTask: Task<Void, Never>?
    @ObservationIgnored
    private var recentLeaveGraceTask: Task<Void, Never>?
    @ObservationIgnored
    private var recentLeaveGraceUntil: Date?
    public static let idleSessionEvictionSeconds: TimeInterval = 600
    var idleEvictionCheckInterval: Duration = .seconds(60)
    var leavePollGraceSeconds: TimeInterval = 15.0
    @ObservationIgnored
    private var pendingPreconnectTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored
    private var inFlightPreconnectHosts: Set<String> = []
    @ObservationIgnored
    private var isEvictingSessions: Bool = false
    @ObservationIgnored
    private var lastPreconnectAtByHost: [String: Date] = [:]
    @ObservationIgnored
    var preconnectHandler: @MainActor (URL) async -> Void = { url in
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.cachePolicy = .reloadIgnoringLocalCacheData
        _ = try? await session.data(for: req)
    }
    @ObservationIgnored
    var beforeFinalPollFilterForTesting: (() -> Void)?
    @ObservationIgnored
    var playbackPollInterval: Duration = .seconds(10)
    @ObservationIgnored
    var playbackProbeTimeout: Duration = .seconds(2)
    @ObservationIgnored
    private var silentPlaybackChannelIDs: Set<String> = []
    @ObservationIgnored
    var playbackStateProbe: @MainActor (WKWebView) async -> WKMediaPlaybackState = { webView in
        await webView.requestMediaPlaybackState()
    }
    struct MediaActivity: Sendable {
        let playing: Bool
        let videoPlaying: Bool
        let audible: Bool
    }

    @ObservationIgnored
    var mediaActivityProbe: @MainActor (WKWebView) async -> MediaActivity? = { webView in
        await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (MediaActivity?) -> Void = { value in
                let shouldResume = resumed.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if shouldResume {
                    continuation.resume(returning: value)
                }
            }
            let timeoutTask = Task {
                try? await Task.sleep(for: .milliseconds(500))
                finish(nil)
            }
            webView.evaluateJavaScript(
                "window.__scenaMedia?.activity?.() ?? null"
            ) { value, _ in
                if let dict = value as? [String: Any],
                   let playing = dict["playing"] as? Bool,
                   let videoPlaying = dict["videoPlaying"] as? Bool,
                   let audible = dict["audible"] as? Bool {
                    finish(MediaActivity(playing: playing, videoPlaying: videoPlaying, audible: audible))
                } else {
                    finish(nil)
                }
                timeoutTask.cancel()
            }
        }
    }

    var hasActivePlaybackPollTask: Bool {
        playbackPollTask != nil
    }

    var isPollingSuspended: Bool {
        let inLeaveGrace = recentLeaveGraceUntil.map { Date() < $0 } ?? false
        return isAppHidden || isScreenSleeping || isSessionInactive || (activeChannelID == nil && playingChannelIDs.isEmpty && !inLeaveGrace)
    }

    public init(
        preferencesStore: WebChannelPreferencesStore = WebChannelPreferencesStore(),
        maxLiveWebViews: Int = WebChannelSessionPool.defaultMaxLiveWebViews,
        observeSystemLifecycle: Bool = true
    ) {
        self.preferencesStore = preferencesStore
        self.maxLiveWebViews = max(1, maxLiveWebViews)
        if observeSystemLifecycle {
            installLifecycleObservers()
            installMemoryPressureMonitor()
        }
    }

    isolated deinit {
        playbackPollTask?.cancel()
        idleEvictionTask?.cancel()
        recentLeaveGraceTask?.cancel()
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        for task in pendingPreconnectTasks.values {
            task.cancel()
        }
        pendingPreconnectTasks.removeAll()
        for task in delayedHistoryReprobeTasks.values {
            task.cancel()
        }
        for task in delayedMediaIdentityReprobeTasks.values {
            task.cancel()
        }
        for task in darkThemeCookieTasks.values {
            task.cancel()
        }
        darkThemeCookieTasks.removeAll()
        for token in lifecycleObservers {
            NotificationCenter.default.removeObserver(token)
        }
        for token in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
    }

    private func installMemoryPressureMonitor() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            let event = source.data
            Task { @MainActor [weak self] in
                guard let self else { return }
                if event.contains(.critical) {
                    self.handleMemoryPressureCritical()
                } else if event.contains(.warning) {
                    self.handleMemoryPressureWarning()
                }
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    public func handleMemoryPressureWarning() {
        let target = max(1, maxLiveWebViews / 2)
        trimIdleSessions(keepAtMost: target)
    }

    public func handleMemoryPressureCritical() {
        trimIdleSessions(keepAtMost: 0)
    }

    @discardableResult
    public func trimIdleSessions(keepAtMost maxLiveCount: Int) -> Int {
        var evictedCount = 0
        while sessionsByID.count > maxLiveCount {
            guard let victimID = selectLRUEvictionCandidate(excluding: nil),
                  let victim = sessionsByID[victimID] else {
                break
            }
            let liveURL = victim.webView.url.flatMap { $0.absoluteString == "about:blank" ? nil : $0 }
            if let snapshotURL = liveURL ?? victim.state.currentURL {
                victim.state.currentURL = snapshotURL
                pendingLaunchURLByID[victimID] = snapshotURL
            }
            if let y = victim.state.savedScrollY, y > 0 {
                victim.state.pendingRestoreScrollY = y
            }
            webChannelLogger.info("Memory-pressure trimming idle web channel \(victimID, privacy: .public)")
            releaseSession(for: victimID)
            evictedCount += 1
        }
        return evictedCount
    }

    public func schedulePreconnect(for descriptor: WebChannelDescriptor, delayMs: Int = 250) {
        pendingPreconnectTasks[descriptor.id]?.cancel()
        pendingPreconnectTasks[descriptor.id] = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(max(0, delayMs)))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.pendingPreconnectTasks.removeValue(forKey: descriptor.id)
            self.preconnect(to: descriptor)
        }
    }

    public func cancelPendingPreconnect(for channelID: String) {
        pendingPreconnectTasks.removeValue(forKey: channelID)?.cancel()
    }

    public func preconnect(to descriptor: WebChannelDescriptor, now: Date = Date()) {
        guard !isChannelSecretProvider(descriptor.id) else { return }
        guard sessionsByID[descriptor.id] == nil else { return }
        let regionID = resolvedRegionID(for: descriptor)
        guard let url = descriptor.effectiveHomeURL(selectedRegionID: regionID),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return
        }
        if inFlightPreconnectHosts.contains(host) {
            return
        }
        if let last = lastPreconnectAtByHost[host],
           now.timeIntervalSince(last) < Self.preconnectCooldownSeconds {
            return
        }
        inFlightPreconnectHosts.insert(host)
        lastPreconnectAtByHost[host] = now
        let handler = preconnectHandler
        Task { @MainActor [weak self] in
            await handler(url)
            self?.inFlightPreconnectHosts.remove(host)
        }
    }

    private func installLifecycleObservers() {
        let nc = NotificationCenter.default
        let wnc = NSWorkspace.shared.notificationCenter
        lifecycleObservers = [
            nc.addObserver(forName: NSApplication.didHideNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isAppHidden = true
                    self?.reconcilePlaybackPolling()
                }
            },
            nc.addObserver(forName: NSApplication.didUnhideNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isAppHidden = false
                    self?.noteChannelActivity()
                }
            }
        ]
        workspaceObservers = [
            wnc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isScreenSleeping = true
                    self?.reconcilePlaybackPolling()
                }
            },
            wnc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isScreenSleeping = false
                    self?.noteChannelActivity()
                }
            },
            wnc.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isSessionInactive = true
                    self?.reconcilePlaybackPolling()
                }
            },
            wnc.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isSessionInactive = false
                    self?.noteChannelActivity()
                }
            }
        ]
    }

    public func markChannelActive(_ channelID: String) {
        activeChannelID = channelID
        if let session = sessionsByID[channelID] {
            session.lastActivatedAt = Date()
            if session.state.needsReloadOnActivation {
                session.state.needsReloadOnActivation = false
                session.state.lastError = nil
                session.state.isLoading = true
                session.webView.reload()
            }
        }
        noteChannelActivity()
    }

    public func markChannelInactive(_ channelID: String) {
        if let session = sessionsByID[channelID] {
            let state = session.state
            session.webView.evaluateJavaScript("window.scrollY || 0") { result, _ in
                if let y = (result as? NSNumber)?.doubleValue, y.isFinite, y >= 0 {
                    Task { @MainActor in
                        state.savedScrollY = y
                    }
                }
            }
            if playingChannelIDs.contains(channelID)
                && !Self.isAudioPlaybackChannel(session.descriptor)
                && !pipOrExternalPlaybackChannelIDs.contains(channelID) {
                pauseHiddenVideoChannelIfNotPiPOrExternal(channelID, session: session)
            }
        } else if playingChannelIDs.contains(channelID)
                    && !Self.isAudioPlaybackChannel(descriptorsByID[channelID])
                    && !pipOrExternalPlaybackChannelIDs.contains(channelID) {
            var remaining = playingChannelIDs
            remaining.remove(channelID)
            setPlayingChannelIDs(remaining)
        }
        if activeChannelID == channelID {
            activeChannelID = nil
        }
        scheduleLeavePollGrace()
        reconcilePlaybackPolling()
    }

    private func scheduleLeavePollGrace() {
        guard leavePollGraceSeconds > 0, !sessionsByID.isEmpty else { return }
        let grace = leavePollGraceSeconds
        recentLeaveGraceUntil = Date().addingTimeInterval(grace)
        recentLeaveGraceTask?.cancel()
        recentLeaveGraceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(max(1, Int((grace * 1000).rounded()))))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.recentLeaveGraceUntil = nil
            self.reconcilePlaybackPolling()
        }
    }

    private func pauseHiddenVideoChannelIfNotPiPOrExternal(_ channelID: String, session: CachedWebChannelSession) {
        var remaining = playingChannelIDs
        remaining.remove(channelID)
        setPlayingChannelIDs(remaining)
        let webView = session.webView
        webView.evaluateJavaScript(Self.pauseIfNotPiPOrExternalJS) { [weak self] result, _ in
            let keptPlaying = (result as? Bool) == false
            Task { @MainActor [weak self] in
                guard let self,
                      self.sessionsByID[channelID]?.webView === webView,
                      self.activeChannelID != channelID else {
                    return
                }
                if keptPlaying {
                    self.pipOrExternalPlaybackChannelIDs.insert(channelID)
                    var restored = self.playingChannelIDs
                    restored.insert(channelID)
                    self.setPlayingChannelIDs(restored)
                    return
                }
                webView.pauseAllMediaPlayback()
            }
        }
    }

    func setPiPOrExternalPlaybackForTesting(_ active: Bool, for channelID: String) {
        if active {
            pipOrExternalPlaybackChannelIDs.insert(channelID)
        } else {
            pipOrExternalPlaybackChannelIDs.remove(channelID)
        }
    }

    public func recordScrollSnapshot(_ scrollY: Double, for channelID: String) {
        guard scrollY.isFinite, scrollY >= 0, let state = statesByID[channelID] else { return }
        state.savedScrollY = scrollY
    }

    func setLastActivatedAtForTesting(_ date: Date, for channelID: String) {
        sessionsByID[channelID]?.lastActivatedAt = date
    }

    func setSystemSuspendedForTesting(appHidden: Bool = false, screenSleeping: Bool = false, sessionInactive: Bool = false) {
        isAppHidden = appHidden
        isScreenSleeping = screenSleeping
        isSessionInactive = sessionInactive
        reconcilePlaybackPolling()
    }

    private func noteChannelActivity() {
        lastInteractionAt = Date()
        reconcilePlaybackPolling(restartIfRunning: true)
    }

    func selectLRUEvictionCandidate(excluding excludedID: String?) -> String? {
        sessionsByID
            .filter { id, session in
                let isPlayingExempt = playingChannelIDs.contains(id)
                    && (Self.isAudioPlaybackChannel(session.descriptor) || pipOrExternalPlaybackChannelIDs.contains(id))
                return id != excludedID
                    && id != activeChannelID
                    && !isPlayingExempt
                    && (authPopupIDsByChannel[id]?.isEmpty ?? true)
            }
            .sorted { lhs, rhs in
                if lhs.value.lastActivatedAt != rhs.value.lastActivatedAt {
                    return lhs.value.lastActivatedAt < rhs.value.lastActivatedAt
                }
                return lhs.key < rhs.key
            }
            .first?.key
    }

    private func selectOldestNonActiveLRUCandidate(excluding excludedID: String?) -> String? {
        sessionsByID
            .filter { id, _ in
                id != excludedID
                    && id != activeChannelID
                    && (authPopupIDsByChannel[id]?.isEmpty ?? true)
            }
            .sorted { lhs, rhs in
                if lhs.value.lastActivatedAt != rhs.value.lastActivatedAt {
                    return lhs.value.lastActivatedAt < rhs.value.lastActivatedAt
                }
                return lhs.key < rhs.key
            }
            .first?.key
    }

    private func evictIfNeeded(for incomingID: String) {
        evictSessionsToFit(targetMaxCount: max(0, maxLiveWebViews - 1), excluding: incomingID)
    }

    private func evictSessionsToFit(targetMaxCount: Int, excluding excludedID: String?) {
        guard !isEvictingSessions else { return }
        isEvictingSessions = true
        defer { isEvictingSessions = false }
        while sessionsByID.count > targetMaxCount {
            let victimID: String?
            let forcePausePlaying: Bool
            if let idleVictim = selectLRUEvictionCandidate(excluding: excludedID) {
                victimID = idleVictim
                forcePausePlaying = false
            } else if let forcedVictim = selectOldestNonActiveLRUCandidate(excluding: excludedID) {
                // All non-active channels are playing/exempt at saturation; pause & evict oldest LRU to uphold strict cap.
                victimID = forcedVictim
                forcePausePlaying = true
            } else {
                break
            }
            guard let victimID, let victim = sessionsByID[victimID] else { break }
            let liveURL = victim.webView.url.flatMap { $0.absoluteString == "about:blank" ? nil : $0 }
            if let snapshotURL = liveURL ?? victim.state.currentURL {
                victim.state.currentURL = snapshotURL
                pendingLaunchURLByID[victimID] = snapshotURL
            }
            if let y = victim.state.savedScrollY, y > 0 {
                victim.state.pendingRestoreScrollY = y
            }
            if forcePausePlaying {
                victim.webView.pauseAllMediaPlayback()
                victim.webView.evaluateJavaScript(Self.pauseAllMediaJS, completionHandler: nil)
                webChannelLogger.info("LRU-evicting saturated playing web channel \(victimID, privacy: .public) (limit \(self.maxLiveWebViews))")
            } else {
                webChannelLogger.info("LRU-evicting idle web channel \(victimID, privacy: .public) (limit \(self.maxLiveWebViews))")
            }
            releaseSession(for: victimID)
        }
    }

    public func state(for descriptor: WebChannelDescriptor) -> WebChannelSessionState {
        descriptorsByID[descriptor.id] = descriptor
        if let existing = statesByID[descriptor.id] {
            if existing.activeRegionID == nil {
                existing.activeRegionID = resolvedRegionID(for: descriptor)
            }
            return existing
        }
        let created = WebChannelSessionState(activeRegionID: resolvedRegionID(for: descriptor))
        statesByID[descriptor.id] = created
        return created
    }

    public func hasLiveWebView(for channelID: String) -> Bool {
        sessionsByID[channelID] != nil
    }

    public func isChannelPlaying(_ channelID: String) -> Bool {
        playingChannelIDs.contains(channelID)
    }

    public func isChannelMuted(_ channelID: String) -> Bool {
        mutedChannelIDs.contains(channelID)
    }

    private static let pauseAllMediaJS = """
    try { if (window.__scenaMedia && typeof window.__scenaMedia.pauseAll === 'function') { window.__scenaMedia.pauseAll(); } } catch (e) {}
    try { document.querySelectorAll('video, audio').forEach(el => { try { el.pause(); } catch (e) {} }); } catch (e) {}
    """

    static let pauseIfNotPiPOrExternalJS = """
    (() => {
        try {
            if (window.__scenaMedia && typeof window.__scenaMedia.pauseIfNotPiPOrExternal === 'function') {
                return window.__scenaMedia.pauseIfNotPiPOrExternal();
            }
            if (document.pictureInPictureElement) { return false; }
            const els = Array.from(document.querySelectorAll('video, audio'));
            if (els.some(el => el.webkitPresentationMode === 'picture-in-picture' || el.webkitCurrentPlaybackTargetIsWireless === true)) {
                return false;
            }
            els.forEach(el => { try { el.pause(); } catch (e) {} });
            return true;
        } catch (e) {
            return true;
        }
    })()
    """

    static let mediaBridgeUserScript: String = """
    (() => {
        if (window.__scenaMediaInstalled) { return; }
        window.__scenaMediaInstalled = true;
        const frameID = window === window.top ? 'main' : Math.random().toString(36).slice(2);
        const trackedMedia = new WeakSet();
        const mediaRefs = [];
        const audioCtxRefs = [];
        let trackedCtx = new WeakSet();
        let pendingTimer = null;
        let lastEvent = 'init';
        let lastPlaying = false;
        let lastAudible = false;
        let enforcedMuted = false;

        function isElementAudible(el) {
            return !!el && !el.paused && !el.ended && !el.muted && el.volume > 0;
        }

        function recordMedia(el) {
            try {
                if (!el) { return; }
                if (enforcedMuted && (el.tagName === 'VIDEO' || el.tagName === 'AUDIO')) {
                    try { el.muted = true; } catch (e) {}
                }
                if (trackedMedia.has(el)) { return; }
                trackedMedia.add(el);
                if (typeof WeakRef === 'function') {
                    mediaRefs.push(new WeakRef(el));
                }
            } catch (e) {}
        }

        function recordAudioCtx(ctx) {
            try {
                if (!ctx || trackedCtx.has(ctx)) { return; }
                trackedCtx.add(ctx);
                if (typeof WeakRef === 'function') {
                    audioCtxRefs.push(new WeakRef(ctx));
                }
            } catch (e) {}
        }

        try {
            const origPlay = HTMLMediaElement.prototype.play;
            if (typeof origPlay === 'function') {
                HTMLMediaElement.prototype.play = function() {
                    recordMedia(this);
                    const self = this;
                    const res = origPlay.apply(this, arguments);
                    if (res && typeof res.then === 'function') {
                        res.then(() => {
                            schedulePost('play', true, self);
                        }, () => {});
                    } else {
                        schedulePost('play', true, self);
                    }
                    return res;
                };
            }
        } catch (e) {}

        function wrapAudioCtor(name) {
            try {
                const Orig = window[name];
                if (typeof Orig !== 'function') { return; }
                const Wrapped = new Proxy(Orig, {
                    construct(target, args, newTarget) {
                        const inst = Reflect.construct(target, args, newTarget);
                        recordAudioCtx(inst);
                        return inst;
                    }
                });
                window[name] = Wrapped;
            } catch (e) {}
        }
        wrapAudioCtor('AudioContext');
        wrapAudioCtor('webkitAudioContext');

        const shadowRoots = [];
        const trackedShadowRoots = new WeakSet();

        function recordShadowRoot(sr) {
            try {
                if (!sr || trackedShadowRoots.has(sr)) { return; }
                trackedShadowRoots.add(sr);
                if (typeof WeakRef === 'function') {
                    shadowRoots.push(new WeakRef(sr));
                }
            } catch (e) {}
        }

        // Track newly attached shadow roots without periodic full-DOM querySelectorAll('*') walks.
        try {
            const origAttachShadow = Element.prototype.attachShadow;
            if (typeof origAttachShadow === 'function') {
                Element.prototype.attachShadow = function() {
                    const sr = origAttachShadow.apply(this, arguments);
                    recordShadowRoot(sr);
                    return sr;
                };
            }
        } catch (e) {}

        function scanShadowRoots(root) {
            try {
                if (!root || typeof root.querySelectorAll !== 'function') { return; }
                const all = root.querySelectorAll('*');
                const limit = Math.min(all.length, 4000);
                for (let i = 0; i < limit; i++) {
                    try {
                        const sr = all[i].shadowRoot;
                        if (sr) {
                            recordShadowRoot(sr);
                            scanShadowRoots(sr);
                        }
                    } catch (e) {}
                }
            } catch (e) {}
        }

        function collectMediaFromRoot(root, out) {
            try {
                if (!root || typeof root.querySelectorAll !== 'function') { return; }
                root.querySelectorAll('video, audio').forEach(el => {
                    recordMedia(el);
                    out.add(el);
                });
            } catch (e) {}
        }

        function collectMedia(root, out, forceShadowFallback) {
            try {
                collectMediaFromRoot(root, out);
                if (root === document && forceShadowFallback) {
                    scanShadowRoots(document);
                }
                if (root === document) {
                    for (let i = shadowRoots.length - 1; i >= 0; i--) {
                        try {
                            const sr = shadowRoots[i].deref();
                            if (sr) { collectMediaFromRoot(sr, out); } else { shadowRoots.splice(i, 1); }
                        } catch (e) {
                            shadowRoots.splice(i, 1);
                        }
                    }
                    root.querySelectorAll('iframe').forEach(frame => {
                        try {
                            if (frame.contentDocument) { collectMediaFromRoot(frame.contentDocument, out); }
                        } catch (e) {}
                    });
                }
            } catch (e) {}
        }

        function allMediaSet(forceShadowFallback) {
            const out = new Set();
            collectMedia(document, out, !!forceShadowFallback);
            for (let i = mediaRefs.length - 1; i >= 0; i--) {
                try {
                    const el = mediaRefs[i].deref();
                    if (el) { out.add(el); } else { mediaRefs.splice(i, 1); }
                } catch (e) {
                    mediaRefs.splice(i, 1);
                }
            }
            return out;
        }

        function isPiPOrExternalActive(mediaList) {
            try {
                const list = mediaList || Array.from(allMediaSet(false));
                if (document.pictureInPictureElement && list.includes(document.pictureInPictureElement)) { return true; }
                return list.some(el => {
                    try {
                        return el.webkitPresentationMode === 'picture-in-picture'
                            || el.webkitCurrentPlaybackTargetIsWireless === true;
                    } catch (e) { return false; }
                });
            } catch (e) {
                return false;
            }
        }

        function safeNum(v) {
            return (typeof v === 'number' && Number.isFinite(v) && v >= 0) ? v : 0;
        }

        // Sample live elements after the event debounce. A resolved play() promise or a
        // site's Media Session metadata can still say "playing" after the user paused.
        function activity(mediaList) {
            // Child documents report their own events. Counting them here would
            // leave a second, stale main-frame entry when a child pauses.
            mediaList = mediaList.filter(el => el.ownerDocument === document);
            if (!mediaList.length) { return null; }
            const active = mediaList.filter(el =>
                !el.paused && !el.ended && !el.error && el.playbackRate !== 0);
            const watchPlayer = mediaList.some(el => el.tagName === 'VIDEO' && el.isConnected && el.closest('.watch-video'));
            const videoPlaying = active.some(el => el.tagName === 'VIDEO' && (
                isPiPOrExternalActive([el]) || (el.isConnected && (!watchPlayer || el.closest('.watch-video')))
            ));
            return {
                playing: videoPlaying || active.some(el => el.tagName === 'AUDIO'),
                videoPlaying,
                audible: active.some(isElementAudible)
            };
        }

        function readSnapshot(eventHint, playingHint, sourceEl) {
            let playing = !!playingHint;
            let videoPlaying = null;
            let audible = false;
            let title = '';
            let artist = '';
            let artwork = '';
            let duration = 0;
            let currentTime = 0;
            try {
                const ms = navigator.mediaSession;
                if (eventHint !== 'pause' && eventHint !== 'ended' && ms && ms.playbackState === 'playing') {
                    playing = true;
                }
                const meta = ms && ms.metadata;
                if (meta) {
                    if (typeof meta.title === 'string') { title = meta.title.slice(0, 256); }
                    if (typeof meta.artist === 'string') { artist = meta.artist.slice(0, 256); }
                    if (Array.isArray(meta.artwork) && meta.artwork.length > 0) {
                        const chosen = meta.artwork[meta.artwork.length - 1] || meta.artwork[0];
                        if (chosen && typeof chosen.src === 'string' && chosen.src.startsWith('https://')) {
                            artwork = chosen.src.slice(0, 1024);
                        }
                    }
                }
            } catch (e) {}
            let pipOrExternal = false;
            let anyUnmuted = false;
            try {
                const mediaList = Array.from(allMediaSet(false));
                const live = activity(mediaList);
                const primary = sourceEl || mediaList.find(el => !el.paused && !el.ended) || mediaList[0];
                if (primary) {
                    duration = safeNum(primary.duration);
                    currentTime = safeNum(primary.currentTime);
                }
                if (live) {
                    playing = live.playing;
                    videoPlaying = live.videoPlaying;
                    audible = live.audible;
                    anyUnmuted = audible;
                }
                pipOrExternal = isPiPOrExternalActive(mediaList);
            } catch (e) {}
            lastAudible = audible;
            return { event: eventHint, frameID, playing, videoPlaying, audible, anyUnmuted, pipOrExternal, title, artist, artwork, duration, currentTime };
        }

        function postNow(payload) {
            try {
                const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.scenaMedia;
                if (handler && typeof handler.postMessage === 'function') {
                    handler.postMessage(payload);
                }
            } catch (e) {}
        }

        function schedulePost(eventName, isPlaying, sourceEl) {
            lastEvent = eventName;
            lastPlaying = isPlaying;
            if (pendingTimer !== null) {
                clearTimeout(pendingTimer);
            }
            pendingTimer = setTimeout(() => {
                pendingTimer = null;
                postNow(readSnapshot(lastEvent, lastPlaying, sourceEl));
            }, 16);
        }

        window.addEventListener('pagehide', () => {
            clearTimeout(pendingTimer);
            pendingTimer = null;
            lastPlaying = false;
            postNow({ event: 'pause', frameID, playing: false });
        });
        ['play', 'playing'].forEach(evt => {
            try {
                document.addEventListener(evt, e => {
                    if (e && e.target) { recordMedia(e.target); }
                    schedulePost(evt, true, e && e.target);
                }, true);
            } catch (e) {}
        });
        ['pause', 'ended', 'emptied', 'error'].forEach(evt => {
            try {
                document.addEventListener(evt, e => {
                    if (!(e.target instanceof HTMLMediaElement)) { return; }
                    recordMedia(e.target);
                    schedulePost(evt, false, e.target);
                }, true);
            } catch (e) {}
        });
        try {
            document.addEventListener('volumechange', e => {
                const target = e && e.target;
                if (!target || (target.tagName !== 'VIDEO' && target.tagName !== 'AUDIO')) { return; }
                const targetUnmuted = !target.muted && target.volume > 0;
                if (targetUnmuted && enforcedMuted) {
                    enforcedMuted = false;
                }
                if (target.paused || target.ended) {
                    if (targetUnmuted) {
                        postNow(Object.assign(readSnapshot('unmute', lastPlaying, target), { volumeChanged: true, anyUnmuted: true }));
                    }
                    return;
                }
                const playingEls = Array.from(allMediaSet()).filter(el => !el.paused && !el.ended);
                const nowAudible = playingEls.some(el => isElementAudible(el));
                if (nowAudible !== lastAudible) {
                    postNow(Object.assign(readSnapshot(nowAudible ? 'playing' : 'mute', playingEls.length > 0, target), { volumeChanged: true, anyUnmuted: nowAudible }));
                }
            }, true);
        } catch (e) {}

        ['enterpictureinpicture', 'leavepictureinpicture', 'webkitpresentationmodechanged', 'webkitcurrentplaybacktargetiswirelesschanged'].forEach(evt => {
            try {
                document.addEventListener(evt, e => {
                    if (e && e.target) { recordMedia(e.target); }
                    schedulePost(lastEvent, lastPlaying, e && e.target);
                }, true);
            } catch (e) {}
        });

        function resumeAudioContexts() {
            for (let i = audioCtxRefs.length - 1; i >= 0; i--) {
                try {
                    const ctx = audioCtxRefs[i].deref();
                    if (ctx && ctx.state === 'suspended' && typeof ctx.resume === 'function') {
                        ctx.resume().catch(() => {});
                    } else if (!ctx) {
                        audioCtxRefs.splice(i, 1);
                    }
                } catch (e) {
                    audioCtxRefs.splice(i, 1);
                }
            }
        }

        function clickFirst(selectors) {
            for (const sel of selectors) {
                try {
                    const el = document.querySelector(sel);
                    if (el && typeof el.click === 'function') {
                        el.click();
                        return true;
                    }
                } catch (e) {}
            }
            return false;
        }

        window.__scenaMedia = {
            pauseAll() {
                try {
                    allMediaSet(true).forEach(el => { try { el.pause(); } catch (e) {} });
                } catch (e) {}
                for (let i = audioCtxRefs.length - 1; i >= 0; i--) {
                    try {
                        const ctx = audioCtxRefs[i].deref();
                        if (ctx && ctx.state === 'running' && typeof ctx.suspend === 'function') {
                            ctx.suspend().catch(() => {});
                        } else if (!ctx) {
                            audioCtxRefs.splice(i, 1);
                        }
                    } catch (e) {
                        audioCtxRefs.splice(i, 1);
                    }
                }
                schedulePost('pause', false, null);
            },
            pauseIfNotPiPOrExternal() {
                const mediaList = Array.from(allMediaSet(true));
                if (isPiPOrExternalActive(mediaList)) { return false; }
                mediaList.forEach(el => { try { el.pause(); } catch (e) {} });
                for (let i = audioCtxRefs.length - 1; i >= 0; i--) {
                    try {
                        const ctx = audioCtxRefs[i].deref();
                        if (ctx && ctx.state === 'running' && typeof ctx.suspend === 'function') {
                            ctx.suspend().catch(() => {});
                        } else if (!ctx) {
                            audioCtxRefs.splice(i, 1);
                        }
                    } catch (e) {
                        audioCtxRefs.splice(i, 1);
                    }
                }
                schedulePost('pause', false, null);
                return true;
            },
            hasActivePiPOrExternalPlayback() {
                return isPiPOrExternalActive(Array.from(allMediaSet(false)));
            },
            setMuted(muted) {
                const flag = !!muted;
                enforcedMuted = flag;
                try {
                    allMediaSet(true).forEach(el => { try { el.muted = flag; } catch (e) {} });
                } catch (e) {}
                return true;
            },
            togglePlayPause() {
                const exactSelectors = [
                    'button[data-uia="control-play-pause-play"]',
                    'button[data-uia="control-play-pause-pause"]',
                    '[data-testid="control-button-playpause"]',
                    '[data-testid="play-pause-button"]',
                    '.ytp-play-button',
                    'button.playback-play__pause',
                    '.btn-play',
                    '.play-button'
                ];
                const list = Array.from(allMediaSet(true));
                const wasPlaying = list.some(el => !el.paused && !el.ended);
                if (clickFirst(exactSelectors)) {
                    if (!wasPlaying) { resumeAudioContexts(); }
                    return true;
                }
                const primary = list.find(el => !el.paused && !el.ended) || list[0];
                if (primary) {
                    try {
                        if (primary.paused || primary.ended) {
                            resumeAudioContexts();
                            primary.play();
                        } else {
                            primary.pause();
                        }
                        return true;
                    } catch (e) {}
                }
                try {
                    const buttons = Array.from(document.querySelectorAll('button[aria-label]'));
                    const safeBtn = buttons.find(btn => {
                        const label = String(btn.getAttribute('aria-label') || '').trim();
                        if (/autoplay|playlist|airplay|display|replay/i.test(label)) { return false; }
                        return /^(play|pause)(\\s|$)/i.test(label);
                    });
                    if (safeBtn && typeof safeBtn.click === 'function') {
                        safeBtn.click();
                        if (!wasPlaying) { resumeAudioContexts(); }
                        return true;
                    }
                } catch (e) {}
                return false;
            },
            activity() {
                return activity(Array.from(allMediaSet(false)));
            },
            hasAudibleMedia() {
                const live = this.activity();
                return live?.playing ? live.audible : null;
            },
            nextTrack() {
                const exactSelectors = [
                    'button[data-uia="control-next"]',
                    'button[data-uia="control-nav-next-episode"]',
                    '[data-testid="control-button-skip-forward"]',
                    '.ytp-next-button',
                    '.btn_big_next',
                    '.nxt'
                ];
                if (clickFirst(exactSelectors)) { return true; }
                const primary = Array.from(allMediaSet(true)).find(el => !el.ended);
                if (primary && Number.isFinite(primary.currentTime)) {
                    try { primary.currentTime = primary.currentTime + 10; return true; } catch (e) {}
                }
                try {
                    const buttons = Array.from(document.querySelectorAll('button[aria-label]'));
                    const safeBtn = buttons.find(btn => /^(next)(\\s|$)/i.test(String(btn.getAttribute('aria-label') || '').trim()));
                    if (safeBtn && typeof safeBtn.click === 'function') {
                        safeBtn.click();
                        return true;
                    }
                } catch (e) {}
                return false;
            },
            previousTrack() {
                const exactSelectors = [
                    'button[data-uia="control-previous"]',
                    'button[data-uia="control-nav-previous-episode"]',
                    '[data-testid="control-button-skip-back"]',
                    '.ytp-prev-button',
                    '.btn_big_prev',
                    '.prv'
                ];
                if (clickFirst(exactSelectors)) { return true; }
                const primary = Array.from(allMediaSet(true)).find(el => !el.ended);
                if (primary && Number.isFinite(primary.currentTime)) {
                    try { primary.currentTime = Math.max(0, primary.currentTime - 10); return true; } catch (e) {}
                }
                try {
                    const buttons = Array.from(document.querySelectorAll('button[aria-label]'));
                    const safeBtn = buttons.find(btn => /^(previous|prev)(\\s|$)/i.test(String(btn.getAttribute('aria-label') || '').trim()));
                    if (safeBtn && typeof safeBtn.click === 'function') {
                        safeBtn.click();
                        return true;
                    }
                } catch (e) {}
                return false;
            },
            snapshot() {
                return readSnapshot(lastEvent, lastPlaying, null);
            }
        };
    })();
    """

    private func syncFrameActivity(_ session: CachedWebChannelSession, for channelID: String) {
        let frames = session.playingFrames.values
        videoPlayingByChannel[channelID] = frames.contains(where: \.videoPlaying)
        if frames.contains(where: \.audible) {
            silentPlaybackChannelIDs.remove(channelID)
        } else {
            silentPlaybackChannelIDs.insert(channelID)
        }
    }

    func handleMediaScriptMessage(_ body: Any, for channelID: String, isMainFrame: Bool = true) {
        guard let dict = body as? [String: Any] else { return }
        let event = (dict["event"] as? String ?? "").lowercased()
        let explicitPlaying = dict["playing"] as? Bool
        let isPlaying: Bool
        if let explicitPlaying {
            isPlaying = explicitPlaying
        } else if event == "play" || event == "playing" {
            isPlaying = true
        } else {
            isPlaying = false
        }

        var metadataChanged = false
        if isMainFrame, let state = statesByID[channelID] {
            let prevTitle = state.nowPlayingTitle
            let prevArtist = state.nowPlayingArtist
            let prevArtwork = state.nowPlayingArtworkURL
            if let rawTitle = dict["title"] as? String {
                let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                state.nowPlayingTitle = title.isEmpty ? nil : String(title.prefix(256))
            }
            if let rawArtist = dict["artist"] as? String {
                let artist = rawArtist.trimmingCharacters(in: .whitespacesAndNewlines)
                state.nowPlayingArtist = artist.isEmpty ? nil : String(artist.prefix(256))
            }
            if let rawArtwork = dict["artwork"] as? String {
                let trimmedArt = rawArtwork.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmedArt.isEmpty {
                    state.nowPlayingArtworkURL = nil
                } else if let validArtwork = WebChannelNavigationPolicy.validatedHTTPSURL(trimmedArt) {
                    state.nowPlayingArtworkURL = validArtwork.absoluteString
                }
            }
            if let cur = (dict["currentTime"] as? NSNumber)?.doubleValue, cur.isFinite, cur >= 0 {
                state.mediaCurrentTime = cur
            }
            if let dur = (dict["duration"] as? NSNumber)?.doubleValue, dur.isFinite, dur >= 0 {
                state.mediaDuration = dur
            }
            metadataChanged = (prevTitle != state.nowPlayingTitle)
                || (prevArtist != state.nowPlayingArtist)
                || (prevArtwork != state.nowPlayingArtworkURL)
        }

        if isMainFrame, dict["volumeChanged"] as? Bool == true,
           let anyUnmuted = dict["anyUnmuted"] as? Bool,
           anyUnmuted,
           mutedChannelIDs.contains(channelID) {
            mutedChannelIDs.remove(channelID)
            recomputeAudiblePlayingChannels()
        }

        if event == "unmute" {
            return
        }

        if isMainFrame, let pipOrExternal = dict["pipOrExternal"] as? Bool {
            if pipOrExternal {
                pipOrExternalPlaybackChannelIDs.insert(channelID)
            } else {
                pipOrExternalPlaybackChannelIDs.remove(channelID)
            }
        }

        // Pause belongs to its own frame. A paused ad must not stop a playing parent
        // and a paused embedded player must not wait for the next WebKit poll.
        let session = sessionsByID[channelID]
        let frameID = isMainFrame ? "main" : "child-" + (dict["frameID"] as? String ?? "unknown")
        session?.playbackRevision &+= 1
        if isPlaying {
            let descriptor = sessionsByID[channelID]?.descriptor ?? descriptorsByID[channelID]
            let isHiddenVideo = channelID != activeChannelID
                && !Self.isAudioPlaybackChannel(descriptor)
                && !pipOrExternalPlaybackChannelIDs.contains(channelID)
            if isHiddenVideo {
                if let session = sessionsByID[channelID] {
                    pauseHiddenVideoChannelIfNotPiPOrExternal(channelID, session: session)
                } else {
                    silentPlaybackChannelIDs.remove(channelID)
                    var remaining = playingChannelIDs
                    remaining.remove(channelID)
                    setPlayingChannelIDs(remaining)
                }
                return
            }
            let audible = dict["audible"] as? Bool ?? true
            if let session, let video = dict["videoPlaying"] as? Bool {
                session.playingFrames[frameID] = MediaActivity(playing: true, videoPlaying: video, audible: audible)
                syncFrameActivity(session, for: channelID)
            } else {
                videoPlayingByChannel[channelID] = dict["videoPlaying"] as? Bool
                if audible {
                    silentPlaybackChannelIDs.remove(channelID)
                } else {
                    silentPlaybackChannelIDs.insert(channelID)
                }
            }
            var next = playingChannelIDs
            next.insert(channelID)
            let allowNoActiveFocus = !hasActiveForegroundNonWebAudio() || audiblePlayingChannelIDs.contains(channelID)
            setPlayingChannelIDs(next, allowFocusWhenNoActiveChannel: allowNoActiveFocus)
            lastInteractionAt = Date()
            if isMainFrame, let session = sessionsByID[channelID] {
                let webView = session.webView
                let shouldForce = metadataChanged
                Task { @MainActor [weak self] in
                    await self?.probeWatchHistoryIfNeeded(channelID: channelID, webView: webView, force: shouldForce)
                }
            }
        } else if event == "pause" || event == "ended" || explicitPlaying == false {
            let wasPlaying = session?.playingFrames.removeValue(forKey: frameID) != nil
            if !isMainFrame && !wasPlaying { return }
            if let session, !session.playingFrames.isEmpty {
                syncFrameActivity(session, for: channelID)
                recomputeAudiblePlayingChannels(notifyNewlyAudible: false)
                return
            }
            silentPlaybackChannelIDs.remove(channelID)
            if playingChannelIDs.contains(channelID) {
                var remaining = playingChannelIDs
                remaining.remove(channelID)
                setPlayingChannelIDs(remaining)
            }
        }
    }

    public func toggleChannelPlayPause(for channelID: String) {
        guard let session = sessionsByID[channelID] else { return }
        session.webView.evaluateJavaScript(
            "try { if (window.__scenaMedia && typeof window.__scenaMedia.togglePlayPause === 'function') { window.__scenaMedia.togglePlayPause(); } } catch (e) {}",
            completionHandler: nil
        )
    }

    public func nextTrack(for channelID: String) {
        guard let session = sessionsByID[channelID] else { return }
        session.webView.evaluateJavaScript(
            "try { if (window.__scenaMedia && typeof window.__scenaMedia.nextTrack === 'function') { window.__scenaMedia.nextTrack(); } } catch (e) {}",
            completionHandler: nil
        )
    }

    public func previousTrack(for channelID: String) {
        guard let session = sessionsByID[channelID] else { return }
        session.webView.evaluateJavaScript(
            "try { if (window.__scenaMedia && typeof window.__scenaMedia.previousTrack === 'function') { window.__scenaMedia.previousTrack(); } } catch (e) {}",
            completionHandler: nil
        )
    }

    public func pauseChannel(_ channelID: String) {
        if let session = sessionsByID[channelID] {
            session.webView.pauseAllMediaPlayback()
            session.webView.evaluateJavaScript(Self.pauseAllMediaJS, completionHandler: nil)
        }
        if playingChannelIDs.contains(channelID) {
            var remaining = playingChannelIDs
            remaining.remove(channelID)
            setPlayingChannelIDs(remaining)
        }
    }

    public func pauseAllPlayback(except excludedChannelID: String? = nil) {
        let targets = Set(sessionsByID.keys).union(playingChannelIDs).filter { $0 != excludedChannelID }
        for channelID in targets {
            if let session = sessionsByID[channelID] {
                session.webView.pauseAllMediaPlayback()
                session.webView.evaluateJavaScript(Self.pauseAllMediaJS, completionHandler: nil)
            }
        }
        let remaining = playingChannelIDs.filter { $0 == excludedChannelID }
        if remaining != playingChannelIDs {
            setPlayingChannelIDs(remaining)
        }
    }

    public func pausePlayback(in channelIDs: Set<String>) {
        guard !channelIDs.isEmpty else { return }
        for channelID in channelIDs {
            pauseChannel(channelID)
        }
    }

    static func setMutedMediaJS(muted: Bool) -> String {
        let jsBool = muted ? "true" : "false"
        return """
        try { if (window.__scenaMedia && typeof window.__scenaMedia.setMuted === 'function') { window.__scenaMedia.setMuted(\(jsBool)); } else { document.querySelectorAll('video, audio').forEach(el => { try { el.muted = \(jsBool); } catch (e) {} }); } } catch (e) {}
        """
    }

    public func setChannelMuted(_ muted: Bool, for channelID: String) {
        if muted {
            mutedChannelIDs.insert(channelID)
        } else {
            mutedChannelIDs.remove(channelID)
        }
        recomputeAudiblePlayingChannels()
        guard let session = sessionsByID[channelID] else { return }
        session.webView.evaluateJavaScript(
            Self.setMutedMediaJS(muted: muted),
            completionHandler: nil
        )
    }

    public func toggleChannelMute(for channelID: String) {
        setChannelMuted(!isChannelMuted(channelID), for: channelID)
    }

    public func requestClearSession(for channelID: String) {
        pendingClearSessionChannelID = channelID
    }

    public func activeRegionID(for descriptor: WebChannelDescriptor) -> String? {
        resolvedRegionID(for: descriptor)
    }

    public func customUserAgentOverride(for channelID: String) -> String {
        preferencesStore.preference(for: channelID).customUserAgent ?? ""
    }

    public func explicitUserAgentOverride(for descriptor: WebChannelDescriptor) -> String? {
        let override = preferencesStore.preference(for: descriptor.id).customUserAgent
        return descriptor.explicitUserAgentOverride(override: override)
    }

    public func effectiveUserAgent(for descriptor: WebChannelDescriptor) -> String {
        let override = preferencesStore.preference(for: descriptor.id).customUserAgent
        return descriptor.effectiveUserAgent(override: override)
    }

    public static func darkThemeBootstrapScript(
        for descriptor: WebChannelDescriptor,
        isDark: Bool
    ) -> String? {
        guard isDark else { return nil }
        let config = descriptor.darkTheme
        if config?.colorScheme == "auto"
            && (config?.cookies.isEmpty ?? true)
            && (config?.localStorage.isEmpty ?? true) {
            return nil
        }

        func jsonLiteral<T: Encodable>(_ value: T, fallback: String) -> String {
            guard let data = try? JSONEncoder().encode(value),
                  let literal = String(data: data, encoding: .utf8) else {
                return fallback
            }
            return literal
        }

        let applyColorScheme = (config?.colorScheme ?? "dark") == "dark"
        let encodedCookies = jsonLiteral(config?.cookies ?? [], fallback: "[]")
        let encodedStorage = jsonLiteral(config?.localStorage ?? [:], fallback: "{}")
        let encodedPrimaryHosts = jsonLiteral(descriptor.primaryLinkHosts, fallback: "[]")

        return """
        (() => {
            try {
                const cookieHints = \(encodedCookies);
                const storageHints = \(encodedStorage);
                const primaryHosts = \(encodedPrimaryHosts);
                const applyColorScheme = \(applyColorScheme ? "true" : "false");

                function isPrimaryChannelHost() {
                    const host = (window.location && window.location.hostname || '').toLowerCase();
                    if (!host || !Array.isArray(primaryHosts) || primaryHosts.length === 0) { return false; }
                    return primaryHosts.some(p => {
                        const pattern = String(p || '').toLowerCase();
                        return pattern && (host === pattern || host.endsWith('.' + pattern));
                    });
                }

                function ensureColorScheme() {
                    if (!applyColorScheme) { return; }
                    if (document.documentElement) {
                        document.documentElement.style.colorScheme = 'dark';
                    }
                    const head = document.head || document.documentElement;
                    if (!head) { return; }
                    let meta = document.querySelector('meta[name="color-scheme"]');
                    if (!meta) {
                        meta = document.createElement('meta');
                        meta.setAttribute('name', 'color-scheme');
                        meta.setAttribute('data-scena-color-scheme', '1');
                        meta.setAttribute('content', 'dark');
                        head.appendChild(meta);
                    } else if (meta.getAttribute('data-scena-color-scheme') === '1') {
                        meta.setAttribute('content', 'dark');
                    }
                }

                function applyCookies() {
                    if (!isPrimaryChannelHost() || !Array.isArray(cookieHints) || cookieHints.length === 0) { return; }
                    const raw = document.cookie || '';
                    const pairs = raw.split(';').map(s => s.trim()).filter(Boolean);
                    for (const hint of cookieHints) {
                        if (!hint || !hint.name || !hint.value) { continue; }
                        const prefix = hint.name + '=';
                        const existing = pairs.find(p => p.startsWith(prefix));
                        const existingVal = existing ? existing.slice(prefix.length) : '';
                        const skips = Array.isArray(hint.skipIfContains) ? hint.skipIfContains : [];
                        if (existingVal && skips.some(tok => tok && existingVal.includes(tok))) {
                            continue;
                        }
                        if (hint.name === 'PREF' && existingVal && existingVal.includes('f6=')) {
                            continue;
                        }
                        if (existingVal && existingVal.includes(hint.value)) {
                            continue;
                        }
                        let nextVal = hint.value;
                        if (existingVal && hint.mergeSeparator) {
                            nextVal = existingVal + hint.mergeSeparator + hint.value;
                        }
                        document.cookie = hint.name + '=' + nextVal + '; path=/; max-age=31536000; SameSite=Lax; Secure';
                    }
                }

                function applyStorage() {
                    if (!isPrimaryChannelHost() || !storageHints || typeof storageHints !== 'object') { return; }
                    for (const [key, val] of Object.entries(storageHints)) {
                        try {
                            if (window.localStorage && window.localStorage.getItem(key) === null) {
                                window.localStorage.setItem(key, val);
                            }
                        } catch (e) {}
                    }
                }

                applyCookies();
                applyStorage();
                ensureColorScheme();
                if (!document.head && document.addEventListener) {
                    document.addEventListener('DOMContentLoaded', ensureColorScheme, { once: true });
                }
            } catch (e) {}
        })();
        """
    }

    public static func darkThemeCleanupScript(for descriptor: WebChannelDescriptor) -> String {
        func jsonLiteral<T: Encodable>(_ value: T, fallback: String) -> String {
            guard let data = try? JSONEncoder().encode(value),
                  let literal = String(data: data, encoding: .utf8) else {
                return fallback
            }
            return literal
        }
        let config = descriptor.darkTheme
        let encodedCookies = jsonLiteral(config?.cookies ?? [], fallback: "[]")
        let encodedStorage = jsonLiteral(config?.localStorage ?? [:], fallback: "{}")
        let encodedPrimaryHosts = jsonLiteral(descriptor.primaryLinkHosts, fallback: "[]")
        return """
        (() => {
            try {
                if (document.documentElement && document.documentElement.style.colorScheme === 'dark') {
                    document.documentElement.style.colorScheme = '';
                }
                const meta = document.querySelector('meta[data-scena-color-scheme="1"]');
                if (meta && meta.parentNode) { meta.parentNode.removeChild(meta); }
                const primaryHosts = \(encodedPrimaryHosts);
                const host = (window.location && window.location.hostname || '').toLowerCase();
                const isPrimary = host && Array.isArray(primaryHosts) && primaryHosts.some(p => {
                    const pattern = String(p || '').toLowerCase();
                    return pattern && (host === pattern || host.endsWith('.' + pattern));
                });
                if (!isPrimary) { return; }
                const storageHints = \(encodedStorage);
                for (const [key, val] of Object.entries(storageHints || {})) {
                    try {
                        if (window.localStorage && window.localStorage.getItem(key) === val) {
                            window.localStorage.removeItem(key);
                        }
                    } catch (e) {}
                }
                const cookieHints = \(encodedCookies);
                const raw = document.cookie || '';
                const pairs = raw.split(';').map(s => s.trim()).filter(Boolean);
                for (const hint of (cookieHints || [])) {
                    if (!hint || !hint.name || !hint.value) { continue; }
                    const prefix = hint.name + '=';
                    const existing = pairs.find(p => p.startsWith(prefix));
                    if (!existing) { continue; }
                    const val = existing.slice(prefix.length);
                    if (val === hint.value) {
                        document.cookie = hint.name + '=; path=/; max-age=0; SameSite=Lax; Secure';
                    } else if (hint.mergeSeparator) {
                        const parts = val.split(hint.mergeSeparator);
                        if (parts.includes(hint.value)) {
                            const filtered = parts.filter(part => part && part !== hint.value).join(hint.mergeSeparator);
                            if (filtered) {
                                document.cookie = hint.name + '=' + filtered + '; path=/; max-age=31536000; SameSite=Lax; Secure';
                            } else {
                                document.cookie = hint.name + '=; path=/; max-age=0; SameSite=Lax; Secure';
                            }
                        }
                    }
                }
            } catch (e) {}
        })();
        """
    }

    public struct DarkThemeCookieMutation: Equatable, Sendable {
        public enum Action: Equatable, Sendable {
            case set
            case delete
        }

        public let action: Action
        public let cookie: HTTPCookie

        public init(action: Action, cookie: HTTPCookie) {
            self.action = action
            self.cookie = cookie
        }

        public static func == (lhs: DarkThemeCookieMutation, rhs: DarkThemeCookieMutation) -> Bool {
            lhs.action == rhs.action
                && lhs.cookie.name == rhs.cookie.name
                && lhs.cookie.value == rhs.cookie.value
                && lhs.cookie.domain == rhs.cookie.domain
                && lhs.cookie.path == rhs.cookie.path
        }
    }

    private static func cookieDomainMatches(_ rawDomain: String, host: String) -> Bool {
        let normalizedHost = host.lowercased()
        let trimmed = rawDomain.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !normalizedHost.isEmpty else { return false }
        if trimmed.hasPrefix(".") {
            let bare = String(trimmed.dropFirst())
            guard !bare.isEmpty else { return false }
            return normalizedHost == bare || normalizedHost.hasSuffix(".\(bare)")
        }
        return normalizedHost == trimmed
    }

    public static func resolveDarkThemeCookieMutations(
        for descriptor: WebChannelDescriptor,
        targetURL: URL?,
        selectedRegionID: String? = nil,
        existingCookies: [HTTPCookie],
        enabled: Bool,
        now: Date = Date()
    ) -> [DarkThemeCookieMutation] {
        guard let hints = descriptor.darkTheme?.cookies, !hints.isEmpty else {
            return []
        }
        let primaryHosts = descriptor.primaryLinkHosts.compactMap {
            WebChannelNavigationPolicy.normalizeHostPattern($0)
        }
        guard !primaryHosts.isEmpty else { return [] }

        func primaryHostIfValid(_ url: URL?) -> String? {
            guard let url,
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http",
                  let host = url.host?.lowercased(),
                  !host.isEmpty,
                  primaryHosts.contains(where: { WebChannelNavigationPolicy.hostMatches(host: host, pattern: $0) }) else {
                return nil
            }
            return host
        }

        guard let candidateHost = primaryHostIfValid(targetURL)
            ?? primaryHostIfValid(descriptor.effectiveHomeURL(selectedRegionID: selectedRegionID)) else {
            return []
        }

        var mutations: [DarkThemeCookieMutation] = []
        for hint in hints where !hint.name.isEmpty && !hint.value.isEmpty {
            let matchingCookies = existingCookies.filter { cookie in
                cookie.name == hint.name
                    && cookieDomainMatches(cookie.domain, host: candidateHost)
                    && (cookie.path.isEmpty || cookie.path == "/")
            }

            if enabled {
                let existing = matchingCookies.first
                let existingVal = existing?.value ?? ""
                if !existingVal.isEmpty && hint.skipIfContains.contains(where: { !$0.isEmpty && existingVal.contains($0) }) {
                    continue
                }
                if hint.name == "PREF" && !existingVal.isEmpty && existingVal.contains("f6=") {
                    continue
                }
                if !existingVal.isEmpty && existingVal.contains(hint.value) {
                    continue
                }
                let nextVal: String
                if !existingVal.isEmpty, let sep = hint.mergeSeparator, !sep.isEmpty {
                    nextVal = existingVal + sep + hint.value
                } else {
                    nextVal = hint.value
                }
                var props: [HTTPCookiePropertyKey: Any] = [
                    .name: hint.name,
                    .value: nextVal,
                    .domain: existing?.domain ?? candidateHost,
                    .path: (existing?.path.isEmpty == false ? existing!.path : "/"),
                    .secure: "TRUE",
                    .expires: now.addingTimeInterval(31_536_000),
                    .sameSitePolicy: HTTPCookieStringPolicy.sameSiteLax
                ]
                if let existingProps = existing?.properties {
                    for (key, value) in existingProps where props[key] == nil {
                        props[key] = value
                    }
                }
                if let cookie = HTTPCookie(properties: props) {
                    mutations.append(DarkThemeCookieMutation(action: .set, cookie: cookie))
                }
            } else {
                for existing in matchingCookies {
                    if existing.value == hint.value {
                        mutations.append(DarkThemeCookieMutation(action: .delete, cookie: existing))
                    } else if let sep = hint.mergeSeparator, !sep.isEmpty {
                        let parts = existing.value.components(separatedBy: sep)
                        guard parts.contains(hint.value) else { continue }
                        let filtered = parts.filter { !$0.isEmpty && $0 != hint.value }.joined(separator: sep)
                        if filtered.isEmpty {
                            mutations.append(DarkThemeCookieMutation(action: .delete, cookie: existing))
                        } else {
                            var props = existing.properties ?? [:]
                            props[.name] = existing.name
                            props[.value] = filtered
                            props[.domain] = existing.domain
                            props[.path] = existing.path.isEmpty ? "/" : existing.path
                            if let updated = HTTPCookie(properties: props) {
                                mutations.append(DarkThemeCookieMutation(action: .set, cookie: updated))
                            }
                        }
                    }
                }
            }
        }
        return mutations
    }

    public func refreshDarkThemeScripts() {
        applyDarkThemePreference(preferencesStore.preferDarkThemeOnWebChannels, persist: false)
    }

    public func applyDarkThemePreference(_ enabled: Bool, persist: Bool = true) {
        if persist {
            preferencesStore.preferDarkThemeOnWebChannels = enabled
        }
        darkThemeApplyGeneration &+= 1
        let generation = darkThemeApplyGeneration
        for task in darkThemeCookieTasks.values {
            task.cancel()
        }
        darkThemeCookieTasks.removeAll()

        for (channelID, session) in sessionsByID {
            Self.configureBackground(for: session.webView, isDark: enabled)
            rebuildUserScripts(for: session, darkThemeEnabled: enabled)

            let toggleJS: String
            if enabled, let bootstrap = Self.darkThemeBootstrapScript(for: session.descriptor, isDark: true) {
                toggleJS = bootstrap
            } else {
                toggleJS = Self.darkThemeCleanupScript(for: session.descriptor)
            }
            darkThemeScriptEvaluator(session.webView, toggleJS)

            if let hints = session.descriptor.darkTheme?.cookies, !hints.isEmpty {
                let webView = session.webView
                let descriptor = session.descriptor
                let selectedRegionID = session.state.activeRegionID
                let liveURL = webView.url.flatMap { $0.absoluteString == "about:blank" ? nil : $0 }
                let targetURL = liveURL ?? session.state.currentURL
                let cookieStore = webView.configuration.websiteDataStore.httpCookieStore
                let fetch = darkThemeCookieFetch
                let apply = darkThemeCookieApply
                darkThemeCookieTasks[channelID] = Task { @MainActor [weak self] in
                    let existing = await fetch(cookieStore)
                    guard let self,
                          !Task.isCancelled,
                          self.darkThemeApplyGeneration == generation,
                          self.sessionsByID[channelID]?.webView === webView else {
                        return
                    }
                    let mutations = Self.resolveDarkThemeCookieMutations(
                        for: descriptor,
                        targetURL: targetURL,
                        selectedRegionID: selectedRegionID,
                        existingCookies: existing,
                        enabled: enabled
                    )
                    if !mutations.isEmpty {
                        await apply(cookieStore, mutations)
                    }
                    if self.darkThemeApplyGeneration == generation {
                        self.darkThemeCookieTasks.removeValue(forKey: channelID)
                    }
                }
            }
        }
    }

    private func rebuildUserScripts(for session: CachedWebChannelSession, darkThemeEnabled: Bool) {
        let controller = session.webView.configuration.userContentController
        controller.removeAllUserScripts()
        controller.addUserScript(
            WKUserScript(
                source: Self.mediaBridgeUserScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )
        if darkThemeEnabled,
           let script = Self.darkThemeBootstrapScript(for: session.descriptor, isDark: true) {
            controller.addUserScript(
                WKUserScript(
                    source: script,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true
                )
            )
        }
        if let pluginDir = session.pluginDirectoryURL {
            injectOptionalPluginAssets(
                descriptor: session.descriptor,
                pluginDirectoryURL: pluginDir,
                into: controller,
                state: session.state,
                reportErrors: false
            )
        }
    }

    public static func configureBackground(for webView: WKWebView, isDark: Bool = true) {
        let targetAppearanceName: NSAppearance.Name = isDark ? .darkAqua : .aqua
        let targetColor = isDark
            ? ScenaTokens.Palette.obsidianUnderPageNSColor
            : ScenaTokens.Palette.lightUnderPageNSColor
        if webView.appearance?.name == targetAppearanceName
            && webView.underPageBackgroundColor == targetColor {
            return
        }
        let drawsBGSetter = NSSelectorFromString("setDrawsBackground:")
        let privateDrawsBGSetter = NSSelectorFromString("_setDrawsBackground:")
        if webView.responds(to: drawsBGSetter) || webView.responds(to: privateDrawsBGSetter) {
            webView.setValue(false, forKey: "drawsBackground")
        }
        webView.underPageBackgroundColor = targetColor
        webView.appearance = NSAppearance(named: targetAppearanceName)
    }

    public func effectiveDataStoreID(for descriptor: WebChannelDescriptor) -> UUID {
        let isSecret = isChannelSecretProvider(descriptor.id) || preferencesStore.isSecret(for: descriptor.id)
        let isolated = preferencesStore.useIsolatedProfile(for: descriptor.id)
        return descriptor.effectiveDataStoreID(isSecret: isSecret, useIsolatedProfile: isolated)
    }

    public func isUsingIsolatedProfile(for channelID: String) -> Bool {
        preferencesStore.useIsolatedProfile(for: channelID)
    }

    public func isUsingSharedStore(for descriptor: WebChannelDescriptor) -> Bool {
        let resolved = effectiveDataStoreID(for: descriptor)
        return resolved == WebChannelDescriptor.sharedDefaultDataStoreID
            || resolved == WebChannelDescriptor.sharedSecretDataStoreID
    }

    @discardableResult
    public func setUseIsolatedProfile(_ isolated: Bool, for descriptor: WebChannelDescriptor) -> Bool {
        guard preferencesStore.setUseIsolatedProfile(isolated, for: descriptor.id) else {
            return false
        }
        releaseSession(for: descriptor.id)
        return true
    }

    public func releaseSessionIfStoreChanged(for descriptor: WebChannelDescriptor) {
        guard let existing = sessionsByID[descriptor.id] else { return }
        if existing.effectiveDataStoreID != effectiveDataStoreID(for: descriptor) {
            releaseSession(for: descriptor.id)
        }
    }

    public func webView(
        for descriptor: WebChannelDescriptor,
        pluginDirectoryURL: URL? = nil
    ) -> WKWebView {
        descriptorsByID[descriptor.id] = descriptor
        let targetStoreID = effectiveDataStoreID(for: descriptor)
        let wasAlreadyActive = (activeChannelID == descriptor.id)
        activeChannelID = descriptor.id
        if let existing = sessionsByID[descriptor.id] {
            if existing.effectiveDataStoreID != targetStoreID {
                releaseSession(for: descriptor.id)
            } else {
                existing.descriptor = descriptor
                existing.coordinator.descriptor = descriptor
                if !wasAlreadyActive {
                    existing.lastActivatedAt = Date()
                }
                if let pluginDirectoryURL {
                    existing.pluginDirectoryURL = pluginDirectoryURL
                }
                var didReload = false
                if existing.state.needsReloadOnActivation {
                    existing.state.needsReloadOnActivation = false
                    existing.state.lastError = nil
                    existing.state.isLoading = true
                    existing.webView.reload()
                    didReload = true
                }
                if !wasAlreadyActive || didReload {
                    noteChannelActivity()
                }
                return existing.webView
            }
        }

        evictIfNeeded(for: descriptor.id)

        let sessionState = state(for: descriptor)
        let activeRegion = resolvedRegionID(for: descriptor)
        sessionState.activeRegionID = activeRegion
        sessionState.needsReloadOnActivation = false
        if let savedY = sessionState.savedScrollY, savedY > 0 {
            sessionState.pendingRestoreScrollY = savedY
        }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: targetStoreID)
        config.applicationNameForUserAgent = WebChannelDescriptor.defaultSafariApplicationNameForUserAgent
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.isElementFullscreenEnabled = true
        config.allowsAirPlayForMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.defaultWebpagePreferences.preferredContentMode = .desktop

        config.userContentController.addUserScript(
            WKUserScript(
                source: Self.mediaBridgeUserScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )
        let effectiveDark = preferencesStore.preferDarkThemeOnWebChannels
        if let darkScript = Self.darkThemeBootstrapScript(for: descriptor, isDark: effectiveDark) {
            config.userContentController.addUserScript(
                WKUserScript(
                    source: darkScript,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true
                )
            )
        }
        config.userContentController.add(
            WeakScriptMessageHandler(pool: self, channelID: descriptor.id),
            name: Self.mediaScriptMessageName
        )

        if let pluginDirectoryURL {
            injectOptionalPluginAssets(
                descriptor: descriptor,
                pluginDirectoryURL: pluginDirectoryURL,
                into: config.userContentController,
                state: sessionState
            )
        }

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = explicitUserAgentOverride(for: descriptor)
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsLinkPreview = true
        Self.configureBackground(for: webView, isDark: effectiveDark)

        let coordinator = WebChannelCoordinator(
            descriptor: descriptor,
            state: sessionState,
            extraAllowedHostsProvider: { [weak self] channelID in
                self?.preferencesStore.extraAllowedHosts(for: channelID) ?? []
            },
            isVisibleProvider: { [weak self] in
                self?.activeChannelID == descriptor.id
            },
            isPlayingProvider: { [weak self] in
                self?.playingChannelIDs.contains(descriptor.id) ?? false
            },
            onNotice: { [weak self] message in
                self?.showTransientNotice(message, for: descriptor.id)
            },
            onDidCommit: { [weak self] _ in
                guard let self else { return }
                self.sessionsByID[descriptor.id]?.playbackRevision &+= 1
                self.silentPlaybackChannelIDs.remove(descriptor.id)
                self.pipOrExternalPlaybackChannelIDs.remove(descriptor.id)
                if self.playingChannelIDs.contains(descriptor.id) {
                    var remaining = self.playingChannelIDs
                    remaining.remove(descriptor.id)
                    self.setPlayingChannelIDs(remaining)
                }
            },
            onDidFinish: { [weak self] finishedWebView in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.mutedChannelIDs.contains(descriptor.id) {
                        _ = try? await finishedWebView.evaluateJavaScript(Self.setMutedMediaJS(muted: true))
                    }
                    await self.probeMediaIdentityIfNeeded(channelID: descriptor.id, webView: finishedWebView)
                }
            },
            onRouteExternalURL: { [weak self] url, sourceID in
                self?.onRouteExternalURL?(url, sourceID)
            },
            onCreateAuthPopup: { [weak self] configuration, desc, activeRegionID in
                self?.createAuthPopup(
                    configuration: configuration,
                    descriptor: desc,
                    activeRegionID: activeRegionID
                )
            }
        )
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator

        let cached = CachedWebChannelSession(
            descriptor: descriptor,
            pluginDirectoryURL: pluginDirectoryURL,
            effectiveDataStoreID: targetStoreID,
            webView: webView,
            coordinator: coordinator,
            state: sessionState,
            lastActivatedAt: Date()
        )
        attachObservers(to: cached)
        sessionsByID[descriptor.id] = cached
        ensureIdleEvictionLoop()
        noteChannelActivity()

        let initialURL = pendingLaunchURLByID.removeValue(forKey: descriptor.id)
            ?? sessionState.currentURL
            ?? descriptor.effectiveHomeURL(selectedRegionID: activeRegion)
        if let initialURL {
            sessionState.currentURL = initialURL
            if sessionState.pageTitle.isEmpty {
                sessionState.pageTitle = descriptor.name
            }
            webView.load(URLRequest(url: initialURL))
        }

        return webView
    }

    public func goBack(for channelID: String) {
        sessionsByID[channelID]?.webView.goBack()
    }

    public func goForward(for channelID: String) {
        sessionsByID[channelID]?.webView.goForward()
    }

    public func reloadOrStop(for channelID: String) {
        guard let session = sessionsByID[channelID] else { return }
        noteChannelActivity()
        if session.state.isLoading {
            session.webView.stopLoading()
        } else {
            session.coordinator.resetCrashRecoveryBudget()
            session.state.needsReloadOnActivation = false
            session.state.lastError = nil
            session.state.lastBlockedHost = nil
            session.state.lastBlockedURL = nil
            session.state.lastHTTPStatusCode = nil
            session.webView.reload()
        }
    }

    public func adjustZoom(by delta: Double, for channelID: String) {
        guard let session = sessionsByID[channelID] else { return }
        let next = max(0.5, min(2.5, (session.state.pageZoom + delta) * 100 / 100))
        let rounded = (next * 100).rounded() / 100
        session.state.pageZoom = rounded
        session.webView.pageZoom = rounded
        showTransientNotice(ScenaLocalized.webChannelZoom(Int((rounded * 100).rounded())), for: channelID)
    }

    public func resetZoom(for channelID: String) {
        guard let session = sessionsByID[channelID] else { return }
        session.state.pageZoom = 1.0
        session.webView.pageZoom = 1.0
        showTransientNotice(ScenaLocalized.webChannelZoom(100), for: channelID)
    }

    public func toggleFindBar(for channelID: String) {
        guard let state = statesByID[channelID] else { return }
        state.isFindBarVisible.toggle()
        if !state.isFindBarVisible {
            state.findDidMiss = false
        }
    }

    public func performFind(for channelID: String, backwards: Bool = false) {
        guard let session = sessionsByID[channelID] else { return }
        let query = session.state.findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            session.state.findDidMiss = false
            return
        }
        let state = session.state
        let config = WKFindConfiguration()
        config.backwards = backwards
        config.caseSensitive = false
        config.wraps = true
        session.webView.find(query, configuration: config) { result in
            Task { @MainActor in
                state.findDidMiss = !result.matchFound
            }
        }
    }

    public func allowBlockedHostAndReload(for descriptor: WebChannelDescriptor) {
        guard let state = statesByID[descriptor.id],
              let host = state.lastBlockedHost else { return }
        preferencesStore.addExtraAllowedHost(host, for: descriptor.id)
        let targetURL = state.lastBlockedURL
        state.lastBlockedHost = nil
        state.lastBlockedURL = nil
        state.lastError = nil
        showTransientNotice(ScenaLocalized.webChannelAllowedHost(host), for: descriptor.id)
        if let targetURL {
            openURL(targetURL, for: descriptor)
        } else {
            reloadOrStop(for: descriptor.id)
        }
    }

    public func goHome(for descriptor: WebChannelDescriptor) {
        let regionID = resolvedRegionID(for: descriptor)
        guard let homeURL = descriptor.effectiveHomeURL(selectedRegionID: regionID) else { return }
        openURL(homeURL, for: descriptor)
    }

    /// Validates an HTTPS URL against channel navigation policy, ensures a session exists, and loads it in-app.
    @discardableResult
    public func navigate(channelID: String, to url: URL, descriptor: WebChannelDescriptor) -> Bool {
        guard channelID == descriptor.id,
              url.scheme?.lowercased() == "https" else {
            return false
        }
        let decision = WebChannelNavigationPolicy.decide(
            url: url,
            descriptor: descriptor,
            activeRegionID: resolvedRegionID(for: descriptor),
            isMainFrame: true,
            extraAllowedHosts: preferencesStore.extraAllowedHosts(for: descriptor.id)
        )
        guard decision == .allow else { return false }
        let sessionState = state(for: descriptor)
        sessionState.lastError = nil
        sessionState.lastBlockedHost = nil
        sessionState.lastBlockedURL = nil
        sessionState.lastHTTPStatusCode = nil
        sessionState.currentURL = url
        pendingLaunchURLByID[descriptor.id] = url
        let hadLiveSession = sessionsByID[descriptor.id] != nil
        let targetWebView = webView(for: descriptor)
        if hadLiveSession {
            pendingLaunchURLByID.removeValue(forKey: descriptor.id)
            sessionsByID[descriptor.id]?.coordinator.resetCrashRecoveryBudget()
            sessionsByID[descriptor.id]?.state.needsReloadOnActivation = false
            sessionsByID[descriptor.id]?.lastActivatedAt = Date()
            noteChannelActivity()
            targetWebView.load(URLRequest(url: url))
        }
        return true
    }

    @discardableResult
    public func openURL(_ url: URL, for descriptor: WebChannelDescriptor) -> Bool {
        let decision = WebChannelNavigationPolicy.decide(
            url: url,
            descriptor: descriptor,
            activeRegionID: resolvedRegionID(for: descriptor),
            isMainFrame: true,
            extraAllowedHosts: preferencesStore.extraAllowedHosts(for: descriptor.id)
        )
        guard decision == .allow else { return false }
        let sessionState = state(for: descriptor)
        sessionState.lastError = nil
        sessionState.lastBlockedHost = nil
        sessionState.lastBlockedURL = nil
        sessionState.lastHTTPStatusCode = nil
        if let session = sessionsByID[descriptor.id] {
            session.coordinator.resetCrashRecoveryBudget()
            session.state.needsReloadOnActivation = false
            session.lastActivatedAt = Date()
            noteChannelActivity()
            session.webView.load(URLRequest(url: url))
        } else {
            pendingLaunchURLByID[descriptor.id] = url
            sessionState.currentURL = url
        }
        return true
    }

    public func selectRegion(_ regionID: String, for descriptor: WebChannelDescriptor) {
        guard descriptor.regionPresets.contains(where: { $0.id == regionID }) else { return }
        preferencesStore.setRegionID(regionID, for: descriptor.id)
        let sessionState = state(for: descriptor)
        sessionState.activeRegionID = regionID
        sessionState.lastError = nil
        sessionState.lastBlockedHost = nil
        sessionState.lastBlockedURL = nil
        sessionState.lastHTTPStatusCode = nil

        if let session = sessionsByID[descriptor.id],
           let homeURL = descriptor.effectiveHomeURL(selectedRegionID: regionID) {
            session.coordinator.resetCrashRecoveryBudget()
            session.webView.load(URLRequest(url: homeURL))
        } else if let homeURL = descriptor.effectiveHomeURL(selectedRegionID: regionID) {
            sessionState.currentURL = homeURL
        }
    }

    public func setCustomUserAgent(_ userAgent: String?, for descriptor: WebChannelDescriptor) {
        preferencesStore.setCustomUserAgent(userAgent, for: descriptor.id)
        if let session = sessionsByID[descriptor.id] {
            session.webView.customUserAgent = explicitUserAgentOverride(for: descriptor)
        }
        showTransientNotice(ScenaLocalized.webChannelUpdatedUA(descriptor.name), for: descriptor.id)
    }

    public func resetUserAgent(for descriptor: WebChannelDescriptor) {
        preferencesStore.resetUserAgent(for: descriptor.id)
        if let session = sessionsByID[descriptor.id] {
            session.webView.customUserAgent = explicitUserAgentOverride(for: descriptor)
        }
        showTransientNotice(ScenaLocalized.webChannelResetUA, for: descriptor.id)
    }

    public func openCurrentInSafari(for descriptor: WebChannelDescriptor) {
        let sessionState = state(for: descriptor)
        let regionID = resolvedRegionID(for: descriptor)
        let targetURL = sessionState.currentURL ?? descriptor.effectiveHomeURL(selectedRegionID: regionID)
        guard let targetURL,
              WebChannelNavigationPolicy.validatedHTTPSURL(targetURL.absoluteString) != nil else {
            return
        }
        NSWorkspace.shared.open(targetURL)
    }

    public func copyCurrentURL(for descriptor: WebChannelDescriptor) {
        let sessionState = state(for: descriptor)
        let regionID = resolvedRegionID(for: descriptor)
        let targetURL = sessionState.currentURL ?? descriptor.effectiveHomeURL(selectedRegionID: regionID)
        guard let targetURL,
              WebChannelNavigationPolicy.validatedHTTPSURL(targetURL.absoluteString) != nil else {
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(targetURL.absoluteString, forType: .string)
        showTransientNotice(ScenaLocalized.webChannelCopiedLink, for: descriptor.id)
    }

    public func clearSession(for descriptor: WebChannelDescriptor) async {
        closeAuthPopups(for: descriptor.id)
        let storeID = effectiveDataStoreID(for: descriptor)
        let store = WKWebsiteDataStore(forIdentifier: storeID)
        let allTypes = WKWebsiteDataStore.allWebsiteDataTypes()
        let usesShared = (storeID == WebChannelDescriptor.sharedDefaultDataStoreID)
            || (storeID == WebChannelDescriptor.sharedSecretDataStoreID)
        if usesShared {
            // Scope shared-profile deletion strictly to primaryLinkHosts so clearing one channel
            // (e.g. IMDb) never wipes shared commerce/SSO hosts (e.g. amazon.com for Kindle/Prime Video).
            let channelHosts = Set(
                descriptor.primaryLinkHosts
                    .compactMap { WebChannelNavigationPolicy.normalizeHostPattern($0) }
            )
            let records = await withCheckedContinuation { (continuation: CheckedContinuation<[WKWebsiteDataRecord], Never>) in
                store.fetchDataRecords(ofTypes: allTypes) { fetched in
                    continuation.resume(returning: fetched)
                }
            }
            let matching = records.filter { record in
                let display = record.displayName.lowercased()
                return channelHosts.contains { pattern in
                    WebChannelNavigationPolicy.hostMatches(host: display, pattern: pattern)
                }
            }
            if !matching.isEmpty {
                await withCheckedContinuation { continuation in
                    store.removeData(ofTypes: allTypes, for: matching) {
                        continuation.resume()
                    }
                }
            }
        } else {
            await withCheckedContinuation { continuation in
                store.removeData(ofTypes: allTypes, modifiedSince: .distantPast) {
                    continuation.resume()
                }
            }
        }
        routeCoverCache.clear(channelID: descriptor.id)
        pendingLaunchURLByID.removeValue(forKey: descriptor.id)
        onClearChannelExternalState?(descriptor.id)
        let sessionState = state(for: descriptor)
        sessionState.lastError = nil
        sessionState.lastBlockedHost = nil
        sessionState.lastBlockedURL = nil
        sessionState.nowPlayingTitle = nil
        sessionState.nowPlayingArtist = nil
        sessionState.nowPlayingArtworkURL = nil
        sessionState.mediaCurrentTime = 0
        sessionState.mediaDuration = 0
        sessionState.mediaIdentity = nil
        sessionState.savedScrollY = nil
        sessionState.pendingRestoreScrollY = nil
        showTransientNotice(ScenaLocalized.webChannelClearedSession(descriptor.name), for: descriptor.id)
        goHome(for: descriptor)
    }

    public func resetSharedDefaultProfile() async {
        let store = WKWebsiteDataStore(forIdentifier: WebChannelDescriptor.sharedDefaultDataStoreID)
        let allTypes = WKWebsiteDataStore.allWebsiteDataTypes()
        await withCheckedContinuation { continuation in
            store.removeData(ofTypes: allTypes, modifiedSince: .distantPast) {
                continuation.resume()
            }
        }
        for (id, desc) in descriptorsByID where effectiveDataStoreID(for: desc) == WebChannelDescriptor.sharedDefaultDataStoreID {
            closeAuthPopups(for: id)
            routeCoverCache.clear(channelID: id)
            pendingLaunchURLByID.removeValue(forKey: id)
            onClearChannelExternalState?(id)
            if let st = statesByID[id] {
                st.nowPlayingTitle = nil
                st.nowPlayingArtist = nil
                st.nowPlayingArtworkURL = nil
                st.mediaCurrentTime = 0
                st.mediaDuration = 0
                st.mediaIdentity = nil
                st.savedScrollY = nil
                st.pendingRestoreScrollY = nil
            }
            if sessionsByID[id] != nil {
                goHome(for: desc)
            }
        }
    }

    public func hasLegacyPerChannelDataStores(
        knownIsolatedIDs: Set<UUID> = [],
        websiteDataStoreDirectoryURL: URL? = nil
    ) async -> Bool {
        let reserved: Set<UUID> = Set([
            WebChannelDescriptor.sharedDefaultDataStoreID,
            WebChannelDescriptor.sharedSecretDataStoreID
        ]).union(knownIsolatedIDs)
        let storeDirs: [URL]
        if let explicit = websiteDataStoreDirectoryURL {
            storeDirs = [explicit]
        } else {
            guard let libraryURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else {
                return false
            }
            var bundleIDs: [String] = []
            if let bid = Bundle.main.bundleIdentifier, !bid.isEmpty {
                bundleIDs.append(bid)
            }
            let webKitRoot = libraryURL.appendingPathComponent("WebKit", isDirectory: true)
            storeDirs = bundleIDs.map {
                webKitRoot.appendingPathComponent($0, isDirectory: true)
                    .appendingPathComponent("WebsiteDataStore", isDirectory: true)
            }
        }
        // Inspect WebKit UUID folders directly on disk rather than calling
        // WKWebsiteDataStore.fetchAllDataStoreIdentifiers, which SIGSEGVs on macOS 26/27
        // if invoked before WebKit's main RunLoop has been initialized (e.g. launching directly to Settings).
        return await Task.detached(priority: .utility) {
            let fm = FileManager.default
            for dir in storeDirs {
                guard let entries = try? fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                ) else {
                    continue
                }
                for entry in entries {
                    guard let uuid = UUID(uuidString: entry.lastPathComponent),
                          !reserved.contains(uuid) else {
                        continue
                    }
                    return true
                }
            }
            return false
        }.value
    }

    public func clearError(for channelID: String) {
        statesByID[channelID]?.lastError = nil
        statesByID[channelID]?.lastBlockedHost = nil
        statesByID[channelID]?.lastBlockedURL = nil
    }

    /// Pauses any playing web media and tears down the live `WKWebView` without erasing persistent cookies.
    public func releaseSession(for channelID: String) {
        statusClearTasks[channelID]?.cancel()
        statusClearTasks.removeValue(forKey: channelID)
        darkThemeCookieTasks[channelID]?.cancel()
        darkThemeCookieTasks.removeValue(forKey: channelID)
        delayedHistoryReprobeTasks.removeValue(forKey: channelID)?.cancel()
        reprobedURLByChannel.removeValue(forKey: channelID)
        delayedMediaIdentityReprobeTasks.removeValue(forKey: channelID)?.cancel()
        mediaIdentityReprobeStateByChannel.removeValue(forKey: channelID)
        inFlightProbeTasks.removeValue(forKey: channelID)?.task.cancel()
        lastHistoryProbeByChannel.removeValue(forKey: channelID)
        mutedChannelIDs.remove(channelID)
        silentPlaybackChannelIDs.remove(channelID)
        pipOrExternalPlaybackChannelIDs.remove(channelID)
        if playingChannelIDs.contains(channelID) {
            var remaining = playingChannelIDs
            remaining.remove(channelID)
            setPlayingChannelIDs(remaining)
        }
        guard let session = sessionsByID.removeValue(forKey: channelID) else { return }
        closeAuthPopups(for: channelID)
        session.observations.forEach { $0.invalidate() }
        session.observations.removeAll()
        session.webView.pauseAllMediaPlayback()
        session.webView.evaluateJavaScript(Self.pauseAllMediaJS, completionHandler: nil)
        session.webView.configuration.userContentController.removeScriptMessageHandler(
            forName: Self.mediaScriptMessageName
        )
        session.webView.stopLoading()
        session.webView.navigationDelegate = nil
        session.webView.uiDelegate = nil
        session.webView.removeFromSuperview()
        session.state.isLoading = false
        session.state.hasCommittedNavigation = false
        session.state.estimatedProgress = 0
        session.state.canGoBack = false
        session.state.canGoForward = false
        if sessionsByID.isEmpty {
            stopPlaybackPolling()
            stopIdleEvictionLoop()
        } else {
            reconcilePlaybackPolling()
        }
    }

    public func releaseAllSessions() {
        activeChannelID = nil
        for id in Array(sessionsByID.keys) {
            releaseSession(for: id)
        }
        stopPlaybackPolling()
        stopIdleEvictionLoop()
    }

    private func ensureIdleEvictionLoop() {
        guard idleEvictionTask == nil, !sessionsByID.isEmpty else { return }
        let checkInterval = idleEvictionCheckInterval
        idleEvictionTask = Task { @MainActor [weak self] in
            defer { self?.idleEvictionTask = nil }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: checkInterval)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                if self.sessionsByID.isEmpty { return }
                _ = self.evictIdleSessions()
            }
        }
    }

    private func stopIdleEvictionLoop() {
        idleEvictionTask?.cancel()
        idleEvictionTask = nil
    }

    @discardableResult
    public func evictIdleSessions(
        olderThan maxIdleSeconds: TimeInterval = WebChannelSessionPool.idleSessionEvictionSeconds,
        now: Date = Date()
    ) -> Int {
        let victims = sessionsByID.compactMap { id, session -> (String, CachedWebChannelSession)? in
            guard id != activeChannelID,
                  !playingChannelIDs.contains(id),
                  (authPopupIDsByChannel[id]?.isEmpty ?? true),
                  now.timeIntervalSince(session.lastActivatedAt) >= maxIdleSeconds else {
                return nil
            }
            return (id, session)
        }
        for (id, victim) in victims {
            let liveURL = victim.webView.url.flatMap { $0.absoluteString == "about:blank" ? nil : $0 }
            if let snapshotURL = liveURL ?? victim.state.currentURL {
                victim.state.currentURL = snapshotURL
                pendingLaunchURLByID[id] = snapshotURL
            }
            if let y = victim.state.savedScrollY, y > 0 {
                victim.state.pendingRestoreScrollY = y
            }
            webChannelLogger.info("Idle-evicting inactive web channel \(id, privacy: .public)")
            releaseSession(for: id)
        }
        return victims.count
    }

    private func currentEffectivePollInterval() -> Duration {
        if playingChannelIDs.isEmpty && Date().timeIntervalSince(lastInteractionAt) > Self.idlePollBackoffThresholdSeconds {
            return max(playbackPollInterval, Self.idlePollBackoffInterval)
        }
        return playbackPollInterval
    }

    private func reconcilePlaybackPolling(restartIfRunning: Bool = false) {
        if sessionsByID.isEmpty || isPollingSuspended {
            playbackPollTask?.cancel()
            playbackPollTask = nil
            playbackPollToken = nil
            if sessionsByID.isEmpty {
                setPlayingChannelIDs([])
            }
            return
        }
        if restartIfRunning && playbackPollTask != nil {
            playbackPollTask?.cancel()
            playbackPollTask = nil
            playbackPollToken = nil
        }
        ensurePlaybackPolling()
    }

    private func ensurePlaybackPolling() {
        guard playbackPollTask == nil, !sessionsByID.isEmpty, !isPollingSuspended else { return }
        let token = UUID()
        playbackPollToken = token
        playbackPollTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.playbackPollToken == token {
                    self.playbackPollTask = nil
                    self.playbackPollToken = nil
                }
            }
            while !Task.isCancelled {
                guard let self else { return }
                let interval = self.currentEffectivePollInterval()
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                guard !Task.isCancelled, !self.isPollingSuspended else { return }
                if self.sessionsByID.isEmpty {
                    self.setPlayingChannelIDs([])
                    return
                }
                let nextPlaying = await self.pollPlayingChannelIDsOnce()
                guard !Task.isCancelled else { return }
                let stillLive = nextPlaying.filter { self.sessionsByID[$0] != nil }
                var allowedPlaying = Set<String>()
                var hiddenVideosToPause: [(String, CachedWebChannelSession)] = []
                for channelID in stillLive {
                    guard let session = self.sessionsByID[channelID] else { continue }
                    let isHiddenVideo = channelID != self.activeChannelID
                        && !Self.isAudioPlaybackChannel(session.descriptor)
                        && !self.pipOrExternalPlaybackChannelIDs.contains(channelID)
                    if isHiddenVideo {
                        hiddenVideosToPause.append((channelID, session))
                    } else {
                        allowedPlaying.insert(channelID)
                    }
                }
                if self.sessionsByID.isEmpty {
                    self.setPlayingChannelIDs([])
                    return
                }
                if !allowedPlaying.isEmpty {
                    self.lastInteractionAt = Date()
                }
                self.setPlayingChannelIDs(allowedPlaying, allowFocusWhenNoActiveChannel: false)
                for (channelID, session) in hiddenVideosToPause {
                    self.pauseHiddenVideoChannelIfNotPiPOrExternal(channelID, session: session)
                }
            }
        }
    }

    func pollAnyChannelPlayingOnce() async -> Bool {
        !(await pollPlayingChannelIDsOnce()).isEmpty
    }

    func pollPlayingChannelIDsOnce() async -> Set<String> {
        let entries = sessionsByID.map { ($0.key, $0.value.webView) }
        guard !entries.isEmpty, !Task.isCancelled else { return [] }
        let expectedByID = Dictionary(uniqueKeysWithValues: entries.map { ($0.0, ObjectIdentifier($0.1)) })
        let revisions = sessionsByID.mapValues(\.playbackRevision)
        let timeout = playbackProbeTimeout
        let probe = playbackStateProbe

        final class ProbeTaskList: @unchecked Sendable {
            private let lock = NSLock()
            private var tasks: [Task<WKMediaPlaybackState?, Never>] = []
            private var cancelled = false

            func add(_ task: Task<WKMediaPlaybackState?, Never>) {
                lock.lock()
                if cancelled {
                    lock.unlock()
                    task.cancel()
                    return
                }
                tasks.append(task)
                lock.unlock()
            }

            func cancelAll() {
                lock.lock()
                cancelled = true
                let snapshot = tasks
                lock.unlock()
                for task in snapshot {
                    task.cancel()
                }
            }
        }

        let taskList = ProbeTaskList()
        var active = Set<String>()
        await withTaskCancellationHandler {
            var tasks: [(String, Task<WKMediaPlaybackState?, Never>)] = []
            tasks.reserveCapacity(entries.count)
            for (channelID, webView) in entries {
                let task: Task<WKMediaPlaybackState?, Never> = Task { @MainActor [weak self] in
                    guard let self, !Task.isCancelled else { return nil }
                    return await self.probePlaybackStateWithTimeout(
                        channelID: channelID,
                        webView: webView,
                        timeout: timeout,
                        probe: probe
                    )
                }
                taskList.add(task)
                tasks.append((channelID, task))
            }

            for (channelID, task) in tasks {
                guard !Task.isCancelled else {
                    taskList.cancelAll()
                    return
                }
                let state = await task.value
                guard !Task.isCancelled else {
                    taskList.cancelAll()
                    return
                }
                if state == .playing,
                   let currentWebView = sessionsByID[channelID]?.webView,
                   ObjectIdentifier(currentWebView) == expectedByID[channelID] {
                    active.insert(channelID)
                }
            }
            beforeFinalPollFilterForTesting?()
            let activityProbe = mediaActivityProbe
            for channelID in active {
                guard !Task.isCancelled else {
                    active.removeAll()
                    return
                }
                if let webView = sessionsByID[channelID]?.webView,
                   ObjectIdentifier(webView) == expectedByID[channelID] {
                    if let live = await activityProbe(webView),
                       let session = sessionsByID[channelID], session.webView === webView,
                       session.playbackRevision == revisions[channelID] {
                        // A main-frame probe cannot inspect cross-origin child players.
                        session.playingFrames["main"] = live.playing ? live : nil
                        if session.playingFrames.isEmpty {
                            active.remove(channelID)
                            continue
                        }
                        syncFrameActivity(session, for: channelID)
                    }
                    await probeWatchHistoryIfNeeded(channelID: channelID, webView: webView)
                }
            }
        } onCancel: {
            taskList.cancelAll()
        }
        guard !Task.isCancelled else { return [] }
        // Never let a slow poll undo a newer play, pause, or navigation.
        return Set(sessionsByID.compactMap { id, session in
            guard ObjectIdentifier(session.webView) == expectedByID[id],
                  session.playbackRevision == revisions[id] else {
                return playingChannelIDs.contains(id) ? id : nil
            }
            return active.contains(id) ? id : nil
        })
    }

    private func probePlaybackStateWithTimeout(
        channelID: String,
        webView: WKWebView,
        timeout: Duration,
        probe: @escaping @MainActor (WKWebView) async -> WKMediaPlaybackState
    ) async -> WKMediaPlaybackState? {
        guard !Task.isCancelled, inFlightProbeTasks[channelID] == nil else { return nil }
        let token = UUID()
        return await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (WKMediaPlaybackState?) -> Void = { value in
                let shouldResume = resumed.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if shouldResume {
                    continuation.resume(returning: value)
                }
            }
            var timeoutTask: Task<Void, Never>?
            let innerTask = Task { @MainActor [weak self] in
                guard !Task.isCancelled else {
                    timeoutTask?.cancel()
                    self?.clearInFlightProbe(channelID: channelID, token: token)
                    finish(nil)
                    return
                }
                let state = await probe(webView)
                timeoutTask?.cancel()
                self?.clearInFlightProbe(channelID: channelID, token: token)
                guard !Task.isCancelled else {
                    finish(nil)
                    return
                }
                finish(state)
            }
            inFlightProbeTasks[channelID] = (token: token, task: innerTask)
            timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                finish(nil)
                innerTask.cancel()
                await MainActor.run { [weak self] in
                    self?.clearInFlightProbe(channelID: channelID, token: token)
                }
            }
        }
    }

    private func clearInFlightProbe(channelID: String, token: UUID) {
        if inFlightProbeTasks[channelID]?.token == token {
            inFlightProbeTasks.removeValue(forKey: channelID)
        }
    }

    func recordCarriedCover(for channelID: String, url: URL, artworkURL: String, title: String?, strategy: String) {
        routeCoverCache.record(
            channelID: channelID,
            routeKey: Self.routeCoverKey(for: url),
            artworkURL: artworkURL,
            title: title,
            strategy: strategy
        )
    }

    func resolveCarriedCover(
        for channelID: String,
        url: URL,
        extractedArtwork: String?,
        extractedStrategy: String?
    ) -> (artworkURL: String?, strategy: String?) {
        if let extractedArtwork, !extractedArtwork.isEmpty {
            return (extractedArtwork, extractedStrategy)
        }
        guard let carried = routeCoverCache.lookup(channelID: channelID, routeKey: Self.routeCoverKey(for: url)) else {
            return (nil, nil)
        }
        return (carried.artworkURL, carried.strategy)
    }

    static func watchHistoryMetadataJS(
        channelName: String,
        config: WebChannelRecentlyEnjoyedConfig = WebChannelRecentlyEnjoyedConfig.defaultConfig(for: .custom)
    ) -> String {
        func jsonLiteral<T: Encodable>(_ value: T, fallback: String) -> String {
            guard let data = try? JSONEncoder().encode(value),
                  let literal = String(data: data, encoding: .utf8) else {
                return fallback
            }
            return literal
        }
        let encodedChannel = jsonLiteral(channelName, fallback: "\"\"")
        let encodedStrategies = jsonLiteral(config.coverStrategies.map(\.rawValue), fallback: "[]")
        let encodedTitleSelectors = jsonLiteral(config.domSelectors.title, fallback: "[]")
        let encodedSubtitleSelectors = jsonLiteral(config.domSelectors.subtitle, fallback: "[]")
        let encodedCoverSelectors = jsonLiteral(config.domSelectors.coverImage, fallback: "[]")
        let allowVideoPoster = !config.mediaKind.isAudioOrBook
        let allowGenericImgFallback = config.allowsGenericImageFallback
        return """
        (() => {
            const channelName = \(encodedChannel);
            const coverStrategies = \(encodedStrategies);
            const titleSelectors = \(encodedTitleSelectors);
            const subtitleSelectors = \(encodedSubtitleSelectors);
            const coverSelectors = \(encodedCoverSelectors);
            const allowVideoPoster = \(allowVideoPoster ? "true" : "false");
            const allowGenericImgFallback = \(allowGenericImgFallback ? "true" : "false");
            const norm = s => (typeof s === 'string' ? s.replace(/\\s+/g, ' ').trim() : '');
            const lowerChannel = norm(channelName).toLowerCase();
            const isUseful = s => {
                const v = norm(s);
                return v.length > 0 && v.toLowerCase() !== lowerChannel;
            };
            const isVisible = el => {
                if (!el) return false;
                try {
                    if (el.offsetParent === null && (!el.getClientRects || el.getClientRects().length === 0)) {
                        return false;
                    }
                    const r = el.getBoundingClientRect();
                    return r && r.width > 0 && r.height > 0;
                } catch (e) { return false; }
            };
            const toHTTPS = raw => {
                const s = norm(raw);
                if (!s) return '';
                try {
                    const resolved = new URL(s, location.href).href;
                    return resolved.startsWith('https://') ? resolved.slice(0, 1024) : '';
                } catch (e) { return ''; }
            };
            const parseArtArea = sizes => {
                const s = norm(sizes).toLowerCase();
                if (!s) return 0;
                let best = 0;
                for (const part of s.split(/\\s+/)) {
                    const m = part.match(/^(\\d+)x(\\d+)$/);
                    if (m) {
                        const area = parseInt(m[1], 10) * parseInt(m[2], 10);
                        if (area > best) best = area;
                    }
                }
                return best;
            };
            const extractJSONLDImage = () => {
                try {
                    const scripts = document.querySelectorAll('script[type="application/ld+json"]');
                    const fromNode = node => {
                        if (!node) return '';
                        if (typeof node === 'string') return toHTTPS(node);
                        if (Array.isArray(node)) {
                            for (const item of node) {
                                const hit = fromNode(item);
                                if (hit) return hit;
                            }
                            return '';
                        }
                        if (typeof node === 'object') {
                            for (const key of ['image', 'thumbnailUrl', 'coverImage', 'url']) {
                                if (key === 'url' && typeof node['@type'] === 'string' && !/image/i.test(node['@type'])) continue;
                                const hit = fromNode(node[key]);
                                if (hit) return hit;
                            }
                        }
                        return '';
                    };
                    for (let i = 0; i < Math.min(scripts.length, 8); i++) {
                        const txt = (scripts[i].textContent || '').trim();
                        if (!txt || txt.length > 32768) continue;
                        try {
                            const parsed = JSON.parse(txt);
                            const hit = fromNode(parsed);
                            if (hit) return hit;
                            if (parsed && Array.isArray(parsed['@graph'])) {
                                const gHit = fromNode(parsed['@graph']);
                                if (gHit) return gHit;
                            }
                        } catch (e) {}
                    }
                } catch (e) {}
                return '';
            };

            let title = '';
            let subtitleParts = [];
            let mediaSessionArtwork = '';
            const ms = navigator.mediaSession;
            const meta = ms && ms.metadata;
            if (meta) {
                if (isUseful(meta.title)) title = norm(meta.title).slice(0, 256);
                if (isUseful(meta.artist)) subtitleParts.push(norm(meta.artist).slice(0, 128));
                if (isUseful(meta.album)) {
                    const alb = norm(meta.album).slice(0, 128);
                    if (!subtitleParts.some(p => p.toLowerCase() === alb.toLowerCase())) {
                        subtitleParts.push(alb);
                    }
                }
                if (Array.isArray(meta.artwork) && meta.artwork.length > 0) {
                    let bestArea = -1;
                    for (const item of meta.artwork) {
                        const src = item && toHTTPS(item.src);
                        if (!src) continue;
                        const area = parseArtArea(item.sizes);
                        if (area >= bestArea) {
                            bestArea = area;
                            mediaSessionArtwork = src;
                        }
                    }
                }
            }

            if (!title) {
                for (const sel of titleSelectors) {
                    try {
                        const el = document.querySelector(sel);
                        if (el && isVisible(el) && isUseful(el.textContent)) {
                            title = norm(el.textContent).slice(0, 256);
                            break;
                        }
                    } catch (e) {}
                }
            }
            if (!title) {
                const ogTitle = document.querySelector('meta[property="og:title"]');
                const twTitle = document.querySelector('meta[name="twitter:title"]');
                const metaTitle = (ogTitle && ogTitle.content) || (twTitle && twTitle.content) || '';
                if (isUseful(metaTitle)) title = norm(metaTitle).slice(0, 256);
            }
            if (!title) {
                try {
                    const h1s = document.querySelectorAll('h1');
                    for (let i = 0; i < Math.min(h1s.length, 12); i++) {
                        if (isVisible(h1s[i]) && isUseful(h1s[i].textContent)) {
                            title = norm(h1s[i].textContent).slice(0, 256);
                            break;
                        }
                    }
                } catch (e) {}
            }
            if (!title) title = norm(document.title).slice(0, 256);

            if (subtitleSelectors.length > 0) {
                const epParts = [];
                for (const sel of subtitleSelectors) {
                    try {
                        const nodes = document.querySelectorAll(sel);
                        for (let i = 0; i < Math.min(nodes.length, 6); i++) {
                            const t = norm(nodes[i].textContent);
                            if (isUseful(t) && !epParts.some(p => p.toLowerCase() === t.toLowerCase())) {
                                epParts.push(t.slice(0, 128));
                            }
                        }
                    } catch (e) {}
                }
                if (epParts.length > 0) {
                    subtitleParts = epParts.concat(subtitleParts.filter(p => !epParts.some(e => e.toLowerCase() === p.toLowerCase())));
                }
            }

            let videoRect = null;
            let bestVideo = null;
            let bestVideoArea = 0;
            try {
                const videos = Array.from(document.querySelectorAll('video'));
                const playingVideos = videos.filter(v => !v.paused && !v.ended);
                const pool = playingVideos.length > 0 ? playingVideos : videos;
                for (const v of pool) {
                    const r = v.getBoundingClientRect();
                    const area = Math.max(0, r.width) * Math.max(0, r.height);
                    if (r.width >= 200 && r.height >= 120 && r.right > 0 && r.bottom > 0 && r.left < window.innerWidth && r.top < window.innerHeight && area > bestVideoArea) {
                        bestVideoArea = area;
                        bestVideo = v;
                        videoRect = { x: r.left, y: r.top, width: r.width, height: r.height };
                    }
                }
            } catch (e) {}

            let artwork = '';
            let artworkStrategy = '';
            const setArtwork = (candidate, strategy) => {
                if (!artwork && candidate) {
                    artwork = candidate;
                    artworkStrategy = strategy;
                }
            };

            for (const strat of coverStrategies) {
                if (artwork) break;
                if (strat === 'mediaSession') {
                    setArtwork(mediaSessionArtwork, 'media_session');
                } else if (strat === 'jsonLD') {
                    setArtwork(extractJSONLDImage(), 'json_ld');
                } else if (strat === 'ogImage') {
                    const ogImg = document.querySelector('meta[property="og:image"]');
                    const twImg = document.querySelector('meta[name="twitter:image"]');
                    setArtwork(toHTTPS((ogImg && ogImg.content) || (twImg && twImg.content) || ''), 'og_image');
                } else if (strat === 'domSelector') {
                    for (const sel of coverSelectors) {
                        try {
                            const el = document.querySelector(sel);
                            if (!el) continue;
                            const raw = (el.currentSrc || el.src || (el.getAttribute && (el.getAttribute('data-src') || el.getAttribute('src'))) || '');
                            const candidate = toHTTPS(raw);
                            if (candidate) {
                                setArtwork(candidate, 'dom_selector');
                                break;
                            }
                        } catch (e) {}
                    }
                }
            }

            if (!artwork && allowVideoPoster && bestVideo && bestVideo.poster) {
                setArtwork(toHTTPS(bestVideo.poster), 'video_poster');
            }

            if (!artwork && allowGenericImgFallback) {
                try {
                    const imgs = document.images || [];
                    let bestArea = 0;
                    const limit = Math.min(imgs.length, 400);
                    for (let i = 0; i < limit; i++) {
                        const img = imgs[i];
                        if (!img.complete || img.naturalWidth < 240 || img.naturalHeight < 135) continue;
                        if (!isVisible(img)) continue;
                        const src = toHTTPS(img.currentSrc || img.src);
                        if (!src) continue;
                        const hint = ((img.alt || '') + ' ' + (img.className || '') + ' ' + src).toLowerCase();
                        if (hint.includes('logo') || hint.includes('avatar') || hint.includes('icon') || hint.includes('sprite')) continue;
                        const area = img.naturalWidth * img.naturalHeight;
                        if (area > bestArea) {
                            bestArea = area;
                            artwork = src;
                            artworkStrategy = 'dom_selector';
                        }
                    }
                } catch (e) {}
            }

            return JSON.stringify({
                title,
                subtitle: subtitleParts.join(' · ').slice(0, 160),
                href: location.href || "",
                artwork,
                artworkStrategy,
                videoRect
            });
        })();
        """
    }

    static func shouldRunDelayedHistoryReprobe(
        isChannelPlaying: Bool,
        descriptor: WebChannelDescriptor
    ) -> Bool {
        isChannelPlaying || shouldProbeWatchHistoryOnNavigation(for: descriptor)
    }

    static func shouldThrottleHistoryProbe(
        lastProbe: (url: String, timestamp: Date)?,
        keyURL: String,
        now: Date,
        force: Bool
    ) -> Bool {
        guard !force, let lastProbe, lastProbe.url == keyURL else { return false }
        return now.timeIntervalSince(lastProbe.timestamp) < 30.0
    }

    private func probeWatchHistoryIfNeeded(
        channelID: String,
        webView: WKWebView,
        force: Bool = false,
        isDelayedReprobe: Bool = false
    ) async {
        guard onWatchHistoryEvent != nil || onWatchHistorySnapshotRequest != nil,
              let session = sessionsByID[channelID],
              let currentURL = webView.url ?? session.state.currentURL,
              WebChannelWatchURLParser.matchesWatchURL(currentURL, descriptor: session.descriptor) else {
            return
        }
        let now = Date()
        let keyURL = currentURL.absoluteString
        if Self.shouldThrottleHistoryProbe(
            lastProbe: lastHistoryProbeByChannel[channelID],
            keyURL: keyURL,
            now: now,
            force: force
        ) {
            return
        }

        struct RawVideoRect: Decodable {
            let x: Double
            let y: Double
            let width: Double
            let height: Double
        }
        struct RawMetadata: Decodable {
            let title: String?
            let subtitle: String?
            let href: String?
            let artwork: String?
            let artworkStrategy: String?
            let videoRect: RawVideoRect?
        }

        let coverConfig = session.descriptor.resolvedRecentlyEnjoyed
        let js = Self.watchHistoryMetadataJS(channelName: session.descriptor.name, config: coverConfig)
        let timeout = playbackProbeTimeout
        let jsonString: String? = await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (String?) -> Void = { value in
                let shouldResume = resumed.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if shouldResume {
                    continuation.resume(returning: value)
                }
            }
            let timeoutTask = Task {
                try? await Task.sleep(for: timeout)
                finish(nil)
            }
            webView.evaluateJavaScript(js) { value, _ in
                timeoutTask.cancel()
                finish(value as? String)
            }
        }
        guard !Task.isCancelled,
              let jsonString,
              let data = jsonString.data(using: .utf8),
              let meta = try? JSONDecoder().decode(RawMetadata.self, from: data) else {
            return
        }
        let candidateURL = meta.href.flatMap { WebChannelNavigationPolicy.validatedHTTPSURL($0) } ?? currentURL
        let allowed = WebChannelNavigationPolicy.decide(
            url: candidateURL,
            descriptor: session.descriptor,
            activeRegionID: session.state.activeRegionID,
            isMainFrame: true
        )
        guard allowed == .allow else { return }

        var effectiveArtwork = meta.artwork.flatMap { $0.isEmpty ? nil : $0 }
        var effectiveStrategy = meta.artworkStrategy.flatMap { $0.isEmpty ? nil : $0 }
        if coverConfig.carryCoverAcrossRoutes {
            if let art = effectiveArtwork {
                recordCarriedCover(
                    for: channelID,
                    url: candidateURL,
                    artworkURL: art,
                    title: meta.title,
                    strategy: effectiveStrategy ?? "dom_selector"
                )
            } else {
                let carried = resolveCarriedCover(
                    for: channelID,
                    url: candidateURL,
                    extractedArtwork: nil,
                    extractedStrategy: nil
                )
                effectiveArtwork = carried.artworkURL
                effectiveStrategy = carried.strategy
            }
        }

        let videoRect: CGRect? = meta.videoRect.flatMap { r in
            guard r.x.isFinite, r.y.isFinite, r.width.isFinite, r.height.isFinite,
                  r.width >= 200, r.height >= 120 else {
                return nil
            }
            return CGRect(x: r.x, y: r.y, width: r.width, height: r.height)
        }
        if let parsed = WebChannelWatchURLParser.parse(
            url: candidateURL,
            pageTitle: meta.title ?? session.state.pageTitle,
            ogImageURL: effectiveArtwork,
            descriptor: session.descriptor,
            subtitle: meta.subtitle,
            artworkStrategy: effectiveStrategy
        ) {
            // Only arm the 30s throttle once artwork is captured or after the delayed retry finishes,
            // so a subsequent navigation/title update can pick up hydrated covers.
            if effectiveArtwork != nil || isDelayedReprobe {
                lastHistoryProbeByChannel[channelID] = (url: keyURL, timestamp: now)
            } else if lastHistoryProbeByChannel[channelID]?.url == keyURL {
                lastHistoryProbeByChannel.removeValue(forKey: channelID)
            }
            onWatchHistoryEvent?(parsed)
            onWatchHistorySnapshotRequest?(parsed, videoRect, webView)
            if !Self.shouldProbeWatchHistoryOnNavigation(for: session.descriptor) {
                await probeMediaIdentityIfNeeded(channelID: channelID, webView: webView)
            }
            // Schedule a single delayed re-probe (~2.8s) per watch URL so SPAs hydrate real titles & frames.
            if !isDelayedReprobe && reprobedURLByChannel[channelID] != keyURL {
                reprobedURLByChannel[channelID] = keyURL
                delayedHistoryReprobeTasks.removeValue(forKey: channelID)?.cancel()
                delayedHistoryReprobeTasks[channelID] = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(2800))
                    guard !Task.isCancelled,
                          let self,
                          let liveSession = self.sessionsByID[channelID],
                          Self.shouldRunDelayedHistoryReprobe(
                              isChannelPlaying: self.playingChannelIDs.contains(channelID),
                              descriptor: liveSession.descriptor
                          ),
                          (liveSession.webView.url ?? liveSession.state.currentURL)?.absoluteString == keyURL else {
                        return
                    }
                    await self.probeWatchHistoryIfNeeded(
                        channelID: channelID,
                        webView: liveSession.webView,
                        force: true,
                        isDelayedReprobe: true
                    )
                }
            }
        }
    }

    private func probeCarriedCoverIfNeeded(channelID: String, webView: WKWebView) async {
        guard let session = sessionsByID[channelID] else { return }
        let coverConfig = session.descriptor.resolvedRecentlyEnjoyed
        guard coverConfig.carryCoverAcrossRoutes,
              let currentURL = webView.url ?? session.state.currentURL else {
            return
        }
        struct RawCover: Decodable {
            let title: String?
            let artwork: String?
            let artworkStrategy: String?
        }
        let js = Self.watchHistoryMetadataJS(channelName: session.descriptor.name, config: coverConfig)
        let timeout = playbackProbeTimeout
        let jsonString: String? = await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (String?) -> Void = { value in
                let send = resumed.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if send { continuation.resume(returning: value) }
            }
            let timeoutTask = Task {
                try? await Task.sleep(for: timeout)
                finish(nil)
            }
            webView.evaluateJavaScript(js) { value, _ in
                timeoutTask.cancel()
                finish(value as? String)
            }
        }
        guard !Task.isCancelled,
              let jsonString,
              let data = jsonString.data(using: .utf8),
              let meta = try? JSONDecoder().decode(RawCover.self, from: data),
              let artwork = meta.artwork, !artwork.isEmpty else {
            return
        }
        recordCarriedCover(
            for: channelID,
            url: currentURL,
            artworkURL: artwork,
            title: meta.title,
            strategy: meta.artworkStrategy.flatMap { $0.isEmpty ? nil : $0 } ?? "dom_selector"
        )
    }

    static func shouldProbeWatchHistoryOnNavigation(for descriptor: WebChannelDescriptor) -> Bool {
        let config = descriptor.resolvedRecentlyEnjoyed
        return config.mediaKind == .book || config.carryCoverAcrossRoutes
    }

    func probeMediaIdentityIfNeeded(channelID: String, webView: WKWebView, isDelayedReprobe: Bool = false) async {
        guard let session = sessionsByID[channelID] else { return }
        if session.descriptor.resolvedCategory == .music || session.descriptor.resolvedCategory == .reading {
            delayedMediaIdentityReprobeTasks.removeValue(forKey: channelID)?.cancel()
            mediaIdentityReprobeStateByChannel.removeValue(forKey: channelID)
            if session.state.mediaIdentity != nil {
                session.state.mediaIdentity = nil
                onMediaIdentityChanged?(channelID, nil)
            }
            if Self.shouldProbeWatchHistoryOnNavigation(for: session.descriptor) {
                if let currentURL = webView.url ?? session.state.currentURL,
                   WebChannelWatchURLParser.matchesWatchURL(currentURL, descriptor: session.descriptor) {
                    await probeWatchHistoryIfNeeded(channelID: channelID, webView: webView)
                } else {
                    await probeCarriedCoverIfNeeded(channelID: channelID, webView: webView)
                }
            }
            return
        }
        guard let currentURL = webView.url ?? session.state.currentURL else { return }
        let urlKey = currentURL.absoluteString
        let isEligibleRoute = WebChannelMediaIdentityParser.isMediaDetailOrWatchRoute(
            url: currentURL,
            descriptor: session.descriptor
        )
        if !isEligibleRoute {
            delayedMediaIdentityReprobeTasks.removeValue(forKey: channelID)?.cancel()
            mediaIdentityReprobeStateByChannel.removeValue(forKey: channelID)
        } else if mediaIdentityReprobeStateByChannel[channelID]?.url != urlKey {
            delayedMediaIdentityReprobeTasks.removeValue(forKey: channelID)?.cancel()
            mediaIdentityReprobeStateByChannel.removeValue(forKey: channelID)
        }

        let probeKey = "\(urlKey)|\(session.state.pageTitle)"
        let now = Date()
        let urlMatchesExistingIdentity = session.state.mediaIdentity?.canonicalURL.absoluteString == urlKey
        if !isDelayedReprobe,
           session.state.mediaIdentity == nil || urlMatchesExistingIdentity,
           let last = session.lastMediaIdentityProbe,
           last.key == probeKey,
           now.timeIntervalSince(last.timestamp) < 2.0 {
            return
        }
        session.lastMediaIdentityProbe = (key: probeKey, timestamp: now)
        let js = WebChannelMediaIdentityJS.extractionScript()
        let timeout = playbackProbeTimeout
        let jsonString: String? = await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (String?) -> Void = { value in
                let send = resumed.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if send { continuation.resume(returning: value) }
            }
            let timeoutTask = Task {
                try? await Task.sleep(for: timeout)
                finish(nil)
            }
            webView.evaluateJavaScript(js) { value, _ in
                timeoutTask.cancel()
                finish(value as? String)
            }
        }
        guard !Task.isCancelled,
              let liveSession = sessionsByID[channelID],
              (liveSession.webView.url ?? liveSession.state.currentURL)?.absoluteString == urlKey else {
            return
        }
        guard let jsonString else {
            if !isEligibleRoute && liveSession.state.mediaIdentity != nil {
                liveSession.state.mediaIdentity = nil
                onMediaIdentityChanged?(channelID, nil)
            }
            return
        }
        let parsed = WebChannelMediaIdentityParser.parse(
            rawJSON: jsonString,
            descriptor: liveSession.descriptor,
            currentURL: currentURL
        )
        if liveSession.state.mediaIdentity != parsed {
            liveSession.state.mediaIdentity = parsed
            onMediaIdentityChanged?(channelID, parsed)
        }
        if parsed?.source == "json-ld" {
            delayedMediaIdentityReprobeTasks.removeValue(forKey: channelID)?.cancel()
        } else if isEligibleRoute,
                  delayedMediaIdentityReprobeTasks[channelID] == nil {
            let existing = mediaIdentityReprobeStateByChannel[channelID]
            let attempt = (existing?.url == urlKey) ? (existing?.attempt ?? 0) : 0
            if attempt < Self.mediaIdentityReprobeDelaysMs.count {
                let delayMs = Self.mediaIdentityReprobeDelaysMs[attempt]
                mediaIdentityReprobeStateByChannel[channelID] = (url: urlKey, attempt: attempt + 1)
                delayedMediaIdentityReprobeTasks[channelID] = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(delayMs))
                    guard !Task.isCancelled,
                          let self,
                          let activeSession = self.sessionsByID[channelID],
                          (activeSession.webView.url ?? activeSession.state.currentURL)?.absoluteString == urlKey else {
                        return
                    }
                    self.delayedMediaIdentityReprobeTasks.removeValue(forKey: channelID)
                    await self.probeMediaIdentityIfNeeded(
                        channelID: channelID,
                        webView: activeSession.webView,
                        isDelayedReprobe: true
                    )
                }
            }
        }
    }

    private func stopPlaybackPolling() {
        playbackPollTask?.cancel()
        playbackPollTask = nil
        playbackPollToken = nil
        setPlayingChannelIDs([])
    }

    func setPlayingChannelIDs(_ ids: Set<String>, allowFocusWhenNoActiveChannel: Bool = true) {
        let stopped = playingChannelIDs.subtracting(ids)
        for id in stopped {
            sessionsByID[id]?.playbackRevision &+= 1
            sessionsByID[id]?.playingFrames.removeAll()
            videoPlayingByChannel.removeValue(forKey: id)
        }
        silentPlaybackChannelIDs.formIntersection(ids)
        pipOrExternalPlaybackChannelIDs.formIntersection(ids)
        if playingChannelIDs != ids {
            playingChannelIDs = ids
        }
        let anyPlaying = !ids.isEmpty
        if isAnyChannelPlaying != anyPlaying {
            isAnyChannelPlaying = anyPlaying
        }
        recomputeAudiblePlayingChannels(
            notifyNewlyAudible: true,
            allowFocusWhenNoActiveChannel: allowFocusWhenNoActiveChannel
        )
        if !stopped.isEmpty && sessionsByID.count > maxLiveWebViews {
            evictSessionsToFit(targetMaxCount: maxLiveWebViews, excluding: activeChannelID)
        }
    }

    private func recomputeAudiblePlayingChannels(
        notifyNewlyAudible: Bool = true,
        allowFocusWhenNoActiveChannel: Bool = true
    ) {
        let previousAudible = audiblePlayingChannelIDs
        let audible = playingChannelIDs
            .subtracting(silentPlaybackChannelIDs)
            .subtracting(mutedChannelIDs)
        if audiblePlayingChannelIDs != audible {
            audiblePlayingChannelIDs = audible
        }
        let anyAudible = !audible.isEmpty
        if isAnyAudibleChannelPlaying != anyAudible {
            isAnyAudibleChannelPlaying = anyAudible
        }
        guard notifyNewlyAudible else { return }
        let newlyAudible = audible.subtracting(previousAudible)
        for channelID in newlyAudible.sorted() {
            // Never let a non-active background channel steal audio focus from the foreground channel.
            if let activeChannelID, channelID != activeChannelID {
                continue
            }
            // Never let a background poll report steal audio focus while Cinema/TubeWall is foreground.
            if activeChannelID == nil && !allowFocusWhenNoActiveChannel {
                continue
            }
            onChannelStartedPlaying?(channelID)
        }
    }

    private func resolvedRegionID(for descriptor: WebChannelDescriptor) -> String? {
        let saved = preferencesStore.preference(for: descriptor.id).regionID
        return descriptor.activeRegion(selectedID: saved)?.id
    }

    public func authPopup(id: UUID) -> WebChannelAuthPopup? {
        authPopupsByID[id]
    }

    public var activeAuthPopupCount: Int {
        authPopupsByID.count
    }

    public func closeAuthPopup(id: UUID) {
        guard let popup = authPopupsByID.removeValue(forKey: id) else { return }
        authPopupIDsByChannel[popup.channelID]?.remove(id)
        if authPopupIDsByChannel[popup.channelID]?.isEmpty == true {
            authPopupIDsByChannel.removeValue(forKey: popup.channelID)
        }
        popup.closeAndCleanup()
        if sessionsByID.count > maxLiveWebViews {
            evictSessionsToFit(targetMaxCount: maxLiveWebViews, excluding: activeChannelID)
        }
    }

    private func closeAuthPopups(for channelID: String) {
        guard let ids = authPopupIDsByChannel.removeValue(forKey: channelID) else { return }
        for id in ids {
            authPopupsByID.removeValue(forKey: id)?.closeAndCleanup()
        }
        if sessionsByID.count > maxLiveWebViews {
            evictSessionsToFit(targetMaxCount: maxLiveWebViews, excluding: activeChannelID)
        }
    }

    private func createAuthPopup(
        configuration: WKWebViewConfiguration,
        descriptor: WebChannelDescriptor,
        activeRegionID: String?,
        parentUserAgent: String? = nil
    ) -> WKWebView {
        let popupID = UUID()
        let controller = WebChannelAuthPopupController(
            configuration: configuration,
            descriptor: descriptor,
            activeRegionID: activeRegionID,
            parentUserAgent: parentUserAgent ?? explicitUserAgentOverride(for: descriptor),
            extraAllowedHostsProvider: { [weak self] channelID in
                self?.preferencesStore.extraAllowedHosts(for: channelID) ?? []
            },
            onNotice: { [weak self] msg in
                self?.showTransientNotice(msg, for: descriptor.id)
            },
            onCreateNestedPopup: { [weak self] nestedConfig, desc, regionID, ua in
                self?.createAuthPopup(
                    configuration: nestedConfig,
                    descriptor: desc,
                    activeRegionID: regionID,
                    parentUserAgent: ua
                )
            }
        ) { [weak self] in
            self?.closeAuthPopup(id: popupID)
        }
        let popup = WebChannelAuthPopup(
            id: popupID,
            channelID: descriptor.id,
            title: ScenaLocalized.webChannelSignInTitle(descriptor.name),
            controller: controller
        )
        authPopupsByID[popupID] = popup
        authPopupIDsByChannel[descriptor.id, default: []].insert(popupID)
        onOpenAuthPopupWindow?(popupID)
        return popup.webView
    }

    public func showNotice(_ message: String, for channelID: String) {
        showTransientNotice(message, for: channelID)
    }

    private func showTransientNotice(_ message: String, for channelID: String) {
        guard let state = statesByID[channelID] else { return }
        state.statusNotice = message
        statusClearTasks[channelID]?.cancel()
        statusClearTasks[channelID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.statesByID[channelID]?.statusNotice = nil
        }
    }

    private func attachObservers(to session: CachedWebChannelSession) {
        let webView = session.webView
        let state = session.state
        let channelID = session.descriptor.id

        session.observations = [
            webView.observe(\.url, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in
                    if state.currentURL != view.url {
                        state.currentURL = view.url
                        self?.delayedMediaIdentityReprobeTasks.removeValue(forKey: channelID)?.cancel()
                        self?.mediaIdentityReprobeStateByChannel.removeValue(forKey: channelID)
                        await self?.probeMediaIdentityIfNeeded(channelID: channelID, webView: view)
                    }
                }
            },
            webView.observe(\.title, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in
                    if let title = view.title,
                       !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       state.pageTitle != title {
                        state.pageTitle = title
                        await self?.probeMediaIdentityIfNeeded(channelID: channelID, webView: view)
                    }
                }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in
                    let wasLoading = state.isLoading
                    let isNowLoading = view.isLoading
                    if wasLoading != isNowLoading {
                        state.isLoading = isNowLoading
                        if wasLoading && !isNowLoading && state.mediaIdentity?.source != "json-ld" {
                            await self?.probeMediaIdentityIfNeeded(
                                channelID: channelID,
                                webView: view,
                                isDelayedReprobe: true
                            )
                        }
                    }
                }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { view, _ in
                Task { @MainActor in
                    let next = view.estimatedProgress
                    if next == 0 || next == 1 || abs(state.estimatedProgress - next) >= 0.01 {
                        if state.estimatedProgress != next {
                            state.estimatedProgress = next
                        }
                    }
                }
            },
            webView.observe(\.canGoBack, options: [.new]) { view, _ in
                Task { @MainActor in
                    if state.canGoBack != view.canGoBack {
                        state.canGoBack = view.canGoBack
                    }
                }
            },
            webView.observe(\.canGoForward, options: [.new]) { view, _ in
                Task { @MainActor in
                    if state.canGoForward != view.canGoForward {
                        state.canGoForward = view.canGoForward
                    }
                }
            }
        ]
    }

    static func customCSSInjectorScript(for data: Data) -> String {
        let base64 = data.base64EncodedString()
        return """
        (() => {
            try {
                const bytes = Uint8Array.from(atob("\(base64)"), c => c.charCodeAt(0));
                const css = new TextDecoder('utf-8').decode(bytes);
                const style = document.createElement('style');
                style.setAttribute('data-scena-channel', 'custom-css');
                style.textContent = css;
                (document.head || document.documentElement).appendChild(style);
            } catch (e) {}
        })();
        """
    }

    private func injectOptionalPluginAssets(
        descriptor: WebChannelDescriptor,
        pluginDirectoryURL: URL,
        into controller: WKUserContentController,
        state: WebChannelSessionState,
        reportErrors: Bool = true
    ) {
        if let scriptPath = descriptor.userScriptPath {
            do {
                let url = try WebChannelNavigationPolicy.validatedAssetURL(
                    relativePath: scriptPath,
                    pluginDirectoryURL: pluginDirectoryURL
                )
                let data = try Data(contentsOf: url)
                if data.count <= Self.maxInjectedAssetBytes,
                   let source = String(data: data, encoding: .utf8) {
                    let userScript = WKUserScript(
                        source: source,
                        injectionTime: .atDocumentEnd,
                        forMainFrameOnly: true
                    )
                    controller.addUserScript(userScript)
                }
            } catch {
                if reportErrors {
                    state.lastError = "Failed to load user script: \(error.localizedDescription)"
                }
            }
        }

        if let cssPath = descriptor.customCSSPath {
            do {
                let url = try WebChannelNavigationPolicy.validatedAssetURL(
                    relativePath: cssPath,
                    pluginDirectoryURL: pluginDirectoryURL
                )
                let data = try Data(contentsOf: url)
                if data.count <= Self.maxInjectedAssetBytes {
                    let cssInjector = Self.customCSSInjectorScript(for: data)
                    let userScript = WKUserScript(
                        source: cssInjector,
                        injectionTime: .atDocumentEnd,
                        forMainFrameOnly: true
                    )
                    controller.addUserScript(userScript)
                }
            } catch {
                if reportErrors {
                    state.lastError = "Failed to load custom CSS: \(error.localizedDescription)"
                }
            }
        }
    }
}

@MainActor
@Observable
public final class WebChannelAuthPopup: Identifiable {
    public let id: UUID
    public let channelID: String
    public let title: String
    public var isClosed: Bool = false
    fileprivate let controller: WebChannelAuthPopupController
    public var webView: WKWebView { controller.webView }

    fileprivate init(
        id: UUID,
        channelID: String,
        title: String,
        controller: WebChannelAuthPopupController
    ) {
        self.id = id
        self.channelID = channelID
        self.title = title
        self.controller = controller
    }

    fileprivate func closeAndCleanup() {
        guard !isClosed else { return }
        isClosed = true
        controller.closeAndCleanup()
    }
}

public struct WebChannelAuthPopupView: View {
    public let popup: WebChannelAuthPopup
    public let onClose: () -> Void
    @Environment(\.dismiss) private var dismiss

    public init(popup: WebChannelAuthPopup, onClose: @escaping () -> Void) {
        self.popup = popup
        self.onClose = onClose
    }

    public var body: some View {
        WebChannelPopupWebViewHost(webView: popup.webView)
            .frame(
                minWidth: ScenaTokens.Space.addChannelSheetWidth,
                idealWidth: ScenaTokens.Space.channelSettingsSheetWidth,
                minHeight: ScenaTokens.Space.channelSettingsSheetHeight,
                idealHeight: ScenaTokens.Space.settingsMinHeight
            )
            .navigationTitle(popup.title)
            .onChange(of: popup.isClosed) { _, closed in
                if closed {
                    dismiss()
                }
            }
            .onDisappear {
                onClose()
            }
    }
}

private struct WebChannelPopupWebViewHost: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: .zero)
        mount(into: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        mount(into: container)
    }

    static func dismantleNSView(_ container: NSView, coordinator: ()) {
        for subview in container.subviews {
            subview.removeFromSuperview()
        }
    }

    private func mount(into container: NSView) {
        guard webView.superview !== container else { return }
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.topAnchor.constraint(equalTo: container.topAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
    }
}

@MainActor
final class WebChannelAuthPopupController: NSObject, WKNavigationDelegate, WKUIDelegate {
    let descriptor: WebChannelDescriptor
    let activeRegionID: String?
    let extraAllowedHostsProvider: @MainActor (String) -> [String]
    let onNotice: (@MainActor (String) -> Void)?
    let onCreateNestedPopup: (@MainActor (WKWebViewConfiguration, WebChannelDescriptor, String?, String?) -> WKWebView?)?
    let webView: WKWebView
    private var onClose: (@MainActor () -> Void)?
    private var isClosed = false

    init(
        configuration: WKWebViewConfiguration,
        descriptor: WebChannelDescriptor,
        activeRegionID: String?,
        parentUserAgent: String? = nil,
        extraAllowedHostsProvider: @escaping @MainActor (String) -> [String],
        onNotice: (@MainActor (String) -> Void)? = nil,
        onCreateNestedPopup: (@MainActor (WKWebViewConfiguration, WebChannelDescriptor, String?, String?) -> WKWebView?)? = nil,
        onClose: @escaping @MainActor () -> Void
    ) {
        self.descriptor = descriptor
        self.activeRegionID = activeRegionID
        self.extraAllowedHostsProvider = extraAllowedHostsProvider
        self.onNotice = onNotice
        self.onCreateNestedPopup = onCreateNestedPopup
        self.onClose = onClose

        let popupWebView = WKWebView(frame: .zero, configuration: configuration)
        popupWebView.customUserAgent = parentUserAgent
        popupWebView.allowsBackForwardNavigationGestures = true
        self.webView = popupWebView

        super.init()
        popupWebView.navigationDelegate = self
        popupWebView.uiDelegate = self
    }

    func closeAndCleanup() {
        guard !isClosed else { return }
        isClosed = true
        let callback = onClose
        onClose = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
        callback?()
    }

    func webViewDidClose(_ webView: WKWebView) {
        closeAndCleanup()
    }

    private var isCurrentlyBlank: Bool {
        let raw = webView.url?.absoluteString.lowercased() ?? ""
        return raw.isEmpty || raw == "about:blank"
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let decision = WebChannelNavigationPolicy.decide(
            url: url,
            descriptor: descriptor,
            activeRegionID: activeRegionID,
            isMainFrame: isMainFrame,
            allowCommonAuthHosts: true,
            extraAllowedHosts: extraAllowedHostsProvider(descriptor.id)
        )
        switch decision {
        case .allow:
            decisionHandler(.allow)
        case .openExternally:
            if isMainFrame && navigationAction.navigationType == .linkActivated {
                NSWorkspace.shared.open(url)
                if isCurrentlyBlank {
                    closeAndCleanup()
                }
            } else if isMainFrame && isCurrentlyBlank {
                onNotice?(ScenaLocalized.webChannelPopupBlocked(url.host ?? url.absoluteString))
                closeAndCleanup()
            }
            decisionHandler(.cancel)
        case .block:
            if isMainFrame {
                onNotice?(ScenaLocalized.webChannelPopupBlocked(url.host ?? url.absoluteString))
                if isCurrentlyBlank {
                    closeAndCleanup()
                }
            }
            decisionHandler(.cancel)
        }
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url,
           WebChannelNavigationPolicy.isAuthPopupRequest(url: url, descriptor: descriptor) {
            return onCreateNestedPopup?(configuration, descriptor, activeRegionID, webView.customUserAgent)
        }
        if let url = navigationAction.request.url {
            let decision = WebChannelNavigationPolicy.decide(
                url: url,
                descriptor: descriptor,
                activeRegionID: activeRegionID,
                isMainFrame: true,
                allowCommonAuthHosts: true,
                extraAllowedHosts: extraAllowedHostsProvider(descriptor.id)
            )
            switch decision {
            case .allow:
                webView.load(navigationAction.request)
            case .openExternally:
                if navigationAction.navigationType == .linkActivated {
                    NSWorkspace.shared.open(url)
                }
            case .block:
                onNotice?(ScenaLocalized.webChannelPopupBlocked(url.host ?? url.absoluteString))
            }
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor () -> Void
    ) {
        guard let window = webView.window else {
            completionHandler()
            return
        }
        let alert = NSAlert()
        alert.messageText = descriptor.name
        alert.informativeText = message
        alert.addButton(withTitle: ScenaLocalized.panelOK)
        WebChannelCoordinator.presentAlertSheet(alert: alert, in: window) { _ in
            completionHandler()
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (Bool) -> Void
    ) {
        guard let window = webView.window else {
            completionHandler(false)
            return
        }
        let alert = NSAlert()
        alert.messageText = descriptor.name
        alert.informativeText = message
        alert.addButton(withTitle: ScenaLocalized.panelOK)
        alert.addButton(withTitle: ScenaLocalized.panelCancel)
        WebChannelCoordinator.presentAlertSheet(alert: alert, in: window) { response in
            completionHandler(response == .alertFirstButtonReturn)
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (String?) -> Void
    ) {
        guard let window = webView.window else {
            completionHandler(nil)
            return
        }
        let alert = NSAlert()
        alert.messageText = descriptor.name
        alert.informativeText = prompt
        alert.addButton(withTitle: ScenaLocalized.panelOK)
        alert.addButton(withTitle: ScenaLocalized.panelCancel)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = defaultText ?? ""
        alert.accessoryView = field
        alert.layout()
        alert.window.initialFirstResponder = field
        WebChannelCoordinator.presentAlertSheet(alert: alert, in: window) { response in
            completionHandler(response == .alertFirstButtonReturn ? field.stringValue : nil)
        }
    }
}

@MainActor
final class WebChannelCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
    static let maxWebContentCrashRetries = 2
    static let crashBudgetDecaySeconds: TimeInterval = 60
    private static let authLoginPathTokens = ["/login", "/signin", "/ap/signin", "/auth"]

    var descriptor: WebChannelDescriptor
    let state: WebChannelSessionState
    let extraAllowedHostsProvider: @MainActor (String) -> [String]
    let isVisibleProvider: @MainActor () -> Bool
    let isPlayingProvider: @MainActor () -> Bool
    let onNotice: @MainActor (String) -> Void
    let onDidCommit: (@MainActor (WKWebView) -> Void)?
    let onDidFinish: (@MainActor (WKWebView) -> Void)?
    let onRouteExternalURL: (@MainActor (_ url: URL, _ sourceChannelID: String) -> String?)?
    let onCreateAuthPopup: (@MainActor (WKWebViewConfiguration, WebChannelDescriptor, String?) -> WKWebView?)?
    private(set) var webContentCrashRecoveryCount: Int = 0
    private var lastHealthyLoadAt: Date?

    init(
        descriptor: WebChannelDescriptor,
        state: WebChannelSessionState,
        extraAllowedHostsProvider: @escaping @MainActor (String) -> [String] = { _ in [] },
        isVisibleProvider: @escaping @MainActor () -> Bool = { true },
        isPlayingProvider: @escaping @MainActor () -> Bool = { false },
        onNotice: @escaping @MainActor (String) -> Void,
        onDidCommit: (@MainActor (WKWebView) -> Void)? = nil,
        onDidFinish: (@MainActor (WKWebView) -> Void)? = nil,
        onRouteExternalURL: (@MainActor (_ url: URL, _ sourceChannelID: String) -> String?)? = nil,
        onCreateAuthPopup: (@MainActor (WKWebViewConfiguration, WebChannelDescriptor, String?) -> WKWebView?)? = nil
    ) {
        self.descriptor = descriptor
        self.state = state
        self.extraAllowedHostsProvider = extraAllowedHostsProvider
        self.isVisibleProvider = isVisibleProvider
        self.isPlayingProvider = isPlayingProvider
        self.onNotice = onNotice
        self.onDidCommit = onDidCommit
        self.onDidFinish = onDidFinish
        self.onRouteExternalURL = onRouteExternalURL
        self.onCreateAuthPopup = onCreateAuthPopup
    }

    func resetCrashRecoveryBudget() {
        webContentCrashRecoveryCount = 0
        state.webContentCrashCount = 0
    }

    func noteHealthyLoad(at date: Date = Date()) {
        lastHealthyLoadAt = date
    }

    static func isLikelyAuthLoginPage(url: URL?, statusCode: Int) -> Bool {
        guard statusCode == 401, let path = url?.path.lowercased() else {
            return false
        }
        return authLoginPathTokens.contains(where: { path.contains($0) })
    }

    func handleMainFrameHTTPResponse(statusCode: Int, url: URL?) {
        state.lastHTTPStatusCode = statusCode
        guard statusCode >= 400 else { return }
        guard !Self.isLikelyAuthLoginPage(url: url, statusCode: statusCode) else {
            webChannelLogger.info("Allowing auth response HTTP \(statusCode) for \(self.descriptor.id, privacy: .public) at \(url?.host ?? "unknown", privacy: .public)")
            return
        }
        let host = url?.host ?? descriptor.name
        let message = "\(descriptor.name) returned HTTP \(statusCode) from \(host). Click Reload to try again."
        webChannelLogger.error("Main-frame HTTP \(statusCode) for \(self.descriptor.id, privacy: .public) at \(host, privacy: .public)")
        state.lastError = message
    }

    @discardableResult
    func handleWebContentProcessTermination(now: Date = Date(), reload: () -> Void) -> Bool {
        if let healthyAt = lastHealthyLoadAt, now.timeIntervalSince(healthyAt) >= Self.crashBudgetDecaySeconds {
            resetCrashRecoveryBudget()
        }
        lastHealthyLoadAt = nil

        if !isVisibleProvider() && !isPlayingProvider() {
            webChannelLogger.info("Hidden WebContent process terminated for \(self.descriptor.id, privacy: .public); deferring reload until activation")
            state.isLoading = false
            state.needsReloadOnActivation = true
            return false
        }

        webContentCrashRecoveryCount += 1
        state.webContentCrashCount = webContentCrashRecoveryCount
        if webContentCrashRecoveryCount <= Self.maxWebContentCrashRetries {
            let attempt = webContentCrashRecoveryCount
            webChannelLogger.error("WebContent process terminated for \(self.descriptor.id, privacy: .public); auto-reloading \(attempt)/\(Self.maxWebContentCrashRetries)")
            state.isLoading = true
            state.lastError = nil
            onNotice("Reloading \(descriptor.name) after renderer restart (\(attempt)/\(Self.maxWebContentCrashRetries))…")
            reload()
            return true
        }
        webChannelLogger.error("WebContent process terminated repeatedly for \(self.descriptor.id, privacy: .public); halting auto-reload")
        state.isLoading = false
        state.lastError = "\(descriptor.name) stopped responding after repeated crashes. Click Reload to try again."
        return false
    }

    func handleNavigationDecision(
        _ decision: WebChannelNavigationDecision,
        url: URL,
        isMainFrame: Bool,
        navigationType: WKNavigationType
    ) -> WKNavigationActionPolicy {
        switch decision {
        case .allow:
            return .allow
        case .openExternally:
            if isMainFrame {
                if navigationType == .linkActivated {
                    if let routedName = onRouteExternalURL?(url, descriptor.id) {
                        onNotice(ScenaLocalized.webChannelOpenedIn(routedName))
                    } else {
                        NSWorkspace.shared.open(url)
                        onNotice(ScenaLocalized.webChannelOpenedExternalBrowser)
                    }
                } else {
                    let host = url.host ?? url.absoluteString
                    webChannelLogger.error("Blocked main-frame redirect for \(self.descriptor.id, privacy: .public) to \(host, privacy: .public)")
                    state.isLoading = false
                    state.lastBlockedHost = url.host
                    state.lastBlockedURL = url
                    state.lastError = ScenaLocalized.webChannelBlockedRedirect(host, channelName: descriptor.name)
                }
            }
            return .cancel
        case .block(let reason):
            if isMainFrame {
                webChannelLogger.error("Blocked main-frame navigation for \(self.descriptor.id, privacy: .public): \(reason, privacy: .public)")
                state.isLoading = false
                state.lastError = reason
            } else {
                webChannelLogger.warning("Blocked subframe navigation for \(self.descriptor.id, privacy: .public): \(reason, privacy: .public)")
            }
            return .cancel
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }

        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let decision = WebChannelNavigationPolicy.decide(
            url: url,
            descriptor: descriptor,
            activeRegionID: state.activeRegionID,
            isMainFrame: isMainFrame,
            extraAllowedHosts: extraAllowedHostsProvider(descriptor.id)
        )
        decisionHandler(
            handleNavigationDecision(
                decision,
                url: url,
                isMainFrame: isMainFrame,
                navigationType: navigationAction.navigationType
            )
        )
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
    ) {
        if navigationResponse.isForMainFrame,
           let httpResponse = navigationResponse.response as? HTTPURLResponse {
            handleMainFrameHTTPResponse(statusCode: httpResponse.statusCode, url: httpResponse.url)
        }
        decisionHandler(.allow)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        handleWebContentProcessTermination {
            webView.reload()
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        state.isLoading = true
        state.hasCommittedNavigation = false
        state.lastError = nil
        state.lastBlockedHost = nil
        state.lastBlockedURL = nil
        state.lastHTTPStatusCode = nil
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        state.hasCommittedNavigation = true
        state.nowPlayingTitle = nil
        state.nowPlayingArtist = nil
        state.nowPlayingArtworkURL = nil
        state.mediaCurrentTime = 0
        state.mediaDuration = 0
        onDidCommit?(webView)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        state.isLoading = false
        state.hasCommittedNavigation = true
        state.needsReloadOnActivation = false
        state.currentURL = webView.url
        if let title = webView.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            state.pageTitle = title
        }
        noteHealthyLoad()
        if let pendingY = state.pendingRestoreScrollY, pendingY > 0 {
            state.pendingRestoreScrollY = nil
            let targetY = Int(pendingY.rounded())
            webView.evaluateJavaScript("window.scrollTo(0, \(targetY));", completionHandler: nil)
        }
        onDidFinish?(webView)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleLoadError(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleLoadError(error)
    }

    private func handleLoadError(_ error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        // WebKit emits code 102 when a navigation policy delegate intentionally cancels a load.
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 {
            return
        }
        webChannelLogger.error("Load failed for \(self.descriptor.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
        state.isLoading = false
        state.lastError = error.localizedDescription
    }

    @discardableResult
    func handleCreateWebViewDecision(
        _ decision: WebChannelNavigationDecision,
        url: URL,
        navigationType: WKNavigationType,
        loadInPlace: () -> Void,
        openExternal: (URL) -> Void = { NSWorkspace.shared.open($0) },
        routeExternal: ((URL) -> String?)? = nil
    ) -> Bool {
        switch decision {
        case .allow:
            loadInPlace()
            return true
        case .openExternally:
            if navigationType == .linkActivated {
                if let routedName = routeExternal?(url) {
                    onNotice(ScenaLocalized.webChannelOpenedIn(routedName))
                    return true
                }
                openExternal(url)
                onNotice(ScenaLocalized.webChannelOpenedExternalBrowser)
                return true
            }
            let host = url.host ?? url.absoluteString
            webChannelLogger.error("Blocked popup navigation for \(self.descriptor.id, privacy: .public) to \(host, privacy: .public)")
            state.lastBlockedHost = url.host
            state.lastBlockedURL = url
            state.lastError = ScenaLocalized.webChannelBlockedPopup(host, channelName: descriptor.name)
            return false
        case .block(let reason):
            state.lastError = reason
            return false
        }
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let url = navigationAction.request.url else {
            return onCreateAuthPopup?(configuration, descriptor, state.activeRegionID)
        }
        if WebChannelNavigationPolicy.isAuthPopupRequest(url: url, descriptor: descriptor) {
            return onCreateAuthPopup?(configuration, descriptor, state.activeRegionID)
        }
        let decision = WebChannelNavigationPolicy.decide(
            url: url,
            descriptor: descriptor,
            activeRegionID: state.activeRegionID,
            isMainFrame: true,
            extraAllowedHosts: extraAllowedHostsProvider(descriptor.id)
        )
        handleCreateWebViewDecision(
            decision,
            url: url,
            navigationType: navigationAction.navigationType,
            loadInPlace: { webView.load(navigationAction.request) },
            routeExternal: { [weak self] targetURL in
                guard let self else { return nil }
                return self.onRouteExternalURL?(targetURL, self.descriptor.id)
            }
        )
        return nil
    }

    static func presentAlertSheet(
        alert: NSAlert,
        in window: NSWindow?,
        onResponse: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) {
        guard let window else {
            onResponse(.alertSecondButtonReturn)
            return
        }
        alert.beginSheetModal(for: window) { response in
            Task { @MainActor in
                onResponse(response)
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor () -> Void
    ) {
        guard let window = webView.window else {
            completionHandler()
            return
        }
        let alert = NSAlert()
        alert.messageText = descriptor.name
        alert.informativeText = message
        alert.addButton(withTitle: ScenaLocalized.panelOK)
        Self.presentAlertSheet(alert: alert, in: window) { _ in
            completionHandler()
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (Bool) -> Void
    ) {
        guard let window = webView.window else {
            completionHandler(false)
            return
        }
        let alert = NSAlert()
        alert.messageText = descriptor.name
        alert.informativeText = message
        alert.addButton(withTitle: ScenaLocalized.panelOK)
        alert.addButton(withTitle: ScenaLocalized.panelCancel)
        Self.presentAlertSheet(alert: alert, in: window) { response in
            completionHandler(response == .alertFirstButtonReturn)
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (String?) -> Void
    ) {
        guard let window = webView.window else {
            completionHandler(nil)
            return
        }
        let alert = NSAlert()
        alert.messageText = descriptor.name
        alert.informativeText = prompt
        alert.addButton(withTitle: ScenaLocalized.panelOK)
        alert.addButton(withTitle: ScenaLocalized.panelCancel)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = defaultText ?? ""
        alert.accessoryView = field
        alert.layout()
        alert.window.initialFirstResponder = field
        Self.presentAlertSheet(alert: alert, in: window) { response in
            if response == .alertFirstButtonReturn {
                completionHandler(field.stringValue)
            } else {
                completionHandler(nil)
            }
        }
    }
}

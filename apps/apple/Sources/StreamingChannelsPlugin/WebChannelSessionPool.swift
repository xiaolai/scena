import AppKit
import Foundation
import Observation
import os
import RatingsCore
import ScenaDesignSystem
import SwiftUI
import WebChannelCore
import WebKit

let webChannelLogger = Logger(subsystem: "com.scenaplayer.app", category: "WebChannel")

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
final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var pool: WebChannelSessionPool?
    let channelID: String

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
            isMainFrame: message.frameInfo.isMainFrame,
            frameInfo: message.frameInfo
        )
    }
}

struct KnownSubframeEntry<Frame> {
    let token: String?
    let urlKey: String
    let originKey: String
    let frameInfo: Frame
}

@MainActor
final class CachedWebChannelSession {
    var descriptor: WebChannelDescriptor
    var pluginDirectoryURL: URL?
    let effectiveDataStoreID: UUID
    let webView: WKWebView
    let coordinator: WebChannelCoordinator
    let state: WebChannelSessionState
    var observations: [NSKeyValueObservation] = []
    var knownSubframes: [KnownSubframeEntry<WKFrameInfo>] = []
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
    static let maxInjectedAssetBytes = 512 * 1024
    static let mediaScriptMessageName = "scenaMedia"
    static let preconnectCooldownSeconds: TimeInterval = 60

    public static var defaultMaxLiveWebViews: Int {
        maxLiveWebViews(forPhysicalMemoryBytes: ProcessInfo.processInfo.physicalMemory)
    }

    public static func maxLiveWebViews(forPhysicalMemoryBytes bytes: UInt64) -> Int {
        let gib = Double(bytes) / 1_073_741_824.0
        return gib <= 16.5 ? 3 : 4
    }

    /// Classifies audio-only vs video channels via Rust core `audio_session.classify_channel`.
    static func isAudioPlaybackChannel(_ descriptor: WebChannelDescriptor?) -> Bool {
        isAudioPlaybackChannel(channelID: descriptor?.id, descriptor: descriptor)
    }

    static func isAudioPlaybackChannel(channelID: String?, descriptor: WebChannelDescriptor?) -> Bool {
        let mappedMediaKind: String? = descriptor?.recentlyEnjoyed.flatMap { cfg -> String? in
            switch cfg.mediaKind {
            case .music: return "music"
            case .podcast: return "podcast"
            case .audiobook: return "audio"
            case .movieOrTV, .video: return "video"
            case .book: return nil
            }
        }
        let resolvedCategory: String?
        if let explicit = descriptor?.category {
            resolvedCategory = explicit
        } else if let descriptor, descriptor.resolvedCategory == .music {
            resolvedCategory = "music"
        } else {
            resolvedCategory = nil
        }
        let request = ScenaClassifyChannelRequest(
            channelId: descriptor?.id ?? channelID,
            slug: nil,
            title: descriptor?.name,
            mediaKind: mappedMediaKind,
            category: resolvedCategory,
            isAudioOnly: nil
        )
        if let bridge = ScenaCoreBridge.shared,
           let response = try? bridge.classifyAudioChannel(request) {
            return response.isAudioChannel
        }
        // Safe fallback only if Rust core library is unavailable.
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
    public internal(set) var activeChannelID: String?
    public internal(set) var activeWebFullscreenChannelID: String?
    public var onWebFullscreenChanged: (@MainActor (String, Bool) -> Void)?
    public internal(set) var isAnyChannelPlaying: Bool = false
    public internal(set) var isAnyAudibleChannelPlaying: Bool = false
    public internal(set) var playingChannelIDs: Set<String> = []
    public internal(set) var audiblePlayingChannelIDs: Set<String> = []
    public internal(set) var mutedChannelIDs: Set<String> = []
    public internal(set) var suspendedChannelIDs: Set<String> = []
    public internal(set) var pipOrExternalPlaybackChannelIDs: Set<String> = []
    public var autoPauseAudioFocus: Bool = true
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

    public func loadedWebView(for channelID: String) -> WKWebView? {
        sessionsByID[channelID]?.webView
    }

    public var preferDarkThemeOnWebChannels: Bool {
        get { preferencesStore.preferDarkThemeOnWebChannels }
        set { applyDarkThemePreference(newValue) }
    }

    public var allowBackgroundVideoAudio: Bool {
        get { preferencesStore.allowBackgroundVideoAudio }
        set { preferencesStore.allowBackgroundVideoAudio = newValue }
    }

    public var liveWebViewCount: Int { sessionsByID.count }
    public var liveWebViewIDs: [String] { Array(sessionsByID.keys) }

    @ObservationIgnored
    var activeWebFullscreenIsIframe: Bool = false
    @ObservationIgnored
    var activeWebFullscreenFrameInfo: WKFrameInfo?
    @ObservationIgnored
    var statesByID: [String: WebChannelSessionState] = [:]
    @ObservationIgnored
    var sessionsByID: [String: CachedWebChannelSession] = [:]
    @ObservationIgnored
    var descriptorsByID: [String: WebChannelDescriptor] = [:]
    @ObservationIgnored
    var pendingLaunchURLByID: [String: URL] = [:]
    @ObservationIgnored
    var authPopupsByID: [UUID: WebChannelAuthPopup] = [:]
    @ObservationIgnored
    var authPopupIDsByChannel: [String: Set<UUID>] = [:]
    @ObservationIgnored
    var statusClearTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored
    var darkThemeApplyGeneration: UInt64 = 0
    @ObservationIgnored
    var darkThemeCookieTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored
    var darkThemeScriptEvaluator: @MainActor (WKWebView, String) -> Void = { webView, script in
        webView.evaluateJavaScript(script, completionHandler: nil)
    }
    @ObservationIgnored
    var mediaJSEvaluator: @MainActor (WKWebView, String, WKFrameInfo?) -> Void = { webView, script, frameInfo in
        if let frameInfo {
            webView.evaluateJavaScript(script, in: frameInfo, in: .page, completionHandler: nil)
        } else {
            webView.evaluateJavaScript(script, completionHandler: nil)
        }
    }
    @ObservationIgnored
    var pipOrExternalProbe: @MainActor (WKWebView, @escaping @MainActor (Bool) -> Void) -> Void = { webView, completion in
        webView.evaluateJavaScript(WebChannelSessionPool.hasActivePiPOrExternalJS) { result, _ in
            let isActive = (result as? Bool) == true
            Task { @MainActor in
                completion(isActive)
            }
        }
    }
    @ObservationIgnored
    var audioSessionTransitionDispatcher: @MainActor (ScenaAudioSessionTransitionRequest) throws -> ScenaAudioSessionTransitionResponse? = { req in
        guard let bridge = ScenaCoreBridge.shared else { return nil }
        return try bridge.transitionAudioSession(req)
    }
    @ObservationIgnored
    var deactivationGenerationByID: [String: UInt64] = [:]
    @ObservationIgnored
    var isApplyingAudioSessionCommands: Bool = false

    static let maxKnownSubframes = 16

    /// Upserts a subframe entry so token-matched frames refresh in place, simultaneous same-URL
    /// embeds stay distinct, and token-less replacements evict stale detached frames.
    /// Returns `true` when the frame is newly registered or replaces a stale token-less entry.
    @discardableResult
    static func upsertKnownSubframe<Frame>(
        _ entry: KnownSubframeEntry<Frame>,
        into entries: inout [KnownSubframeEntry<Frame>],
        maxCount: Int = maxKnownSubframes
    ) -> Bool {
        let insertedOrReplaced: Bool
        if let token = entry.token, !token.isEmpty {
            let hadExisting = entries.contains { $0.token == token }
            entries.removeAll { $0.token == token }
            entries.append(entry)
            insertedOrReplaced = !hadExisting
        } else {
            entries.removeAll { existing in
                existing.token == nil && existing.urlKey == entry.urlKey && existing.originKey == entry.originKey
            }
            entries.append(entry)
            insertedOrReplaced = true
        }
        let boundedMax = max(1, maxCount)
        if entries.count > boundedMax {
            entries.removeFirst(entries.count - boundedMax)
        }
        return insertedOrReplaced
    }

    static func shouldImmediatelyMuteSubframe(
        channelIsMuted: Bool,
        isNewOrReplaced: Bool,
        isPlaying: Bool,
        audibleField: Bool?,
        anyUnmutedField: Bool?
    ) -> Bool {
        guard channelIsMuted else { return false }
        return isNewOrReplaced || (isPlaying && (audibleField ?? true)) || (anyUnmutedField == true)
    }

    static func shouldImmediatelyUnmuteSubframe(
        channelIsMuted: Bool,
        isNewOrReplaced: Bool,
        isPlaying: Bool
    ) -> Bool {
        !channelIsMuted && isNewOrReplaced && isPlaying
    }

    @discardableResult
    func recordKnownSubframe(
        _ frameInfo: WKFrameInfo,
        frameToken: String? = nil,
        for channelID: String
    ) -> Bool {
        guard !frameInfo.isMainFrame, let session = sessionsByID[channelID] else { return false }
        if let frameWebView = frameInfo.webView, frameWebView !== session.webView {
            return false
        }
        let urlKey = frameInfo.request.url?.absoluteString ?? ""
        let originKey = "\(frameInfo.securityOrigin.`protocol`)://\(frameInfo.securityOrigin.host):\(frameInfo.securityOrigin.port)"
        let entry = KnownSubframeEntry(
            token: frameToken,
            urlKey: urlKey,
            originKey: originKey,
            frameInfo: frameInfo
        )
        return Self.upsertKnownSubframe(entry, into: &session.knownSubframes)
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
    var playbackPollTask: Task<Void, Never>?
    @ObservationIgnored
    var playbackPollToken: UUID?
    @ObservationIgnored
    var lastHistoryProbeByChannel: [String: (url: String, timestamp: Date)] = [:]
    @ObservationIgnored
    var routeCoverCache = RouteCoverLRUCache()
    @ObservationIgnored
    var reprobedURLByChannel: [String: String] = [:]
    @ObservationIgnored
    var delayedHistoryReprobeTasks: [String: Task<Void, Never>] = [:]
    static let mediaIdentityReprobeDelaysMs: [Int] = [1500, 3000, 5000]
    @ObservationIgnored
    var mediaIdentityReprobeStateByChannel: [String: (url: String, attempt: Int)] = [:]
    @ObservationIgnored
    var delayedMediaIdentityReprobeTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored
    var inFlightProbeTasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored
    var lastInteractionAt: Date = Date()
    @ObservationIgnored
    var isAppHidden: Bool = false
    @ObservationIgnored
    var isScreenSleeping: Bool = false
    @ObservationIgnored
    var isSessionInactive: Bool = false
    @ObservationIgnored
    var lifecycleObservers: [NSObjectProtocol] = []
    @ObservationIgnored
    var workspaceObservers: [NSObjectProtocol] = []
    @ObservationIgnored
    var memoryPressureSource: (any DispatchSourceMemoryPressure)?
    @ObservationIgnored
    var idleEvictionTask: Task<Void, Never>?
    @ObservationIgnored
    var recentLeaveGraceTask: Task<Void, Never>?
    @ObservationIgnored
    var recentLeaveGraceUntil: Date?
    public static let idleSessionEvictionSeconds: TimeInterval = 600
    var idleEvictionCheckInterval: Duration = .seconds(60)
    var leavePollGraceSeconds: TimeInterval = 15.0
    @ObservationIgnored
    var pendingPreconnectTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored
    var inFlightPreconnectHosts: Set<String> = []
    @ObservationIgnored
    var isEvictingSessions: Bool = false
    @ObservationIgnored
    var lastPreconnectAtByHost: [String: Date] = [:]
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
    var silentPlaybackChannelIDs: Set<String> = []
    @ObservationIgnored
    var playbackStateProbe: @MainActor (WKWebView) async -> WKMediaPlaybackState = { webView in
        await webView.requestMediaPlaybackState()
    }
    @ObservationIgnored
    var audibleMediaProbe: @MainActor (WKWebView) async -> Bool? = { webView in
        await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (Bool?) -> Void = { value in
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
                "window.__scenaMedia && typeof window.__scenaMedia.hasAudibleMedia === 'function' ? window.__scenaMedia.hasAudibleMedia() : null"
            ) { value, _ in
                timeoutTask.cancel()
                finish(value as? Bool)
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
        self.mutedChannelIDs = preferencesStore.mutedChannelIDs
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

}

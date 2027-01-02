import AppKit
import Foundation
import Observation
import os
import ScenaDesignSystem
import SwiftUI
import WebChannelCore
import WebKit

extension WebChannelSessionPool {
    private func currentEffectivePollInterval() -> Duration {
        if playingChannelIDs.isEmpty && Date().timeIntervalSince(lastInteractionAt) > Self.idlePollBackoffThresholdSeconds {
            return max(playbackPollInterval, Self.idlePollBackoffInterval)
        }
        return playbackPollInterval
    }

    func reconcilePlaybackPolling(restartIfRunning: Bool = false) {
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
            let audibleProbe = audibleMediaProbe
            for channelID in active {
                guard !Task.isCancelled else {
                    active.removeAll()
                    return
                }
                if let webView = sessionsByID[channelID]?.webView,
                   ObjectIdentifier(webView) == expectedByID[channelID] {
                    if let hasAudible = await audibleProbe(webView) {
                        if hasAudible {
                            silentPlaybackChannelIDs.remove(channelID)
                        } else {
                            silentPlaybackChannelIDs.insert(channelID)
                        }
                    }
                    await probeWatchHistoryIfNeeded(channelID: channelID, webView: webView)
                }
            }
        } onCancel: {
            taskList.cancelAll()
        }
        guard !Task.isCancelled else { return [] }
        return active.filter { channelID in
            guard let currentWebView = sessionsByID[channelID]?.webView else { return false }
            return ObjectIdentifier(currentWebView) == expectedByID[channelID]
        }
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

    func probeWatchHistoryIfNeeded(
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

    func stopPlaybackPolling() {
        playbackPollTask?.cancel()
        playbackPollTask = nil
        playbackPollToken = nil
        setPlayingChannelIDs([])
    }

    func setPlayingChannelIDs(_ ids: Set<String>, allowFocusWhenNoActiveChannel: Bool = true) {
        let stoppedAny = !playingChannelIDs.subtracting(ids).isEmpty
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
        if stoppedAny && sessionsByID.count > maxLiveWebViews {
            evictSessionsToFit(targetMaxCount: maxLiveWebViews, excluding: activeChannelID)
        }
    }

    func recomputeAudiblePlayingChannels(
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
        let allowExclusivePause = newlyAudible.count == 1
        for channelID in newlyAudible.sorted() {
            // Never let a non-active background channel steal audio focus from the foreground channel.
            if let activeChannelID, channelID != activeChannelID {
                continue
            }
            // Never let a background poll report steal audio focus while Cinema/TubeWall is foreground.
            if activeChannelID == nil && !allowFocusWhenNoActiveChannel {
                continue
            }
            if !isApplyingAudioSessionCommands {
                let descriptor = sessionsByID[channelID]?.descriptor ?? descriptorsByID[channelID]
                let isAudio = Self.isAudioPlaybackChannel(channelID: channelID, descriptor: descriptor)
                if let cmds = dispatchAudioSessionTransition(
                    .sourceStartedPlaying(source: "webChannel:\(channelID)", isAudioChannel: isAudio, isAudible: true),
                    overrideAutoPauseAudioFocus: allowExclusivePause ? nil : false
                ) {
                    executeAudioSessionCommands(cmds)
                }
            }
            onChannelStartedPlaying?(channelID)
        }
    }

}

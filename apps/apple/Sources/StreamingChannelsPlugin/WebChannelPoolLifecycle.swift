import AppKit
import Foundation
import Observation
import os
import RatingsCore
import ScenaDesignSystem
import SwiftUI
import WebChannelCore
import WebKit

extension WebChannelSessionPool {
    func installMemoryPressureMonitor() {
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

    func installLifecycleObservers() {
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

    static let hasActivePiPOrExternalJS = """
    (() => {
        try {
            if (window.__scenaMedia && typeof window.__scenaMedia.hasActivePiPOrExternalPlayback === 'function') {
                return !!window.__scenaMedia.hasActivePiPOrExternalPlayback();
            }
            if (document.pictureInPictureElement) { return true; }
            const els = Array.from(document.querySelectorAll('video, audio'));
            return els.some(el => el.webkitPresentationMode === 'picture-in-picture' || el.webkitCurrentPlaybackTargetIsWireless === true);
        } catch (e) {
            return false;
        }
    })()
    """

    public func markChannelActive(_ channelID: String) {
        activeChannelID = channelID
        deactivationGenerationByID[channelID, default: 0] &+= 1
        let now = Date()
        if let session = sessionsByID[channelID] {
            session.lastActivatedAt = now
            if session.state.needsReloadOnActivation {
                session.state.needsReloadOnActivation = false
                session.state.lastError = nil
                session.state.isLoading = true
                session.webView.reload()
            }
            _ = corePoolUpdate(
                action: "touch",
                channelID: channelID,
                maxSessions: max(1, maxLiveWebViews),
                timestampMs: Int64((now.timeIntervalSince1970 * 1000.0).rounded())
            )
        }
        let isAudio = Self.isAudioPlaybackChannel(channelID: channelID, descriptor: sessionsByID[channelID]?.descriptor ?? descriptorsByID[channelID])
        if let cmds = dispatchAudioSessionTransition(.channelActivated(channelId: channelID, isAudioChannel: isAudio)) {
            executeAudioSessionCommands(cmds)
        } else if suspendedChannelIDs.contains(channelID) {
            executeAudioSessionCommands([.suspendWebMedia(channelId: channelID, suspended: false)])
        }
        noteChannelActivity()
    }

    public func markChannelInactive(_ channelID: String) {
        if activeWebFullscreenChannelID == channelID {
            exitWebFullscreenFromHost(for: channelID)
        }
        if let session = sessionsByID[channelID] {
            let state = session.state
            session.webView.evaluateJavaScript("window.scrollY || 0") { result, _ in
                if let y = (result as? NSNumber)?.doubleValue, y.isFinite, y >= 0 {
                    Task { @MainActor in
                        state.savedScrollY = y
                    }
                }
            }
        }
        let descriptor = sessionsByID[channelID]?.descriptor ?? descriptorsByID[channelID]
        let isAudio = Self.isAudioPlaybackChannel(channelID: channelID, descriptor: descriptor)
        let wasPlaying = playingChannelIDs.contains(channelID)
        if activeChannelID == channelID {
            activeChannelID = nil
        }
        let shouldProbePiP = !isAudio
            && !allowBackgroundVideoAudio
            && !pipOrExternalPlaybackChannelIDs.contains(channelID)
        if shouldProbePiP, let session = sessionsByID[channelID] {
            if wasPlaying {
                var remaining = playingChannelIDs
                remaining.remove(channelID)
                setPlayingChannelIDs(remaining)
            }
            let gen = (deactivationGenerationByID[channelID] ?? 0) &+ 1
            deactivationGenerationByID[channelID] = gen
            let webView = session.webView
            pipOrExternalProbe(webView) { [weak self] isPiPOrExternal in
                guard let self,
                      self.deactivationGenerationByID[channelID] == gen,
                      self.sessionsByID[channelID]?.webView === webView,
                      self.activeChannelID != channelID else {
                    return
                }
                if isPiPOrExternal {
                    self.pipOrExternalPlaybackChannelIDs.insert(channelID)
                    if wasPlaying {
                        var restored = self.playingChannelIDs
                        restored.insert(channelID)
                        self.setPlayingChannelIDs(restored, allowFocusWhenNoActiveChannel: false)
                    }
                }
                self.applyChannelDeactivationTransition(channelID: channelID, isAudio: isAudio)
            }
        } else {
            applyChannelDeactivationTransition(channelID: channelID, isAudio: isAudio)
        }
        scheduleLeavePollGrace()
        reconcilePlaybackPolling()
    }

    func applyChannelDeactivationTransition(channelID: String, isAudio: Bool) {
        if let cmds = dispatchAudioSessionTransition(.channelDeactivated(channelId: channelID, isAudioChannel: isAudio)) {
            executeAudioSessionCommands(cmds)
            return
        }
        // Fail-safe fallback when Rust core bridge is unavailable or throws (e.g. older dylib).
        if !isAudio && !allowBackgroundVideoAudio && !pipOrExternalPlaybackChannelIDs.contains(channelID) {
            executeAudioSessionCommands([
                .pauseSource(source: "webChannel:\(channelID)"),
                .suspendWebMedia(channelId: channelID, suspended: true)
            ])
        }
    }

    public func resyncAudioForRouteChange(targets: Set<String>? = nil) {
        let source = targets ?? playingChannelIDs
        let targetIDs = source.filter { !mutedChannelIDs.contains($0) }.sorted()
        for channelID in targetIDs {
            evaluateMediaJS(Self.resyncVolumeJS, for: channelID)
            evaluateMediaJS(Self.resumeAudioContextJS, for: channelID)
        }
    }

    public func setChannelMuted(_ muted: Bool, for channelID: String) {
        guard let cmds = dispatchAudioSessionTransition(.userMuteToggled(channelId: channelID, muted: muted)) else {
            var next = mutedChannelIDs
            if muted { next.insert(channelID) } else { next.remove(channelID) }
            setPersistedMutedChannelIDs(next)
            executeAudioSessionCommands([.enforceMute(channelId: channelID, muted: muted)])
            recomputeAudiblePlayingChannels()
            return
        }
        executeAudioSessionCommands(cmds)
        recomputeAudiblePlayingChannels()
    }

    public func toggleChannelMute(for channelID: String) {
        setChannelMuted(!isChannelMuted(channelID), for: channelID)
    }

    public func requestClearSession(for channelID: String) {
        pendingClearSessionChannelID = channelID
    }

    func setWebFullscreen(
        _ isFullscreen: Bool,
        for channelID: String,
        isIframe: Bool,
        frameInfo: WKFrameInfo?
    ) {
        if isFullscreen {
            guard channelID == activeChannelID else { return }
            if let existing = activeWebFullscreenChannelID, existing != channelID {
                exitWebFullscreenFromHost(for: existing)
            }
            let wasAlreadyActive = (activeWebFullscreenChannelID == channelID)
            activeWebFullscreenChannelID = channelID
            activeWebFullscreenIsIframe = isIframe
            activeWebFullscreenFrameInfo = isIframe ? frameInfo : nil
            if isIframe, let webView = sessionsByID[channelID]?.webView {
                var meta: [String: Any] = [:]
                if let urlString = frameInfo?.request.url?.absoluteString, !urlString.isEmpty {
                    meta["url"] = urlString
                }
                if let origin = frameInfo?.securityOrigin {
                    if !origin.`protocol`.isEmpty { meta["protocol"] = origin.`protocol` }
                    if !origin.host.isEmpty { meta["host"] = origin.host }
                    if origin.port > 0 { meta["port"] = origin.port }
                }
                let metaJS: String
                if !meta.isEmpty,
                   let data = try? JSONSerialization.data(withJSONObject: meta),
                   let json = String(data: data, encoding: .utf8) {
                    metaJS = json
                } else {
                    metaJS = "null"
                }
                webView.evaluateJavaScript(
                    "try { if (window.__scenaMedia && typeof window.__scenaMedia.setIframeFullscreen === 'function') { window.__scenaMedia.setIframeFullscreen(true, \(metaJS)); } } catch (e) {}",
                    completionHandler: nil
                )
            }
            if !wasAlreadyActive {
                onWebFullscreenChanged?(channelID, true)
            }
            return
        }

        guard activeWebFullscreenChannelID == channelID else { return }
        let wasIframe = activeWebFullscreenIsIframe
        let savedFrame = activeWebFullscreenFrameInfo
        activeWebFullscreenChannelID = nil
        activeWebFullscreenIsIframe = false
        activeWebFullscreenFrameInfo = nil
        if (isIframe || wasIframe), let webView = sessionsByID[channelID]?.webView {
            webView.evaluateJavaScript(
                "try { if (window.__scenaMedia && typeof window.__scenaMedia.setIframeFullscreen === 'function') { window.__scenaMedia.setIframeFullscreen(false); } } catch (e) {}",
                completionHandler: nil
            )
            if let savedFrame {
                webView.evaluateJavaScript(
                    "try { if (window.__scenaMedia && typeof window.__scenaMedia.exitFullscreenFromHost === 'function') { window.__scenaMedia.exitFullscreenFromHost(); } } catch (e) {}",
                    in: savedFrame,
                    in: .page,
                    completionHandler: nil
                )
            }
        }
        onWebFullscreenChanged?(channelID, false)
    }

    public func exitWebFullscreenFromHost(for channelID: String? = nil) {
        let targetID = channelID ?? activeWebFullscreenChannelID
        guard let targetID else { return }
        let wasFullscreen = (activeWebFullscreenChannelID == targetID)
        let wasIframe = wasFullscreen && activeWebFullscreenIsIframe
        let savedFrame = wasFullscreen ? activeWebFullscreenFrameInfo : nil
        if wasFullscreen {
            activeWebFullscreenChannelID = nil
            activeWebFullscreenIsIframe = false
            activeWebFullscreenFrameInfo = nil
        }
        if let session = sessionsByID[targetID] {
            let exitJS = "try { if (window.__scenaMedia && typeof window.__scenaMedia.exitFullscreenFromHost === 'function') { window.__scenaMedia.exitFullscreenFromHost(); } } catch (e) {}"
            session.webView.evaluateJavaScript(exitJS, completionHandler: nil)
            if wasIframe {
                session.webView.evaluateJavaScript(
                    "try { if (window.__scenaMedia && typeof window.__scenaMedia.setIframeFullscreen === 'function') { window.__scenaMedia.setIframeFullscreen(false); } } catch (e) {}",
                    completionHandler: nil
                )
                if let savedFrame {
                    session.webView.evaluateJavaScript(
                        exitJS,
                        in: savedFrame,
                        in: .page,
                        completionHandler: nil
                    )
                }
            }
        }
        if wasFullscreen {
            onWebFullscreenChanged?(targetID, false)
        }
    }

    func clearWebFullscreenIfNeeded(for channelID: String) {
        guard activeWebFullscreenChannelID == channelID else { return }
        activeWebFullscreenChannelID = nil
        activeWebFullscreenIsIframe = false
        activeWebFullscreenFrameInfo = nil
        onWebFullscreenChanged?(channelID, false)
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

    func pauseHiddenVideoChannelIfNotPiPOrExternal(_ channelID: String, session: CachedWebChannelSession) {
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

    func noteChannelActivity() {
        lastInteractionAt = Date()
        reconcilePlaybackPolling(restartIfRunning: true)
    }

    private func corePoolPayloadSessions(excluding excludedID: String?) -> [[String: Any]] {
        sessionsByID.map { id, session in
            let isPlayingExempt = playingChannelIDs.contains(id)
                && (Self.isAudioPlaybackChannel(session.descriptor) || pipOrExternalPlaybackChannelIDs.contains(id))
            let isPinned = (id == excludedID)
                || (id == activeChannelID)
                || !(authPopupIDsByChannel[id]?.isEmpty ?? true)
            return [
                "channelId": id,
                "lastUsedMs": Int64((session.lastActivatedAt.timeIntervalSince1970 * 1000.0).rounded()),
                "isAudioPlaying": isPlayingExempt,
                "pinned": isPinned
            ]
        }
    }

    private func corePoolUpdate(
        action: String,
        channelID: String? = nil,
        maxSessions: Int? = nil,
        timestampMs: Int64? = nil,
        excluding excludedID: String? = nil
    ) -> [String] {
        guard let bridge = try? ScenaCoreBridge.requireShared() else { return [] }
        var payload: [String: Any] = [
            "action": action,
            "sessions": corePoolPayloadSessions(excluding: excludedID)
        ]
        if let channelID { payload["channelId"] = channelID }
        if let maxSessions { payload["maxSessions"] = max(1, maxSessions) }
        if let timestampMs { payload["timestampMs"] = NSNumber(value: timestampMs) }
        guard let res = try? bridge.dispatch(op: "webchannel_pool.update", payload: payload) else {
            return []
        }
        return (res["evictedIds"] as? [String]) ?? []
    }

    func selectLRUEvictionCandidate(excluding excludedID: String?) -> String? {
        guard !sessionsByID.isEmpty else { return nil }
        if sessionsByID.count == 1, let (id, session) = sessionsByID.first {
            let isPlayingExempt = playingChannelIDs.contains(id)
                && (Self.isAudioPlaybackChannel(session.descriptor) || pipOrExternalPlaybackChannelIDs.contains(id))
            let isPinned = (id == excludedID)
                || (id == activeChannelID)
                || !(authPopupIDsByChannel[id]?.isEmpty ?? true)
            return (!isPlayingExempt && !isPinned) ? id : nil
        }
        return corePoolUpdate(
            action: "evict",
            maxSessions: sessionsByID.count - 1,
            excluding: excludedID
        ).first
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

    func evictIfNeeded(for incomingID: String) {
        evictSessionsToFit(targetMaxCount: max(0, maxLiveWebViews - 1), excluding: incomingID)
    }

    func evictSessionsToFit(targetMaxCount: Int, excluding excludedID: String?) {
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


    func ensureIdleEvictionLoop() {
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

    func stopIdleEvictionLoop() {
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


    func attachObservers(to session: CachedWebChannelSession) {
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

    func injectOptionalPluginAssets(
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

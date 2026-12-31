import AppKit
import Foundation
import Observation
import os
import ScenaDesignSystem
import SwiftUI
import WebChannelCore
import WebKit

extension WebChannelSessionPool {
    static let pauseAllMediaJS = """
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

    static let mediaBridgeUserScript: String = mainMediaBridgeUserScript + "\n" + WebChannelFullscreenShim.script

    private static let mainMediaBridgeUserScript: String = """
    (() => {
        if (window.__scenaMediaInstalled) { return; }
        window.__scenaMediaInstalled = true;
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
                if (document.pictureInPictureElement) { return true; }
                const list = mediaList || Array.from(allMediaSet(false));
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

        function readSnapshot(eventHint, playingHint, sourceEl) {
            let playing = !!playingHint;
            let audible = false;
            let title = '';
            let artist = '';
            let artwork = '';
            let duration = 0;
            let currentTime = 0;
            let mediaSessionPlaying = false;
            try {
                const ms = navigator.mediaSession;
                if (eventHint !== 'pause' && eventHint !== 'ended' && ms && ms.playbackState === 'playing') {
                    playing = true;
                    mediaSessionPlaying = true;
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
                const playingEls = mediaList.filter(el => !el.paused && !el.ended);
                const primary = sourceEl || playingEls[0] || mediaList[0];
                if (primary) {
                    duration = safeNum(primary.duration);
                    currentTime = safeNum(primary.currentTime);
                    if (eventHint !== 'pause' && eventHint !== 'ended' && !primary.paused && !primary.ended) {
                        playing = true;
                    }
                }
                if (playingEls.length > 0) {
                    audible = playingEls.some(el => isElementAudible(el));
                    anyUnmuted = playingEls.some(el => !el.muted && el.volume > 0);
                } else if (sourceEl) {
                    audible = isElementAudible(sourceEl);
                    anyUnmuted = !sourceEl.muted && sourceEl.volume > 0;
                } else {
                    // Never infer audible=true from navigator.mediaSession.playbackState alone when no media element is playing.
                    audible = false;
                }
                pipOrExternal = isPiPOrExternalActive(mediaList);
            } catch (e) {}
            lastAudible = audible;
            return { event: eventHint, playing, audible, anyUnmuted, pipOrExternal, title, artist, artwork, duration, currentTime };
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

        ['play', 'playing'].forEach(evt => {
            try {
                document.addEventListener(evt, e => {
                    if (e && e.target) { recordMedia(e.target); }
                    schedulePost(evt, true, e && e.target);
                }, true);
            } catch (e) {}
        });
        ['pause', 'ended'].forEach(evt => {
            try {
                document.addEventListener(evt, e => {
                    let anyStillPlaying = false;
                    try {
                        allMediaSet().forEach(el => {
                            if (el !== (e && e.target) && !el.paused && !el.ended) { anyStillPlaying = true; }
                        });
                    } catch (err) {}
                    schedulePost(evt, anyStillPlaying, e && e.target);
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
            hasAudibleMedia() {
                try {
                    const playingEls = Array.from(allMediaSet(false)).filter(el => !el.paused && !el.ended);
                    if (playingEls.length > 0) {
                        return playingEls.some(el => isElementAudible(el));
                    }
                } catch (e) {}
                return null;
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

    func handleMediaScriptMessage(
        _ body: Any,
        for channelID: String,
        isMainFrame: Bool = true,
        frameInfo: WKFrameInfo? = nil
    ) {
        guard let dict = body as? [String: Any] else { return }
        let event = (dict["event"] as? String ?? "").lowercased()
        if event == "fullscreen" {
            let isFullscreen = (dict["fullscreen"] as? Bool) ?? false
            let isIframe = !isMainFrame || (dict["isIframe"] as? Bool == true)
            setWebFullscreen(
                isFullscreen,
                for: channelID,
                isIframe: isIframe,
                frameInfo: frameInfo
            )
            return
        }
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
            if let explicitAudible = dict["audible"] as? Bool, !explicitAudible {
                silentPlaybackChannelIDs.insert(channelID)
            } else {
                silentPlaybackChannelIDs.remove(channelID)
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
        } else if isMainFrame, (event == "pause" || event == "ended" || explicitPlaying == false) {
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

}

import Foundation
import LibraryPlugin
import Observation
import PodcastsPlugin
import RatingsCore
import ScenaDesignSystem
import ScenaEngine
import ScenaPluginSDK
import StreamingChannelsPlugin
import TubeWallCore
import TubeWallPlugin
import UniformTypeIdentifiers
import AppKit
import WebChannelCore
import WebKit

extension AppModel {
    public func syncPowerAssertion() {
        let playingWebIsAudio: Bool?
        if webChannelPool.playingChannelIDs.isEmpty {
            playingWebIsAudio = nil
        } else {
            playingWebIsAudio = webChannelPool.playingChannelIDs.allSatisfy { id in
                let cat = webChannelsPlugin.catalogStore.descriptor(for: id)?.resolvedCategory
                return cat == .music || cat == .reading
            }
        }
        let level = PlaybackPowerAssertionController.resolveLevel(
            cinemaPlaying: session.isPlaying,
            cinemaAudioOnly: session.isAudioOnly,
            tubeWallPlaying: tubeWallPlugin.isAnyTilePlaying,
            playingWebChannelIsAudioOnly: playingWebIsAudio
        )
        powerAssertionController.update(level: level)
    }

    func observeAndSyncPowerAssertion() {
        guard !isShutdown, !isObservingPowerState else { return }
        isObservingPowerState = true
        withObservationTracking {
            _ = session.isPlaying
            _ = session.currentURL
            _ = session.tracks
            _ = tubeWallPlugin.isAnyTilePlaying
            _ = tubeWallPlugin.controller.globalMuted
            _ = webChannelPool.playingChannelIDs
            _ = webChannelPool.audiblePlayingChannelIDs
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isShutdown else { return }
                self.isObservingPowerState = false
                self.observeAndSyncPowerAssertion()
            }
        }
        syncPowerAssertion()
        if hasFinishedInit {
            syncNowPlaying()
        }
    }

    func pausePlayingMediaIfNeededForDisconnect() -> Bool {
        guard autoPauseOnOutputDisconnect, isAnyMediaPlaying else { return false }
        session.pause()
        tubeWallPlugin.controller.pauseAllTiles()
        webChannelPool.pauseAllPlayback(except: nil)
        return true
    }

    func emitAudioDisconnectOSD(switchedToDefault: Bool, didPause: Bool) {
        let now = Date()
        if switchedToDefault {
            lastAudioDisconnectOSDAt = now
            let text = didPause
                ? ScenaLocalized.osdAudioOutputDisconnectedPausedFallback
                : ScenaLocalized.audioOutputDisconnectedFallback
            showOSD(systemImage: didPause ? "speaker.slash.fill" : "speaker.wave.2", text: text)
            return
        }
        if let prev = lastAudioDisconnectOSDAt, now.timeIntervalSince(prev) < 1.5 {
            return
        }
        lastAudioDisconnectOSDAt = now
        showOSD(systemImage: "speaker.slash.fill", text: ScenaLocalized.osdAudioOutputChangedPaused)
    }

    public func handleAudioRouteDecision(_ decision: ScenaEvaluateRouteChangeResponse) {
        let driver = AudioSessionDriver(model: self)
        driver.execute(routeCommands: decision.commands, reason: decision.reason)
    }

    public func pauseAllForAudioRouteDisconnect() {
        audioOutputDeviceManager.refreshDevices()
        guard pausePlayingMediaIfNeededForDisconnect() else { return }
        emitAudioDisconnectOSD(switchedToDefault: false, didPause: true)
    }

    public func pauseAllMediaForSleepTimer() {
        session.pause()
        tubeWallPlugin.controller.pauseAllTiles()
        webChannelPool.pauseAllPlayback(except: nil)
        showOSD(systemImage: "moon.zzz.fill", text: ScenaLocalized.sleepTimerTitle)
    }

    public func setSleepTimerPreset(_ preset: SleepTimerPreset) {
        sleepTimer.setPreset(preset)
        if preset == .off {
            showOSD(systemImage: "moon.zzz", text: ScenaLocalized.sleepTimerCancelled)
        } else {
            showOSD(systemImage: "moon.zzz.fill", text: sleepTimerOSDLabel(for: preset))
        }
    }

    public func sleepTimerOSDLabel(for preset: SleepTimerPreset) -> String {
        switch preset {
        case .off: return ScenaLocalized.sleepTimerOff
        case .minutes(15): return ScenaLocalized.sleepTimer15m
        case .minutes(30): return ScenaLocalized.sleepTimer30m
        case .minutes(45): return ScenaLocalized.sleepTimer45m
        case .minutes(60): return ScenaLocalized.sleepTimer60m
        case .minutes(let m): return "\(m)m"
        case .endOfCurrentItem: return ScenaLocalized.sleepTimerEndOfItem
        }
    }

    public func selectAudioOutputDevice(uid: String?) {
        let accepted = audioOutputDeviceManager.selectDevice(uid: uid)
        let effective = audioOutputDeviceManager.selectedDeviceUID
        session.setAudioOutputDevice(uid: effective)
        if let effective {
            userDefaults.set(effective, forKey: Self.audioOutputDeviceUIDDefaultsKey)
        } else {
            userDefaults.removeObject(forKey: Self.audioOutputDeviceUIDDefaultsKey)
        }
        if accepted {
            let label = audioOutputDeviceManager.resolvedDisplayName(
                for: effective,
                defaultLabel: ScenaLocalized.audioOutputSystemDefault
            )
            showOSD(systemImage: "hifispeaker", text: label)
        }
    }

    func restoreNonPodcastPlaybackRateIfNeeded() {
        guard isPlayingPodcastEpisode else { return }
        isPlayingPodcastEpisode = false
        if let saved = prePodcastPlaybackRate {
            prePodcastPlaybackRate = nil
            session.setRate(saved)
        }
    }

    public func handleMainWindowWillClose(hasVisibleMiniPlayer: Bool) {
        let decision = WindowClosePolicy.resolve(
            isAudioOnly: session.isAudioOnly,
            isPrivateSession: session.queue.isCurrentSessionPrivate,
            hasMiniPlayer: hasVisibleMiniPlayer
        )
        if decision.pauseCinema {
            session.pause()
        }
        if decision.pauseTubeWall {
            tubeWallPlugin.controller.pauseAllTiles()
        }
        if decision.pauseVideoWebChannels {
            let videoChannelIDs = Set(webChannelPool.playingChannelIDs.filter { id in
                let desc = webChannelsPlugin.catalogStore.descriptor(for: id)
                return desc?.resolvedCategory != .music && desc?.resolvedCategory != .reading
            })
            webChannelPool.pausePlayback(in: videoChannelIDs)
        }
    }

    func applyAppAppearance() {
        if let nsApp = NSApp {
            switch appearanceMode {
            case .dark:
                nsApp.appearance = NSAppearance(named: .darkAqua)
            case .light:
                nsApp.appearance = NSAppearance(named: .aqua)
            case .system:
                nsApp.appearance = nil
            }
        }
        if !isInitializingPool {
            webChannelPool.refreshDarkThemeScripts()
        }
    }


    public func notifySourceStartedPlaying(_ source: AudioPlaybackSource) {
        lastActivePlaybackSource = source
        guard autoPauseAudioFocus, !isApplyingAudioFocus else { return }
        isApplyingAudioFocus = true
        defer { isApplyingAudioFocus = false }

        switch source {
        case .cinema:
            tubeWallPlugin.controller.pauseAllTiles()
            webChannelPool.pauseAllPlayback(except: nil)
        case .tubeWall:
            session.pause()
            webChannelPool.pauseAllPlayback(except: nil)
        case .webChannel(let channelID):
            session.pause()
            tubeWallPlugin.controller.pauseAllTiles()
            webChannelPool.pauseAllPlayback(except: channelID)
        }
    }


    public func toggleActiveSourceMute() {
        switch workspaceMode {
        case .cinema:
            toggleMuteWithOSD()
        case .stage(let pluginID) where pluginID == TubeWallPlugin.pluginID:
            tubeWallPlugin.controller.toggleGlobalMute()
        case .webChannel:
            if let id = activeWebChannelDescriptor?.id {
                webChannelPool.toggleChannelMute(for: id)
            }
        default:
            if session.isPlaying {
                toggleMuteWithOSD()
            } else if tubeWallPlugin.isAnyTilePlaying {
                tubeWallPlugin.controller.toggleGlobalMute()
            } else if let playingID = webChannelPool.playingChannelIDs.first {
                webChannelPool.toggleChannelMute(for: playingID)
            } else {
                toggleMuteWithOSD()
            }
        }
    }

    public var isActiveSourceMuted: Bool {
        switch workspaceMode {
        case .cinema:
            return session.isMuted
        case .stage(let pluginID) where pluginID == TubeWallPlugin.pluginID:
            return tubeWallPlugin.controller.globalMuted
        case .webChannel:
            if let id = activeWebChannelDescriptor?.id {
                return webChannelPool.isChannelMuted(id)
            }
            return false
        default:
            if session.isPlaying { return session.isMuted }
            if tubeWallPlugin.isAnyTilePlaying { return tubeWallPlugin.controller.globalMuted }
            if let playingID = webChannelPool.playingChannelIDs.first {
                return webChannelPool.isChannelMuted(playingID)
            }
            return session.isMuted
        }
    }

    public func playPauseActiveSource() {
        // 1. If any source is currently playing, pause THAT playing source immediately.
        if session.isPlaying {
            session.pause()
            return
        }
        if tubeWallPlugin.isAnyTilePlaying {
            tubeWallPlugin.controller.pauseAllTiles()
            return
        }
        if !webChannelPool.playingChannelIDs.isEmpty {
            webChannelPool.pauseAllPlayback(except: nil)
            return
        }

        // 2. Otherwise if viewing a WebChannel, toggle that channel.
        if case .webChannel(let pluginID) = workspaceMode {
            let channelID = activeWebChannelDescriptor?.id ?? pluginID
            webChannelPool.toggleChannelPlayPause(for: channelID)
            return
        }

        // 3. Otherwise if in Cinema (or Cinema was last active with media loaded), play Cinema.
        if workspaceMode == .cinema || (session.currentURL != nil && lastActivePlaybackSource == .cinema) {
            if session.currentURL != nil {
                session.play()
            }
            return
        }

        // 4. Otherwise if viewing Video Wall, toggle hero play/pause.
        if workspaceMode == .stage(pluginID: TubeWallPlugin.pluginID) {
            tubeWallPlugin.controller.toggleHeroPlayPause()
            return
        }

        // 5. Otherwise if a WebChannel was last active, toggle that channel.
        if case .webChannel(let lastID) = lastActivePlaybackSource, isChannelVisible(lastID) {
            webChannelPool.toggleChannelPlayPause(for: lastID)
            return
        }

        // 6. Otherwise fall back to loaded Cinema media if present.
        if session.currentURL != nil {
            session.play()
        }
    }

}

@MainActor
public struct AudioSessionDriver {
    public unowned let model: AppModel

    public init(model: AppModel) {
        self.model = model
    }

    public func execute(routeCommands: [ScenaAudioRouteChangeCommand], reason: String) {
        let resyncTargets = model.webChannelPool.playingChannelIDs
        var didPause = false
        var didClearOverride = false
        var didRefreshDevices = false

        for command in routeCommands {
            switch command {
            case .autoPauseAll:
                if model.pausePlayingMediaIfNeededForDisconnect() {
                    didPause = true
                }
            case .clearStaleDeviceOverride:
                _ = model.audioOutputDeviceManager.selectDevice(uid: nil)
                model.userDefaults.removeObject(forKey: AppModel.audioOutputDeviceUIDDefaultsKey)
                model.session.setAudioOutputDevice(uid: nil)
                didClearOverride = true
            case .reloadMpvAo:
                model.session.reloadAudioOutput()
            case .resyncWebAudio:
                model.webChannelPool.resyncAudioForRouteChange(targets: resyncTargets)
            case .reregisterListeners:
                model.audioRouteMonitor.reregisterListeners()
                model.audioOutputDeviceManager.reregisterListeners()
                didRefreshDevices = true
            case .noop:
                break
            }
        }

        if !didRefreshDevices && reason != "unrelated_device_removed" {
            model.audioOutputDeviceManager.refreshDevices()
        }

        if didClearOverride {
            model.emitAudioDisconnectOSD(switchedToDefault: true, didPause: didPause)
        } else if didPause {
            model.emitAudioDisconnectOSD(switchedToDefault: false, didPause: true)
        }
    }
}

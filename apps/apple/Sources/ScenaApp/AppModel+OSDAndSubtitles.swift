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
    public func showOSD(systemImage: String, text: String) {
        let message = PlaybackOSDMessage(systemImage: systemImage, text: text)
        osdMessage = message
        osdClearTask?.cancel()
        let displaySeconds = ScenaTokens.Motion.osdDisplaySeconds
        osdClearTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(displaySeconds))
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.osdMessage?.id == message.id else { return }
            self.osdMessage = nil
        }
    }

    public func togglePlayPauseWithOSD() {
        guard session.currentURL != nil else { return }
        session.togglePlayPause()
        showOSD(
            systemImage: session.isPlaying ? "play.fill" : "pause.fill",
            text: session.isPlaying ? ScenaLocalized.osdPlay : ScenaLocalized.osdPause
        )
    }

    public func skipWithOSD(by delta: Double) {
        guard session.currentURL != nil else { return }
        session.skip(by: delta)
        let label = delta < 0 ? "\(Int(delta))s" : "+\(Int(delta))s"
        showOSD(systemImage: delta < 0 ? "gobackward.10" : "goforward.10", text: label)
    }

    public func adjustVolumeWithOSD(by delta: Double) {
        session.setVolume(session.volume + delta)
        let percent = Int((session.volume * 100).rounded())
        let symbol = (session.isMuted || percent == 0) ? "speaker.slash.fill" : "speaker.wave.2.fill"
        showOSD(systemImage: symbol, text: ScenaLocalized.osdVolume(percent))
    }

    public func toggleMuteWithOSD() {
        session.toggleMute()
        showOSD(
            systemImage: session.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
            text: session.isMuted ? ScenaLocalized.osdMuted : ScenaLocalized.osdUnmuted
        )
    }

    public func adjustSpeedWithOSD(by delta: Double) {
        let stepped = ((session.rate + delta) * 4).rounded() / 4
        session.setRate(stepped)
        showOSD(systemImage: "speedometer", text: PlaybackRatePreset.label(for: session.rate))
    }

    public func stepFrameWithOSD(by count: Int) {
        guard session.currentURL != nil else { return }
        session.stepFrame(by: count)
        showOSD(
            systemImage: count < 0 ? "backward.frame.fill" : "forward.frame.fill",
            text: count < 0 ? ScenaLocalized.osdFrameStepBack : ScenaLocalized.osdFrameStepForward
        )
    }

    public func seekFractionWithOSD(_ fraction: Double) {
        guard session.currentURL != nil, session.duration > 0 else { return }
        let clamped = max(0, min(1, fraction))
        session.seek(to: session.duration * clamped)
        showOSD(systemImage: "clock.fill", text: "\(Int((clamped * 100).rounded()))%")
    }

    public func toggleSubtitlesWithOSD() {
        let next = session.toggleSubtitles()
        switch next {
        case .off:
            if session.hasAnySubtitles {
                showOSD(systemImage: "captions.bubble", text: ScenaLocalized.osdSubtitlesOff)
            } else {
                showOSD(systemImage: "captions.bubble", text: ScenaLocalized.osdNoSubtitle)
            }
        case .embedded, .external:
            let label = session.activeSubtitleDisplayName ?? ScenaLocalized.osdSubtitlesOn
            showOSD(systemImage: "captions.bubble.fill", text: label)
        }
    }

    public func adjustSubtitleOffsetWithOSD(by delta: Double) {
        session.adjustSubtitleOffset(by: delta)
        showOSD(
            systemImage: "captions.bubble.fill",
            text: ScenaLocalized.cinemaHudSubtitleDelayFormat(session.formattedSubtitleOffset)
        )
    }

    private static func defaultSubtitleAppearanceFromContracts() -> SubtitleAppearance {
        SubtitleAppearance(
            fontSize: ScenaTokens.Defaults.subtitleFontSize,
            fontFamily: SubtitleFontFamily(rawValue: ScenaTokens.Defaults.subtitleFontFamily) ?? .system,
            fontWeight: SubtitleFontWeight(rawValue: ScenaTokens.Defaults.subtitleFontWeight) ?? .semibold,
            textColor: SubtitleTextColor(rawValue: ScenaTokens.Defaults.subtitleTextColor) ?? .white,
            backdropStyle: SubtitleBackdropStyle(rawValue: ScenaTokens.Defaults.subtitleBackdropStyle) ?? .cinemaShadow,
            verticalPosition: SubtitleVerticalPosition(rawValue: ScenaTokens.Defaults.subtitleVerticalPosition) ?? .bottom,
            verticalMarginPercent: ScenaTokens.Defaults.subtitleVerticalMarginPercent
        )
    }

    static func loadSubtitleAppearance(from defaults: UserDefaults) -> SubtitleAppearance {
        guard let data = defaults.data(forKey: subtitleAppearanceDefaultsKey),
              let decoded = try? JSONDecoder().decode(SubtitleAppearance.self, from: data) else {
            return defaultSubtitleAppearanceFromContracts()
        }
        return decoded
    }

    func persistSubtitleAppearance() {
        session.applySubtitleAppearance(subtitleAppearance, secondaryTopAnchored: secondarySubtitleTopAnchored)
        if let data = try? JSONEncoder().encode(subtitleAppearance) {
            userDefaults.set(data, forKey: Self.subtitleAppearanceDefaultsKey)
        }
    }

    public func adjustSubtitleFontSize(by delta: Double) {
        let updated = SubtitleAppearance.clampFontSize(subtitleAppearance.fontSize + delta)
        subtitleAppearance.fontSize = updated
        showOSD(
            systemImage: "textformat.size",
            text: "\(ScenaLocalized.osdSubtitleSizePrefix): \(Int(updated))pt"
        )
    }

    public func resetSubtitleFontSize() {
        let target = Self.defaultSubtitleAppearanceFromContracts().fontSize
        subtitleAppearance.fontSize = target
        showOSD(
            systemImage: "textformat.size",
            text: "\(ScenaLocalized.osdSubtitleSizePrefix): \(Int(target))pt"
        )
    }

    public func resetSubtitleAppearance() {
        subtitleAppearance = Self.defaultSubtitleAppearanceFromContracts()
        showOSD(
            systemImage: "captions.bubble",
            text: ScenaLocalized.osdSubtitleStyleReset
        )
    }

    public func resetSubtitleOffsetWithOSD() {
        session.resetSubtitleOffset()
        showOSD(systemImage: "captions.bubble.fill", text: "\(ScenaLocalized.subtitleOffsetLabel) 0.0s")
    }

    public func adjustSecondarySubtitleOffsetWithOSD(by delta: Double) {
        session.adjustSecondarySubtitleOffset(by: delta)
        showOSD(
            systemImage: "captions.bubble.fill",
            text: "\(ScenaLocalized.subtitleSecondaryOffsetLabel) \(session.formattedSecondarySubtitleOffset)"
        )
    }

    public func resetSecondarySubtitleOffsetWithOSD() {
        session.resetSecondarySubtitleOffset()
        showOSD(
            systemImage: "captions.bubble.fill",
            text: "\(ScenaLocalized.subtitleSecondaryOffsetLabel) 0.0s"
        )
    }

}

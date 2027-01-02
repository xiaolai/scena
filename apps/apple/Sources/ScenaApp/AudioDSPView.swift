import ScenaDesignSystem
import ScenaEngine
import SwiftUI

/// Shared Audio Boost (`0–200%`), Delay (`-5000...+5000ms`), and 10-Band Graphic EQ controls
/// used in both the Cinema Inspector and `Settings > Playback`.
public struct AudioDSPControlsView: View {
    @Bindable var session: PlaybackSession
    let compact: Bool
    let outputDeviceManager: AudioOutputDeviceManager?
    let onSelectOutputDevice: ((String?) -> Void)?

    public init(
        session: PlaybackSession,
        compact: Bool = false,
        outputDeviceManager: AudioOutputDeviceManager? = nil,
        onSelectOutputDevice: ((String?) -> Void)? = nil
    ) {
        self.session = session
        self.compact = compact
        self.outputDeviceManager = outputDeviceManager
        self.onSelectOutputDevice = onSelectOutputDevice
    }

    private var dspUnavailable: Bool {
        session.currentURL != nil && !session.audioDSPAvailable
    }

    private var volumePercent: Int {
        Int((session.volume * 100).rounded())
    }

    private static func formattedGainLabel(_ raw: Double) -> String {
        let rounded = raw.rounded()
        if abs(rounded) < 0.5 {
            return "0"
        }
        return String(format: "%+.0f", rounded)
    }

    public var body: some View {
        let settings = session.audioDSPSettings

        VStack(alignment: .leading, spacing: compact ? ScenaTokens.Space.xs : ScenaTokens.Space.sm) {
            HStack(spacing: ScenaTokens.Space.sm) {
                Text(ScenaLocalized.audioBoost)
                    .font(.system(size: ScenaTokens.FontSize.footnote))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                Slider(
                    value: Binding(
                        get: { session.volume },
                        set: { session.setVolume($0) }
                    ),
                    in: AudioDSPSettings.minVolume...(dspUnavailable ? 1.0 : AudioDSPSettings.maxVolume)
                )
                .tint(session.volume > 1.001 ? ScenaTokens.Palette.anticipationAmber : Color.accentColor)
                .controlSize(compact ? .small : .regular)
                .accessibilityLabel(ScenaLocalized.audioBoost)
                .accessibilityValue("\(volumePercent)%")

                Text("\(volumePercent)%")
                    .font(.system(size: ScenaTokens.FontSize.footnote, weight: session.volume > 1.001 ? .semibold : .regular).monospacedDigit())
                    .foregroundStyle(session.volume > 1.001 ? ScenaTokens.Palette.anticipationAmber : Color.primary)
                    .lineLimit(1)
                    .fixedSize()
                    .frame(minWidth: ScenaTokens.Space.timeLabelWidth, alignment: .trailing)
            }

            if session.volume > 1.001 {
                Text(ScenaLocalized.audioBoostHint)
                    .font(.system(size: ScenaTokens.FontSize.caption))
                    .foregroundStyle(ScenaTokens.Palette.anticipationAmber)
            }

            if dspUnavailable {
                Label(
                    session.audioDSPUnavailableReason ?? ScenaLocalized.audioDSPUnavailable,
                    systemImage: "exclamationmark.circle"
                )
                .font(.system(size: ScenaTokens.FontSize.caption))
                .foregroundStyle(.secondary)
            }

            if compact {
                VStack(alignment: .leading, spacing: ScenaTokens.Space.xs) {
                    Text(ScenaLocalized.audioDelay)
                        .font(.system(size: ScenaTokens.FontSize.footnote))
                        .foregroundStyle(.secondary)
                    delayControlRow(settings: settings)
                }
            } else {
                HStack(spacing: ScenaTokens.Space.xs) {
                    Text(ScenaLocalized.audioDelay)
                        .font(.system(size: ScenaTokens.FontSize.footnote))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: ScenaTokens.Space.xs)
                    delayControlRow(settings: settings)
                }
            }

            if let delayWarning = session.audioDelayWarning {
                Label(delayWarning, systemImage: "exclamationmark.triangle")
                    .font(.system(size: ScenaTokens.FontSize.caption))
                    .foregroundStyle(ScenaTokens.Palette.anticipationAmber)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: ScenaTokens.Space.sm) {
                Toggle(
                    ScenaLocalized.audioEQEnable,
                    isOn: Binding(
                        get: { settings.eqEnabled },
                        set: { session.setEQEnabled($0) }
                    )
                )
                .toggleStyle(.switch)
                .controlSize(.small)
                .lineLimit(1)
                .fixedSize()
                .disabled(dspUnavailable)

                Spacer(minLength: ScenaTokens.Space.xs)

                Picker(
                    ScenaLocalized.audioEQPreset,
                    selection: Binding(
                        get: { settings.eqPreset },
                        set: { session.selectEQPreset($0) }
                    )
                ) {
                    ForEach(AudioEQPreset.allCases) { preset in
                        Text(preset.localizedDisplayName).tag(preset)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .disabled(dspUnavailable)
            }

            HStack(spacing: compact ? ScenaTokens.Space.none : ScenaTokens.Space.xs) {
                ForEach(0..<AudioDSPSettings.bandCount, id: \.self) { idx in
                    let gain = settings.eqBandsDB.indices.contains(idx) ? settings.eqBandsDB[idx] : 0
                    VStack(spacing: ScenaTokens.Space.badgePadV) {
                        Text(Self.formattedGainLabel(gain))
                            .font(.system(size: ScenaTokens.FontSize.caption).monospacedDigit())
                            .foregroundStyle(abs(gain) >= 0.5 && settings.eqEnabled ? Color.accentColor : Color.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)

                        // Overlay inside an unrotated frame so SwiftUI's layout engine never sees the 88pt unrotated Slider width.
                        Color.clear
                            .frame(height: ScenaTokens.Space.eqSliderHeight)
                            .overlay {
                                Slider(
                                    value: Binding(
                                        get: { session.audioDSPSettings.eqBandsDB.indices.contains(idx) ? session.audioDSPSettings.eqBandsDB[idx] : 0 },
                                        set: { session.setEQBand(index: idx, gainDB: $0) }
                                    ),
                                    in: AudioDSPSettings.minGainDB...AudioDSPSettings.maxGainDB
                                )
                                .frame(width: ScenaTokens.Space.eqSliderHeight)
                                .rotationEffect(.degrees(-90))
                                .controlSize(.mini)
                                .disabled(dspUnavailable)
                                .accessibilityLabel(ScenaLocalized.a11yEQBand(AudioDSPSettings.bandLabels[idx]))
                                .accessibilityValue(ScenaLocalized.a11yDecibels(Self.formattedGainLabel(gain)))
                            }
                            .frame(maxWidth: .infinity)
                            .clipped()

                        Text(AudioDSPSettings.bandLabels[idx])
                            .font(.system(size: ScenaTokens.FontSize.caption).monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, ScenaTokens.Space.xs)

            HStack {
                Spacer()
                Button(ScenaLocalized.audioResetDSP) {
                    session.resetAudioDSP()
                }
                .buttonStyle(.borderless)
                .font(.system(size: ScenaTokens.FontSize.caption))
                .disabled(settings.isBypassed && !settings.eqEnabled && settings.eqPreset == .flat)
            }

            if let manager = outputDeviceManager, let onSelect = onSelectOutputDevice {
                VStack(alignment: .leading, spacing: ScenaTokens.Space.xs) {
                    Picker(
                        ScenaLocalized.audioOutputDevice,
                        selection: Binding(
                            get: { manager.selectedDeviceUID ?? "" },
                            set: { next in
                                onSelect(next.isEmpty ? nil : next)
                            }
                        )
                    ) {
                        Text(ScenaLocalized.audioOutputSystemDefault).tag("")
                        ForEach(manager.devices) { device in
                            Text(device.name).tag(device.uid)
                        }
                    }
                    .pickerStyle(.menu)
                    .controlSize(compact ? .small : .regular)
                    .accessibilityLabel(ScenaLocalized.audioOutputDevice)

                    Text(ScenaLocalized.audioOutputWebChannelNote)
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func delayControlRow(settings: AudioDSPSettings) -> some View {
        HStack(spacing: ScenaTokens.Space.xs) {
            Button("−50") {
                session.adjustAudioDelay(by: -AudioDSPSettings.delayStepMs)
            }
            .controlSize(.small)
            .fixedSize()
            .disabled(dspUnavailable || settings.delayMs <= AudioDSPSettings.minDelayMs)

            Text(Self.formattedDelayLabel(settings.delayMs))
                .font(.system(size: ScenaTokens.FontSize.footnote).monospacedDigit())
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: ScenaTokens.Space.timeLabelWidth, alignment: .center)

            Button("+50") {
                session.adjustAudioDelay(by: AudioDSPSettings.delayStepMs)
            }
            .controlSize(.small)
            .fixedSize()
            .disabled(dspUnavailable || settings.delayMs >= AudioDSPSettings.maxDelayMs)

            Button(ScenaLocalized.audioDelayReset) {
                session.setAudioDelayMs(0)
            }
            .buttonStyle(.borderless)
            .font(.system(size: ScenaTokens.FontSize.caption))
            .fixedSize()
            .disabled(dspUnavailable || settings.delayMs == 0)
        }
    }

    private static func formattedDelayLabel(_ ms: Int) -> String {
        if ms == 0 {
            return "0 ms"
        }
        return String(format: "%+d ms", ms)
    }
}

extension AudioEQPreset {
    var localizedDisplayName: String {
        switch self {
        case .flat: return ScenaLocalized.audioEQPresetFlat
        case .dialogue: return ScenaLocalized.audioEQPresetDialogue
        case .cinema: return ScenaLocalized.audioEQPresetCinema
        case .lateNight: return ScenaLocalized.audioEQPresetLateNight
        case .bassBoost: return ScenaLocalized.audioEQPresetBassBoost
        case .trebleLift: return ScenaLocalized.audioEQPresetTrebleLift
        case .music: return ScenaLocalized.audioEQPresetMusic
        case .custom: return ScenaLocalized.audioEQPresetCustom
        }
    }
}

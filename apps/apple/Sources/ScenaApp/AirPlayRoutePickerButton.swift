import AppKit
import AVFoundation
import AVKit
import ScenaDesignSystem
import SwiftUI

/// Native macOS AirPlay video and AirPlay 2 audio route picker wrapping `AVKit.AVRoutePickerView`.
public struct AirPlayRoutePickerButton: View {
    public let player: AVPlayer
    public let isAudioOnly: Bool
    public let controlSize: CGFloat
    public let normalColor: NSColor
    public let activeColor: NSColor
    public let isEnabled: Bool
    public let disabledTooltip: String?

    public init(
        player: AVPlayer,
        isAudioOnly: Bool = false,
        controlSize: CGFloat? = nil,
        normalColor: NSColor = .labelColor,
        activeColor: NSColor = .controlAccentColor,
        isEnabled: Bool = true,
        disabledTooltip: String? = nil
    ) {
        self.player = player
        self.isAudioOnly = isAudioOnly
        self.controlSize = controlSize ?? ScenaTokens.Space.controlSm
        self.normalColor = normalColor
        self.activeColor = activeColor
        self.isEnabled = isEnabled
        self.disabledTooltip = disabledTooltip
    }

    public var body: some View {
        let tooltip = isEnabled ? ScenaLocalized.actionAirPlay : (disabledTooltip ?? ScenaLocalized.playbackAirplayRequiresAVFoundation)
        AirPlayRoutePickerRepresentable(
            player: player,
            isAudioOnly: isAudioOnly,
            controlSize: controlSize,
            normalColor: normalColor,
            activeColor: activeColor,
            isEnabled: isEnabled,
            tooltip: tooltip
        )
        .frame(width: controlSize, height: controlSize)
        .opacity(isEnabled ? 1.0 : ScenaTokens.Opacity.wallMutedDim)
        .allowsHitTesting(isEnabled)
        .disabled(!isEnabled)
        .help(tooltip)
        .accessibilityLabel(ScenaLocalized.actionAirPlay)
        .accessibilityHint(isEnabled ? "" : tooltip)
    }

    @MainActor
    public static func configure(
        _ picker: AVRoutePickerView,
        player: AVPlayer,
        isAudioOnly: Bool,
        normalColor: NSColor = .labelColor,
        activeColor: NSColor = .controlAccentColor,
        isEnabled: Bool = true,
        tooltip: String? = nil
    ) {
        // AVRoutePickerView.prioritizesVideoDevices is API_UNAVAILABLE(macos) in the macOS SDK;
        // binding `player` lets AppKit route both AirPlay video and AirPlay 2 audio natively.
        _ = isAudioOnly
        if picker.player !== player {
            picker.player = player
        }
        picker.isRoutePickerButtonBordered = false
        picker.setRoutePickerButtonColor(isEnabled ? normalColor : .disabledControlTextColor, for: .normal)
        picker.setRoutePickerButtonColor(isEnabled ? .labelColor : .disabledControlTextColor, for: .normalHighlighted)
        picker.setRoutePickerButtonColor(activeColor, for: .active)
        picker.setRoutePickerButtonColor(activeColor, for: .activeHighlighted)
        picker.toolTip = tooltip ?? (isEnabled ? ScenaLocalized.actionAirPlay : ScenaLocalized.playbackAirplayRequiresAVFoundation)
    }
}

private struct AirPlayRoutePickerRepresentable: NSViewRepresentable {
    let player: AVPlayer
    let isAudioOnly: Bool
    let controlSize: CGFloat
    let normalColor: NSColor
    let activeColor: NSColor
    let isEnabled: Bool
    let tooltip: String

    func makeNSView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        AirPlayRoutePickerButton.configure(
            picker,
            player: player,
            isAudioOnly: isAudioOnly,
            normalColor: normalColor,
            activeColor: activeColor,
            isEnabled: isEnabled,
            tooltip: tooltip
        )
        return picker
    }

    func updateNSView(_ nsView: AVRoutePickerView, context: Context) {
        AirPlayRoutePickerButton.configure(
            nsView,
            player: player,
            isAudioOnly: isAudioOnly,
            normalColor: normalColor,
            activeColor: activeColor,
            isEnabled: isEnabled,
            tooltip: tooltip
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AVRoutePickerView, context: Context) -> CGSize? {
        CGSize(width: controlSize, height: controlSize)
    }
}

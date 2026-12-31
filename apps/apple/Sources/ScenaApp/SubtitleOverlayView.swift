import ScenaDesignSystem
import ScenaEngine
import SwiftUI

public extension SubtitleFontFamily {
    var displayName: String {
        switch self {
        case .system: return ScenaLocalized.subtitleFontSystem
        case .pingFangSC: return ScenaLocalized.subtitleFontPingFangSC
        case .hiraginoSans: return ScenaLocalized.subtitleFontHiraginoSans
        case .rounded: return ScenaLocalized.subtitleFontRounded
        case .serif: return ScenaLocalized.subtitleFontSerif
        case .monospaced: return ScenaLocalized.subtitleFontMonospaced
        }
    }

    func font(size: CGFloat, weight: SubtitleFontWeight) -> Font {
        let swiftWeight = weight.swiftUIWeight
        switch self {
        case .system:
            return .system(size: size, weight: swiftWeight, design: .default)
        case .pingFangSC:
            return .custom("PingFang SC", size: size).weight(swiftWeight)
        case .hiraginoSans:
            return .custom("Hiragino Sans", size: size).weight(swiftWeight)
        case .rounded:
            return .system(size: size, weight: swiftWeight, design: .rounded)
        case .serif:
            return .system(size: size, weight: swiftWeight, design: .serif)
        case .monospaced:
            return .system(size: size, weight: swiftWeight, design: .monospaced)
        }
    }
}

public extension SubtitleFontWeight {
    var displayName: String {
        switch self {
        case .regular: return ScenaLocalized.subtitleWeightRegular
        case .medium: return ScenaLocalized.subtitleWeightMedium
        case .semibold: return ScenaLocalized.subtitleWeightSemibold
        case .bold: return ScenaLocalized.subtitleWeightBold
        }
    }

    var swiftUIWeight: Font.Weight {
        switch self {
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        }
    }
}

public extension SubtitleTextColor {
    var displayName: String {
        switch self {
        case .white: return ScenaLocalized.subtitleColorWhite
        case .cinemaYellow: return ScenaLocalized.subtitleColorCinemaYellow
        case .cyan: return ScenaLocalized.subtitleColorCyan
        }
    }

    var swiftUIColor: Color {
        switch self {
        case .white:
            return ScenaTokens.Palette.cinemaText
        case .cinemaYellow:
            return ScenaTokens.Palette.subtitleYellow
        case .cyan:
            return ScenaTokens.Palette.subtitleCyan
        }
    }
}

public extension SubtitleBackdropStyle {
    var displayName: String {
        switch self {
        case .cinemaShadow: return ScenaLocalized.subtitleBackdropCinemaShadow
        case .translucentPill: return ScenaLocalized.subtitleBackdropTranslucentPill
        case .highContrastBox: return ScenaLocalized.subtitleBackdropHighContrastBox
        }
    }
}

public extension SubtitleVerticalPosition {
    var displayName: String {
        switch self {
        case .bottom: return ScenaLocalized.subtitlePositionBottom
        case .lower: return ScenaLocalized.subtitlePositionLower
        case .top: return ScenaLocalized.subtitlePositionTop
        }
    }
}

public extension SubtitleSizePreset {
    var displayName: String {
        switch self {
        case .small: return ScenaLocalized.subtitleSizeSmall
        case .medium: return ScenaLocalized.subtitleSizeMedium
        case .large: return ScenaLocalized.subtitleSizeLarge
        case .extraLarge: return ScenaLocalized.subtitleSizeExtraLarge
        }
    }
}

/// Reusable dual-subtitle renderer shared by Cinema, Mini-Player, and the Settings live preview card.
/// Never intercepts pointer events, honors `SubtitleAppearance`, scales proportionally to stage height,
/// renders Secondary cues at `0.82×` size / `0.92` opacity, and elevates to a high-contrast box for Reduce Transparency.
public struct SubtitleOverlayView: View {
    public static let secondaryScaleFactor: CGFloat = 0.82
    public static let secondaryOpacity: Double = 0.92

    let text: String?
    let secondaryText: String?
    let secondaryTopAnchored: Bool
    let compact: Bool
    let bottomLift: CGFloat
    let appearance: SubtitleAppearance
    let stageHeight: CGFloat
    let topSafeInset: CGFloat

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        text: String?,
        secondaryText: String? = nil,
        secondaryTopAnchored: Bool = false,
        compact: Bool = false,
        bottomLift: CGFloat,
        appearance: SubtitleAppearance = .default,
        stageHeight: CGFloat? = nil,
        topSafeInset: CGFloat? = nil
    ) {
        self.text = text
        self.secondaryText = secondaryText
        self.secondaryTopAnchored = secondaryTopAnchored
        self.compact = compact
        self.bottomLift = bottomLift
        self.appearance = appearance
        self.stageHeight = stageHeight ?? ScenaTokens.Space.windowDefaultHeight
        self.topSafeInset = topSafeInset ?? (ScenaTokens.Space.toolbarHeight + ScenaTokens.Space.base)
    }

    private var effectiveBackdrop: SubtitleBackdropStyle {
        if compact {
            return reduceTransparency ? .highContrastBox : .cinemaShadow
        }
        if reduceTransparency && appearance.backdropStyle != .highContrastBox {
            return .highContrastBox
        }
        return appearance.backdropStyle
    }

    private var computedFontSize: CGFloat {
        compact
            ? CGFloat(appearance.compactMiniPlayerFontSize())
            : CGFloat(appearance.scaledFontSize(forStageHeight: Double(stageHeight)))
    }

    private var secondaryFontSize: CGFloat {
        computedFontSize * Self.secondaryScaleFactor
    }

    private var resolvedBottomPadding: CGFloat {
        guard !compact else { return bottomLift }
        let marginFraction = CGFloat(appearance.verticalMarginPercent / 100.0)
        let baseMargin: CGFloat
        switch appearance.verticalPosition {
        case .bottom:
            baseMargin = stageHeight * marginFraction
        case .lower:
            baseMargin = stageHeight * max(0.02, marginFraction * 0.5)
        case .top:
            return ScenaTokens.Space.none
        }
        return max(baseMargin, bottomLift)
    }

    private var resolvedTopPadding: CGFloat {
        guard !compact else { return ScenaTokens.Space.none }
        let marginFraction = CGFloat(appearance.verticalMarginPercent / 100.0)
        return max(topSafeInset, stageHeight * marginFraction)
    }

    public var body: some View {
        let primaryIsTop = !compact && appearance.verticalPosition == .top
        let alignment: Alignment = primaryIsTop ? .top : .bottom
        let hasPrimary = text.map { !$0.isEmpty } ?? false
        let hasSecondary = !compact && (secondaryText.map { !$0.isEmpty } ?? false)

        ZStack {
            if hasSecondary && secondaryTopAnchored, let sec = secondaryText {
                SubtitleStyledText(
                    text: sec,
                    fontSize: secondaryFontSize,
                    appearance: appearance,
                    backdrop: effectiveBackdrop,
                    compact: false
                )
                .opacity(Self.secondaryOpacity)
                .padding(.horizontal, ScenaTokens.Space.lg)
                .padding(.top, resolvedTopPadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .transition(.opacity)
                .accessibilityLabel(sec)
            }

            if hasPrimary || (hasSecondary && !secondaryTopAnchored) {
                VStack(spacing: ScenaTokens.Space.subtitleDualStackGap) {
                    if hasSecondary && !secondaryTopAnchored, let sec = secondaryText {
                        SubtitleStyledText(
                            text: sec,
                            fontSize: secondaryFontSize,
                            appearance: appearance,
                            backdrop: effectiveBackdrop,
                            compact: false
                        )
                        .opacity(Self.secondaryOpacity)
                        .accessibilityLabel(sec)
                    }
                    if hasPrimary, let pri = text {
                        SubtitleStyledText(
                            text: pri,
                            fontSize: computedFontSize,
                            appearance: appearance,
                            backdrop: effectiveBackdrop,
                            compact: compact
                        )
                        .accessibilityLabel(pri)
                    }
                }
                .padding(.horizontal, compact ? ScenaTokens.Space.miniEdgeInset : ScenaTokens.Space.lg)
                .padding(.top, primaryIsTop ? resolvedTopPadding : ScenaTokens.Space.none)
                .padding(.bottom, primaryIsTop ? ScenaTokens.Space.none : resolvedBottomPadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .animation(reduceMotion ? nil : ScenaTokens.Motion.lightsDownEase, value: bottomLift)
        .animation(reduceMotion ? nil : ScenaTokens.Motion.subtleSnap, value: text)
        .animation(reduceMotion ? nil : ScenaTokens.Motion.subtleSnap, value: secondaryText)
    }
}

/// Core styled subtitle text run shared by overlays and the Settings live preview card.
public struct SubtitleStyledText: View {
    public let text: String
    public let fontSize: CGFloat
    public let appearance: SubtitleAppearance
    public let backdrop: SubtitleBackdropStyle
    public let compact: Bool

    public init(
        text: String,
        fontSize: CGFloat,
        appearance: SubtitleAppearance,
        backdrop: SubtitleBackdropStyle,
        compact: Bool = false
    ) {
        self.text = text
        self.fontSize = fontSize
        self.appearance = appearance
        self.backdrop = backdrop
        self.compact = compact
    }

    public var body: some View {
        let padH = compact ? ScenaTokens.Space.subtitleMiniPadH : ScenaTokens.Space.subtitlePadH
        let padV = compact ? ScenaTokens.Space.subtitleMiniPadV : ScenaTokens.Space.subtitlePadV
        let baseText = Text(text)
            .font(appearance.fontFamily.font(size: fontSize, weight: appearance.fontWeight))
            .foregroundStyle(appearance.textColor.swiftUIColor)
            .multilineTextAlignment(.center)
            .lineSpacing(compact ? ScenaTokens.Space.badgePadV : ScenaTokens.Space.xs)
            .lineLimit(compact ? 2 : nil)
            .minimumScaleFactor(compact ? 0.85 : 1.0)
            .frame(maxWidth: compact ? .infinity : ScenaTokens.Space.subtitleMaxWidth)

        switch backdrop {
        case .cinemaShadow:
            baseText
                .shadow(color: ScenaTokens.Palette.subtitleShadow, radius: ScenaTokens.Shadow.sm, x: ScenaTokens.Space.none, y: ScenaTokens.Space.strokeThin)
        case .translucentPill:
            baseText
                .padding(.horizontal, padH)
                .padding(.vertical, padV)
                .background(
                    ScenaTokens.Palette.cinemaSurface.opacity(ScenaTokens.Opacity.subtitleScrim),
                    in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.subtitle, style: .continuous)
                )
        case .highContrastBox:
            baseText
                .padding(.horizontal, padH)
                .padding(.vertical, padV)
                .background(
                    ScenaTokens.Palette.subtitleHighContrast,
                    in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.subtitle, style: .continuous)
                )
        }
    }
}

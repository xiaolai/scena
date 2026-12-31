import CoreGraphics
import SpinaGenerated
import SwiftUI

/// Single typed facade over Spina-generated tokens and defaults.
/// Zero raw layout constants live here — all dimensions derive from `SpinaGenerated.ScenaTokens`.
public enum ScenaTokens {
    public typealias Space = SpinaGenerated.ScenaTokens.Space
    public typealias Radius = SpinaGenerated.ScenaTokens.Radius
    public typealias Shadow = SpinaGenerated.ScenaTokens.Shadow
    public typealias FontSize = SpinaGenerated.ScenaTokens.FontSize
    public typealias MotionMs = SpinaGenerated.ScenaTokens.MotionMs
    public typealias Defaults = SpinaDefaults

    public enum Opacity {
        public static let hairline: Double = Double(SpinaGenerated.ScenaTokens.Opacity.hairline)
        public static let subtleFill: Double = Double(SpinaGenerated.ScenaTokens.Opacity.subtleFill)
        public static let badgeFill: Double = Double(SpinaGenerated.ScenaTokens.Opacity.badgeFill)
        public static let cardStroke: Double = Double(SpinaGenerated.ScenaTokens.Opacity.cardStroke)
        public static let curveFill: Double = Double(SpinaGenerated.ScenaTokens.Opacity.curveFill)
        public static let curveStroke: Double = Double(SpinaGenerated.ScenaTokens.Opacity.curveStroke)
        public static let overlayBackdrop: Double = Double(SpinaGenerated.ScenaTokens.Opacity.overlayBackdrop)
        public static let wallScrim: Double = Double(SpinaGenerated.ScenaTokens.Opacity.wallScrim)
        public static let wallChipFill: Double = Double(SpinaGenerated.ScenaTokens.Opacity.wallChipFill)
        public static let wallRimIdle: Double = Double(SpinaGenerated.ScenaTokens.Opacity.wallRimIdle)
        public static let wallRimActive: Double = Double(SpinaGenerated.ScenaTokens.Opacity.wallRimActive)
        public static let wallRimGlowLow: Double = Double(SpinaGenerated.ScenaTokens.Opacity.wallRimGlowLow)
        public static let wallRimGlowHigh: Double = Double(SpinaGenerated.ScenaTokens.Opacity.wallRimGlowHigh)
        public static let wallMutedDim: Double = Double(SpinaGenerated.ScenaTokens.Opacity.wallMutedDim)
        public static let liveDotActive: Double = Double(SpinaGenerated.ScenaTokens.Opacity.liveDotActive)
        public static let subtitleScrim: Double = Double(SpinaGenerated.ScenaTokens.Opacity.subtitleScrim)
        public static let hudScrimBottom: Double = Double(SpinaGenerated.ScenaTokens.Opacity.hudScrimBottom)
        public static let miniScrimTop: Double = Double(SpinaGenerated.ScenaTokens.Opacity.miniScrimTop)
        public static let miniScrimBottom: Double = Double(SpinaGenerated.ScenaTokens.Opacity.miniScrimBottom)
        public static let chromeVisible: Double = Double(SpinaGenerated.ScenaTokens.Opacity.chromeVisible)
        public static let chromeHidden: Double = Double(SpinaGenerated.ScenaTokens.Opacity.chromeHidden)
    }

    public enum ZIndex {
        public static let base: Double = Double(SpinaGenerated.ScenaTokens.ZIndex.base)
        public static let hud: Double = Double(SpinaGenerated.ScenaTokens.ZIndex.hud)
        public static let modal: Double = Double(SpinaGenerated.ScenaTokens.ZIndex.modal)
        public static let toast: Double = Double(SpinaGenerated.ScenaTokens.ZIndex.toast)
    }

    public enum Palette {
        private static func nsColor(argb: UInt32) -> NSColor {
            NSColor(
                srgbRed: CGFloat((argb >> 16) & 0xFF) / 255.0,
                green: CGFloat((argb >> 8) & 0xFF) / 255.0,
                blue: CGFloat(argb & 0xFF) / 255.0,
                alpha: CGFloat((argb >> 24) & 0xFF) / 255.0
            )
        }

        private static func color(argb: UInt32) -> Color {
            Color(
                .sRGB,
                red: Double((argb >> 16) & 0xFF) / 255.0,
                green: Double((argb >> 8) & 0xFF) / 255.0,
                blue: Double(argb & 0xFF) / 255.0,
                opacity: Double((argb >> 24) & 0xFF) / 255.0
            )
        }

        private static func dynamicColor(lightARGB: UInt32, darkARGB: UInt32) -> Color {
            let light = nsColor(argb: lightARGB)
            let dark = nsColor(argb: darkARGB)
            return Color(nsColor: NSColor(name: nil) { appearance in
                let match = appearance.bestMatch(from: [
                    .darkAqua,
                    .vibrantDark,
                    .accessibilityHighContrastDarkAqua,
                    .accessibilityHighContrastVibrantDark,
                    .aqua,
                    .vibrantLight,
                    .accessibilityHighContrastAqua,
                    .accessibilityHighContrastVibrantLight,
                ])
                switch match {
                case .darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark:
                    return dark
                default:
                    return light
                }
            })
        }

        public static let curveAccent = dynamicColor(
            lightARGB: SpinaGenerated.ScenaTokens.LightColorARGB.curveAccent,
            darkARGB: SpinaGenerated.ScenaTokens.DarkColorARGB.curveAccent
        )
        public static let bookmarkGold = dynamicColor(
            lightARGB: SpinaGenerated.ScenaTokens.LightColorARGB.bookmarkGold,
            darkARGB: SpinaGenerated.ScenaTokens.DarkColorARGB.bookmarkGold
        )
        public static let anticipationAmber = dynamicColor(
            lightARGB: SpinaGenerated.ScenaTokens.LightColorARGB.anticipationAmber,
            darkARGB: SpinaGenerated.ScenaTokens.DarkColorARGB.anticipationAmber
        )
        public static let favoriteRose = dynamicColor(
            lightARGB: SpinaGenerated.ScenaTokens.LightColorARGB.favoriteRose,
            darkARGB: SpinaGenerated.ScenaTokens.DarkColorARGB.favoriteRose
        )
        public static let superFavoriteViolet = dynamicColor(
            lightARGB: SpinaGenerated.ScenaTokens.LightColorARGB.superFavoriteViolet,
            darkARGB: SpinaGenerated.ScenaTokens.DarkColorARGB.superFavoriteViolet
        )
        public static let cinemaStage = color(argb: SpinaGenerated.ScenaTokens.DarkColorARGB.background)
        public static let obsidianSurface = color(argb: SpinaGenerated.ScenaTokens.DarkColorARGB.surface)
        public static let obsidianChrome = color(argb: SpinaGenerated.ScenaTokens.DarkColorARGB.chrome)
        public static let cinemaSurface = color(argb: SpinaGenerated.ScenaTokens.DarkColorARGB.cinemaSurface)
        public static let cinemaText = color(argb: SpinaGenerated.ScenaTokens.DarkColorARGB.cinemaText)
        public static let cinemaSubText = color(argb: SpinaGenerated.ScenaTokens.DarkColorARGB.cinemaSubText)
        public static let subtitleShadow = color(argb: SpinaGenerated.ScenaTokens.DarkColorARGB.subtitleShadow)
        public static let subtitleHighContrast = color(argb: SpinaGenerated.ScenaTokens.DarkColorARGB.subtitleHighContrast)
        public static let subtitleYellow = color(argb: SpinaGenerated.ScenaTokens.DarkColorARGB.bookmarkGold)
        public static let subtitleCyan = color(argb: SpinaGenerated.ScenaTokens.DarkColorARGB.primary)
        public static let abLoopRange = color(argb: SpinaGenerated.ScenaTokens.DarkColorARGB.abLoopRange)

        public static func canvasBackground(for colorScheme: ColorScheme) -> Color {
            colorScheme == .dark
                ? color(argb: SpinaGenerated.ScenaTokens.DarkColorARGB.background)
                : color(argb: SpinaGenerated.ScenaTokens.LightColorARGB.background)
        }

        public static func cardSurface(for colorScheme: ColorScheme) -> Color {
            colorScheme == .dark
                ? color(argb: SpinaGenerated.ScenaTokens.DarkColorARGB.surface)
                : color(argb: SpinaGenerated.ScenaTokens.LightColorARGB.surface)
        }

        public static func chromeBackground(for colorScheme: ColorScheme) -> Color {
            colorScheme == .dark
                ? color(argb: SpinaGenerated.ScenaTokens.DarkColorARGB.chrome)
                : color(argb: SpinaGenerated.ScenaTokens.LightColorARGB.chrome)
        }

        public static let obsidianUnderPageNSColor = nsColor(argb: SpinaGenerated.ScenaTokens.DarkColorARGB.background)

        public static let lightUnderPageNSColor = nsColor(argb: SpinaGenerated.ScenaTokens.LightColorARGB.background)

        public static func underPageNSColor(for colorScheme: ColorScheme) -> NSColor {
            colorScheme == .dark ? obsidianUnderPageNSColor : lightUnderPageNSColor
        }

        private static func makeSRGB(_ argb: UInt32) -> CGColor {
            CGColor(
                srgbRed: CGFloat((argb >> 16) & 0xFF) / 255.0,
                green: CGFloat((argb >> 8) & 0xFF) / 255.0,
                blue: CGFloat(argb & 0xFF) / 255.0,
                alpha: CGFloat((argb >> 24) & 0xFF) / 255.0
            )
        }

        public static let iconIndigoTopCG = makeSRGB(SpinaGenerated.ScenaTokens.DarkColorARGB.iconIndigoTop)
        public static let iconIndigoBottomCG = makeSRGB(SpinaGenerated.ScenaTokens.DarkColorARGB.iconIndigoBottom)

        public static let windowBackground = Color(nsColor: .windowBackgroundColor)
        public static let controlBackground = Color(nsColor: .controlBackgroundColor)
        public static let separator = Color(nsColor: .separatorColor)
    }

    public enum Motion {
        public static let fastSeconds: Double = Double(MotionMs.fast) / 1000.0
        public static let baseSeconds: Double = Double(MotionMs.base) / 1000.0
        public static let wallMorphResponse: Double = Double(MotionMs.wallMorph) / 1000.0
        public static let wallCrossfadeSeconds: Double = Double(MotionMs.wallCrossfade) / 1000.0
        public static let wallAnticipationSeconds: Double = Double(MotionMs.wallAnticipation) / 1000.0
        public static let wallUndoToastSeconds: Double = Double(MotionMs.wallUndoToast) / 1000.0
        public static let osdDisplaySeconds: Double = Double(MotionMs.osdDisplay) / 1000.0
        public static let subtleSnap: Animation = .snappy(duration: fastSeconds)
        public static let lightsDownEase: Animation = .easeInOut(duration: 0.25)
        public static let wallMorphSpring: Animation = .spring(response: wallMorphResponse, dampingFraction: 0.88)
        public static let wallAnticipationPulse: Animation = .easeInOut(duration: 0.85).repeatForever(autoreverses: true)
    }

    public enum Wall {
        public static let heroWidthRatio: Double = Double(Space.wallHeroPercent) / 100.0
        public static let maxGridSide: Int = 4
        public static let maxTilesPerPage: Int = 16
        public static let diamondRotationDegrees: Double = 45
        public static let hudMinTileWidth: CGFloat = 280
        public static let fullChromeMinTileWidth: CGFloat = 340
    }

    public static let miniAspectRatio: CGFloat = Space.miniDefaultWidth / Space.miniDefaultHeight
}

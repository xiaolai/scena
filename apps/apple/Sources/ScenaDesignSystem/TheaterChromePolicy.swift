import CoreGraphics
import Foundation
import SwiftUI

/// User-configurable appearance mode. Defaults to `.dark` obsidian theater canvas.
public enum ScenaAppearanceMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case dark
    case system
    case light

    public var id: String { rawValue }

    public static let defaultMode: ScenaAppearanceMode = .dark

    public var colorScheme: ColorScheme? {
        switch self {
        case .dark: return .dark
        case .system: return nil
        case .light: return .light
        }
    }

    public var displayName: String {
        switch self {
        case .dark: return ScenaLocalized.settingsAppearanceDark
        case .system: return ScenaLocalized.settingsAppearanceSystem
        case .light: return ScenaLocalized.settingsAppearanceLight
        }
    }

    public static func parse(_ raw: String?) -> ScenaAppearanceMode {
        guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              let mode = ScenaAppearanceMode(rawValue: normalized) else {
            return .defaultMode
        }
        return mode
    }
}

/// High-level workspace routes driving contextual toolbar items and Lights-Down chrome.
public enum TheaterRoute: String, CaseIterable, Equatable, Sendable {
    case library
    case podcasts
    case cinema
    case tubeWall
    case webChannel
}

/// Strict contextual toolbar items permitted per route (zero dead buttons).
public enum TheaterToolbarItem: String, Equatable, Sendable {
    case webNavControls
    case webRegionMenu
    case webOverflowMenu
    case addFolder
    case openFile
    case openURL
    case refreshLibrary
    case inspectorToggle
    case miniPlayer
    case tubeWallOpenFolder
    case tubeWallStreamURL
    case tubeWallDirectorMenu
    case podcastsAddFeed
    case podcastsRefresh
}

public enum TheaterToolbarPolicy {
    public static func items(
        for route: TheaterRoute,
        hasRegionPresets: Bool = false,
        canRefreshLibrary: Bool = false
    ) -> [TheaterToolbarItem] {
        switch route {
        case .library:
            var list: [TheaterToolbarItem] = [.addFolder, .openFile, .openURL]
            if canRefreshLibrary {
                list.append(.refreshLibrary)
            }
            return list
        case .podcasts:
            return [.podcastsAddFeed, .podcastsRefresh]
        case .cinema:
            return [.inspectorToggle]
        case .webChannel:
            return [.webNavControls, .webOverflowMenu]
        case .tubeWall:
            return [.tubeWallOpenFolder, .tubeWallStreamURL, .tubeWallDirectorMenu]
        }
    }
}

public struct TheaterChromeInput: Equatable, Sendable {
    public var route: TheaterRoute
    public var isPlaying: Bool
    public var isWebWatchRoute: Bool
    public var pointerAtTopEdge: Bool
    public var pointerIdleSeconds: Double
    public var userSidebarOverride: Bool?
    public var sidebarOpen: Bool
    public var inspectorVisible: Bool
    public var isHUDInteractionLocked: Bool
    public var isWebFullscreen: Bool

    public init(
        route: TheaterRoute,
        isPlaying: Bool = false,
        isWebWatchRoute: Bool = false,
        pointerAtTopEdge: Bool = false,
        pointerIdleSeconds: Double = 0,
        userSidebarOverride: Bool? = nil,
        sidebarOpen: Bool = true,
        inspectorVisible: Bool = false,
        isHUDInteractionLocked: Bool = false,
        isWebFullscreen: Bool = false
    ) {
        self.route = route
        self.isPlaying = isPlaying
        self.isWebWatchRoute = isWebWatchRoute
        self.pointerAtTopEdge = pointerAtTopEdge
        self.pointerIdleSeconds = pointerIdleSeconds
        self.userSidebarOverride = userSidebarOverride
        self.sidebarOpen = sidebarOpen
        self.inspectorVisible = inspectorVisible
        self.isHUDInteractionLocked = isHUDInteractionLocked
        self.isWebFullscreen = isWebFullscreen
    }
}

public struct TheaterChromeOutput: Equatable, Sendable {
    public let isLightsDown: Bool
    public let effectiveSidebarVisible: Bool
    public let chromeOpacity: Double
    public let isEdgeToEdge: Bool
    public let showsTopToolbarContent: Bool

    public var fadesNativeTitlebar: Bool {
        isEdgeToEdge && isLightsDown && chromeOpacity < 0.01
    }

    public init(
        isLightsDown: Bool,
        effectiveSidebarVisible: Bool,
        chromeOpacity: Double,
        isEdgeToEdge: Bool,
        showsTopToolbarContent: Bool
    ) {
        self.isLightsDown = isLightsDown
        self.effectiveSidebarVisible = effectiveSidebarVisible
        self.chromeOpacity = chromeOpacity
        self.isEdgeToEdge = isEdgeToEdge
        self.showsTopToolbarContent = showsTopToolbarContent
    }
}

/// Pure testable state machine governing automatic Lights-Down screening mode and native toolbar chrome.
public enum TheaterChromePolicy {
    public static let idleFadeThresholdSeconds: Double = 2.0
    public static let topEdgePeekHeight: CGFloat = ScenaTokens.Space.edgePeekZone
    public static let topScrimHeight: CGFloat = ScenaTokens.Space.toolbarHeight * 2

    public static func isWebWatchURL(_ url: URL?) -> Bool {
        guard let url else { return false }
        let components = url.path
            .lowercased()
            .split(separator: "/")
            .map(String.init)
        guard !components.isEmpty else { return false }
        let watchTokens: Set<String> = ["watch", "player", "playback"]
        return components.contains(where: { watchTokens.contains($0) })
    }

    public static func resolve(_ input: TheaterChromeInput) -> TheaterChromeOutput {
        switch input.route {
        case .library, .podcasts:
            return TheaterChromeOutput(
                isLightsDown: false,
                effectiveSidebarVisible: input.userSidebarOverride ?? input.sidebarOpen,
                chromeOpacity: ScenaTokens.Opacity.chromeVisible,
                isEdgeToEdge: false,
                showsTopToolbarContent: true
            )
        case .webChannel:
            if input.isWebFullscreen {
                return TheaterChromeOutput(
                    isLightsDown: true,
                    effectiveSidebarVisible: false,
                    chromeOpacity: ScenaTokens.Opacity.chromeHidden,
                    isEdgeToEdge: true,
                    showsTopToolbarContent: false
                )
            }
            let isLightsDown = input.isPlaying && input.isWebWatchRoute
            let effectiveSidebarVisible = input.userSidebarOverride ?? input.sidebarOpen
            let shouldFade = isLightsDown
                && !input.inspectorVisible
                && !input.isHUDInteractionLocked
                && !input.pointerAtTopEdge
                && input.pointerIdleSeconds >= idleFadeThresholdSeconds
                && !effectiveSidebarVisible
            let chromeOpacity = shouldFade ? ScenaTokens.Opacity.chromeHidden : ScenaTokens.Opacity.chromeVisible
            return TheaterChromeOutput(
                isLightsDown: isLightsDown,
                effectiveSidebarVisible: effectiveSidebarVisible,
                chromeOpacity: chromeOpacity,
                isEdgeToEdge: input.isWebWatchRoute && !effectiveSidebarVisible,
                showsTopToolbarContent: chromeOpacity > 0.01
            )
        case .cinema:
            let isLightsDown = input.isPlaying
            let effectiveSidebarVisible = input.userSidebarOverride ?? false
            let shouldFade = isLightsDown
                && !input.inspectorVisible
                && !input.isHUDInteractionLocked
                && !input.pointerAtTopEdge
                && input.pointerIdleSeconds >= idleFadeThresholdSeconds
                && !effectiveSidebarVisible
            let chromeOpacity = shouldFade ? ScenaTokens.Opacity.chromeHidden : ScenaTokens.Opacity.chromeVisible
            return TheaterChromeOutput(
                isLightsDown: isLightsDown,
                effectiveSidebarVisible: effectiveSidebarVisible,
                chromeOpacity: chromeOpacity,
                isEdgeToEdge: !effectiveSidebarVisible,
                showsTopToolbarContent: chromeOpacity > 0.01
            )
        case .tubeWall:
            let isLightsDown = input.isPlaying
            let effectiveSidebarVisible = input.userSidebarOverride ?? input.sidebarOpen
            let shouldFade = isLightsDown
                && !input.inspectorVisible
                && !input.isHUDInteractionLocked
                && !input.pointerAtTopEdge
                && input.pointerIdleSeconds >= idleFadeThresholdSeconds
                && !effectiveSidebarVisible
            let chromeOpacity = shouldFade ? ScenaTokens.Opacity.chromeHidden : ScenaTokens.Opacity.chromeVisible
            return TheaterChromeOutput(
                isLightsDown: isLightsDown,
                effectiveSidebarVisible: effectiveSidebarVisible,
                chromeOpacity: chromeOpacity,
                isEdgeToEdge: !effectiveSidebarVisible,
                showsTopToolbarContent: chromeOpacity > 0.01
            )
        }
    }

    public static func isPointerInTopEdgePeekZone(
        locationYInWindow: CGFloat,
        windowHeight: CGFloat,
        peekHeight: CGFloat = topEdgePeekHeight
    ) -> Bool {
        guard windowHeight > 0 else { return false }
        return locationYInWindow >= max(0, windowHeight - peekHeight) && locationYInWindow <= windowHeight
    }
}

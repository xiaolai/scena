import AppKit
import Darwin
import Foundation
import Observation
import TubeWallCore
import ScenaDesignSystem
import ScenaPluginSDK

public enum DirectorPreset: String, CaseIterable, Identifiable, Sendable {
    case calm
    case balanced
    case energetic

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .calm: return ScenaLocalized.wallDirectorPresetCalm
        case .balanced: return ScenaLocalized.wallDirectorPresetBalanced
        case .energetic: return ScenaLocalized.wallDirectorPresetEnergetic
        }
    }

    public var timing: (minHold: Double, maxHold: Double, cooldown: Double) {
        switch self {
        case .calm: return (25, 60, 60)
        case .balanced: return (12, 35, 35)
        case .energetic: return (6, 18, 15)
        }
    }
}

public enum WallSourceMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case libraryFolders
    case favorites
    case bestMoments
    case streamURL

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .libraryFolders: return ScenaLocalized.wallSourceLibrary
        case .favorites: return ScenaLocalized.wallSourceFavorites
        case .bestMoments: return ScenaLocalized.wallSourceBestMoments
        case .streamURL: return ScenaLocalized.wallSourceStreamURL
        }
    }

    public var systemImage: String {
        switch self {
        case .libraryFolders: return "folder"
        case .favorites: return "heart.fill"
        case .bestMoments: return "bookmark.fill"
        case .streamURL: return "globe"
        }
    }

    public static func parse(_ raw: String) -> WallSourceMode? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "library", "libraryfolders", "folders": return .libraryFolders
        case "favorites", "fav", "favs": return .favorites
        case "bestmoments", "best-moments", "best", "bookmarks": return .bestMoments
        case "stream", "streamurl", "url": return .streamURL
        default: return nil
        }
    }
}

public struct StreamTileItem: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let streamURL: String
    public let title: String
    public let duration: Double
    public let httpHeaders: [String: String]?
    public let overlay: ExternalTimelineOverlay?
}

struct TubeWallPersistedSettings: Codable {
    var layoutStyle: WallLayoutStyle
    var directorMode: DirectorMode
    var sourceMode: WallSourceMode
    var minHoldSec: Double
    var maxHoldSec: Double
    var cooldownSec: Double
    var preCueEnabled: Bool
    var audioCrossfadeEnabled: Bool
    var styleDriftEnabled: Bool
    var randomIntervalSec: Double
    var favoritesDirPath: String
    var hasExplicitFavoritesDirOverride: Bool?
    var manualFolderPaths: [String]
    var globalMuted: Bool
    var knownCollections: [String]
    var isControlsPinned: Bool?
}

public struct WallFolderScanReport: Sendable, Equatable {
    public let playableURLs: [URL]
    public let skippedVideoCount: Int
    public let truncated: Bool

    public init(playableURLs: [URL], skippedVideoCount: Int, truncated: Bool = false) {
        self.playableURLs = playableURLs
        self.skippedVideoCount = skippedVideoCount
        self.truncated = truncated
    }
}


extension WallTileController {
    func overlayInit(_ overlay: ExternalTimelineOverlay?) {
        self.activityOverlay = overlay
    }
}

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

public enum WorkspaceMode: Equatable, Hashable, Identifiable, Sendable {
    case library
    case recentlyWatched
    case cinema
    case stage(pluginID: String)
    case webChannel(pluginID: String)

    public var id: String {
        switch self {
        case .library: return "library"
        case .recentlyWatched: return "recentlyWatched"
        case .cinema: return "cinema"
        case .stage(let pluginID): return "stage:\(pluginID)"
        case .webChannel(let pluginID): return "channel:\(pluginID)"
        }
    }
}

public enum SettingsTab: Hashable, Sendable, CaseIterable {
    case general
    case playback
    case channels
    case plugins
    case videoWall
    case ratings

    public static func resolve(_ raw: String, pluginTabs: [PluginSettingsTab] = []) -> SettingsTab {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "general": return .general
        case "playback": return .playback
        case "channels", "netflix", "primevideo", "prime":
            return .channels
        case "plugins":
            return .plugins
        case "videowall", "video-wall", "video wall", "tubewall", "wall":
            return .videoWall
        case "ratings", "imdb", "douban", "tmdb":
            return .ratings
        default:
            if normalized.contains("tubewall") || normalized.contains("wall") {
                return .videoWall
            }
            if normalized.contains("rating") || normalized.contains("imdb") || normalized.contains("douban") || normalized.contains("tmdb") {
                return .ratings
            }
            if normalized.contains("netflix") || normalized.contains("prime") || normalized.contains("channel") {
                return .channels
            }
            return .plugins
        }
    }
}

public struct SidebarShortcutTarget: Identifiable, Equatable, Sendable {
    public let slot: Int
    public let sidebarID: String
    public let title: String
    public var id: Int { slot }

    public init(slot: Int, sidebarID: String, title: String) {
        self.slot = slot
        self.sidebarID = sidebarID
        self.title = title
    }
}

public enum AudioPlaybackSource: Equatable, Sendable {
    case cinema
    case tubeWall
    case webChannel(String)
}

import Foundation
import SwiftUI
import TubeWallCore
import ScenaDesignSystem
import ScenaPluginSDK
import WebChannelCore

@MainActor
public final class TubeWallPlugin: ScenaPlugin {
    nonisolated public static let pluginID = "com.scenaplayer.plugin.tubewall"
    nonisolated public static let stageSidebarID = "\(pluginID).stage"
    nonisolated public static let settingsTabID = "\(pluginID).settings"

    public let manifest = PluginManifest(
        id: TubeWallPlugin.pluginID,
        name: "Wall",
        version: "1.0.0",
        summary: "Persistent multi-stream wall with Smart Heat Director, Moment Bookmarks, dual-display Hero output, and scheduled yt-dlp feeds.",
        kind: .inProcess,
        capabilities: [.workspaceStage, .settingsPane],
        permissions: ["files.read", "files.write", "network.outbound", "process.ffmpeg"],
        author: "Scena"
    )

    public let controller: WallStageController

    public var isAnyTilePlaying: Bool {
        controller.isAnyTilePlaying
    }

    public init(
        favoritesRootDirectory: URL = FavoritesStore.defaultRootDirectory(),
        tasteProfileURL: URL = TasteProfileStore.defaultFileURL(),
        feedSupportDirectory: URL = FeedConfigStore.defaultSupportDirectory(),
        hasInjectedFavoritesRoot: Bool? = nil,
        launchdPlistURL: URL = LaunchdPlistGenerator.defaultPlistURL(),
        allowLaunchctl: Bool = true
    ) {
        self.controller = WallStageController(
            favoritesRootDirectory: favoritesRootDirectory,
            tasteProfileURL: tasteProfileURL,
            feedSupportDirectory: feedSupportDirectory,
            hasInjectedFavoritesRoot: hasInjectedFavoritesRoot,
            launchdPlistURL: launchdPlistURL,
            allowLaunchctl: allowLaunchctl
        )
    }

    public func activate(context: PluginHostContext) throws {
        controller.attach(context: context)
    }

    public func deactivate() {
        controller.detach()
    }

    public func makeSidebarSections() -> [SidebarSectionContribution] {
        [
            SidebarSectionContribution(
                id: "\(Self.pluginID).section",
                pluginID: Self.pluginID,
                title: ScenaLocalized.navStages,
                items: [
                    SidebarNavItem(
                        id: Self.stageSidebarID,
                        title: ScenaLocalized.navTubeWall,
                        systemImage: "square.grid.3x3.fill",
                        badgeCount: controller.visibleTiles.isEmpty ? nil : controller.visibleTiles.count,
                        onSelect: { [controller] in
                            controller.refreshSources()
                        }
                    )
                ]
            )
        ]
    }

    public func makeWorkspaceStageView() -> AnyView? {
        AnyView(WallStageView(controller: controller))
    }

    public func makeSettingsTab() -> PluginSettingsTab? {
        PluginSettingsTab(
            id: Self.settingsTabID,
            pluginID: Self.pluginID,
            title: ScenaLocalized.settingsTubeWall,
            systemImage: "square.grid.3x3.fill",
            view: AnyView(TubeWallSettingsView(controller: controller))
        )
    }

    public func resolveHistoryCovers(for request: HistoryCoverRequest) async -> [HistoryCoverCandidate] {
        let target = request.resumeTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return [] }
        var candidates: [HistoryCoverCandidate] = []

        if target.hasPrefix("/") {
            let videoURL = URL(fileURLWithPath: target)
            if let sidecarURL = FavoritesStore.siblingInfoJSONURL(for: videoURL),
               let data = try? Data(contentsOf: sidecarURL),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let rawThumb = json["thumbnail"] as? String,
               let thumbURL = WebChannelNavigationPolicy.validatedHTTPSURL(rawThumb) {
                candidates.append(
                    HistoryCoverCandidate(
                        source: .remoteHTTPS(thumbURL, referer: nil),
                        aspect: .landscape,
                        provenance: "og_image",
                        priority: 85
                    )
                )
            }
        } else if let rawExisting = request.existingArtwork,
                  let thumbURL = WebChannelNavigationPolicy.validatedHTTPSURL(rawExisting) {
            candidates.append(
                HistoryCoverCandidate(
                    source: .remoteHTTPS(thumbURL, referer: nil),
                    aspect: .landscape,
                    provenance: "og_image",
                    priority: 80
                )
            )
        }

        return candidates.sorted { $0.priority > $1.priority }
    }
}

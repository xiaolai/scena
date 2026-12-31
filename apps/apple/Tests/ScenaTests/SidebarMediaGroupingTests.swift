import Foundation
import LibraryPlugin
import PodcastsPlugin
@testable import ScenaApp
import ScenaDesignSystem
import ScenaEngine
import ScenaPluginSDK
import Testing
import TubeWallPlugin
import WebChannelCore

@Suite("Sidebar Media Domain Grouping & EnjoyMediaDomain Tests")
struct SidebarMediaGroupingTests {
    private func makeEntry(
        id: String = UUID().uuidString,
        pluginID: String,
        kind: WatchSourceKind,
        title: String = "Sample",
        target: String
    ) -> WatchHistoryEntry {
        WatchHistoryEntry(
            id: id,
            sourcePluginID: pluginID,
            sourceKind: kind,
            title: title,
            resumeTarget: target
        )
    }

    @Test("EnjoyMediaDomain.classify maps local video, audio, ebooks, podcasts, TubeWall, and web channels")
    func classifyDomains() {
        #expect(EnjoyMediaDomain.classify(entry: makeEntry(pluginID: LibraryPlugin.pluginID, kind: .local, target: "/tmp/movie.mp4")) == .video)
        #expect(EnjoyMediaDomain.classify(entry: makeEntry(pluginID: LibraryPlugin.pluginID, kind: .local, target: "/tmp/clip.mkv")) == .video)
        #expect(EnjoyMediaDomain.classify(entry: makeEntry(pluginID: "core.url", kind: .url, target: "https://example.com/watch?v=123")) == .video)

        for ext in ["mp3", "m4a", "m4b", "flac", "aac", "wav", "aiff", "caf", "alac", "ogg", "opus"] {
            let entry = makeEntry(pluginID: LibraryPlugin.pluginID, kind: .local, target: "/tmp/My Track.\(ext)")
            #expect(EnjoyMediaDomain.classify(entry: entry) == .audio, "Expected audio for .\(ext)")
        }
        #expect(EnjoyMediaDomain.classify(entry: makeEntry(pluginID: "core.url", kind: .url, target: "https://cdn.example.com/ep.m4a?sig=abc")) == .audio)

        for ext in ["epub", "pdf", "azw3", "mobi"] {
            let entry = makeEntry(pluginID: LibraryPlugin.pluginID, kind: .local, target: "/tmp/Book.\(ext)")
            #expect(EnjoyMediaDomain.classify(entry: entry) == .reading, "Expected reading for .\(ext)")
        }
        #expect(EnjoyMediaDomain.classify(entry: makeEntry(pluginID: "core.url", kind: .url, target: "https://cdn.example.com/paper.pdf?dl=1")) == .reading)

        #expect(EnjoyMediaDomain.classify(entry: makeEntry(pluginID: PodcastsPlugin.pluginID, kind: .url, target: "https://example.com/feed/ep1")) == .audio)
        #expect(EnjoyMediaDomain.classify(entry: makeEntry(pluginID: "com.example.custom.podcast", kind: .local, target: "/tmp/ep1.mp4")) == .audio)
        #expect(EnjoyMediaDomain.classify(entry: makeEntry(pluginID: TubeWallPlugin.pluginID, kind: .tubeWall, target: "/tmp/hero.mp4")) == .video)

        #expect(EnjoyMediaDomain.classify(entry: makeEntry(pluginID: "com.scenaplayer.plugin.netflix", kind: .webChannel, target: "https://www.netflix.com/watch/1")) == .video)
        #expect(EnjoyMediaDomain.classify(entry: makeEntry(pluginID: "com.scenaplayer.plugin.bilibili", kind: .webChannel, target: "https://www.bilibili.com/video/BV1")) == .video)
        #expect(EnjoyMediaDomain.classify(entry: makeEntry(pluginID: "com.scenaplayer.plugin.spotify", kind: .webChannel, target: "https://open.spotify.com/track/1")) == .audio)
        #expect(EnjoyMediaDomain.classify(entry: makeEntry(pluginID: "com.scenaplayer.plugin.qqmusic", kind: .webChannel, target: "https://y.qq.com/n/ryqq/song/1")) == .audio)
        #expect(EnjoyMediaDomain.classify(entry: makeEntry(pluginID: "com.scenaplayer.plugin.applepodcasts", kind: .webChannel, target: "https://podcasts.apple.com/podcast/1")) == .audio)
        #expect(EnjoyMediaDomain.classify(entry: makeEntry(pluginID: "com.scenaplayer.plugin.audible", kind: .webChannel, target: "https://www.audible.com/webplayer?asin=B001")) == .audio)
        #expect(EnjoyMediaDomain.classify(entry: makeEntry(pluginID: "com.scenaplayer.plugin.kindle", kind: .webChannel, target: "https://read.amazon.com/")) == .reading)
        #expect(EnjoyMediaDomain.classify(entry: makeEntry(pluginID: "com.scenaplayer.plugin.weread", kind: .webChannel, target: "https://weread.qq.com/web/reader/1")) == .reading)

        // Explicit channelCategory override wins over inference.
        #expect(EnjoyMediaDomain.classify(entry: makeEntry(pluginID: "com.example.site", kind: .webChannel, target: "https://example.org/"), channelCategory: .reading) == .reading)
        #expect(EnjoyMediaDomain.classify(entry: makeEntry(pluginID: "com.example.site", kind: .webChannel, target: "https://example.org/"), channelCategory: .music) == .audio)
        #expect(EnjoyMediaDomain.classify(entry: makeEntry(pluginID: "com.example.site", kind: .webChannel, target: "https://example.org/"), channelCategory: .custom) == .video)
    }

    @Test("SidebarGroupedSections groups watch stages and channels and matches exact shortcut order")
    @MainActor
    func groupingAndShortcutOrder() {
        let localItem = SidebarNavItem(id: LibraryPlugin.allVideosSidebarID, title: "Library", systemImage: "film.stack", badgeCount: 42, onSelect: {})
        let wallItem = SidebarNavItem(id: TubeWallPlugin.stageSidebarID, title: "Wall", systemImage: "square.grid.3x3.fill", badgeCount: 9, onSelect: {})
        let podcastsItem = SidebarNavItem(id: PodcastsPlugin.stageSidebarID, title: "Podcasts", systemImage: "dot.radiowaves.left.and.right", badgeCount: 3, onSelect: {})
        let extraStage = SidebarNavItem(id: "com.example.extra.stage", title: "Extras", systemImage: "sparkles", onSelect: {})
        let actionItem = SidebarNavItem(id: "com.example.action", title: "Add", systemImage: "plus", isAction: true, onSelect: {})

        let netflix = SidebarNavItem(id: PluginManager.channelSidebarID(for: "com.scenaplayer.plugin.netflix"), title: "Netflix", systemImage: "play.tv", onSelect: {})
        let bilibili = SidebarNavItem(id: PluginManager.channelSidebarID(for: "com.scenaplayer.plugin.bilibili"), title: "Bilibili", systemImage: "play.tv", onSelect: {})
        let spotify = SidebarNavItem(id: PluginManager.channelSidebarID(for: "com.scenaplayer.plugin.spotify"), title: "Spotify", systemImage: "music.note", onSelect: {})
        let applePodcasts = SidebarNavItem(id: PluginManager.channelSidebarID(for: "com.scenaplayer.plugin.applepodcasts"), title: "Apple Podcasts", systemImage: "mic", onSelect: {})
        let kindle = SidebarNavItem(id: PluginManager.channelSidebarID(for: "com.scenaplayer.plugin.kindle"), title: "Kindle", systemImage: "book", onSelect: {})
        let weread = SidebarNavItem(id: PluginManager.channelSidebarID(for: "com.scenaplayer.plugin.weread"), title: "WeRead", systemImage: "book.closed", onSelect: {})
        let custom = SidebarNavItem(id: PluginManager.channelSidebarID(for: "com.example.custom"), title: "My Stream", systemImage: "globe", onSelect: {})

        let categories: [String: WebChannelCategory] = [
            netflix.id: .international,
            bilibili.id: .cn,
            spotify.id: .music,
            applePodcasts.id: .music,
            kindle.id: .reading,
            weread.id: .reading,
            custom.id: .custom
        ]

        let grouped = SidebarGroupedSections(
            watchPlugins: [localItem, podcastsItem, wallItem, extraStage, actionItem],
            channelItems: [custom, weread, spotify, bilibili, kindle, applePodcasts, netflix],
            categoryForChannelSidebarID: { categories[$0] ?? .custom }
        )

        #expect(grouped.libraryItems.map(\.id) == [LibraryPlugin.allVideosSidebarID, extraStage.id])
        #expect(grouped.libraryItems.first?.title == ScenaLocalized.navLocalMedia)
        #expect(grouped.libraryItems.first?.badgeCount == 42)
        #expect(grouped.libraryItems.first?.systemImage == "film.stack")

        #expect(grouped.videoStageItems.map(\.id) == [TubeWallPlugin.stageSidebarID])
        #expect(grouped.videoChannelItems.map(\.id) == [bilibili.id, netflix.id])

        #expect(grouped.audioStageItems.map(\.id) == [PodcastsPlugin.stageSidebarID])
        #expect(grouped.audioChannelItems.map(\.id) == [spotify.id, applePodcasts.id])

        #expect(grouped.readingChannelItems.map(\.id) == [weread.id, kindle.id])
        #expect(grouped.otherChannelItems.map(\.id) == [custom.id])

        #expect(grouped.showsVideoSection)
        #expect(grouped.showsAudioSection)
        #expect(grouped.showsReadingSection)
        #expect(grouped.showsOtherSection)

        let ordered = grouped.orderedShortcutEntries(recentlyEnjoyedTitle: "Recently Enjoyed")
        #expect(ordered.map(\.id) == [
            AppModel.recentlyWatchedSidebarID,
            LibraryPlugin.allVideosSidebarID,
            extraStage.id,
            TubeWallPlugin.stageSidebarID,
            bilibili.id,
            netflix.id,
            PodcastsPlugin.stageSidebarID,
            spotify.id,
            applePodcasts.id,
            weread.id,
            kindle.id,
            custom.id
        ])
        #expect(ordered.first?.title == "Recently Enjoyed")
        #expect(ordered[1].title == ScenaLocalized.navLocalMedia)
    }

    @Test("SidebarGroupedSections hides empty optional sections")
    @MainActor
    func emptyOptionalSectionsHidden() {
        let localItem = SidebarNavItem(id: LibraryPlugin.allVideosSidebarID, title: "Library", systemImage: "film.stack", onSelect: {})
        let grouped = SidebarGroupedSections(
            watchPlugins: [localItem],
            channelItems: [],
            categoryForChannelSidebarID: { _ in .custom }
        )
        #expect(grouped.libraryItems.count == 1)
        #expect(!grouped.showsVideoSection)
        #expect(!grouped.showsAudioSection)
        #expect(!grouped.showsReadingSection)
        #expect(!grouped.showsOtherSection)
    }
}

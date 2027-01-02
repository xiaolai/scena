import AppKit
import CoreGraphics
import Foundation
import ImageIO
@testable import LibraryPlugin
@testable import PodcastsPlugin
@testable import ScenaApp
import ScenaDesignSystem
import ScenaEngine
@testable import StreamingChannelsPlugin
import Testing
import TubeWallPlugin
import UniformTypeIdentifiers
import WebChannelCore

@Suite("Cycle 4 Polish & Ergonomics Tests (#3502)")
struct Cycle4PolishTests {
    @Test("Section A: Silent WebChannel autoplay gates audible presence, fallback tray image is cached, and muted channel stops animation")
    @MainActor
    func silentWebChannelPresenceGate() async {
        // 1. Static fallback image reference stability prevents MenuBarExtra redraw churn.
        let renderer = ScenaIconRenderer(resourcesURL: nil)
        let img1 = renderer.staticTrayFallbackImage()
        let img2 = renderer.staticTrayFallbackImage()
        #expect(img1 === img2)

        // 2. mediaBridgeUserScript emits audible state, listens for volumechange, and exposes hasAudibleMedia()/setMuted().
        let script = WebChannelSessionPool.mediaBridgeUserScript
        #expect(script.contains("isElementAudible"))
        #expect(script.contains("volumechange"))
        #expect(script.contains("hasAudibleMedia()"))
        #expect(script.contains("setMuted(muted)"))
        let muteJS = WebChannelSessionPool.setMutedMediaJS(muted: true)
        let unmuteJS = WebChannelSessionPool.setMutedMediaJS(muted: false)
        #expect(muteJS.contains("window.__scenaMedia.setMuted(true)"))
        #expect(unmuteJS.contains("window.__scenaMedia.setMuted(false)"))
        #expect(!muteJS.contains("pause"))

        // 3. Silent autoplay payload sets playingChannelIDs but NOT audiblePlayingChannelIDs.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scena-cycle4-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = WebChannelPreferencesStore(fileURL: tmp.appendingPathComponent("prefs.json"))
        let pool = WebChannelSessionPool(preferencesStore: store, observeSystemLifecycle: false)
        let desc = WebChannelCatalog.netflix
        pool.markChannelActive(desc.id)
        pool.handleMediaScriptMessage([
            "event": "playing",
            "playing": true,
            "audible": false
        ], for: desc.id)
        #expect(pool.isAnyChannelPlaying)
        #expect(!pool.isAnyAudibleChannelPlaying)

        // Unmuting flips audible presence ON.
        pool.handleMediaScriptMessage([
            "event": "playing",
            "playing": true,
            "audible": true
        ], for: desc.id)
        #expect(pool.isAnyAudibleChannelPlaying)

        // Channel-level mute gates audible presence OFF.
        pool.setChannelMuted(true, for: desc.id)
        #expect(!pool.isAnyAudibleChannelPlaying)
        pool.setChannelMuted(false, for: desc.id)
        #expect(pool.isAnyAudibleChannelPlaying)

        // Pause clears both sets.
        pool.handleMediaScriptMessage([
            "event": "pause",
            "playing": false
        ], for: desc.id)
        #expect(!pool.isAnyChannelPlaying)
        #expect(!pool.isAnyAudibleChannelPlaying)

        // 4. Polling path checks audibleMediaProbe so muted autoplay trailers stay silent across polls.
        let dummy = WebChannelSessionPool(preferencesStore: store, observeSystemLifecycle: false)
        _ = dummy.webView(for: desc, pluginDirectoryURL: nil)
        dummy.playbackStateProbe = { _ in .playing }
        dummy.audibleMediaProbe = { _ in false }
        let polledSilent = await dummy.pollPlayingChannelIDsOnce()
        dummy.setPlayingChannelIDs(polledSilent)
        #expect(dummy.isAnyChannelPlaying)
        #expect(!dummy.isAnyAudibleChannelPlaying)

        dummy.audibleMediaProbe = { _ in true }
        let polledAudible = await dummy.pollPlayingChannelIDsOnce()
        dummy.setPlayingChannelIDs(polledAudible)
        #expect(dummy.isAnyAudibleChannelPlaying)

        dummy.releaseAllSessions()
    }

    @Test("Section A: ScenaIconPresenceController skips trayIconState churn when showMenuBarIcon is false")
    @MainActor
    func trayStateSkippedWhenMenuBarHidden() {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("scena-c4-tray-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let suiteName = "scena-c4-tray-defaults-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let app = AppModel(arguments: ["scena"], appSupportDir: tmp, userDefaults: defaults)
        app.showMenuBarIcon = false
        let controller = ScenaIconPresenceController(resourcesURL: nil)
        controller.bind(appModel: app)
        controller.reconcile(isPlaying: true, reduceMotion: true, lowPowerMode: false)
        #expect(!controller.trayIconState.isPlaying)
        #expect(controller.trayIconState.statusText == ScenaLocalized.statusReady)

        app.showMenuBarIcon = true
        controller.reconcile(isPlaying: true, reduceMotion: true, lowPowerMode: false)
        #expect(controller.trayIconState.isPlaying)
        #expect(controller.trayIconState.statusText == ScenaLocalized.statusPlaying)
    }

    @Test("Section B: Localized stage titles, Find in Page capitalization, and AudioContext resume JS")
    @MainActor
    func stageTitlesFindCapAndAudioContextResume() {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("scena-c4-titles-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let suiteName = "scena-c4-titles-defaults-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let app = AppModel(arguments: ["scena"], appSupportDir: tmp, userDefaults: defaults)
        app.workspaceMode = .stage(pluginID: TubeWallPlugin.pluginID)
        #expect(app.currentWindowTitle == ScenaLocalized.navTubeWall)
        app.workspaceMode = .stage(pluginID: PodcastsPlugin.pluginID)
        #expect(app.currentWindowTitle == ScenaLocalized.navPodcasts)

        #expect(ScenaLocalized.webChannelFindPlaceholder == "Find in Page…")
        #expect(ScenaLocalized.menuFindInPage == "Find in Page…")

        let script = WebChannelSessionPool.mediaBridgeUserScript
        #expect(script.contains("function resumeAudioContexts()"))
        #expect(script.contains("ctx.state === 'suspended' && typeof ctx.resume === 'function'"))
        #expect(script.contains("resumeAudioContexts();"))
    }

    @Test("Section C.1: Library indexes native audio files, filters by Videos/Audio/All Media, and decodes artwork seam")
    @MainActor
    func libraryAudioIndexingFilteringAndArtwork() async throws {
        let expectedAudio: Set<String> = ["mp3", "m4a", "flac", "wav", "aiff", "m4b", "caf", "alac"]
        #expect(expectedAudio.isSubset(of: LibraryStore.audioExtensions))
        #expect(expectedAudio.isSubset(of: LibraryStore.supportedExtensions))
        #expect(LibraryStore.supportedExtensions.contains("mkv") == LibMPVBackend.supportsVideoRendering)
        #expect(LibraryStore.mediaKind(forExtension: "FLAC") == .audio)
        #expect(LibraryStore.mediaKind(forExtension: "mp4") == .video)

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("scena-c4-lib-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        for name in ["clip.mp4", "song.mp3", "album.flac", "book.m4b", "notes.txt"] {
            try Data("fixture".utf8).write(to: tmp.appendingPathComponent(name))
        }

        let scanned = await LibraryStore.scanFolders(folders: [tmp], positions: [:], durations: [:])
        let names = scanned.map(\.url.lastPathComponent).sorted()
        #expect(names == ["album.flac", "book.m4b", "clip.mp4", "song.mp3"])
        #expect(scanned.filter { $0.mediaKind == .audio }.count == 3)
        #expect(scanned.filter { $0.mediaKind == .video }.count == 1)

        // Filter chip behavior via LibraryStore
        let store = LibraryStore()
        store.addFolder(tmp)
        for _ in 0..<25 where store.items.count < 4 {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(store.visibleItems.count == 4)
        #expect(store.videoItems.count == 1)
        #expect(store.audioItems.count == 3)

        store.selectedFilter = .videos
        #expect(store.filteredItems.map(\.url.lastPathComponent) == ["clip.mp4"])

        store.selectedFilter = .audio
        #expect(store.filteredItems.map(\.url.lastPathComponent).sorted() == ["album.flac", "book.m4b", "song.mp3"])

        store.selectedFilter = .allVideos
        #expect(store.filteredItems.count == 4)

        // Artwork decoder seam accepts valid JPEG/PNG bytes and rejects empty/corrupt data.
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: nil, width: 12, height: 12, bitsPerComponent: 8, bytesPerRow: 48, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(red: 0.9, green: 0.3, blue: 0.2, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 12, height: 12))
        let cg = ctx.makeImage()!
        let buf = NSMutableData()
        let dest = CGImageDestinationCreateWithData(buf, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cg, nil)
        #expect(CGImageDestinationFinalize(dest))
        #expect(LibraryStore.decodeArtworkImage(from: buf as Data) != nil)
        #expect(LibraryStore.decodeArtworkImage(from: Data()) == nil)

        // Plain audio stub without cover art returns nil cleanly without video frame errors.
        let noArt = await LibraryStore.generateThumbnail(
            url: tmp.appendingPathComponent("song.mp3"),
            seconds: 1,
            mediaKind: .audio
        )
        #expect(noArt == nil)
    }

    @Test("Section C.2: Podcast show notes safely strip HTML/scripts, prefer richer content:encoded, and expose episode link & file size")
    func podcastRichShowNotesParsing() throws {
        let rss = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd" xmlns:content="http://purl.org/rss/1.0/modules/content/">
          <channel>
            <title>Show Notes Test</title>
            <item>
              <guid>ep-rich</guid>
              <title>Rich Episode</title>
              <link>https://podcast.example.com/episodes/42</link>
              <description>Short teaser.</description>
              <content:encoded><![CDATA[<script>alert(1)</script><style>.x{color:red}</style><p>First paragraph &amp; &#8217;quote&#8217;.</p><ul><li>One</li><li>Two</li></ul>]]></content:encoded>
              <pubDate>Tue, 20 May 2025 10:00:00 +0000</pubDate>
              <itunes:duration>18:00</itunes:duration>
              <enclosure url="https://cdn.example.com/ep42.mp3" length="4096" type="audio/mpeg" />
            </item>
          </channel>
        </rss>
        """
        let show = try PodcastFeedParser.parse(data: Data(rss.utf8), feedURL: "https://podcast.example.com/feed.xml")
        let ep = try #require(show.episodes.first)
        #expect(!ep.summary.contains("alert(1)"))
        #expect(!ep.resolvedShowNotes.contains("<p>"))
        #expect(!ep.resolvedShowNotes.contains("alert(1)"))
        #expect(!ep.resolvedShowNotes.contains("color:red"))
        #expect(ep.resolvedShowNotes.contains("First paragraph"))
        #expect(ep.resolvedShowNotes.contains("• One"))
        #expect(ep.resolvedShowNotes.contains("• Two"))
        #expect(ep.resolvedShowNotes.contains("\n"))
        #expect(ep.resolvedShareLinkURL == "https://podcast.example.com/episodes/42")
        #expect(!PodcastTimeFormatter.formatFileSize(1_536_000).isEmpty)
    }
}

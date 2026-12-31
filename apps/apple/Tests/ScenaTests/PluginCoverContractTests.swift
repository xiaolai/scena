import CoreGraphics
import Foundation
import ImageIO
import LibraryPlugin
import PodcastsPlugin
import RatingsCore
@testable import ScenaApp
import ScenaEngine
import ScenaPluginSDK
@testable import StreamingChannelsPlugin
import Testing
import TubeWallPlugin
import UniformTypeIdentifiers
import WebChannelCore

@Suite("Plugin Cover Contract Tests")
struct PluginCoverContractTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("scena-cover-contract-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeDescriptor(
        id: String = "com.example.channel",
        homeURL: String = "https://example.com/",
        category: String? = nil,
        recentlyEnjoyed: WebChannelRecentlyEnjoyedConfig?
    ) -> WebChannelDescriptor {
        WebChannelDescriptor(
            id: id,
            name: "Example",
            homeURL: homeURL,
            allowedHosts: ["example.com"],
            category: category,
            recentlyEnjoyed: recentlyEnjoyed
        )
    }

    @Test("WebChannelRecentlyEnjoyedConfig decodes defaults and preserves legacy descriptors")
    func configDecodingAndLegacyDefaults() throws {
        let minimalJSON = """
        {
          "id": "com.example.legacy",
          "name": "Legacy",
          "homeURL": "https://legacy.example.com/",
          "allowedHosts": ["legacy.example.com"]
        }
        """
        let legacy = try JSONDecoder().decode(WebChannelDescriptor.self, from: Data(minimalJSON.utf8))
        #expect(legacy.recentlyEnjoyed == nil)
        #expect(legacy.resolvedRecentlyEnjoyed.mediaKind == .video)
        #expect(legacy.resolvedRecentlyEnjoyed.coverAspect == .landscape)
        #expect(!legacy.resolvedRecentlyEnjoyed.drmProtected)
        #expect(legacy.resolvedRecentlyEnjoyed.coverStrategies.contains(.snapshot))

        let musicLegacy = makeDescriptor(id: "com.example.music", category: "music", recentlyEnjoyed: nil)
        #expect(musicLegacy.resolvedRecentlyEnjoyed.mediaKind == .music)
        #expect(musicLegacy.resolvedRecentlyEnjoyed.coverAspect == .square)
        #expect(!musicLegacy.resolvedRecentlyEnjoyed.allowsGenericImageFallback)

        let bookLegacy = makeDescriptor(id: "com.example.book", category: "reading", recentlyEnjoyed: nil)
        #expect(bookLegacy.resolvedRecentlyEnjoyed.mediaKind == .book)
        #expect(bookLegacy.resolvedRecentlyEnjoyed.coverAspect == .poster)
        #expect(bookLegacy.resolvedRecentlyEnjoyed.carryCoverAcrossRoutes)
        #expect(!bookLegacy.resolvedRecentlyEnjoyed.allowsGenericImageFallback)

        let explicitJSON = """
        {
          "mediaKind": "book",
          "coverAspect": "poster",
          "drmProtected": false,
          "coverStrategies": ["ogImage", "domSelector"]
        }
        """
        let decoded = try JSONDecoder().decode(WebChannelRecentlyEnjoyedConfig.self, from: Data(explicitJSON.utf8))
        #expect(decoded.coverURLTemplates.isEmpty)
        #expect(decoded.domSelectors == .empty)
        #expect(!decoded.carryCoverAcrossRoutes)
        #expect(decoded.refererPolicy == .none)
        #expect(decoded.enrichment == .none)
    }

    @Test("WebChannelDescriptor.validated enforces fail-closed recentlyEnjoyed rules")
    func validationRejectsUnsafeConfigs() {
        let drmSnapshot = makeDescriptor(
            recentlyEnjoyed: WebChannelRecentlyEnjoyedConfig(
                mediaKind: .movieOrTV,
                coverAspect: .poster,
                drmProtected: true,
                coverStrategies: [.jsonLD, .snapshot]
            )
        )
        #expect(throws: WebChannelValidationError.self) {
            _ = try drmSnapshot.validated()
        }

        let dupStrategies = makeDescriptor(
            recentlyEnjoyed: WebChannelRecentlyEnjoyedConfig(
                mediaKind: .video,
                coverAspect: .landscape,
                drmProtected: false,
                coverStrategies: [.ogImage, .ogImage]
            )
        )
        #expect(throws: WebChannelValidationError.self) {
            _ = try dupStrategies.validated()
        }

        let httpTemplate = makeDescriptor(
            recentlyEnjoyed: WebChannelRecentlyEnjoyedConfig(
                mediaKind: .video,
                coverAspect: .landscape,
                drmProtected: false,
                coverStrategies: [.urlTemplate],
                coverURLTemplates: [.init(urlRegex: "v=([A-Za-z0-9]+)", template: "http://cdn.example.com/$1.jpg")]
            )
        )
        #expect(throws: WebChannelValidationError.self) {
            _ = try httpTemplate.validated()
        }

        let redosTemplate = makeDescriptor(
            recentlyEnjoyed: WebChannelRecentlyEnjoyedConfig(
                mediaKind: .video,
                coverAspect: .landscape,
                drmProtected: false,
                coverStrategies: [.urlTemplate],
                coverURLTemplates: [.init(urlRegex: "(a+)+$", template: "https://cdn.example.com/$1.jpg")]
            )
        )
        #expect(throws: WebChannelValidationError.self) {
            _ = try redosTemplate.validated()
        }

        let invalidZeroPlaceholder = makeDescriptor(
            recentlyEnjoyed: WebChannelRecentlyEnjoyedConfig(
                mediaKind: .video,
                coverAspect: .landscape,
                drmProtected: false,
                coverStrategies: [.urlTemplate],
                coverURLTemplates: [.init(urlRegex: "v=([A-Za-z0-9]+)", template: "https://cdn.example.com/$0.jpg")]
            )
        )
        #expect(throws: WebChannelValidationError.self) {
            _ = try invalidZeroPlaceholder.validated()
        }

        let invalidTenPlaceholder = makeDescriptor(
            recentlyEnjoyed: WebChannelRecentlyEnjoyedConfig(
                mediaKind: .video,
                coverAspect: .landscape,
                drmProtected: false,
                coverStrategies: [.urlTemplate],
                coverURLTemplates: [.init(urlRegex: "v=([A-Za-z0-9]+)", template: "https://cdn.example.com/$10.jpg")]
            )
        )
        #expect(throws: WebChannelValidationError.self) {
            _ = try invalidTenPlaceholder.validated()
        }

        let hostInjectionTemplate = makeDescriptor(
            recentlyEnjoyed: WebChannelRecentlyEnjoyedConfig(
                mediaKind: .video,
                coverAspect: .landscape,
                drmProtected: false,
                coverStrategies: [.urlTemplate],
                coverURLTemplates: [.init(urlRegex: "h=([a-z.]+)", template: "https://$1/cover.jpg")]
            )
        )
        #expect(throws: WebChannelValidationError.self) {
            _ = try hostInjectionTemplate.validated()
        }

        let tooManySelectors = makeDescriptor(
            recentlyEnjoyed: WebChannelRecentlyEnjoyedConfig(
                mediaKind: .video,
                coverAspect: .landscape,
                drmProtected: false,
                coverStrategies: [.domSelector],
                domSelectors: .init(title: (1...9).map { ".sel-\($0)" })
            )
        )
        #expect(throws: WebChannelValidationError.self) {
            _ = try tooManySelectors.validated()
        }

        let newlineSelector = makeDescriptor(
            recentlyEnjoyed: WebChannelRecentlyEnjoyedConfig(
                mediaKind: .video,
                coverAspect: .landscape,
                drmProtected: false,
                coverStrategies: [.domSelector],
                domSelectors: .init(coverImage: ["img\n.cover"])
            )
        )
        #expect(throws: WebChannelValidationError.self) {
            _ = try newlineSelector.validated()
        }
    }

    @Test("WebChannelCoverResolver expands templates, sanitizes captures, computes referer, and gates snapshots")
    func coverResolverBehavior() throws {
        let ytTemplate = [
            WebChannelCoverURLTemplate(
                urlRegex: #"(?:[?&]v=|/shorts/|/live/)([A-Za-z0-9_-]{11})"#,
                template: "https://i.ytimg.com/vi/$1/hqdefault.jpg"
            )
        ]
        #expect(
            WebChannelCoverResolver.resolveTemplateCoverURL(
                for: URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42")!,
                templates: ytTemplate
            )?.absoluteString == "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg"
        )
        #expect(
            WebChannelCoverResolver.resolveTemplateCoverURL(
                for: URL(string: "https://www.youtube.com/shorts/abcdefghijk")!,
                templates: ytTemplate
            )?.absoluteString == "https://i.ytimg.com/vi/abcdefghijk/hqdefault.jpg"
        )

        let kindleTemplate = [
            WebChannelCoverURLTemplate(
                urlRegex: #"[?&]asin=([A-Z0-9]{10})"#,
                template: "https://m.media-amazon.com/images/P/$1.01.LZZZZZZZ.jpg"
            )
        ]
        #expect(
            WebChannelCoverResolver.resolveTemplateCoverURL(
                for: URL(string: "https://read.amazon.com/reader?asin=B08N5WRWNW&ref=foo")!,
                templates: kindleTemplate
            )?.absoluteString == "https://m.media-amazon.com/images/P/B08N5WRWNW.01.LZZZZZZZ.jpg"
        )

        // Path traversal and special delimiters are neutralized.
        let permissiveTemplate = [
            WebChannelCoverURLTemplate(urlRegex: #"id=([^&]+)"#, template: "https://cdn.example.com/img/$1.jpg")
        ]
        #expect(
            WebChannelCoverResolver.resolveTemplateCoverURL(
                for: URL(string: "https://example.com/?id=..")!,
                templates: permissiveTemplate
            ) == nil
        )
        let encoded = try #require(
            WebChannelCoverResolver.resolveTemplateCoverURL(
                for: URL(string: "https://example.com/?id=a/b?c#d")!,
                templates: permissiveTemplate
            )
        )
        #expect(encoded.absoluteString == "https://cdn.example.com/img/a%2Fb%3Fc%23d.jpg")

        // Referer policy
        let bili = makeDescriptor(
            id: "com.scenaplayer.plugin.bilibili",
            homeURL: "https://www.bilibili.com/v/popular",
            recentlyEnjoyed: .init(
                mediaKind: .video,
                coverAspect: .landscape,
                drmProtected: false,
                coverStrategies: [.ogImage],
                refererPolicy: .channelOrigin
            )
        )
        #expect(WebChannelCoverResolver.refererURL(for: bili, policy: .channelOrigin)?.absoluteString == "https://www.bilibili.com/")
        #expect(WebChannelCoverResolver.refererURL(for: bili, policy: .none) == nil)

        // Snapshot gating
        #expect(!WebChannelCoverResolver.allowsWebViewSnapshot(for: WebChannelCatalog.netflix, url: URL(string: "https://www.netflix.com/watch/1")!))
        #expect(!WebChannelCoverResolver.allowsWebViewSnapshot(for: WebChannelCatalog.primeVideo, url: URL(string: "https://www.primevideo.com/detail/1")!))
        #expect(WebChannelCoverResolver.allowsWebViewSnapshot(for: nil, url: URL(string: "https://example.com/watch/1")!))
        #expect(!WebChannelCoverResolver.allowsWebViewSnapshot(for: nil, url: URL(string: "https://www.netflix.com/watch/1")!))
        #expect(WebChannelCoverResolver.allowsWebViewSnapshot(for: bili, url: URL(string: "https://www.bilibili.com/video/BV1")!) == false)
    }

    @Test("WatchHistoryStore enforces provenance upgrade hierarchy and decodes legacy JSON")
    @MainActor
    func provenanceUpgradeAndLegacyDecode() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let legacyJSON = """
        {
          "schemaVersion": 1,
          "isHistoryPaused": false,
          "hiddenFolderPaths": [],
          "entries": [
            {
              "id": "channel:com.scenaplayer.plugin.youtube:watch_abc",
              "sourcePluginID": "com.scenaplayer.plugin.youtube",
              "sourceKind": "webChannel",
              "title": "Legacy Video",
              "resumeTarget": "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
              "lastWatchedAt": "2026-12-01T00:00:00Z",
              "playCount": 1,
              "isCompleted": false
            }
          ]
        }
        """
        try Data(legacyJSON.utf8).write(to: dir.appendingPathComponent("watch-history.json"))

        let store = WatchHistoryStore(appSupportDir: dir)
        let entryID = "channel:com.scenaplayer.plugin.youtube:watch_abc"
        let legacy = try #require(store.entry(id: entryID))
        #expect(legacy.coverAspect == nil)
        #expect(legacy.coverProvenance == nil)

        // Initial snapshot succeeds.
        #expect(store.saveThumbnailPNG(Data([1, 2, 3, 4]), forEntryID: entryID, coverAspect: "landscape", coverProvenance: "snapshot") != nil)
        #expect(store.entry(id: entryID)?.coverProvenance == "snapshot")

        // Higher-trust url_template upgrades snapshot.
        #expect(store.saveThumbnailPNG(Data([5, 6, 7, 8]), forEntryID: entryID, coverAspect: "landscape", coverProvenance: "url_template") != nil)
        #expect(store.entry(id: entryID)?.coverProvenance == "url_template")

        // Lower-trust snapshot MUST NOT overwrite url_template.
        #expect(store.saveThumbnailPNG(Data([9, 9, 9, 9]), forEntryID: entryID, coverAspect: "landscape", coverProvenance: "snapshot") == nil)
        #expect(store.entry(id: entryID)?.coverProvenance == "url_template")

        // official_poster upgrades url_template and blocks subsequent dom_selector overwrite.
        #expect(store.attachOfficialPosterPNG(Data([10, 11, 12, 13]), forEntryID: entryID, coverAspect: "poster"))
        #expect(store.entry(id: entryID)?.coverProvenance == "official_poster")
        #expect(store.saveThumbnailPNG(Data([14, 15, 16, 17]), forEntryID: entryID, coverAspect: "landscape", coverProvenance: "dom_selector") == nil)
        #expect(store.entry(id: entryID)?.coverProvenance == "official_poster")
    }

    @Test("WebHistoryPosterFetcher sends Referer only for validated HTTPS URLs")
    func posterFetcherRefererHeader() async throws {
        final class RefererCaptureProtocol: URLProtocol, @unchecked Sendable {
            private static let lock = NSLock()
            nonisolated(unsafe) static var lastReferer: String?

            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

            override func startLoading() {
                Self.lock.withLock { Self.lastReferer = request.value(forHTTPHeaderField: "Referer") }
                let res = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "image/png"]
                )!
                client?.urlProtocol(self, didReceive: res, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
                client?.urlProtocolDidFinishLoading(self)
            }

            override func stopLoading() {}
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RefererCaptureProtocol.self]

        _ = await WebHistoryPosterFetcher.fetchImageData(
            from: URL(string: "https://i0.hdslb.com/bfs/archive/cover.jpg")!,
            referer: URL(string: "https://www.bilibili.com/")!,
            configuration: config
        )
        #expect(RefererCaptureProtocol.lastReferer == "https://www.bilibili.com/")

        _ = await WebHistoryPosterFetcher.fetchImageData(
            from: URL(string: "https://i0.hdslb.com/bfs/archive/cover.jpg")!,
            referer: URL(string: "http://insecure.example.com/")!,
            configuration: config
        )
        #expect(RefererCaptureProtocol.lastReferer == nil)
    }

    @Test("WebChannelSessionPool carries covers across routes with bounded LRU and excludes generic imgs for audio/books")
    @MainActor
    func routeCarryAndMetadataJSGating() throws {
        var cache = WebChannelSessionPool.RouteCoverLRUCache()
        let bookDetailURL = URL(string: "https://weread.qq.com/web/bookDetail/abc123")!
        let readerURL = URL(string: "https://weread.qq.com/web/reader/abc123")!
        let key = WebChannelSessionPool.routeCoverKey(for: bookDetailURL)
        #expect(key == WebChannelSessionPool.routeCoverKey(for: readerURL))

        cache.record(
            channelID: "com.scenaplayer.plugin.weread",
            routeKey: key,
            artworkURL: "https://cdn.weread.qq.com/cover.jpg",
            title: "Example Book",
            strategy: "dom_selector"
        )
        let carriedValue = cache.lookup(channelID: "com.scenaplayer.plugin.weread", routeKey: key)
        let carried = try #require(carriedValue)
        #expect(carried.artworkURL == "https://cdn.weread.qq.com/cover.jpg")

        for i in 0..<40 {
            cache.record(
                channelID: "com.scenaplayer.plugin.weread",
                routeKey: "id:book-\(i)",
                artworkURL: "https://cdn.weread.qq.com/book-\(i).jpg",
                title: "Book \(i)",
                strategy: "og_image"
            )
        }
        #expect(cache.count(for: "com.scenaplayer.plugin.weread") == WebChannelSessionPool.RouteCoverLRUCache.maxEntriesPerChannel)

        let bookJS = WebChannelSessionPool.watchHistoryMetadataJS(
            channelName: "WeRead",
            config: WebChannelRecentlyEnjoyedConfig(
                mediaKind: .book,
                coverAspect: .poster,
                drmProtected: false,
                coverStrategies: [.ogImage, .domSelector],
                domSelectors: .init(coverImage: ["img.wr_bookCover_img"]),
                carryCoverAcrossRoutes: true,
                refererPolicy: .channelOrigin,
                enrichment: .book
            )
        )
        #expect(bookJS.contains("const allowGenericImgFallback = false;"))
        #expect(bookJS.contains("const allowVideoPoster = false;"))
        #expect(bookJS.contains("img.wr_bookCover_img"))
        #expect(bookJS.contains("artworkStrategy"))

        let musicJS = WebChannelSessionPool.watchHistoryMetadataJS(
            channelName: "Spotify",
            config: WebChannelRecentlyEnjoyedConfig(
                mediaKind: .music,
                coverAspect: .square,
                drmProtected: false,
                coverStrategies: [.mediaSession, .domSelector, .ogImage]
            )
        )
        #expect(musicJS.contains("const allowGenericImgFallback = false;"))
        #expect(musicJS.contains("const allowVideoPoster = false;"))
    }

    @Test("Built-in native plugins implement ScenaPlugin.resolveHistoryCovers")
    @MainActor
    func nativePluginHistoryCovers() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // LibraryPlugin resolves sidecar poster.jpg inside owning folder.
        let movieURL = dir.appendingPathComponent("Inception.2010.mkv")
        let posterURL = dir.appendingPathComponent("poster.jpg")
        try Data([0x01, 0x02]).write(to: movieURL)
        try Data([0xFF, 0xD8, 0xFF]).write(to: posterURL)
        let library = LibraryPlugin()
        library.store.addFolder(dir)
        let libCovers = await library.resolveHistoryCovers(
            for: HistoryCoverRequest(
                entryID: "file:\(movieURL.path)",
                sourcePluginID: LibraryPlugin.pluginID,
                resumeTarget: movieURL.path,
                title: "Inception"
            )
        )
        #expect(libCovers.first?.aspect == .poster)
        #expect(libCovers.first?.provenance == "official_poster")
        if case .localFile(let resolved) = libCovers.first?.source {
            #expect(resolved.lastPathComponent == "poster.jpg")
        } else {
            Issue.record("Expected .localFile cover candidate from LibraryPlugin")
        }

        // PodcastsPlugin resolves RSS episode artwork as .square.
        let podcasts = PodcastsPlugin(storageDirectory: dir.appendingPathComponent("podcasts"))
        let show = PodcastShow(
            feedURL: "https://example.com/feed.xml",
            title: "Tech Show",
            artworkURL: "https://cdn.example.com/show.jpg",
            episodes: [
                PodcastEpisode(
                    showID: "pod-test",
                    guid: "ep-1",
                    title: "Episode 1",
                    audioURL: "https://cdn.example.com/ep1.mp3",
                    artworkURL: "https://cdn.example.com/ep1.jpg"
                )
            ]
        )
        try podcasts.store.addAndRefreshParsedShow(show)
        let podCovers = await podcasts.resolveHistoryCovers(
            for: HistoryCoverRequest(
                entryID: "url:https://cdn.example.com/ep1.mp3",
                sourcePluginID: PodcastsPlugin.pluginID,
                resumeTarget: "https://cdn.example.com/ep1.mp3",
                title: "Episode 1"
            )
        )
        #expect(podCovers.count == 1)
        #expect(podCovers[0].aspect == .square)
        #expect(podCovers[0].source == .remoteHTTPS(URL(string: "https://cdn.example.com/ep1.jpg")!, referer: nil))

        // TubeWallPlugin resolves sibling .info.json HTTPS thumbnail URL as .landscape.
        let wallVideo = dir.appendingPathComponent("clip.mp4")
        let wallInfo = dir.appendingPathComponent("clip.info.json")
        try Data([0x00]).write(to: wallVideo)
        try Data(#"{"title":"Clip","thumbnail":"https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg"}"#.utf8).write(to: wallInfo)
        let wall = TubeWallPlugin(
            favoritesRootDirectory: dir.appendingPathComponent("WallTube"),
            tasteProfileURL: dir.appendingPathComponent("taste.json"),
            feedSupportDirectory: dir,
            hasInjectedFavoritesRoot: true,
            launchdPlistURL: dir.appendingPathComponent("agent.plist"),
            allowLaunchctl: false
        )
        let wallCovers = await wall.resolveHistoryCovers(
            for: HistoryCoverRequest(
                entryID: "file:\(wallVideo.path)",
                sourcePluginID: TubeWallPlugin.pluginID,
                resumeTarget: wallVideo.path,
                title: "Clip"
            )
        )
        #expect(wallCovers.count == 1)
        #expect(wallCovers[0].aspect == .landscape)
        #expect(wallCovers[0].source == .remoteHTTPS(URL(string: "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg")!, referer: nil))
    }

    private func makeValidTestPNG(width: Int = 64, height: Int = 96) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                bytes[i] = UInt8((x * 255) / max(1, width - 1))
                bytes[i + 1] = UInt8((y * 255) / max(1, height - 1))
                bytes[i + 2] = UInt8(((x + y) * 127) / max(1, width + height - 2))
                bytes[i + 3] = 255
            }
        }
        let cs = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        let cg = try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let out = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cg, nil)
        #expect(CGImageDestinationFinalize(dest))
        return out as Data
    }

    @Test("Round 1 regression: legacy DRM descriptor excludes snapshot, Kindle preserves ASIN, cache misses stay isolated")
    @MainActor
    func round1CoreAndParserRegressions() throws {
        // P1 #6: legacy Disney+ descriptor with recentlyEnjoyed == nil still denies snapshots.
        let legacyDisney = WebChannelDescriptor(
            id: "com.scenaplayer.plugin.disneyplus",
            name: "Disney+",
            homeURL: "https://www.disneyplus.com/",
            allowedHosts: ["disneyplus.com"],
            recentlyEnjoyed: nil
        )
        #expect(legacyDisney.resolvedRecentlyEnjoyed.drmProtected)
        #expect(!legacyDisney.resolvedRecentlyEnjoyed.coverStrategies.contains(.snapshot))
        #expect(!WebChannelCoverResolver.allowsWebViewSnapshot(
            for: legacyDisney,
            url: URL(string: "https://www.disneyplus.com/video/123")!
        ))

        // P1 #5: Kindle preserves ?asin= on both /reader?asin=... and /?asin=... with distinct IDs.
        let kindleDesc = WebChannelDescriptor(
            id: "com.scenaplayer.plugin.kindle",
            name: "Kindle",
            homeURL: "https://read.amazon.com/",
            allowedHosts: ["read.amazon.com"],
            historyPatterns: ["/kp/kshare", "/reader", #"[?&]asin=[A-Z0-9]{10}"#],
            category: "reading",
            recentlyEnjoyed: .init(
                mediaKind: .book,
                coverAspect: .poster,
                drmProtected: false,
                coverStrategies: [.urlTemplate, .ogImage, .domSelector],
                coverURLTemplates: [.init(urlRegex: #"[?&]asin=([A-Z0-9]{10})"#, template: "https://m.media-amazon.com/images/P/$1.01.LZZZZZZZ.jpg")],
                domSelectors: .init(coverImage: ["img.cover"]),
                carryCoverAcrossRoutes: true,
                enrichment: .book
            )
        )
        let book1 = try #require(WebChannelWatchURLParser.parse(
            url: URL(string: "https://read.amazon.com/reader?asin=B08N5WRWNW&ref=foo")!,
            pageTitle: "Book One",
            ogImageURL: nil,
            descriptor: kindleDesc
        ))
        let book2 = try #require(WebChannelWatchURLParser.parse(
            url: URL(string: "https://read.amazon.com/?asin=0596517742&ref=bar")!,
            pageTitle: "Book Two",
            ogImageURL: nil,
            descriptor: kindleDesc
        ))
        #expect(book1.contentID != book2.contentID)
        #expect(book1.canonicalURL.absoluteString == "https://read.amazon.com/reader?asin=B08N5WRWNW")
        #expect(book2.canonicalURL.absoluteString == "https://read.amazon.com/?asin=0596517742")
        #expect(
            WebChannelCoverResolver.resolveTemplateCoverURL(
                for: book1.canonicalURL,
                templates: kindleDesc.resolvedRecentlyEnjoyed.coverURLTemplates
            )?.absoluteString == "https://m.media-amazon.com/images/P/B08N5WRWNW.01.LZZZZZZZ.jpg"
        )

        // P1 #3: RouteCoverLRUCache never carries book A cover onto unrelated book B or nil key.
        var cache = WebChannelSessionPool.RouteCoverLRUCache()
        cache.record(
            channelID: "com.scenaplayer.plugin.weread",
            routeKey: "id:book-a",
            artworkURL: "https://cdn.weread.qq.com/a.jpg",
            title: "Book A",
            strategy: "dom_selector"
        )
        #expect(cache.lookup(channelID: "com.scenaplayer.plugin.weread", routeKey: "id:book-b") == nil)
        #expect(cache.lookup(channelID: "com.scenaplayer.plugin.weread", routeKey: nil) == nil)
        cache.record(
            channelID: "com.scenaplayer.plugin.weread",
            routeKey: nil,
            artworkURL: "https://cdn.weread.qq.com/shelf.jpg",
            title: "Shelf",
            strategy: "dom_selector"
        )
        #expect(cache.lookup(channelID: "com.scenaplayer.plugin.weread", routeKey: "id:book-b") == nil)

        // P1 #4: Reading/book channels probe watch history on navigation without media playback.
        #expect(WebChannelSessionPool.shouldProbeWatchHistoryOnNavigation(for: kindleDesc))
        #expect(!WebChannelSessionPool.shouldProbeWatchHistoryOnNavigation(for: WebChannelCatalog.netflix))
    }

    @Test("Round 1 regression: untyped frames cannot downgrade official or legacy poster_*.png covers")
    @MainActor
    func round1ProvenanceDowngradeGuards() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = WatchHistoryStore(appSupportDir: dir)
        let entryID = WatchHistoryStore.channelEntryID(pluginID: "com.scenaplayer.plugin.netflix", contentID: "legacy-1")
        _ = store.record(
            id: entryID,
            sourcePluginID: "com.scenaplayer.plugin.netflix",
            sourceKind: .webChannel,
            title: "Legacy Film",
            resumeTarget: "https://www.netflix.com/watch/legacy-1"
        )

        // Simulate legacy poster_<sha>.png written before coverProvenance existed (coverProvenance == nil).
        let legacyPosterName = WatchHistoryStore.officialPosterFilename(for: entryID)
        try FileManager.default.createDirectory(at: store.thumbsDirectoryURL, withIntermediateDirectories: true)
        try Data([1, 2, 3, 4]).write(to: store.thumbsDirectoryURL.appendingPathComponent(legacyPosterName))
        let legacyEntry = WatchHistoryEntry(
            id: entryID,
            sourcePluginID: "com.scenaplayer.plugin.netflix",
            sourceKind: .webChannel,
            title: "Legacy Film",
            resumeTarget: "https://www.netflix.com/watch/legacy-1",
            artworkPathOrURL: legacyPosterName,
            coverAspect: nil,
            coverProvenance: nil
        )
        let doc = WatchHistoryDocument(entries: [legacyEntry])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(doc).write(to: store.fileURL)
        store.load()

        let loaded = try #require(store.entry(id: entryID))
        #expect(WatchHistoryStore.effectiveCoverProvenanceRank(for: loaded) == WatchHistoryStore.coverProvenanceRank("official_poster"))
        #expect(store.saveThumbnailPNG(Data([5, 6, 7]), forEntryID: entryID, coverProvenance: "json_ld") == nil)
        #expect(store.saveThumbnailPNG(Data([5, 6, 7]), forEntryID: entryID, coverProvenance: "og_image") == nil)
        #expect(store.saveThumbnailPNG(Data([5, 6, 7]), forEntryID: entryID, coverProvenance: nil) == nil)
        #expect(store.entry(id: entryID)?.artworkPathOrURL == legacyPosterName)

        // Explicit official_poster also rejects untyped (nil) overwrite.
        let moviePath = dir.appendingPathComponent("example-movie.mkv").path
        let recordedLocal = try #require(store.record(
            id: WatchHistoryStore.localEntryID(for: moviePath),
            sourcePluginID: LibraryPlugin.pluginID,
            sourceKind: .local,
            title: "Movie",
            resumeTarget: moviePath
        ))
        #expect(store.attachOfficialPosterPNG(Data([10, 11, 12]), forEntryID: recordedLocal.id, coverAspect: "poster"))
        #expect(store.saveThumbnailPNG(Data([99, 98, 97]), forEntryID: recordedLocal.id, coverProvenance: nil) == nil)
        #expect(store.entry(id: recordedLocal.id)?.coverProvenance == "official_poster")
    }

    @Test("Round 1 regression: native plugin upgrades cached snapshot frame and cancelled template download clears retry key")
    @MainActor
    func round1NativeUpgradeAndCancelRetry() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let defaultsName = "scena.cover.regression.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }

        let app = AppModel(arguments: ["scena"], appSupportDir: dir.appendingPathComponent("support"), userDefaults: defaults)
        defer {
            app.audioRouteMonitor.stop()
            app.audioOutputDeviceManager.stop()
            app.webChannelPool.releaseAllSessions()
            app.podcastsPlugin.store.shutdown()
            app.tubeWallPlugin.deactivate()
        }

        // P0 #1: Cached snapshot frame on local video must be upgraded to LibraryPlugin sidecar poster.png.
        let mediaDir = dir.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        let movieURL = mediaDir.appendingPathComponent("Blade.Runner.1982.mkv")
        let posterURL = mediaDir.appendingPathComponent("poster.png")
        let validPNG = try makeValidTestPNG()
        try Data([0x01, 0x02]).write(to: movieURL)
        try validPNG.write(to: posterURL)
        app.libraryPlugin.store.addFolder(mediaDir)

        let canonical = WatchHistoryStore.canonicalizePath(movieURL.path)
        let localID = WatchHistoryStore.localEntryID(for: canonical)
        _ = app.watchHistoryStore.record(
            id: localID,
            sourcePluginID: LibraryPlugin.pluginID,
            sourceKind: .local,
            title: "Blade Runner",
            resumeTarget: canonical
        )
        #expect(app.watchHistoryStore.saveThumbnailPNG(
            Data([0x89, 0x50, 0x4E, 0x47, 0x01]),
            forEntryID: localID,
            localPath: canonical,
            coverAspect: "landscape",
            coverProvenance: "snapshot"
        ) != nil)
        let initialEntry = try #require(app.watchHistoryStore.entry(id: localID))
        await app.resolveHistoryEntryRatingAndPoster(for: initialEntry)
        let upgraded = try #require(app.watchHistoryStore.entry(id: localID))
        #expect(upgraded.coverProvenance == "official_poster")
        #expect(upgraded.coverAspect == "poster")
        #expect(upgraded.artworkPathOrURL?.hasPrefix("poster_") == true)

        // P1 #8: Cancelled template download clears tpl:<id> retry suppression key.
        final class HangingCancelProtocol: URLProtocol, @unchecked Sendable {
            nonisolated(unsafe) static var onStart: (@Sendable () -> Void)?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                Self.onStart?()
            }
            override func stopLoading() {
                client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            }
        }
        let started = AsyncStream<Void>.makeStream()
        HangingCancelProtocol.onStart = { started.continuation.yield() }
        defer { HangingCancelProtocol.onStart = nil }

        let ytID = "com.scenaplayer.plugin.youtube"
        let ytManifest: [String: Any] = [
            "id": ytID,
            "name": "YouTube",
            "version": "1.0.0",
            "summary": "YouTube",
            "capabilities": ["webChannel"],
            "webChannel": [
                "homeURL": "https://www.youtube.com/",
                "allowedHosts": ["youtube.com"],
                "historyPatterns": ["/watch"],
                "recentlyEnjoyed": [
                    "mediaKind": "video",
                    "coverAspect": "landscape",
                    "drmProtected": false,
                    "coverStrategies": ["urlTemplate", "snapshot"],
                    "coverURLTemplates": [["urlRegex": #"[?&]v=([A-Za-z0-9_-]{11})"#, "template": "https://i.ytimg.com/vi/$1/hqdefault.jpg"]]
                ]
            ]
        ]
        let ytDir = app.webChannelsPlugin.catalogStore.channelsDir.appendingPathComponent("youtube", isDirectory: true)
        try FileManager.default.createDirectory(at: ytDir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ytManifest).write(to: ytDir.appendingPathComponent("plugin.json"))
        app.webChannelsPlugin.reloadChannels()
        app.historyPosterSessionConfigFactory = {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.protocolClasses = [HangingCancelProtocol.self]
            return cfg
        }
        let ytEntryID = WatchHistoryStore.channelEntryID(pluginID: ytID, contentID: "watch_dQw4w9WgXcQ")
        let ytEntry = try #require(app.watchHistoryStore.record(
            id: ytEntryID,
            sourcePluginID: ytID,
            sourceKind: .webChannel,
            title: "Test Video",
            resumeTarget: "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
        ))
        let task = Task { @MainActor in
            await app.resolveHistoryEntryRatingAndPoster(for: ytEntry)
        }
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
        task.cancel()
        await task.value
        #expect(!app.attemptedHistoryPosterIDs.contains("tpl:\(ytEntryID)"))
    }

    @Test("Round 2 delta: reading delayed reprobe runs without playback and missing-artwork throttle stays disarmed")
    @MainActor
    func round2ReadingReprobeAndThrottle() {
        let weread = WebChannelDescriptor(
            id: "com.scenaplayer.plugin.weread",
            name: "WeRead",
            homeURL: "https://weread.qq.com/",
            allowedHosts: ["weread.qq.com"],
            historyPatterns: ["/web/reader/"],
            category: "reading",
            recentlyEnjoyed: .init(
                mediaKind: .book,
                coverAspect: .poster,
                drmProtected: false,
                coverStrategies: [.ogImage, .domSelector],
                carryCoverAcrossRoutes: true,
                refererPolicy: .channelOrigin,
                enrichment: .book
            )
        )
        #expect(WebChannelSessionPool.shouldRunDelayedHistoryReprobe(isChannelPlaying: false, descriptor: weread))
        #expect(!WebChannelSessionPool.shouldRunDelayedHistoryReprobe(isChannelPlaying: false, descriptor: WebChannelCatalog.netflix))
        #expect(WebChannelSessionPool.shouldRunDelayedHistoryReprobe(isChannelPlaying: true, descriptor: WebChannelCatalog.netflix))

        let now = Date()
        let url = "https://weread.qq.com/web/reader/abc123"
        #expect(!WebChannelSessionPool.shouldThrottleHistoryProbe(lastProbe: nil, keyURL: url, now: now, force: false))
        #expect(WebChannelSessionPool.shouldThrottleHistoryProbe(lastProbe: (url: url, timestamp: now.addingTimeInterval(-5)), keyURL: url, now: now, force: false))
        #expect(!WebChannelSessionPool.shouldThrottleHistoryProbe(lastProbe: (url: url, timestamp: now.addingTimeInterval(-35)), keyURL: url, now: now, force: false))
        #expect(!WebChannelSessionPool.shouldThrottleHistoryProbe(lastProbe: (url: url, timestamp: now.addingTimeInterval(-5)), keyURL: url, now: now, force: true))
    }

    @Test("Round 2 delta: non-DRM catalogEnrich-before-snapshot upgrades cached snapshots without replacing og_image")
    @MainActor
    func round2CatalogPosterUpgradePolicy() {
        let iqiyiConfig = WebChannelRecentlyEnjoyedConfig(
            mediaKind: .movieOrTV,
            coverAspect: .poster,
            drmProtected: false,
            coverStrategies: [.jsonLD, .ogImage, .catalogEnrich, .snapshot],
            refererPolicy: .channelOrigin,
            enrichment: .imdb
        )
        let snapshotEntry = WatchHistoryEntry(
            id: "channel:com.scenaplayer.plugin.iqiyi:v_1",
            sourcePluginID: "com.scenaplayer.plugin.iqiyi",
            sourceKind: .webChannel,
            title: "Show",
            resumeTarget: "https://www.iqiyi.com/v_1.html",
            artworkPathOrURL: "abc.png",
            coverAspect: "poster",
            coverProvenance: "snapshot"
        )
        #expect(AppModel.shouldFetchCatalogPoster(for: snapshotEntry, config: iqiyiConfig, alreadyAttempted: false))
        #expect(!AppModel.shouldFetchCatalogPoster(for: snapshotEntry, config: iqiyiConfig, alreadyAttempted: true))

        var ogEntry = snapshotEntry
        ogEntry.coverProvenance = "og_image"
        #expect(!AppModel.shouldFetchCatalogPoster(for: ogEntry, config: iqiyiConfig, alreadyAttempted: false))
    }

    @Test("Round 2 delta: removing or clearing history clears attempted cover retry caches so replay re-resolves")
    @MainActor
    func round2RemoveAndClearResetAttemptCaches() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let defaultsName = "scena.cover.round2.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }

        let app = AppModel(arguments: ["scena"], appSupportDir: dir.appendingPathComponent("support"), userDefaults: defaults)
        defer {
            app.audioRouteMonitor.stop()
            app.audioOutputDeviceManager.stop()
            app.webChannelPool.releaseAllSessions()
            app.podcastsPlugin.store.shutdown()
            app.tubeWallPlugin.deactivate()
        }

        let movieURL = dir.appendingPathComponent("Dune.2021.mkv")
        try Data([0x01, 0x02]).write(to: movieURL)
        app.libraryPlugin.store.addFolder(dir)
        let canonical = WatchHistoryStore.canonicalizePath(movieURL.path)
        let localID = WatchHistoryStore.localEntryID(for: canonical)
        let entry = try #require(app.watchHistoryStore.record(
            id: localID,
            sourcePluginID: LibraryPlugin.pluginID,
            sourceKind: .local,
            title: "Dune",
            resumeTarget: canonical
        ))
        // First resolution with no sidecar caches native:<id>.
        await app.resolveHistoryEntryRatingAndPoster(for: entry)
        #expect(app.attemptedHistoryPosterIDs.contains("native:\(localID)"))

        // Removing the entry clears retry suppression keys, so adding sidecar poster + replaying upgrades cleanly.
        app.removeHistoryEntry(id: localID)
        #expect(!app.attemptedHistoryPosterIDs.contains("native:\(localID)"))
        #expect(!app.attemptedHistoryPosterIDs.contains("tpl:\(localID)"))
        #expect(!app.attemptedHistoryPosterIDs.contains(localID))

        try makeValidTestPNG().write(to: dir.appendingPathComponent("poster.png"))
        let replayed = try #require(app.watchHistoryStore.record(
            id: localID,
            sourcePluginID: LibraryPlugin.pluginID,
            sourceKind: .local,
            title: "Dune",
            resumeTarget: canonical
        ))
        await app.resolveHistoryEntryRatingAndPoster(for: replayed)
        #expect(app.watchHistoryStore.entry(id: localID)?.coverProvenance == "official_poster")

        // Clearing all history wipes all cached attempt keys.
        app.attemptedHistoryPosterIDs.insert("tpl:other")
        app.clearAllWatchHistory()
        #expect(app.attemptedHistoryPosterIDs.isEmpty)
    }

    @Test("Follow-up #3554: validated() rejects domSelector without coverImage selectors and accepts non-empty ones")
    func validationRequiresCoverSelectorsForDOMSelectorStrategy() throws {
        let missingCoverSelectors = makeDescriptor(
            recentlyEnjoyed: WebChannelRecentlyEnjoyedConfig(
                mediaKind: .music,
                coverAspect: .square,
                drmProtected: false,
                coverStrategies: [.mediaSession, .domSelector, .ogImage],
                domSelectors: .init(title: [".track-title"], coverImage: [])
            )
        )
        #expect(throws: WebChannelValidationError.invalidRecentlyEnjoyed(
            "coverStrategies includes 'domSelector' but domSelectors.coverImage is empty."
        )) {
            _ = try missingCoverSelectors.validated()
        }

        let withCoverSelectors = makeDescriptor(
            recentlyEnjoyed: WebChannelRecentlyEnjoyedConfig(
                mediaKind: .book,
                coverAspect: .poster,
                drmProtected: false,
                coverStrategies: [.ogImage, .domSelector],
                domSelectors: .init(coverImage: ["img.book-cover"])
            )
        )
        let validated = try withCoverSelectors.validated()
        #expect(validated.recentlyEnjoyed?.coverStrategies == [.ogImage, .domSelector])

        for category in WebChannelCategory.allCases {
            #expect(!WebChannelRecentlyEnjoyedConfig.defaultConfig(for: category).coverStrategies.contains(.domSelector))
        }
    }

    @Test("Follow-up #3554: addHiddenHistoryFolder purges entries and clears attempt and rating caches for replay")
    @MainActor
    func addHiddenHistoryFolderPrunesCaches() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let defaultsName = "scena.cover.hidden.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }

        let app = AppModel(arguments: ["scena"], appSupportDir: dir.appendingPathComponent("support"), userDefaults: defaults)
        defer {
            app.audioRouteMonitor.stop()
            app.audioOutputDeviceManager.stop()
            app.webChannelPool.releaseAllSessions()
            app.podcastsPlugin.store.shutdown()
            app.tubeWallPlugin.deactivate()
        }

        let hiddenDir = dir.appendingPathComponent("secret", isDirectory: true)
        let keepDir = dir.appendingPathComponent("public", isDirectory: true)
        try FileManager.default.createDirectory(at: hiddenDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: keepDir, withIntermediateDirectories: true)
        let hiddenMovieURL = hiddenDir.appendingPathComponent("Arrival.2016.mkv")
        let keepMovieURL = keepDir.appendingPathComponent("Heat.1995.mkv")
        try Data([0x01, 0x02]).write(to: hiddenMovieURL)
        try Data([0x03, 0x04]).write(to: keepMovieURL)
        app.libraryPlugin.store.addFolder(hiddenDir)
        app.libraryPlugin.store.addFolder(keepDir)

        let hiddenPath = WatchHistoryStore.canonicalizePath(hiddenMovieURL.path)
        let keepPath = WatchHistoryStore.canonicalizePath(keepMovieURL.path)
        let hiddenID = WatchHistoryStore.localEntryID(for: hiddenPath)
        let keepID = WatchHistoryStore.localEntryID(for: keepPath)
        _ = try #require(app.watchHistoryStore.record(
            id: hiddenID,
            sourcePluginID: LibraryPlugin.pluginID,
            sourceKind: .local,
            title: "Arrival",
            resumeTarget: hiddenPath
        ))
        _ = try #require(app.watchHistoryStore.record(
            id: keepID,
            sourcePluginID: LibraryPlugin.pluginID,
            sourceKind: .local,
            title: "Heat",
            resumeTarget: keepPath
        ))

        let sampleRating = RatingDisplayPayload(
            status: .ok,
            title: "Arrival",
            year: 2016,
            mediaType: .movie,
            imdbID: "tt2543164",
            imdbRating: 7.9,
            imdbVotes: 750_000,
            imdbURL: RatingLinkValidator.imdbTitleURL(id: "tt2543164"),
            doubanID: nil,
            doubanRating: nil,
            doubanVotes: nil,
            doubanURL: nil,
            doubanSearchURL: RatingLinkValidator.doubanSearchURL(title: "Arrival"),
            doubanStatus: .disabled,
            ordering: .imdbFirst,
            imdbIndexPresent: true,
            resolutionSource: "imdb_suggest+sqlite"
        )
        app.attemptedHistoryPosterIDs.formUnion([
            hiddenID,
            "tpl:\(hiddenID)",
            "native:\(hiddenID)",
            keepID,
            "tpl:\(keepID)",
            "native:\(keepID)"
        ])
        app.historyRatingsByEntryID[hiddenID] = sampleRating
        app.historyRatingsByEntryID[keepID] = sampleRating

        app.addHiddenHistoryFolder(hiddenDir.path)

        #expect(app.watchHistoryStore.entry(id: hiddenID) == nil)
        #expect(app.watchHistoryStore.entry(id: keepID) != nil)
        #expect(!app.attemptedHistoryPosterIDs.contains(hiddenID))
        #expect(!app.attemptedHistoryPosterIDs.contains("tpl:\(hiddenID)"))
        #expect(!app.attemptedHistoryPosterIDs.contains("native:\(hiddenID)"))
        #expect(app.historyRatingsByEntryID[hiddenID] == nil)
        #expect(app.attemptedHistoryPosterIDs.contains(keepID))
        #expect(app.attemptedHistoryPosterIDs.contains("tpl:\(keepID)"))
        #expect(app.attemptedHistoryPosterIDs.contains("native:\(keepID)"))
        #expect(app.historyRatingsByEntryID[keepID] != nil)

        // Un-hide, add sidecar poster, and replay: cover re-resolves cleanly.
        app.watchHistoryStore.removeHiddenFolder(hiddenDir.path)
        try makeValidTestPNG().write(to: hiddenDir.appendingPathComponent("poster.png"))
        let replayed = try #require(app.watchHistoryStore.record(
            id: hiddenID,
            sourcePluginID: LibraryPlugin.pluginID,
            sourceKind: .local,
            title: "Arrival",
            resumeTarget: hiddenPath
        ))
        await app.resolveHistoryEntryRatingAndPoster(for: replayed)
        #expect(app.watchHistoryStore.entry(id: hiddenID)?.coverProvenance == "official_poster")
    }
}

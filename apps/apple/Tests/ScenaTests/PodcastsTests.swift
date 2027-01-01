import Foundation
@testable import PodcastsPlugin
@testable import ScenaApp
import Testing

@Suite("Open-RSS Podcasts Plugin Tests")
struct PodcastsTests {
    private static let sampleRSS = """
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
      <channel>
        <title>Engineering Craft</title>
        <link>https://craft.example.com</link>
        <description><![CDATA[<p>Deep dives into <b>systems</b> &amp; audio.</p>]]></description>
        <itunes:author>Ada Lovelace</itunes:author>
        <itunes:image href="https://cdn.example.com/show.jpg" />
        <item>
          <guid>ep-2</guid>
          <title>Episode Two</title>
          <description><![CDATA[<p>Second episode summary.</p>]]></description>
          <pubDate>Tue, 20 May 2025 10:00:00 +0000</pubDate>
          <itunes:duration>1:02:03</itunes:duration>
          <enclosure url="https://cdn.example.com/ep2.mp3" length="12345" type="audio/mpeg" />
        </item>
        <item>
          <guid>ep-1</guid>
          <title>Episode One</title>
          <description>Plain summary</description>
          <pubDate>Mon, 12 May 2025 08:30:00 +0000</pubDate>
          <itunes:duration>15:30</itunes:duration>
          <enclosure url="https://cdn.example.com/ep1.m4a" length="9876" type="audio/x-m4a" />
        </item>
        <item>
          <guid>ep-insecure</guid>
          <title>Insecure Episode</title>
          <enclosure url="http://insecure.example.com/ep3.mp3" length="100" type="audio/mpeg" />
        </item>
      </channel>
    </rss>
    """

    @Test("PodcastFeedParser parses RSS 2.0 + iTunes, strips HTML, sorts newest first, rejects HTTP/XXE/>5MB")
    func feedParserBehavior() throws {
        let show = try PodcastFeedParser.parse(
            data: Data(Self.sampleRSS.utf8),
            feedURL: "https://craft.example.com/feed.xml"
        )
        #expect(show.title == "Engineering Craft")
        #expect(show.author == "Ada Lovelace")
        #expect(show.summary == "Deep dives into systems & audio.")
        #expect(show.artworkURL == "https://cdn.example.com/show.jpg")
        // Insecure http:// enclosure item is dropped
        #expect(show.episodes.count == 2)
        #expect(show.episodes[0].guid == "ep-2")
        #expect(show.episodes[0].duration == 3723)
        #expect(show.episodes[0].summary == "Second episode summary.")
        #expect(show.episodes[1].guid == "ep-1")
        #expect(show.episodes[1].duration == 930)

        // Rejects insecure feed URL
        #expect(throws: PodcastFeedError.self) {
            _ = try PodcastFeedParser.parse(data: Data(Self.sampleRSS.utf8), feedURL: "http://craft.example.com/feed.xml")
        }

        // Rejects DOCTYPE / ENTITY (XXE)
        let xxe = "<!DOCTYPE rss [<!ENTITY bad SYSTEM 'file:///etc/passwd'>]><rss><channel><title>&bad;</title></channel></rss>"
        #expect(throws: PodcastFeedError.forbiddenXMLDirective) {
            _ = try PodcastFeedParser.parse(data: Data(xxe.utf8), feedURL: "https://craft.example.com/feed.xml")
        }

        // Rejects > 5 MB payload
        let oversized = Data(repeating: 65, count: PodcastFeedParser.maxFeedBytes + 1)
        #expect(throws: PodcastFeedError.payloadTooLarge(PodcastFeedParser.maxFeedBytes + 1)) {
            _ = try PodcastFeedParser.parse(data: oversized, feedURL: "https://craft.example.com/feed.xml")
        }
    }

    @Test("PodcastOPMLCodec round-trips HTTPS subscriptions and rejects XXE")
    func opmlRoundTripAndSecurity() throws {
        let show = PodcastShow(
            feedURL: "https://example.com/rss.xml",
            title: "Show & Friends",
            websiteURL: "https://example.com/"
        )
        let insecure = PodcastShow(
            feedURL: "http://insecure.example.com/rss.xml",
            title: "Skipped"
        )
        let xml = PodcastOPMLCodec.exportOPML(shows: [show, insecure])
        let imported = try PodcastOPMLCodec.importSubscriptions(from: Data(xml.utf8))
        #expect(imported.count == 1)
        #expect(imported[0].title == "Show & Friends")
        #expect(imported[0].feedURL == "https://example.com/rss.xml")
        #expect(imported[0].websiteURL == "https://example.com/")

        let xxe = "<!DOCTYPE opml [<!ENTITY x 'y'>]><opml><body></body></opml>"
        #expect(throws: PodcastFeedError.forbiddenXMLDirective) {
            _ = try PodcastOPMLCodec.importSubscriptions(from: Data(xxe.utf8))
        }
    }

    @Test("PodcastStore persists fixtures, backs up corrupt JSON, tracks progress, and unsubscribes")
    @MainActor
    func storePersistenceAndCorruptBackup() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("scena-pod-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fixtureURL = tmp.appendingPathComponent("sample.xml")
        try Data(Self.sampleRSS.utf8).write(to: fixtureURL)

        let storeDir = tmp.appendingPathComponent("podcasts", isDirectory: true)
        let store = PodcastStore(storageDirectory: storeDir)
        let loaded = try store.loadFixtureFeed(from: fixtureURL)
        #expect(store.shows.count == 1)
        let epID = try #require(loaded.episodes.first?.id)

        store.updateEpisodeProgress(episodeID: epID, seconds: 120, duration: 1000, forceSyncHistory: true)
        let reloaded = PodcastStore(storageDirectory: storeDir)
        #expect(reloaded.shows.count == 1)
        #expect(reloaded.shows[0].episodes[0].resumeSeconds == 120)

        reloaded.unsubscribe(showID: loaded.id)
        #expect(reloaded.shows.isEmpty)

        // Corrupt JSON backup preservation
        try Data("{corrupt".utf8).write(to: storeDir.appendingPathComponent("subscriptions.json"))
        let recovered = PodcastStore(storageDirectory: storeDir)
        #expect(recovered.shows.isEmpty)
        let files = try FileManager.default.contentsOfDirectory(atPath: storeDir.path)
        #expect(files.contains(where: { $0.contains("subscriptions.corrupt.") && $0.hasSuffix(".json") }))
    }

    @Test("CLIRunner --podcasts-list and --import-opml exit 0 with valid JSON")
    @MainActor
    func cliPodcastCommands() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("scena-pod-cli-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let opmlURL = tmp.appendingPathComponent("subs.opml")
        let opml = PodcastOPMLCodec.exportOPML(shows: [
            PodcastShow(feedURL: "https://example.com/pod.xml", title: "CLI Test Pod")
        ])
        try Data(opml.utf8).write(to: opmlURL)

        let prevSupport = ProcessInfo.processInfo.environment["SCENA_SUPPORT_DIR"]
        setenv("SCENA_SUPPORT_DIR", tmp.path, 1)
        defer {
            if let prevSupport {
                setenv("SCENA_SUPPORT_DIR", prevSupport, 1)
            } else {
                unsetenv("SCENA_SUPPORT_DIR")
            }
        }

        let importExit = CLIRunner.runIfRequested(arguments: ["scena", "--import-opml", opmlURL.path, "--json"])
        #expect(importExit == 0)

        let listExit = CLIRunner.runIfRequested(arguments: ["scena", "--podcasts-list", "--json"])
        #expect(listExit == 0)
    }

    @Test("Track B audit: PodcastStore throttles progress sync and retains downloaded rolled-off episodes")
    @MainActor
    func progressThrottleAndDownloadedRetention() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("scena-pod-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = PodcastStore(storageDirectory: tmp)
        let feedV1 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"><channel><title>Audit Pod</title><link>https://example.com</link>
        <item><title>Old Downloaded Ep</title><guid>ep-old</guid><enclosure url="https://example.com/old.mp3" type="audio/mpeg"/></item>
        <item><title>Current Ep</title><guid>ep-cur</guid><enclosure url="https://example.com/cur.mp3" type="audio/mpeg"/></item>
        </channel></rss>
        """
        let feedURL = tmp.appendingPathComponent("feed.xml")
        try Data(feedV1.utf8).write(to: feedURL)
        let show = try store.loadFixtureFeed(from: feedURL)
        let oldEp = try #require(show.episodes.first(where: { $0.guid == "ep-old" }))
        let curEp = try #require(show.episodes.first(where: { $0.guid == "ep-cur" }))

        // Mark ep-old as downloaded locally.
        let localFile = tmp.appendingPathComponent("old.mp3")
        try Data("audio".utf8).write(to: localFile)
        store.mutateEpisode(id: oldEp.id) { ep, _ in
            ep.localFilePath = localFile.path
            ep.downloadState = .downloaded
        }

        // Feed rolls off ep-old; retention keeps it.
        let feedV2 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"><channel><title>Audit Pod</title><link>https://example.com</link>
        <item><title>Current Ep</title><guid>ep-cur</guid><enclosure url="https://example.com/cur.mp3" type="audio/mpeg"/></item>
        <item><title>New Ep</title><guid>ep-new</guid><enclosure url="https://example.com/new.mp3" type="audio/mpeg"/></item>
        </channel></rss>
        """
        try Data(feedV2.utf8).write(to: feedURL)
        let parsedV2 = try PodcastFeedParser.parseLocalFixture(fileURL: feedURL)
        try store.addAndRefreshParsedShow(parsedV2)
        let updated = try #require(store.shows.first(where: { $0.id == show.id }))
        #expect(updated.episodes.contains(where: { $0.guid == "ep-old" && $0.localFilePath == localFile.path }))
        #expect(updated.episodes.contains(where: { $0.guid == "ep-new" }))

        // Throttle progress sync to >= 5s intervals; forceSyncHistory bypasses throttle.
        var syncCalls = 0
        store.onSyncEpisodeHistory = { _, _, _, _, _ in syncCalls += 1 }
        let t0 = Date(timeIntervalSince1970: 1_000)
        store.updateEpisodeProgress(episodeID: curEp.id, seconds: 10, duration: 1000, now: t0)
        store.updateEpisodeProgress(episodeID: curEp.id, seconds: 11, duration: 1000, now: t0.addingTimeInterval(0.25))
        store.updateEpisodeProgress(episodeID: curEp.id, seconds: 12, duration: 1000, now: t0.addingTimeInterval(4.5))
        #expect(syncCalls == 1)
        store.updateEpisodeProgress(episodeID: curEp.id, seconds: 15, duration: 1000, now: t0.addingTimeInterval(5.1))
        #expect(syncCalls == 2)
        store.updateEpisodeProgress(episodeID: curEp.id, seconds: 16, duration: 1000, forceSyncHistory: true, now: t0.addingTimeInterval(5.5))
        #expect(syncCalls == 3)
    }
}

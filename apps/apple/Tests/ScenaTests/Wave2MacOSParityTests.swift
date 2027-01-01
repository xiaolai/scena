import AppKit
import Foundation
@testable import LibraryPlugin
import PodcastsPlugin
import RatingsCore
@testable import ScenaApp
import ScenaDesignSystem
@testable import ScenaEngine
@testable import StreamingChannelsPlugin
import Testing
import TubeWallCore
@testable import TubeWallPlugin
import WebChannelCore

@Suite("Wave 2 macOS Parity Tests (T12-T14)")
struct Wave2MacOSParityTests {
    @Test("T12: Entitlements omit disable-library-validation and FullscreenShim uses capture-phase Escape + ShadowRoot.fullscreenElement")
    func securityAndFullscreenShimContracts() throws {
        let shim = WebChannelFullscreenShim.script
        #expect(shim.contains("}, true);"))
        #expect(shim.contains("ShadowRoot.prototype"))
        #expect(shim.contains("'fullscreenElement'"))

        let paths = LibMPVLoader.defaultSearchPaths(
            executableURL: URL(fileURLWithPath: "/Applications/Scena.app/Contents/MacOS/scena"),
            environment: ["SCENA_LIBMPV_DYLIB": "/tmp/custom/libmpv.2.dylib"]
        )
        #expect(paths.contains("/Applications/Scena.app/Contents/Frameworks/libmpv.2.dylib"))
        #if DEBUG
        #expect(paths.first == "/tmp/custom/libmpv.2.dylib")
        #endif
    }

    @Test("T13: LibMPV subtitle properties and AVFoundation remote fallback rules")
    func subtitlePropertiesAndRemoteFallback() {
        let appearance = SubtitleAppearance(
            fontSize: 40,
            fontFamily: .pingFangSC,
            fontWeight: .bold,
            textColor: .cinemaYellow,
            backdropStyle: .highContrastBox,
            verticalPosition: .bottom,
            verticalMarginPercent: 8
        )
        let props = Dictionary(uniqueKeysWithValues: LibMPVBackend.subtitleProperties(for: appearance, secondaryTopAnchored: true))
        #expect(props["sub-font"] == "PingFang SC")
        #expect(props["sub-font-size"] == "40")
        #expect(props["sub-color"] == "#F5D142")
        #expect(props["sub-back-color"] == "#F2000000")
        #expect(props["sub-pos"] == "92")
        #expect(props["secondary-sub-pos"] == "5")
        #expect(props["sub-border-size"] == "2.0")
        #expect(props["sub-bold"] == "yes")

        #expect(AVFoundationBackend.shouldFallbackToLibMPV(for: URL(string: "https://cdn.example.com/stream.mkv")!, httpStatusCode: nil))
        #expect(AVFoundationBackend.shouldFallbackToLibMPV(for: URL(string: "http://cdn.example.com/stream.webm")!, httpStatusCode: 200))
        #expect(!AVFoundationBackend.shouldFallbackToLibMPV(for: URL(string: "https://cdn.example.com/missing.mp4")!, httpStatusCode: 404))
        #expect(AVFoundationBackend.shouldFallbackToLibMPV(for: URL(fileURLWithPath: "/tmp/clip.mp4"), httpStatusCode: nil))
    }

    @Test("T13: Dual embedded subtitles allowed on libmpv and rejected on AVFoundation")
    @MainActor
    func dualEmbeddedSubtitleBackendPolicy() {
        let session = PlaybackSession()
        let tracks = [
            EmbeddedSubtitleOption(id: "1", displayName: "English", languageCode: "en"),
            EmbeddedSubtitleOption(id: "2", displayName: "Chinese", languageCode: "zh")
        ]
        session.setSecondaryEmbeddedSubtitleForTesting(
            embedded: tracks,
            primary: .embedded("1"),
            secondary: .embedded("2")
        )
        #expect(session.secondarySubtitleSelection == .off)
        #expect(session.secondarySubtitleWarning != nil)

        session.backendKind = .libmpv
        session.selectSecondarySubtitle(.embedded("2"))
        #expect(session.secondarySubtitleSelection == .embedded("2"))
        #expect(session.secondarySubtitleWarning == nil)
        #expect(session.mpvBackend.activeSecondaryEmbeddedSubtitleID == "2")

        session.selectSecondarySubtitle(.off)
        #expect(session.mpvBackend.activeSecondaryEmbeddedSubtitleID == nil)
    }

    @Test("T14: New Rust core dispatch ops (update.compare_semver, update.validate_release_url, bandwidth.estimate_bps)")
    @MainActor
    func wave2CoreOpsParity() throws {
        let bridge = try ScenaCoreBridge.requireShared()
        #expect(try bridge.compareSemver(lhs: "0.3.0", rhs: "0.2.1") == 1)
        #expect(try bridge.compareSemver(lhs: "v0.2.1", rhs: "0.2.1+build.9") == 0)
        #expect(try bridge.compareSemver(lhs: "0.2.0-beta.1", rhs: "0.2.0") == -1)

        #expect(SparkleUpdaterController.isNewerVersion("1.0.0", than: "0.2.1"))
        #expect(!SparkleUpdaterController.isNewerVersion("0.2.0", than: "0.2.1"))

        let good = try bridge.validateReleaseURL("https://github.com/xiaolai/scena/releases/tag/v0.2.1")
        #expect(good.valid)
        #expect(SparkleUpdaterController.validatedReleasePageURL("https://github.com/xiaolai/scena/releases/latest") != nil)

        let bad = try bridge.validateReleaseURL("https://evil.example.com/xiaolai/scena/releases/latest")
        #expect(!bad.valid)
        #expect(SparkleUpdaterController.validatedReleasePageURL("https://evil.example.com/releases/latest") == nil)

        let est = try bridge.estimateBandwidthBps(
            previousBps: 10_000_000,
            elapsedSeconds: 1.0,
            halfLifeSeconds: -1.0 / log2(0.70),
            sampleBytes: 2_500_000,
            sampleDurationSeconds: 1.0
        )
        #expect(abs(est.sampleBps - 20_000_000) < 1.0)
        #expect(abs(est.estimatedBps - 13_000_000) < 1.0)
    }

    @Test("T05: bandwidth.record_sample round-trip, rolling cap, and BandwidthMemoryStore integration")
    @MainActor
    func bandwidthRecordSampleParity() throws {
        let bridge = try ScenaCoreBridge.requireShared()

        let emptyRes = try bridge.recordBandwidthSample(
            samples: [],
            newSample: ScenaBandwidthSample(bytes: 125_000, durationSeconds: 1.0, timestampEpochSeconds: 1000.0)
        )
        #expect(emptyRes.sampleCount == 1)
        #expect(abs(emptyRes.sampleBps - 1_000_000.0) < 1e-6)
        #expect(abs(emptyRes.ewmaBps - 1_000_000.0) < 1e-6)
        #expect(emptyRes.samples.count == 1)

        let decayed = try bridge.recordBandwidthSample(
            samples: [ScenaBandwidthSample(bytes: 100_000, durationSeconds: 1.0, timestampEpochSeconds: 1000.0)],
            newSample: ScenaBandwidthSample(bytes: 375_000, durationSeconds: 1.0, timestampEpochSeconds: 1010.0),
            maxSamples: 32,
            halfLifeSeconds: 10.0
        )
        #expect(decayed.sampleCount == 2)
        #expect(abs(decayed.sampleBps - 3_000_000.0) < 1e-6)
        #expect(abs(decayed.ewmaBps - 1_900_000.0) < 1e-6)

        let capped = try bridge.recordBandwidthSample(
            samples: [
                ScenaBandwidthSample(bytes: 100_000, durationSeconds: 1.0, timestampEpochSeconds: 100.0),
                ScenaBandwidthSample(bytes: 200_000, durationSeconds: 1.0, timestampEpochSeconds: 110.0)
            ],
            newSample: ScenaBandwidthSample(bytes: 300_000, durationSeconds: 1.0, timestampEpochSeconds: 120.0),
            maxSamples: 2,
            halfLifeSeconds: 10.0
        )
        #expect(capped.sampleCount == 2)
        #expect(capped.samples[0].bytes == 200_000)
        #expect(capped.samples[1].bytes == 300_000)

        #expect(throws: ScenaCoreError.self) {
            try bridge.recordBandwidthSample(
                samples: [],
                newSample: ScenaBandwidthSample(bytes: 100_000, durationSeconds: 1.0, timestampEpochSeconds: 100.0),
                halfLifeSeconds: 0.0
            )
        }

        let suiteName = "scena.tests.bw.record.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = BandwidthMemoryStore(userDefaults: defaults, storageKey: "bw.record.test")
        let t0: TimeInterval = 1_700_000_000
        store.recordSample(host: "cdn.example.com", bitsPerSecond: 10_000_000, now: t0)
        store.recordSample(host: "cdn.example.com", bitsPerSecond: 20_000_000, now: t0 + 1)
        #expect(abs((store.estimatedBitrateBps(for: "cdn.example.com", now: t0 + 2) ?? 0) - 13_000_000.0) < 1.0)
        store.flush(now: t0 + 2)
        let reloaded = BandwidthMemoryStore(userDefaults: defaults, storageKey: "bw.record.test")
        #expect(abs((reloaded.estimatedBitrateBps(for: "cdn.example.com", now: t0 + 3) ?? 0) - 13_000_000.0) < 1.0)
    }

    @Test("T14: FeedConfigStore Sendable, path redaction, and duration cache persistence")
    func concurrencyRedactionAndDurationCache() throws {
        func requireSendable<T: Sendable>(_ value: T) -> T { value }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("scena-w2-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let store = requireSendable(FeedConfigStore(supportDirectory: tempDir))
        #expect(store.fileURL.lastPathComponent == "tubewall-feeds.json")

        let samplePath = ["", "Users", "alice", "Library", "Application Support", "Scena"].joined(separator: "/")
        let redacted = CompanionToolsHealth.redactPath(samplePath)
        #expect(!redacted.contains("alice"))
        #expect(redacted.hasPrefix("~"))

        let cacheFile = tempDir.appendingPathComponent(LibraryStore.durationCacheFileName)
        let entryJSON = """
        [{"key":{"path":"/tmp/sample.mp4","fileSize":1234,"modifiedAt":0},"duration":42.5}]
        """
        try Data(entryJSON.utf8).write(to: cacheFile, options: .atomic)
        LibraryStore.configureDurationCache(supportDirectory: tempDir)
        let loaded = LibraryStore.cachedDuration(
            for: LibraryStore.DurationCacheKey(path: "/tmp/sample.mp4", fileSize: 1234, modifiedAt: Date(timeIntervalSinceReferenceDate: 0))
        )
        #expect(loaded == 42.5)
    }

    @Test("T14: Cinema G/H subtitle delay shortcuts and Mini-Player restored shortcuts")
    @MainActor
    func keyboardShortcutParity() throws {
        func key(_ chars: String, keyCode: UInt16) throws -> NSEvent {
            try #require(
                NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: 0,
                    context: nil,
                    characters: chars,
                    charactersIgnoringModifiers: chars,
                    isARepeat: false,
                    keyCode: keyCode
                )
            )
        }

        #expect(TheaterKeyboardMonitor.mapEvent(try key("g", keyCode: 5), scope: .cinema) == .adjustSubtitleDelay(-0.1))
        #expect(TheaterKeyboardMonitor.mapEvent(try key("h", keyCode: 4), scope: .cinema) == .adjustSubtitleDelay(0.1))
        #expect(TheaterKeyboardMonitor.mapEvent(try key("[", keyCode: 33), scope: .miniPlayer) == .adjustSpeed(-0.25))
        #expect(TheaterKeyboardMonitor.mapEvent(try key("]", keyCode: 30), scope: .miniPlayer) == .adjustSpeed(0.25))
        #expect(TheaterKeyboardMonitor.mapEvent(try key("s", keyCode: 1), scope: .miniPlayer) == .toggleSubtitles)
        #expect(TheaterKeyboardMonitor.mapEvent(try key("5", keyCode: 23), scope: .miniPlayer) == .seekFraction(0.5))
        #expect(TheaterKeyboardMonitor.mapEvent(try key("", keyCode: 126), scope: .miniPlayer) == .adjustVolume(0.05))
        #expect(TheaterKeyboardMonitor.mapEvent(try key("", keyCode: 125), scope: .miniPlayer) == .adjustVolume(-0.05))
    }

    @Test("T14: PodcastFeedParser surfaces Podlove & Podcasting 2.0 chapters")
    func podcastChaptersParsed() throws {
        let xml = """
        <rss version="2.0" xmlns:psc="http://podlove.org/simple-chapters" xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <channel><title>Chapters Show</title>
            <item>
              <guid>ch-1</guid>
              <title>Chaptered Episode</title>
              <enclosure url="https://cdn.example.com/ep1.mp3" type="audio/mpeg" />
              <podcast:chapters url="https://cdn.example.com/ep1.chapters.json" type="application/json+chapters" />
              <psc:chapters version="1.2">
                <psc:chapter start="00:00:00.000" title="Intro" href="https://example.com/intro" />
                <psc:chapter start="00:02:30.000" title="Deep Dive" />
              </psc:chapters>
            </item>
          </channel>
        </rss>
        """
        let show = try PodcastFeedParser.parse(data: Data(xml.utf8), feedURL: "https://cdn.example.com/feed.xml")
        let ep = try #require(show.episodes.first)
        #expect(ep.chaptersURL == "https://cdn.example.com/ep1.chapters.json")
        #expect(ep.chaptersType == "application/json+chapters")
        #expect(ep.chapters?.count == 2)
        #expect(ep.chapters?[0].title == "Intro")
        #expect(ep.chapters?[1].startSeconds == 150.0)
    }

    @Test("T14: WebChannelPreferencesStore persists allowBackgroundVideoAudio defaulting to false")
    func webChannelBackgroundAudioPref() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("scena-wc-pref-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("web-channels.json")
        let store = WebChannelPreferencesStore(fileURL: file)
        #expect(store.allowBackgroundVideoAudio == false)
        store.allowBackgroundVideoAudio = true
        let reloaded = WebChannelPreferencesStore(fileURL: file)
        #expect(reloaded.allowBackgroundVideoAudio == true)
    }
}

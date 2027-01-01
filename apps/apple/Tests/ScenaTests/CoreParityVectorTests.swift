import Foundation
@testable import LibraryPlugin
@testable import PodcastsPlugin
import RatingsCore
@testable import ScenaEngine
import Testing
@testable import WebChannelCore

@Suite("Rust Core Parity Vector Tests")
struct CoreParityVectorTests {
    private static func loadVectorJSON(_ filename: String) throws -> [String: Any] {
        let testFile = URL(fileURLWithPath: #filePath)
        let repoRoot = testFile
            .deletingLastPathComponent() // ScenaTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // apple
            .deletingLastPathComponent() // apps
            .deletingLastPathComponent() // repo root
        let url = repoRoot
            .appendingPathComponent("core")
            .appendingPathComponent("tests")
            .appendingPathComponent("vectors")
            .appendingPathComponent(filename)
        let data = try Data(contentsOf: url)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("Subtitle golden vectors match Rust core identically")
    func subtitleParity() throws {
        let json = try Self.loadVectorJSON("subtitles.json")
        let cases = try #require(json["cases"] as? [[String: Any]])
        for entry in cases {
            let name = try #require(entry["name"] as? String)
            let formatRaw = try #require(entry["format"] as? String)
            let format = try #require(SubtitleFormat(rawValue: formatRaw))
            let cues: [SubtitleCue]
            if let text = entry["text"] as? String {
                cues = try SubtitleParser.parse(text: text, format: format)
            } else if let b64 = entry["dataBase64"] as? String,
                      let data = Data(base64Encoded: b64) {
                cues = try SubtitleParser.parse(data: data, format: format)
            } else {
                Issue.record("Subtitle vector \(name) missing text/dataBase64")
                continue
            }
            let expected = try #require(entry["expectedCues"] as? [[String: Any]])
            #expect(cues.count == expected.count, "cue count mismatch on \(name)")
            for (cue, exp) in zip(cues, expected) {
                #expect(cue.id == (exp["id"] as? Int))
                #expect(cue.startTime == (exp["startTime"] as? Double))
                #expect(cue.endTime == (exp["endTime"] as? Double))
                #expect(cue.text == (exp["text"] as? String))
            }
        }

        let invalid = try #require(json["invalidTimestamps"] as? [String])
        for ts in invalid {
            let malformedSRT = "1\n\(ts) --> 00:00:05,000\nHello\n"
            let parsed = try SubtitleParser.parse(text: malformedSRT, format: .srt)
            #expect(parsed.isEmpty, "Rust core should reject timestamp '\(ts)'")
        }
    }

    @Test("Media filename and NFO golden vectors match Rust core identically")
    func mediaAndNFOParity() throws {
        let json = try Self.loadVectorJSON("filenames_and_nfo.json")
        let currentYear = try #require(json["currentYear"] as? Int)
        let filenames = try #require(json["filenames"] as? [[String: Any]])
        for entry in filenames {
            let path = try #require(entry["path"] as? String)
            let expected = try #require(entry["expected"] as? [String: Any])
            let parsed = MediaFilenameParser.parse(fileURL: URL(fileURLWithPath: path), currentYear: currentYear)
            #expect(parsed.kind.rawValue == (expected["kind"] as? String), "kind mismatch for \(path)")
            #expect(parsed.title == (expected["title"] as? String), "title mismatch for \(path)")
            #expect(parsed.year == (expected["year"] as? Int), "year mismatch for \(path)")
            #expect(parsed.season == (expected["season"] as? Int), "season mismatch for \(path)")
            #expect(parsed.episode == (expected["episode"] as? Int), "episode mismatch for \(path)")
            #expect(parsed.episodeEnd == (expected["episodeEnd"] as? Int), "episodeEnd mismatch for \(path)")
            #expect(parsed.episodeTitle == (expected["episodeTitle"] as? String), "episodeTitle mismatch for \(path)")
            #expect(parsed.sourceTags == (expected["sourceTags"] as? [String] ?? []), "sourceTags mismatch for \(path)")
        }

        let nfo = try #require(json["nfoValid"] as? [String: Any])
        let xml = try #require(nfo["movieXML"] as? String)
        let exp = try #require(nfo["expected"] as? [String: Any])
        let meta = try NFOMetadataParser.parse(data: Data(xml.utf8))
        #expect(meta.rootKind.rawValue == (exp["rootKind"] as? String))
        #expect(meta.title == (exp["title"] as? String))
        #expect(meta.originalTitle == (exp["originalTitle"] as? String))
        #expect(meta.year == (exp["year"] as? Int))
        #expect(meta.runtimeMinutes == (exp["runtimeMinutes"] as? Int))
        #expect(meta.plot == (exp["plot"] as? String))
        #expect(meta.imdbID == (exp["imdbID"] as? String))
        #expect(meta.tmdbID == (exp["tmdbID"] as? Int))
        #expect(meta.doubanID == (exp["doubanID"] as? String))
        #expect(meta.genres == (exp["genres"] as? [String] ?? []))
        #expect(meta.ratings.count == (exp["ratingsCount"] as? Int))
        #expect(meta.thumbURLs.map(\.absoluteString) == (exp["thumbURLs"] as? [String] ?? []))
        #expect(meta.fanartURLs.map(\.absoluteString) == (exp["fanartURLs"] as? [String] ?? []))

        let xxe = try #require(json["nfoXXE"] as? String)
        #expect(throws: NFOParserError.forbiddenXMLDirective) {
            try NFOMetadataParser.parse(data: Data(xxe.utf8))
        }
    }

    @Test("Podcast RSS, OPML, and HTML entity golden vectors match Rust core identically")
    func podcastParity() throws {
        let json = try Self.loadVectorJSON("podcasts.json")
        let rss = try #require(json["rssFeed"] as? [String: Any])
        let feedURL = try #require(rss["feedURL"] as? String)
        let xml = try #require(rss["xml"] as? String)
        let show = try PodcastFeedParser.parse(data: Data(xml.utf8), feedURL: feedURL)
        #expect(show.id == (rss["expectedShowID"] as? String))
        #expect(show.title == (rss["expectedTitle"] as? String))
        #expect(show.author == (rss["expectedAuthor"] as? String))
        #expect(show.episodes.count == (rss["expectedEpisodeCount"] as? Int))
        let expFirst = try #require(rss["expectedFirstEpisode"] as? [String: Any])
        let first = try #require(show.episodes.first)
        #expect(first.guid == (expFirst["guid"] as? String))
        #expect(first.title == (expFirst["title"] as? String))
        #expect(first.duration == (expFirst["duration"] as? Double))
        #expect(first.audioURL == (expFirst["audioURL"] as? String))
        #expect(first.artworkURL == (expFirst["artworkURL"] as? String))

        let tz = try #require(json["namedTimezoneAndShowNotes"] as? [String: Any])
        let tzShow = try PodcastFeedParser.parse(
            data: Data((try #require(tz["xml"] as? String)).utf8),
            feedURL: try #require(tz["feedURL"] as? String)
        )
        let tzEp = try #require(tzShow.episodes.first)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        #expect(tzEp.pubDate.map { iso.string(from: $0) } == (tz["expectedPubDateISO"] as? String))
        #expect(tzEp.resolvedShowNotes == (tz["expectedShowNotes"] as? String))

        let atom = try #require(json["atomFeed"] as? [String: Any])
        let atomXML = try #require(atom["xml"] as? String)
        let atomURL = try #require(atom["feedURL"] as? String)
        let atomShow = try PodcastFeedParser.parse(data: Data(atomXML.utf8), feedURL: atomURL)
        #expect(atomShow.id == (atom["expectedShowID"] as? String))
        #expect(atomShow.title == (atom["expectedTitle"] as? String))
        #expect(atomShow.author == (atom["expectedAuthor"] as? String))
        #expect(atomShow.episodes.count == (atom["expectedEpisodeCount"] as? Int))
        #expect(atomShow.episodes.first?.audioURL == (atom["expectedFirstAudioURL"] as? String))

        let opml = try #require(json["opml"] as? [String: Any])
        let opmlXML = try #require(opml["xml"] as? String)
        let subs = try PodcastOPMLCodec.importSubscriptions(from: Data(opmlXML.utf8))
        let expSubs = try #require(opml["expected"] as? [[String: Any]])
        #expect(subs.count == expSubs.count)
        for (sub, exp) in zip(subs, expSubs) {
            #expect(sub.title == (exp["title"] as? String))
            #expect(sub.feedURL.lowercased() == (exp["feedURL"] as? String)?.lowercased())
            #expect(sub.websiteURL == (exp["websiteURL"] as? String))
        }

        let entities = try #require(json["htmlEntities"] as? [[String: Any]])
        for entry in entities {
            let input = try #require(entry["input"] as? String)
            let expected = try #require(entry["expected"] as? String)
            let rssXML = """
            <rss version="2.0"><channel><title>Entity Show</title><item>
              <guid>e1</guid><title>Ep</title>
              <description><![CDATA[\(input)]]></description>
              <enclosure url="https://cdn.example.com/e1.mp3" type="audio/mpeg" />
            </item></channel></rss>
            """
            let parsed = try PodcastFeedParser.parse(data: Data(rssXML.utf8), feedURL: "https://cdn.example.com/feed.xml")
            #expect(parsed.episodes.first?.summary == expected)
        }
    }

    @Test("WebChannel UUID, navigation, watch URL, and cover golden vectors match Rust core identically")
    func webChannelParity() throws {
        let json = try Self.loadVectorJSON("webchannels.json")

        let uuids = try #require(json["deterministicUUIDs"] as? [[String: Any]])
        for entry in uuids {
            let channelID = try #require(entry["channelID"] as? String)
            let expectedUUID = try #require(entry["expectedUUID"] as? String)
            #expect(WebChannelDescriptor.deterministicStoreUUID(for: channelID).uuidString == expectedUUID)
        }

        let decoder = JSONDecoder()
        func decodeDesc(_ key: String) throws -> WebChannelDescriptor {
            let raw = try #require(json[key] as? [String: Any])
            let data = try JSONSerialization.data(withJSONObject: raw)
            return try decoder.decode(WebChannelDescriptor.self, from: data).validated()
        }
        let descriptors: [String: WebChannelDescriptor] = [
            "netflix": try decodeDesc("netflixDescriptor"),
            "youtube": try decodeDesc("youtubeDescriptor"),
            "kindle": try decodeDesc("kindleDescriptor"),
            "customPort": try decodeDesc("customPortDescriptor"),
            "imdb": try decodeDesc("imdbDescriptor")
        ]

        let navCases = try #require(json["navigationCases"] as? [[String: Any]])
        for entry in navCases {
            let descKey = try #require(entry["descriptor"] as? String)
            let urlStr = try #require(entry["url"] as? String)
            let isMain = try #require(entry["isMainFrame"] as? Bool)
            let expected = try #require(entry["expected"] as? String)
            let decision = WebChannelNavigationPolicy.decide(
                url: URL(string: urlStr)!,
                descriptor: descriptors[descKey]!,
                isMainFrame: isMain
            )
            let actual: String
            switch decision {
            case .allow: actual = "allow"
            case .openExternally: actual = "openExternally"
            case .block: actual = "block"
            }
            #expect(actual == expected, "nav mismatch for \(urlStr)")
        }

        let watchCases = try #require(json["watchURLCases"] as? [[String: Any]])
        for entry in watchCases {
            let descKey = try #require(entry["descriptor"] as? String)
            let urlStr = try #require(entry["url"] as? String)
            let title = try #require(entry["pageTitle"] as? String)
            let og = entry["ogImageURL"] as? String
            let exp = try #require(entry["expected"] as? [String: Any])
            let item = try #require(
                WebChannelWatchURLParser.parse(
                    url: URL(string: urlStr)!,
                    pageTitle: title,
                    ogImageURL: og,
                    descriptor: descriptors[descKey]!
                )
            )
            #expect(item.contentID == (exp["contentID"] as? String))
            #expect(item.canonicalURL.absoluteString == (exp["canonicalURL"] as? String))
            #expect(item.title == (exp["title"] as? String))
            #expect(item.artworkURL == (exp["artworkURL"] as? String))
        }

        let coverCases = try #require(json["coverCases"] as? [[String: Any]])
        for entry in coverCases {
            let descKey = try #require(entry["descriptor"] as? String)
            let desc = descriptors[descKey]!
            let url = URL(string: try #require(entry["url"] as? String))!
            let policyRaw = try #require(entry["policy"] as? String)
            let policy = try #require(WebChannelCoverRefererPolicy(rawValue: policyRaw))
            #expect(WebChannelCoverResolver.isKnownDRMHost(url) == (entry["expectedIsKnownDRM"] as? Bool))
            #expect(WebChannelCoverResolver.allowsWebViewSnapshot(for: desc, url: url) == (entry["expectedAllowsSnapshot"] as? Bool))
            #expect(WebChannelCoverResolver.refererURL(for: desc, policy: policy)?.absoluteString == (entry["expectedReferer"] as? String))
            let tpl = WebChannelCoverResolver.resolveTemplateCoverURL(
                for: url,
                templates: desc.resolvedRecentlyEnjoyed.coverURLTemplates
            )
            #expect(tpl?.absoluteString == (entry["expectedTemplateCover"] as? String))
        }
    }
}

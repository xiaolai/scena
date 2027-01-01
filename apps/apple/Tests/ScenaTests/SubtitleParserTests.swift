import CoreFoundation
import Foundation
import ScenaEngine
import Testing

@Suite("Subtitle Engine, Encoding, Discovery & Track Formatter Tests")
struct SubtitleParserTests {
    private func encode(_ string: String, cfEncoding: CFStringEncodings) throws -> Data {
        let encoding = CFStringEncoding(cfEncoding.rawValue)
        guard let cfData = CFStringCreateExternalRepresentation(
            kCFAllocatorDefault,
            string as CFString,
            encoding,
            0
        ) else {
            throw SubtitleParserError.unsupportedEncoding
        }
        return cfData as Data
    }

    @Test("Decodes UTF-8, UTF-8 BOM, UTF-16 LE/BE (BOM and BOM-less), GB18030, Big5, and ISO-8859-1")
    func encodingDetectionMatrix() throws {
        let sampleSRT = """
        1
        00:00:01,000 --> 00:00:03,500
        Hello world!
        """

        // UTF-8 plain & BOM
        let utf8Data = Data(sampleSRT.utf8)
        let utf8BOM = Data([0xEF, 0xBB, 0xBF]) + utf8Data
        #expect(try SubtitleParser.parse(data: utf8Data, format: .srt).first?.text == "Hello world!")
        #expect(try SubtitleParser.parse(data: utf8BOM, format: .srt).first?.text == "Hello world!")

        // UTF-16 LE with BOM & BOM-less
        let utf16LEPayload = try #require(sampleSRT.data(using: .utf16LittleEndian))
        let utf16LEBOM = Data([0xFF, 0xFE]) + utf16LEPayload
        #expect(try SubtitleParser.parse(data: utf16LEBOM, format: .srt).first?.text == "Hello world!")
        #expect(try SubtitleParser.parse(data: utf16LEPayload, format: .srt).first?.text == "Hello world!")

        // UTF-16 BE with BOM & BOM-less
        let utf16BEPayload = try #require(sampleSRT.data(using: .utf16BigEndian))
        let utf16BEBOM = Data([0xFE, 0xFF]) + utf16BEPayload
        #expect(try SubtitleParser.parse(data: utf16BEBOM, format: .srt).first?.text == "Hello world!")
        #expect(try SubtitleParser.parse(data: utf16BEPayload, format: .srt).first?.text == "Hello world!")

        // GB18030 Simplified Chinese
        let gbSRT = """
        1
        00:00:01,000 --> 00:00:03,500
        你好世界，这是一个字幕测试。
        """
        let gbData = try encode(gbSRT, cfEncoding: .GB_18030_2000)
        let gbCues = try SubtitleParser.parse(data: gbData, format: .srt)
        #expect(gbCues.count == 1)
        #expect(gbCues[0].text == "你好世界，这是一个字幕测试。")

        // Big5 Traditional Chinese
        let big5SRT = """
        1
        00:00:02,000 --> 00:00:04,000
        你好世界，這是一個繁體中文字幕測試。
        """
        let big5Data = try encode(big5SRT, cfEncoding: .big5)
        let big5Cues = try SubtitleParser.parse(data: big5Data, format: .srt)
        #expect(big5Cues.count == 1)
        #expect(big5Cues[0].text == "你好世界，這是一個繁體中文字幕測試。")

        // ISO-8859-1 fallback
        let latinSRT = """
        1
        00:00:00,500 --> 00:00:02,500
        Café résumé naïve
        """
        let latinData = try #require(latinSRT.data(using: .isoLatin1))
        let latinCues = try SubtitleParser.parse(data: latinData, format: .srt)
        #expect(latinCues.count == 1)
        #expect(latinCues[0].text == "Café résumé naïve")
    }

    @Test("Cleanly rejects binary and corrupt payloads")
    func rejectsBinaryData() {
        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
        #expect(throws: SubtitleParserError.binaryOrCorruptData) {
            _ = try SubtitleParser.parse(data: pngHeader, format: .srt)
        }

        let controlJunk = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        #expect(throws: SubtitleParserError.binaryOrCorruptData) {
            _ = try SubtitleParser.parse(data: controlJunk, format: .srt)
        }

        #expect(throws: SubtitleParserError.noCuesFound) {
            _ = try SubtitleParser.parse(data: Data(), format: .srt)
        }
    }

    @Test("Parses SRT with comma/dot milliseconds and strips basic HTML tags")
    func parsesSRT() throws {
        let raw = """
        1\r
        00:00:05,250 --> 00:00:08.750\r
        <i>Hello</i> &amp; <font color="#ffffff"><b>welcome</b></font>!\r
        2 < 3\r
        \r
        2\r
        00:00:01,000 --> 00:00:03,000\r
        Sorted first!\r
        """
        let cues = try SubtitleParser.parse(text: raw, format: .srt)
        #expect(cues.count == 2)
        // Sorted chronologically
        #expect(cues[0].text == "Sorted first!")
        #expect(cues[0].startTime == 1.0)
        #expect(cues[0].endTime == 3.0)
        #expect(cues[1].text == "Hello & welcome!\n2 < 3")
        #expect(cues[1].startTime == 5.25)
        #expect(cues[1].endTime == 8.75)
    }

    @Test("Parses WebVTT skipping NOTE/STYLE/REGION blocks and stripping voice/class tags")
    func parsesVTT() throws {
        let raw = """
        WEBVTT
        Kind: captions

        STYLE
        ::cue { color: white; }

        NOTE This comment must be skipped.

        REGION
        id:fred
        width:40%

        cue-1
        00:01.000 --> 00:03.500 align:start
        <v Alice><c.loud>Look</c> <i>over there</i>!</v>

        00:00:05.000 --> 00:00:07.250
        Line <00:00:06.000>two
        """
        let cues = try SubtitleParser.parse(text: raw, format: .vtt)
        #expect(cues.count == 2)
        #expect(cues[0].text == "Look over there!")
        #expect(cues[0].startTime == 1.0)
        #expect(cues[0].endTime == 3.5)
        #expect(cues[1].text == "Line two")
        #expect(cues[1].startTime == 5.0)
        #expect(cues[1].endTime == 7.25)
    }

    @Test("Parses ASS/SSA with dynamic Format column map, commas in Text, tag stripping, Comments, and drawing cues")
    func parsesASSAndSSA() throws {
        let raw = """
        [Script Info]
        Title: Dynamic Test

        [Events]
        Format: Start, End, Layer, Text
        Comment: 0:00:01.00,0:00:02.00,0,Should be skipped
        Dialogue: 0:00:02.00,0:00:05.50,0,{\\an8\\fs24}First, second\\Nthird\\hline
        Dialogue: 0:00:06.00,0:00:07.00,0,{\\p1}m 0 0 l 100 0 100 100 0 100{\\p0}
        Dialogue: 0:00:08.00,0:00:10.00,0,{\\p1}m 0 0 l 50 50{\\p0}Visible text
        """
        let cues = try SubtitleParser.parse(text: raw, format: .ass)
        #expect(cues.count == 2)
        #expect(cues[0].startTime == 2.0)
        #expect(cues[0].endTime == 5.5)
        #expect(cues[0].text == "First, second\nthird\u{00A0}line")
        #expect(cues[1].startTime == 8.0)
        #expect(cues[1].endTime == 10.0)
        #expect(cues[1].text == "Visible text")
    }

    @Test("Performs O(log n) binary-search lookup and honors offset delay convention")
    func binarySearchLookupAndOffset() {
        let cues = (0..<10_000).map { i in
            SubtitleCue(
                id: i,
                startTime: Double(i * 4),
                endTime: Double(i * 4 + 2),
                text: "Cue \(i)"
            )
        }
        #expect(SubtitleParser.cueText(in: cues, at: -1.0) == nil)
        #expect(SubtitleParser.cueText(in: cues, at: 0.0) == "Cue 0")
        #expect(SubtitleParser.cueText(in: cues, at: 1.99) == "Cue 0")
        #expect(SubtitleParser.cueText(in: cues, at: 2.0) == nil)
        #expect(SubtitleParser.cueText(in: cues, at: 20_001.0) == "Cue 5000")
        #expect(SubtitleParser.cueText(in: cues, at: 39_996.5) == "Cue 9999")
        #expect(SubtitleParser.cueText(in: cues, at: 40_000.0) == nil)

        let track = ExternalSubtitleTrack(
            url: URL(fileURLWithPath: "/tmp/demo.srt"),
            displayName: "Demo",
            format: .srt,
            cues: [SubtitleCue(id: 0, startTime: 10.0, endTime: 12.0, text: "Delayed")]
        )
        // Positive offset delays subtitle (+0.5s -> cue shows at playback 10.5s)
        #expect(track.cueText(at: 10.2, offset: 0.5) == nil)
        #expect(track.cueText(at: 10.5, offset: 0.5) == "Delayed")
        // Negative offset advances subtitle (-0.5s -> cue shows at playback 9.5s)
        #expect(track.cueText(at: 9.5, offset: -0.5) == "Delayed")
    }

    @Test("Discovers local sibling and Subs/Subtitles sidecar files and picks preferred locale")
    func sidecarDiscovery() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scena-sub-disc-\(UUID().uuidString)", isDirectory: true)
        let subsDir = tmp.appendingPathComponent("Subs", isDirectory: true)
        let subtitlesDir = tmp.appendingPathComponent("Subtitles", isDirectory: true)
        try FileManager.default.createDirectory(at: subsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subtitlesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let videoURL = tmp.appendingPathComponent("Movie.mp4")
        try Data().write(to: videoURL)
        try Data().write(to: tmp.appendingPathComponent("Movie.srt"))
        try Data().write(to: tmp.appendingPathComponent("Movie.en.vtt"))
        try Data().write(to: subsDir.appendingPathComponent("Movie.chs.ass"))
        try Data().write(to: subtitlesDir.appendingPathComponent("Movie.jpn.srt"))
        try Data().write(to: tmp.appendingPathComponent("OtherFilm.en.srt"))

        let discovered = SubtitleDiscovery.discover(for: videoURL, preferredLanguages: ["zh-Hans", "en"])
        #expect(discovered.count == 4)
        #expect(!discovered.contains(where: { $0.url.lastPathComponent == "OtherFilm.en.srt" }))

        let autoZh = SubtitleDiscovery.autoLoadCandidate(from: discovered, preferredLanguages: ["zh-Hans"])
        #expect(autoZh?.url.lastPathComponent == "Movie.chs.ass")

        let autoEn = SubtitleDiscovery.autoLoadCandidate(from: discovered, preferredLanguages: ["en-US"])
        #expect(autoEn?.url.lastPathComponent == "Movie.en.vtt")

        let autoFallback = SubtitleDiscovery.autoLoadCandidate(from: discovered, preferredLanguages: ["de-DE"])
        #expect(autoFallback?.url.lastPathComponent == "Movie.srt")
    }

    @Test("TrackLanguageFormatter formats CJK/ISO codes and codecs without leaking UND or avc1")
    func formatterContract() {
        #expect(TrackLanguageFormatter.languageName(for: "und") == nil)
        #expect(TrackLanguageFormatter.languageName(for: "UND") == nil)
        #expect(TrackLanguageFormatter.languageName(for: "chs") != nil)
        #expect(TrackLanguageFormatter.languageName(for: "cht") != nil)
        #expect(TrackLanguageFormatter.languageName(for: "chi") != nil)
        #expect(TrackLanguageFormatter.languageName(for: "zho") != nil)
        #expect(TrackLanguageFormatter.languageName(for: "eng")?.localizedCaseInsensitiveContains("English") == true)
        #expect(TrackLanguageFormatter.languageName(for: "jpn") != nil)
        #expect(TrackLanguageFormatter.languageName(for: "kor") != nil)

        #expect(TrackLanguageFormatter.codecLabel(for: "avc1") == "H.264")
        #expect(TrackLanguageFormatter.codecLabel(for: "hvc1") == "HEVC")
        #expect(TrackLanguageFormatter.codecLabel(for: "hev1") == "HEVC")
        #expect(TrackLanguageFormatter.codecLabel(for: "av01") == "AV1")
        #expect(TrackLanguageFormatter.codecLabel(for: "vp09") == "VP9")
        #expect(TrackLanguageFormatter.codecLabel(for: "mp4a") == "AAC")

        let info = MediaInfo(
            url: URL(fileURLWithPath: "/tmp/sample.mp4"),
            title: "Sample",
            container: "MP4",
            duration: 60,
            resolutionWidth: 1920,
            resolutionHeight: 1080
        )
        let tracks = [
            MediaTrack(id: "1", kind: .video, title: "Video", language: nil, codec: "avc1", isDefault: true)
        ]
        #expect(TrackLanguageFormatter.mediaSummaryLabel(info: info, tracks: tracks) == "1080p · H.264")
        let preformattedTracks = [
            MediaTrack(id: "1", kind: .video, title: "Video", language: nil, codec: "H.264", isDefault: true)
        ]
        #expect(TrackLanguageFormatter.mediaSummaryLabel(info: info, tracks: preformattedTracks) == "1080p · H.264")
    }

    @Test("PlaybackSession enforces mutual exclusion, offset clamping, and reset on media change")
    @MainActor
    func sessionSubtitleControls() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scena-sess-sub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let srtURL = tmp.appendingPathComponent("clip.srt")
        let srtBody = """
        1
        00:00:00,000 --> 00:00:05,000
        Opening line
        """
        try Data(srtBody.utf8).write(to: srtURL)

        let session = PlaybackSession()
        let loaded = try session.loadExternalSubtitle(url: srtURL)
        #expect(session.subtitleSelection == .external(loaded.id))
        #expect(session.activeSubtitleText == "Opening line")

        session.adjustSubtitleOffset(by: 50)
        #expect(session.subtitleOffset == 30.0)
        session.adjustSubtitleOffset(by: -100)
        #expect(session.subtitleOffset == -30.0)
        session.resetSubtitleOffset()
        #expect(session.subtitleOffset == 0.0)

        // Toggle off and back on
        #expect(session.toggleSubtitles() == .off)
        #expect(session.activeSubtitleText == nil)
        #expect(session.toggleSubtitles() == .external(loaded.id))
        #expect(session.activeSubtitleText == "Opening line")

        // Reset on media change
        session.close()
        #expect(session.subtitleSelection == .off)
        #expect(session.subtitleOffset == 0.0)
        #expect(session.activeSubtitleText == nil)
        #expect(session.externalSubtitles.isEmpty)
    }

    @Test("N-19 conservative SxxExx fuzzy matcher matches same show and ranks below exact/tagged")
    func fuzzyEpisodeSubtitleMatching() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scena-sub-fuzzy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let video = tmp.appendingPathComponent("My.Show.S01E02.1080p.WEB.mp4")
        let exact = tmp.appendingPathComponent("My.Show.S01E02.1080p.WEB.srt")
        let tagged = tmp.appendingPathComponent("My.Show.S01E02.1080p.WEB.en.srt")
        let fuzzy = tmp.appendingPathComponent("My.Show.S01E02.720p.HDTV.en.srt")
        let wrongShow = tmp.appendingPathComponent("Other.Show.S01E02.720p.HDTV.en.srt")
        for url in [video, exact, tagged, fuzzy, wrongShow] {
            try Data("1\n00:00:00,000 --> 00:00:02,000\nhi\n".utf8).write(to: url)
        }

        let found = SubtitleDiscovery.discover(for: video, preferredLanguages: ["en"])
        #expect(found.contains(where: { $0.url.lastPathComponent == exact.lastPathComponent }))
        #expect(found.contains(where: { $0.url.lastPathComponent == tagged.lastPathComponent }))
        #expect(found.contains(where: { $0.url.lastPathComponent == fuzzy.lastPathComponent && $0.isFuzzyEpisodeMatch }))
        #expect(!found.contains(where: { $0.url.lastPathComponent == wrongShow.lastPathComponent }))

        // Exact/tagged MUST rank ahead of fuzzy match
        let fuzzyIdx = try #require(found.firstIndex(where: { $0.isFuzzyEpisodeMatch }))
        let exactIdx = try #require(found.firstIndex(where: { $0.isExactStemMatch }))
        let taggedIdx = try #require(found.firstIndex(where: { !$0.isExactStemMatch && !$0.isFuzzyEpisodeMatch }))
        #expect(exactIdx < fuzzyIdx)
        #expect(taggedIdx < fuzzyIdx)
    }
}

import AppKit
import CoreGraphics
import Foundation
import Observation

enum SVGNumberScanner {
    static func scanNumbers(_ raw: String) -> [CGFloat] {
        var result: [CGFloat] = []
        let bytes = Array(raw.utf8)
        var i = 0
        while i < bytes.count {
            skipSep(bytes, &i)
            guard i < bytes.count else { break }
            if let num = readNumber(bytes, &i) {
                result.append(num)
            } else {
                i += 1
            }
        }
        return result
    }

    static func skipSep(_ bytes: [UInt8], _ i: inout Int) {
        while i < bytes.count {
            let b = bytes[i]
            if b <= 32 || b == 44 { // whitespace or ','
                i += 1
            } else {
                break
            }
        }
    }

    static func readNumber(_ bytes: [UInt8], _ i: inout Int) -> CGFloat? {
        skipSep(bytes, &i)
        let start = i
        guard i < bytes.count else { return nil }
        if bytes[i] == 43 || bytes[i] == 45 { // '+' or '-'
            i += 1
        }
        var hasDigits = false
        while i < bytes.count && bytes[i] >= 48 && bytes[i] <= 57 {
            hasDigits = true
            i += 1
        }
        if i < bytes.count && bytes[i] == 46 { // '.'
            i += 1
            while i < bytes.count && bytes[i] >= 48 && bytes[i] <= 57 {
                hasDigits = true
                i += 1
            }
        }
        guard hasDigits else {
            i = start
            return nil
        }
        if i < bytes.count && (bytes[i] == 101 || bytes[i] == 69) { // 'e' or 'E'
            let expStart = i
            i += 1
            if i < bytes.count && (bytes[i] == 43 || bytes[i] == 45) {
                i += 1
            }
            var hasExpDigits = false
            while i < bytes.count && bytes[i] >= 48 && bytes[i] <= 57 {
                hasExpDigits = true
                i += 1
            }
            if !hasExpDigits {
                i = expStart
            }
        }
        guard let str = String(bytes: bytes[start..<i], encoding: .utf8),
              let val = Double(str), val.isFinite else {
            i = start
            return nil
        }
        return CGFloat(val)
    }

    static func readFlag(_ bytes: [UInt8], _ i: inout Int) -> Bool? {
        skipSep(bytes, &i)
        guard i < bytes.count else { return nil }
        if bytes[i] == 48 { i += 1; return false }
        if bytes[i] == 49 { i += 1; return true }
        return nil
    }
}

enum SVGPathParser {
    static func parse(_ d: String) -> [ChannelSVGSegment]? {
        let bytes = Array(d.utf8)
        var i = 0
        var cmd: UInt8 = 0
        var current = CGPoint.zero
        var subpathStart = CGPoint.zero
        var lastCubicControl: CGPoint?
        var lastQuadControl: CGPoint?
        var segments: [ChannelSVGSegment] = []

        func isCommand(_ b: UInt8) -> Bool {
            (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
        }

        while i < bytes.count {
            SVGNumberScanner.skipSep(bytes, &i)
            guard i < bytes.count else { break }
            if isCommand(bytes[i]) {
                cmd = bytes[i]
                i += 1
            } else if cmd == 0 {
                return nil
            }

            switch Character(UnicodeScalar(cmd)) {
            case "M", "m":
                guard let x = SVGNumberScanner.readNumber(bytes, &i),
                      let y = SVGNumberScanner.readNumber(bytes, &i) else { return nil }
                let pt = (cmd == 109) ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                segments.append(.move(pt))
                current = pt
                subpathStart = pt
                lastCubicControl = nil
                lastQuadControl = nil
                cmd = (cmd == 109) ? 108 : 76 // implicit 'l' / 'L'

            case "L", "l":
                guard let x = SVGNumberScanner.readNumber(bytes, &i),
                      let y = SVGNumberScanner.readNumber(bytes, &i) else { return nil }
                let pt = (cmd == 108) ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                segments.append(.line(pt))
                current = pt
                lastCubicControl = nil
                lastQuadControl = nil

            case "H", "h":
                guard let x = SVGNumberScanner.readNumber(bytes, &i) else { return nil }
                let pt = CGPoint(x: (cmd == 104) ? current.x + x : x, y: current.y)
                segments.append(.line(pt))
                current = pt
                lastCubicControl = nil
                lastQuadControl = nil

            case "V", "v":
                guard let y = SVGNumberScanner.readNumber(bytes, &i) else { return nil }
                let pt = CGPoint(x: current.x, y: (cmd == 118) ? current.y + y : y)
                segments.append(.line(pt))
                current = pt
                lastCubicControl = nil
                lastQuadControl = nil

            case "C", "c":
                guard let x1 = SVGNumberScanner.readNumber(bytes, &i),
                      let y1 = SVGNumberScanner.readNumber(bytes, &i),
                      let x2 = SVGNumberScanner.readNumber(bytes, &i),
                      let y2 = SVGNumberScanner.readNumber(bytes, &i),
                      let x = SVGNumberScanner.readNumber(bytes, &i),
                      let y = SVGNumberScanner.readNumber(bytes, &i) else { return nil }
                let rel = (cmd == 99)
                let c1 = rel ? CGPoint(x: current.x + x1, y: current.y + y1) : CGPoint(x: x1, y: y1)
                let c2 = rel ? CGPoint(x: current.x + x2, y: current.y + y2) : CGPoint(x: x2, y: y2)
                let pt = rel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                segments.append(.cubicCurve(to: pt, control1: c1, control2: c2))
                lastCubicControl = c2
                lastQuadControl = nil
                current = pt

            case "S", "s":
                guard let x2 = SVGNumberScanner.readNumber(bytes, &i),
                      let y2 = SVGNumberScanner.readNumber(bytes, &i),
                      let x = SVGNumberScanner.readNumber(bytes, &i),
                      let y = SVGNumberScanner.readNumber(bytes, &i) else { return nil }
                let rel = (cmd == 115)
                let c1: CGPoint
                if let prev = lastCubicControl {
                    c1 = CGPoint(x: 2 * current.x - prev.x, y: 2 * current.y - prev.y)
                } else {
                    c1 = current
                }
                let c2 = rel ? CGPoint(x: current.x + x2, y: current.y + y2) : CGPoint(x: x2, y: y2)
                let pt = rel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                segments.append(.cubicCurve(to: pt, control1: c1, control2: c2))
                lastCubicControl = c2
                lastQuadControl = nil
                current = pt

            case "Q", "q":
                guard let x1 = SVGNumberScanner.readNumber(bytes, &i),
                      let y1 = SVGNumberScanner.readNumber(bytes, &i),
                      let x = SVGNumberScanner.readNumber(bytes, &i),
                      let y = SVGNumberScanner.readNumber(bytes, &i) else { return nil }
                let rel = (cmd == 113)
                let c = rel ? CGPoint(x: current.x + x1, y: current.y + y1) : CGPoint(x: x1, y: y1)
                let pt = rel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                segments.append(.quadCurve(to: pt, control: c))
                lastQuadControl = c
                lastCubicControl = nil
                current = pt

            case "T", "t":
                guard let x = SVGNumberScanner.readNumber(bytes, &i),
                      let y = SVGNumberScanner.readNumber(bytes, &i) else { return nil }
                let rel = (cmd == 116)
                let c: CGPoint
                if let prev = lastQuadControl {
                    c = CGPoint(x: 2 * current.x - prev.x, y: 2 * current.y - prev.y)
                } else {
                    c = current
                }
                let pt = rel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                segments.append(.quadCurve(to: pt, control: c))
                lastQuadControl = c
                lastCubicControl = nil
                current = pt

            case "A", "a":
                guard let rx = SVGNumberScanner.readNumber(bytes, &i),
                      let ry = SVGNumberScanner.readNumber(bytes, &i),
                      let xAxisRot = SVGNumberScanner.readNumber(bytes, &i),
                      let largeArc = SVGNumberScanner.readFlag(bytes, &i),
                      let sweep = SVGNumberScanner.readFlag(bytes, &i),
                      let x = SVGNumberScanner.readNumber(bytes, &i),
                      let y = SVGNumberScanner.readNumber(bytes, &i) else { return nil }
                let pt = (cmd == 97) ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                segments.append(
                    contentsOf: arcToCubicSegments(
                        from: current,
                        to: pt,
                        rx: rx,
                        ry: ry,
                        xAxisRotationDegrees: xAxisRot,
                        largeArcFlag: largeArc,
                        sweepFlag: sweep
                    )
                )
                current = pt
                lastCubicControl = nil
                lastQuadControl = nil

            case "Z", "z":
                segments.append(.close)
                current = subpathStart
                lastCubicControl = nil
                lastQuadControl = nil
                cmd = 0

            default:
                return nil
            }
        }
        return segments
    }

    /// Exact W3C SVG 1.1 Appendix F.6.5 endpoint-to-center elliptical arc conversion into cubic Bézier curves.
    private static func arcToCubicSegments(
        from p1: CGPoint,
        to p2: CGPoint,
        rx rawRX: CGFloat,
        ry rawRY: CGFloat,
        xAxisRotationDegrees: CGFloat,
        largeArcFlag: Bool,
        sweepFlag: Bool
    ) -> [ChannelSVGSegment] {
        if abs(p1.x - p2.x) < 1e-6 && abs(p1.y - p2.y) < 1e-6 {
            return []
        }
        var rx = abs(rawRX)
        var ry = abs(rawRY)
        if rx < 1e-6 || ry < 1e-6 {
            return [.line(p2)]
        }

        let phi = (xAxisRotationDegrees.truncatingRemainder(dividingBy: 360)) * .pi / 180.0
        let cosPhi = cos(phi)
        let sinPhi = sin(phi)

        let dx = (p1.x - p2.x) * 0.5
        let dy = (p1.y - p2.y) * 0.5
        let x1p = cosPhi * dx + sinPhi * dy
        let y1p = -sinPhi * dx + cosPhi * dy

        var rxSq = rx * rx
        var rySq = ry * ry
        let x1pSq = x1p * x1p
        let y1pSq = y1p * y1p

        // Ensure radii are large enough to reach both endpoints.
        let lambda = x1pSq / rxSq + y1pSq / rySq
        if lambda > 1.0 {
            let scale = sqrt(lambda)
            rx *= scale
            ry *= scale
            rxSq = rx * rx
            rySq = ry * ry
        }

        let sign: CGFloat = (largeArcFlag == sweepFlag) ? -1.0 : 1.0
        let num = max(0, rxSq * rySq - rxSq * y1pSq - rySq * x1pSq)
        let den = rxSq * y1pSq + rySq * x1pSq
        let coef = den > 1e-12 ? sign * sqrt(num / den) : 0

        let cxp = coef * ((rx * y1p) / ry)
        let cyp = coef * (-(ry * x1p) / rx)
        let cx = cosPhi * cxp - sinPhi * cyp + (p1.x + p2.x) * 0.5
        let cy = sinPhi * cxp + cosPhi * cyp + (p1.y + p2.y) * 0.5

        func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let dot = ux * vx + uy * vy
            let mag = hypot(ux, uy) * hypot(vx, vy)
            guard mag > 1e-12 else { return 0 }
            let clamped = max(-1.0, min(1.0, dot / mag))
            let a = acos(clamped)
            return (ux * vy - uy * vx) < 0 ? -a : a
        }

        let theta1 = angle(1, 0, (x1p - cxp) / rx, (y1p - cyp) / ry)
        var deltaTheta = angle(
            (x1p - cxp) / rx,
            (y1p - cyp) / ry,
            (-x1p - cxp) / rx,
            (-y1p - cyp) / ry
        )
        if !sweepFlag && deltaTheta > 0 {
            deltaTheta -= 2.0 * .pi
        } else if sweepFlag && deltaTheta < 0 {
            deltaTheta += 2.0 * .pi
        }

        let segmentCount = max(1, Int(ceil(abs(deltaTheta) / (.pi * 0.5))))
        let step = deltaTheta / CGFloat(segmentCount)
        let alpha = (4.0 / 3.0) * tan(step * 0.25)

        var out: [ChannelSVGSegment] = []
        out.reserveCapacity(segmentCount)
        var t1 = theta1

        for _ in 0..<segmentCount {
            let t2 = t1 + step
            let sinT1 = sin(t1)
            let cosT1 = cos(t1)
            let sinT2 = sin(t2)
            let cosT2 = cos(t2)

            let ex1 = rx * cosT1
            let ey1 = ry * sinT1
            let ex2 = rx * cosT2
            let ey2 = ry * sinT2

            let cp1x = ex1 - alpha * rx * sinT1
            let cp1y = ey1 + alpha * ry * cosT1
            let cp2x = ex2 + alpha * rx * sinT2
            let cp2y = ey2 - alpha * ry * cosT2

            func map(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(
                    x: cosPhi * x - sinPhi * y + cx,
                    y: sinPhi * x + cosPhi * y + cy
                )
            }

            out.append(.cubicCurve(to: map(ex2, ey2), control1: map(cp1x, cp1y), control2: map(cp2x, cp2y)))
            t1 = t2
        }
        return out
    }
}

/// Thread-safe cache and resolver for the 30 bundled canonical channel SVGs plus external plugin `icon.svg`.
/// Guarantees zero synchronous disk reads inside SwiftUI `body` for external plugins.
@MainActor
@Observable
public final class ChannelSymbolLoader {
    public static let shared = ChannelSymbolLoader()

    public nonisolated static let canonicalSlugs: [String] = [
        "netflix", "primevideo", "appletv", "apple-music", "apple-podcasts",
        "audible", "bilibili", "crunchyroll", "disneyplus", "douban", "douyin",
        "hulu", "imdb", "iqiyi", "kindle", "max", "mgtv",
        "migu", "mini4k", "netease-music", "paramountplus", "qq-music",
        "soundcloud", "spotify", "tencent-video", "twitch", "weread",
        "xigua", "ximalaya", "youku", "youtube", "youtube-music"
    ]

    private nonisolated static let cacheLock = NSLock()
    private nonisolated(unsafe) static var bundledCache: [String: ChannelSVGDocument] = [:]
    private nonisolated(unsafe) static var bundledMissing: Set<String> = []
    private nonisolated(unsafe) static var externalCache: [String: ExternalCacheEntry] = [:]
    private nonisolated static let maxExternalEntries = 128

    private struct ExternalCacheEntry {
        let document: ChannelSVGDocument?
        let mtime: Date?
        let size: Int?
    }

    public private(set) var revision: Int = 0

    @ObservationIgnored
    private var inFlightExternalDirs: Set<String> = []
    @ObservationIgnored
    private var templateImageCache: [String: NSImage] = [:]

    public init() {}

    /// Maps a built-in/bundled plugin ID or home URL to its canonical SVG slug.
    public nonisolated static func slug(forChannelID channelID: String?, homeURL: String? = nil) -> String? {
        if let rawID = channelID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !rawID.isEmpty {
            let suffix = rawID.split(separator: ".").last.map(String.init) ?? rawID
            if let mapped = slugFromToken(suffix) {
                return mapped
            }
            if let mapped = slugFromToken(rawID) {
                return mapped
            }
        }
        if let rawURL = homeURL, let host = URL(string: rawURL)?.host?.lowercased(), !host.isEmpty {
            if host.contains("netflix.") { return "netflix" }
            if host.contains("primevideo.") || host.contains("amazonvideo.") { return "primevideo" }
            // Check Audible and Kindle Cloud Reader (read.amazon.*) BEFORE Prime Video's generic amazon. fallback.
            if host.contains("audible.") { return "audible" }
            if host.hasPrefix("read.amazon.") || host.contains(".read.amazon.") { return "kindle" }
            if host.contains("amazon.") && rawURL.lowercased().contains("/video") { return "primevideo" }
            // Check Apple Music & Podcasts BEFORE Apple TV, and WeRead / y.qq.com BEFORE .qq.com.
            if host == "music.apple.com" || host.hasSuffix(".music.apple.com") { return "apple-music" }
            if host == "podcasts.apple.com" || host.hasSuffix(".podcasts.apple.com") { return "apple-podcasts" }
            if host == "tv.apple.com" || host.hasSuffix(".tv.apple.com") { return "appletv" }
            if host == "music.163.com" || host.hasSuffix(".music.163.com") { return "netease-music" }
            if host == "weread.qq.com" || host.hasSuffix(".weread.qq.com") || host.contains("weread.") { return "weread" }
            if host == "y.qq.com" || host.hasSuffix(".y.qq.com") { return "qq-music" }
            if host.contains("soundcloud.") { return "soundcloud" }
            if host.contains("ximalaya.") { return "ximalaya" }
            if host.contains("bilibili.") { return "bilibili" }
            if host.contains("crunchyroll.") { return "crunchyroll" }
            if host.contains("disneyplus.") { return "disneyplus" }
            if host.contains("douban.") { return "douban" }
            if host.contains("douyin.") { return "douyin" }
            if host.contains("hulu.") { return "hulu" }
            if host.contains("imdb.") { return "imdb" }
            if host.contains("iqiyi.") { return "iqiyi" }
            if host.contains("max.com") || host.contains("hbomax.") { return "max" }
            if host.contains("mgtv.") { return "mgtv" }
            if host.contains("miguvideo.") || host.contains("migu.") { return "migu" }
            if host.contains("mini4k.") { return "mini4k" }
            if host.contains("paramountplus.") { return "paramountplus" }
            if host.contains("spotify.") { return "spotify" }
            if host == "v.qq.com" || host.hasSuffix(".qq.com") { return "tencent-video" }
            if host.contains("twitch.") { return "twitch" }
            if host.contains("ixigua.") || host.contains("xigua.") { return "xigua" }
            if host.contains("youku.") { return "youku" }
            // Check music.youtube.com BEFORE youtube. so YouTube Music resolves distinctly.
            if host == "music.youtube.com" || host.hasSuffix(".music.youtube.com") { return "youtube-music" }
            if host.contains("youtube.") || host == "youtu.be" { return "youtube" }
        }
        return nil
    }

    private nonisolated static func slugFromToken(_ token: String) -> String? {
        switch token {
        case "netflix": return "netflix"
        case "primevideo", "prime-video": return "primevideo"
        case "appletv", "apple-tv": return "appletv"
        case "applemusic", "apple-music": return "apple-music"
        case "applepodcasts", "apple-podcasts": return "apple-podcasts"
        case "audible": return "audible"
        case "bilibili": return "bilibili"
        case "crunchyroll": return "crunchyroll"
        case "disneyplus", "disney-plus": return "disneyplus"
        case "douban": return "douban"
        case "douyin": return "douyin"
        case "hulu": return "hulu"
        case "imdb": return "imdb"
        case "iqiyi": return "iqiyi"
        case "kindle": return "kindle"
        case "max", "hbomax": return "max"
        case "mgtv": return "mgtv"
        case "migu", "miguvideo": return "migu"
        case "mini4k": return "mini4k"
        case "neteasemusic", "netease-music": return "netease-music"
        case "paramountplus", "paramount-plus": return "paramountplus"
        case "qqmusic", "qq-music": return "qq-music"
        case "soundcloud": return "soundcloud"
        case "spotify": return "spotify"
        case "tencentvideo", "tencent-video": return "tencent-video"
        case "twitch": return "twitch"
        case "weread": return "weread"
        case "xigua", "ixigua": return "xigua"
        case "ximalaya": return "ximalaya"
        case "youku": return "youku"
        case "youtube": return "youtube"
        case "youtubemusic", "youtube-music": return "youtube-music"
        default: return nil
        }
    }

    /// Resolves the `Scena_ScenaDesignSystem.bundle` safely for both packaged `.app` bundles and SwiftPM tests.
    public nonisolated static func resourceBundle() -> Bundle? {
        let bundleName = "Scena_ScenaDesignSystem.bundle"
        var candidates: [URL] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent(bundleName, isDirectory: true))
        }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent(bundleName, isDirectory: true))
        candidates.append(Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(bundleName, isDirectory: true))
        for url in candidates {
            if let bundle = Bundle(url: url) {
                return bundle
            }
        }
        for loaded in Bundle.allBundles where loaded.bundleURL.lastPathComponent == bundleName {
            return loaded
        }
        return Bundle.module
    }

    public nonisolated static func bundledSymbolURL(slug: String) -> URL? {
        guard let bundle = resourceBundle() else { return nil }
        let subdirectories: [String?] = ["Resources/ChannelSymbols", "ChannelSymbols", nil]
        for subdir in subdirectories {
            if let url = bundle.url(forResource: slug, withExtension: "svg", subdirectory: subdir) {
                return url
            }
        }
        if let resURL = bundle.resourceURL {
            let direct = [
                resURL.appendingPathComponent("Resources/ChannelSymbols/\(slug).svg"),
                resURL.appendingPathComponent("ChannelSymbols/\(slug).svg"),
                resURL.appendingPathComponent("\(slug).svg")
            ]
            for url in direct where FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    public nonisolated static func bundledSymbol(slug: String) -> ChannelSVGDocument? {
        let key = slug.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }
        let cached: (found: Bool, doc: ChannelSVGDocument?) = cacheLock.withLock {
            if let hit = bundledCache[key] { return (true, hit) }
            if bundledMissing.contains(key) { return (true, nil) }
            return (false, nil)
        }
        if cached.found { return cached.doc }

        let parsed = bundledSymbolURL(slug: key).flatMap { ChannelSVGParser.parse(url: $0) }
        cacheLock.withLock {
            if let parsed {
                bundledCache[key] = parsed
            } else {
                bundledMissing.insert(key)
            }
        }
        return parsed
    }

    public nonisolated static func bundledSymbol(channelID: String?, homeURL: String? = nil) -> ChannelSVGDocument? {
        guard let slug = slug(forChannelID: channelID, homeURL: homeURL) else { return nil }
        return bundledSymbol(slug: slug)
    }

    /// Validates that `pluginDirectoryURL/icon.svg` stays strictly inside `pluginDirectoryURL` and obeys size cap.
    public nonisolated static func loadExternalSymbol(in pluginDirectoryURL: URL) -> ChannelSVGDocument? {
        let baseDir = pluginDirectoryURL.resolvingSymlinksInPath().standardizedFileURL
        let basePrefix = baseDir.path.hasSuffix("/") ? baseDir.path : baseDir.path + "/"
        let candidate = baseDir.appendingPathComponent("icon.svg")
        guard FileManager.default.fileExists(atPath: candidate.path) else { return nil }
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(basePrefix) else { return nil }
        return ChannelSVGParser.parse(url: resolved)
    }

    /// Returns a cached resolution-independent template `NSImage` for a bundled slug or channel ID.
    public func templateImage(named key: String, side: CGFloat = 16) -> NSImage? {
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        let clampedSide = max(1, side)
        let resolvedSlug = Self.bundledSymbolURL(slug: normalized) != nil
            ? normalized
            : (Self.slug(forChannelID: normalized) ?? normalized)
        let cacheKey = "\(resolvedSlug)@\(Int((clampedSide * 2).rounded()))"
        if let cached = templateImageCache[cacheKey] {
            return cached
        }
        guard let doc = Self.bundledSymbol(slug: resolvedSlug) else { return nil }
        let image = doc.makeTemplateNSImage(side: clampedSide)
        templateImageCache[cacheKey] = image
        return image
    }

    /// Synchronous cache-only lookup safe inside SwiftUI `body`.
    /// Prefers bundled canonical SF-style SVG; falls back to cached external `icon.svg`.
    public func symbol(forChannelID channelID: String?, homeURL: String? = nil, pluginDirectoryURL: URL? = nil) -> ChannelSVGDocument? {
        _ = revision
        if let bundled = Self.bundledSymbol(channelID: channelID, homeURL: homeURL) {
            return bundled
        }
        guard let dir = pluginDirectoryURL else { return nil }
        let key = dir.standardizedFileURL.path
        return Self.cacheLock.withLock { Self.externalCache[key]?.document }
    }

    /// Triggers off-main load/refresh of an external plugin's `icon.svg` if not yet cached.
    public func ensureExternalSymbolLoaded(for pluginDirectoryURL: URL?) {
        guard let pluginDirectoryURL else { return }
        let key = pluginDirectoryURL.standardizedFileURL.path
        let alreadyCached = Self.cacheLock.withLock { Self.externalCache[key] != nil }
        if alreadyCached || inFlightExternalDirs.contains(key) {
            return
        }
        inFlightExternalDirs.insert(key)
        let dirURL = pluginDirectoryURL
        Task { @MainActor [weak self] in
            let entry = await Task.detached(priority: .utility) { () -> ExternalCacheEntry in
                let iconURL = dirURL.appendingPathComponent("icon.svg")
                let attrs = try? FileManager.default.attributesOfItem(atPath: iconURL.path)
                let mtime = attrs?[.modificationDate] as? Date
                let size = (attrs?[.size] as? NSNumber)?.intValue
                let doc = Self.loadExternalSymbol(in: dirURL)
                return ExternalCacheEntry(document: doc, mtime: mtime, size: size)
            }.value

            Self.cacheLock.withLock {
                if Self.externalCache.count >= Self.maxExternalEntries {
                    Self.externalCache.removeAll(keepingCapacity: true)
                }
                Self.externalCache[key] = entry
            }

            guard let self else { return }
            self.inFlightExternalDirs.remove(key)
            if entry.document != nil {
                self.revision += 1
            }
        }
    }

    public func invalidateExternalSymbols() {
        Self.cacheLock.withLock {
            Self.externalCache.removeAll()
        }
        inFlightExternalDirs.removeAll()
        revision += 1
    }
}

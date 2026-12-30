import Foundation

/// Public title identity for a card that lacks a year, category or series name.
/// No signed-in WebKit state or third-party ratings.
public struct NetflixPosterMetadata: Sendable, Codable {
    public let title: String
    public let year: Int?
    /// Netflix startDate on TV pages can be the latest season, not the premiere.
    public let seasonYear: Int?
    public let type: String?
    public let originalTitle: String?
    public let id: String?

    public init(title: String, year: Int?, type: String?, seasonYear: Int? = nil,
                originalTitle: String? = nil, id: String? = nil) {
        self.title = title
        self.year = type == "tv" ? nil : year
        self.seasonYear = type == "tv" ? seasonYear : nil
        self.type = type
        self.originalTitle = originalTitle
        self.id = id
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 8
        return URLSession(configuration: config)
    }()

    static func titleID(_ url: URL?) -> String? {
        guard let url, url.scheme == "https", url.host == "www.netflix.com",
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              url.pathComponents.dropLast().last == "title" else { return nil }
        let id = url.lastPathComponent
        guard (1...20).contains(id.utf8.count), id.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return id
    }

    /// An episode may redirect to its owning series. Never follow unrelated or off-site links.
    private final class Redirects: NSObject, URLSessionTaskDelegate {
        let id: String
        let episode: Bool
        init(id: String, episode: Bool) {
            self.id = id
            self.episode = episode
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            guard let target = NetflixPosterMetadata.titleID(request.url), target == id || episode else { return nil }
            return request
        }
    }

    public static func fetch(id: String, episode: Bool) async throws -> NetflixPosterMetadata? {
        guard let url = URL(string: "https://www.netflix.com/title/\(id)"), titleID(url) == id else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        try Task.checkCancellation()
        let (bytes, response) = try await session.bytes(for: request, delegate: Redirects(id: id, episode: episode))
        let limit = 4_000_000
        guard let http = response as? HTTPURLResponse else { return nil }
        if http.statusCode == 429 || http.statusCode >= 500 { throw RatingsError.httpStatus(http.statusCode) }
        guard http.statusCode == 200, http.expectedContentLength <= limit,
              let resolved = titleID(http.url), resolved == id || episode else { return nil }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { return nil }
            data.append(byte)
        }
        try Task.checkCancellation()
        return parse(String(decoding: data, as: UTF8.self), id: resolved, episode: episode)
    }

    // The second field is a duration or maturity rating. Do not treat a year in
    // a footer or a navigation list as evidence against the film's IMDb record.
    private static func filmYear(_ html: String) -> Int? {
        let pair = #/<ul\b[^>]*>\s*<li\b[^>]*>\s*(?:<span\b[^>]*>\s*)?((?:19|20)\d{2})\s*(?:<\/span>\s*)?<\/li>\s*<li\b[^>]*>\s*(?:<span\b[^>]*>)?([^<]{1,48})</#.ignoresCase()
        let ratingOrRuntime = #/(?:\d+h(?:\d+m)?|\d+m|(?:TV-|U\/A)?\d{1,2}[A+]?|(?:TV-)?(?:G|R|PG-?13|PG|MA|Y7?|M|A|U|ALL|NR|NC-17|NotRated))/#
            .ignoresCase()
        for match in html.matches(of: pair).prefix(8) {
            let detail = match.2.replacing(#/[\s\p{Cf}]+/#, with: "")
            if detail.wholeMatch(of: ratingOrRuntime) != nil { return Int(match.1) }
        }
        return nil
    }

    static func parse(_ html: String, id: String, episode: Bool = false) -> NetflixPosterMetadata? {
        let script = #/<script\b[^>]*\btype\s*=\s*["']application/ld\+json["'][^>]*>(.*?)</script>/#
            .ignoresCase().dotMatchesNewlines()
        for match in html.matches(of: script).prefix(8) {
            guard var item = try? JSONSerialization.jsonObject(with: Data(match.1.utf8)) as? [String: Any],
                  let rawURL = item["url"] as? String, titleID(URL(string: rawURL)) == id else { continue }
            // Only an explicit relationship in the matching episode's schema can replace its ID.
            if episode, item["@type"] as? String == "TVEpisode", let series = item["partOfSeries"] as? [String: Any] {
                item = series
            }
            guard let url = item["url"] as? String, let canonicalID = titleID(URL(string: url)),
                  let kind = item["@type"] as? String, kind == "TVSeries" || (!episode && kind == "Movie"),
                  let name = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  (1...256).contains(name.count) else { continue }
            // Netflix dateCreated may be an acquisition date, and TV years may refer to the last season.
            let year = kind == "Movie" ? filmYear(html) : nil
            let seasonYear = (item["startDate"] as? String)?.prefix(4).firstMatch(of: #/^(?:19|20)\d{2}$/#)
                .flatMap { Int($0.output) }
            let aliases = item["alternateName"] as? [String] ?? (item["alternateName"] as? String).map { [$0] } ?? []
            return NetflixPosterMetadata(
                title: name, year: year, type: kind == "Movie" ? "movie" : "tv",
                seasonYear: seasonYear, originalTitle: aliases.prefix(4).first { (1...256).contains($0.count) && $0 != name }, id: canonicalID
            )
        }
        return nil
    }
}

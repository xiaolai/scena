import AppKit
import RatingsCore
import ScenaDesignSystem
import WebKit

public protocol NetflixPosterRatingProviding: Sendable {
    func result(for query: NetflixPosterQuery, priority: Int) async -> NetflixPosterOutcome
    func cached(_ queries: [NetflixPosterQuery]) async -> [NetflixPosterRating?]
    func saveOverride(_ imdbID: String?, for id: String) async throws
    func override(for id: String) async -> String?
    func reset() async
}

extension NetflixPosterRatings: NetflixPosterRatingProviding {}

/// Only the isolated main-frame script can request lookups or invoke native actions.
/// Links are constructed here from a validated ID or a bounded title, never a page URL.
@MainActor
final class NetflixPosterBridge: NSObject, WKScriptMessageHandlerWithReply {
    static let defaultsKey = "netflixPosterRatingsEnabled"
    static let name = "scenaNetflixPosterRatings"
    static let world = WKContentWorld.world(name: "ScenaNetflixPosterRatings")
    private static let strings = [
        "loading": ScenaLocalized.inspectorChannelLoading,
        "unrated": ScenaLocalized.netflixPosterUnrated,
        "unavailable": ScenaLocalized.netflixPosterUnavailable,
        "retry": ScenaLocalized.netflixPosterRetry,
        "limit": ScenaLocalized.netflixPosterLimit,
        "missingIndex": ScenaLocalized.netflixPosterMissingIndex,
        "edit": ScenaLocalized.netflixPosterEdit,
        "open": ScenaLocalized.netflixPosterOpen,
        "search": ScenaLocalized.netflixPosterSearch
    ]
    static let source: String? = {
        let resources: Bundle
        if Bundle.main.bundleURL.pathExtension == "app" {
            guard let url = Bundle.main.url(forResource: "Scena_StreamingChannelsPlugin", withExtension: "bundle"),
                  let bundle = Bundle(url: url) else { return nil }
            resources = bundle
        } else {
            resources = .module
        }
        guard let url = resources.url(forResource: "NetflixPosterRatings", withExtension: "js"),
              let script = try? String(contentsOf: url, encoding: .utf8),
              let data = try? JSONEncoder().encode(strings) else { return nil }
        return "globalThis.scenaPosterStrings = \(String(decoding: data, as: UTF8.self));\n" + script
    }()

    private let provider: any NetflixPosterRatingProviding
    private let allowed: @MainActor (WKWebView) -> Bool
    private var pending: [UUID: Task<Void, Never>] = [:]
    private var editing = false
    var openIMDb: (URL) -> Void = { NSWorkspace.shared.open($0) }
    var openIndexSettings: () -> Void = {}
    var editMatch: (WKWebView, String, String?, Bool) async -> NetflixMatchEditor.Choice = NetflixMatchEditor.present

    init(provider: any NetflixPosterRatingProviding, allowed: @escaping @MainActor (WKWebView) -> Bool) {
        self.provider = provider
        self.allowed = allowed
    }

    func install(in controller: WKUserContentController) {
        guard let source = Self.source else { return }
        controller.addScriptMessageHandler(self, contentWorld: Self.world, name: Self.name)
        controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true, in: Self.world))
    }

    func cancel() {
        for task in pending.values { task.cancel() }
        pending.removeAll()
    }

    func update(_ view: WKWebView, refresh: Bool = false) {
        guard let url = view.url, Self.isNetflix(url) else { return }
        let script: String
        if !allowed(view) {
            cancel()
            script = "window.__scenaNetflixPosterRatings?.dispose()"
        } else if refresh {
            script = "window.__scenaNetflixPosterRatings?.refresh()"
        } else if let source = Self.source {
            script = source
        } else { return }
        view.evaluateJavaScript(script, in: nil, in: Self.world, completionHandler: nil)
    }

    func recheck(_ view: WKWebView) {
        guard let host = view.url?.host, active(view, host: host) else { return }
        view.evaluateJavaScript("window.__scenaNetflixPosterRatings?.recheck()", in: nil, in: Self.world,
                                completionHandler: nil)
    }

    static func isNetflix(_ url: URL) -> Bool {
        url.scheme == "https" && (url.host == "www.netflix.com" || url.host == "netflix.com")
            && (url.port == nil || url.port == 443)
    }

    private func active(_ view: WKWebView, host: String) -> Bool {
        guard !Task.isCancelled, allowed(view), let current = view.url,
              Self.isNetflix(current), current.host == host else { return false }
        return !current.path.hasPrefix("/watch/")
    }

    private static func query(_ body: [String: Any]) -> NetflixPosterQuery? {
        guard let id = body["id"] as? String, id.utf8.count <= 20, id.utf8.allSatisfy({ (48...57).contains($0) }),
              let raw = body["title"] as? String, raw.utf8.count <= 1024 else { return nil }
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = body["type"] as? String
        let year = body["year"] as? Int
        guard !title.isEmpty, title.count <= 256, kind == nil || kind == "movie" || kind == "tv",
              year.map({ (1888...2200).contains($0) }) ?? true else { return nil }
        return NetflixPosterQuery(id: id, title: title, year: year, type: kind, episode: body["episode"] as? Bool ?? false)
    }

    private static func payload(_ outcome: NetflixPosterOutcome, for query: NetflixPosterQuery) -> [String: Any] {
        let state: String
        var delay: Int?
        switch outcome {
        case .ready(let rating):
            var parts = [ScenaLocalized.netflixPosterRating(score: rating.score, votes: rating.votes, verified: rating.verified)]
            if let title = rating.matchedTitle {
                parts.append(title + (rating.matchedYear.map { " (\($0))" } ?? ""))
            }
            if rating.userConfirmed { parts.append(ScenaLocalized.netflixPosterConfirmed) }
            if query.episode { parts.append(ScenaLocalized.netflixPosterSeries) }
            if rating.stale { parts.append(ScenaLocalized.netflixPosterRefreshing) }
            var response: [String: Any] = [
                "state": "ready", "score": rating.score, "votes": rating.votes,
                "verified": rating.verified, "label": parts.joined(separator: " · "), "stale": rating.stale
            ]
            if let id = rating.imdbID, MediaIdentityNormalizer.isValidIMDbID(id) { response["imdbID"] = id }
            if rating.stale { response["retryAfter"] = 5 }
            return response
        case .unrated: state = "unrated"
        case .unavailable: state = "unavailable"
        case .retry(let seconds): state = "retry"; delay = seconds
        case .limit(let seconds): state = "limit"; delay = seconds
        case .missingIndex: state = "missingIndex"
        }
        var result: [String: Any] = ["state": state, "label": strings[state] ?? state]
        if let delay { result["retryAfter"] = delay }
        return result
    }

    private func correct(_ query: NetflixPosterQuery, candidate: String?, view: WKWebView, host: String) async -> Bool {
        guard !editing, !query.id.isEmpty else { return false }
        editing = true
        defer { editing = false }
        let saved = await provider.override(for: query.id)
        guard active(view, host: host) else { return false }
        let choice = await editMatch(view, query.title, saved ?? candidate, saved != nil)
        guard active(view, host: host) else { return false }
        let newID: String?
        switch choice {
        case .cancel: return false
        case .automatic: newID = nil
        case .save(let id): newID = id
        }
        do {
            try await provider.saveOverride(newID, for: query.id)
            return true
        } catch {
            if let window = view.window, active(view, host: host) {
                let alert = NSAlert()
                alert.messageText = ScenaLocalized.netflixPosterSaveError
                alert.beginSheetModal(for: window, completionHandler: nil)
            }
            return false
        }
    }

    private func respond(_ body: [String: Any], view: WKWebView, host: String) async -> Any {
        guard active(view, host: host) else { return NSNull() }
        let action = body["action"] as? String
        if action == "cached" {
            guard let items = body["queries"] as? [[String: Any]], items.count <= 64 else { return NSNull() }
            let queries = items.compactMap(Self.query)
            guard queries.count == items.count else { return NSNull() }
            let ratings = await provider.cached(queries)
            let results: [Any] = zip(queries, ratings).map { query, rating -> Any in
                guard let rating else { return NSNull() }
                return Self.payload(.ready(rating), for: query)
            }
            return ["results": results]
        }
        guard let query = Self.query(body) else { return NSNull() }
        let candidate = (body["imdbID"] as? String).flatMap { MediaIdentityNormalizer.isValidIMDbID($0) ? $0 : nil }
        switch action {
        case "indexSettings":
            openIndexSettings()
        case "open":
            guard let candidate, let url = RatingLinkValidator.imdbTitleURL(id: candidate) else { return NSNull() }
            openIMDb(url)
        case "search":
            var search = URLComponents(string: "https://www.imdb.com/find/")
            search?.queryItems = [URLQueryItem(name: "q", value: query.title), URLQueryItem(name: "s", value: "tt")]
            if let url = search?.url { openIMDb(url) }
        case "editMatch":
            return ["changed": await correct(query, candidate: candidate, view: view, host: host)]
        case nil:
            let priority = min(20, max(0, body["priority"] as? Int ?? 0))
            return Self.payload(await provider.result(for: query, priority: priority), for: query)
        default: return NSNull()
        }
        return ["changed": false]
    }

    func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
        replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
    ) {
        let origin = message.frameInfo.securityOrigin
        guard message.name == Self.name, message.frameInfo.isMainFrame, origin.protocol == "https",
              origin.port == 0 || origin.port == 443, let view = message.webView,
              active(view, host: origin.host), let body = message.body as? [String: Any],
              pending.count < 12 else {
            replyHandler(NSNull(), nil)
            return
        }
        let token = UUID()
        let host = origin.host
        pending[token] = Task { [weak self, weak view] in
            defer { self?.pending[token] = nil }
            guard let self, let view else { replyHandler(NSNull(), nil); return }
            let result = await self.respond(body, view: view, host: host)
            replyHandler(self.active(view, host: host) ? result : NSNull(), nil)
        }
    }
}

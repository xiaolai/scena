import Foundation
@testable import RatingsCore
@testable import StreamingChannelsPlugin
import Testing
import WebChannelCore
import WebKit

private actor FixturePosters: NetflixPosterRatingProviding {
    private(set) var queries: [NetflixPosterQuery] = []
    private(set) var cacheBatches: [[NetflixPosterQuery]] = []
    private var toolbarReady = false
    func populateToolbarCache() { toolbarReady = true }
    var ids: [String] { queries.map(\.id) }
    private(set) var corrections: [String: String] = [:]
    func reset() { queries.removeAll() }
    func saveOverride(_ imdbID: String?, for id: String) { corrections[id] = imdbID }
    func override(for id: String) -> String? { corrections[id] }

    func cached(_ queries: [NetflixPosterQuery]) -> [NetflixPosterRating?] {
        cacheBatches.append(queries)
        return queries.map { query in
            if toolbarReady {
                if query.id.isEmpty, query.title == "Twin", query.year == 2018, query.type == "tv" {
                    return .init(score: 8.3, votes: 14000, verified: true, imdbID: "tt1111111")
                }
                if query.id == "456" {
                    return .init(score: 8.5, votes: 1_900_000, verified: true, imdbID: "tt1839578")
                }
            }
            if query.id.isEmpty, query.title == "神秘河", query.year == 2003,
               self.queries.contains(where: { $0.id == "60031232" }) {
                return .init(score: 7.9, votes: 539611, verified: true, imdbID: "tt0327056")
            }
            guard query.id == "333" else { return nil }
            return .init(score: 7.2, votes: 1500, verified: true, imdbID: "tt1234567")
        }
    }

    func result(for query: NetflixPosterQuery, priority: Int) async -> NetflixPosterOutcome {
        queries.append(query)
        switch (query.id, query.title) {
        case ("", "搏击俱乐部") where query.type == "movie" && query.year == 1999:
            return .ready(.init(score: 8.8, votes: 2_698_062, verified: false, imdbID: "tt0137523"))
        case ("60031232", "神秘河"):
            return .ready(.init(score: 7.9, votes: 539611, verified: true, imdbID: "tt0327056"))
        case ("123", "Arrival"):
            return .ready(.init(score: 8.1, votes: 825_300, verified: true, imdbID: "tt2543164", matchedTitle: "Arrival", matchedYear: 2016))
        case ("456", "疑犯追踪"):
            return .ready(.init(score: 8.5, votes: 1_900_000, verified: false, imdbID: "tt1839578"))
        case (_, "Example"):
            return .ready(.init(score: 8.6, votes: 2_100_000, verified: query.year == 2020, imdbID: "tt1234567"))
        case (_, "Unrated"): return .unrated
        case (_, "Missing"): return .unavailable
        case (_, "No index"): return .missingIndex
        case (_, "Throttled"): return .limit(30)
        case (_, "Retry"):
            if queries.filter({ $0.id == query.id }).count == 1 { return .retry(1) }
            return .ready(.init(score: 7.5, votes: 1_000, verified: true, imdbID: "tt1234567"))
        case (_, "Slow"):
            try? await Task.sleep(for: .milliseconds(700))
            return .ready(.init(score: 1.0, votes: 25, verified: true, imdbID: "tt7654321"))
        default: return .unavailable
        }
    }
}

@MainActor
@Suite("Netflix poster ratings", .serialized)
struct NetflixPosterTests {
    @Test("Series metadata keeps a Netflix season hint separate from an IMDb air date")
    func seasonHint() throws {
        let html = #"""
        <script type="application/ld+json">
        {"@type":"TVSeries","name":"House of Cards","url":"https://www.netflix.com/title/70178217",
         "dateCreated":"2016-3-3","startDate":"2018-1-1","numberOfSeasons":6}
        </script>
        """#
        let series = try #require(NetflixPosterMetadata.parse(html, id: "70178217"))
        #expect(series.seasonYear == 2018 && series.year == nil)
        let json = #"""
        {"d":[
            {"id":"tt1856010","l":"House of Cards","qid":"tvSeries","y":2013,"yr":"2013-2018"},
            {"id":"tt0098825","l":"House of Cards","qid":"tvMiniSeries","y":1990,"yr":"1990–1990"},
            {"id":"tt2085059","l":"Black Mirror","qid":"tvSeries","y":2011},
            {"id":"tt1586680","l":"Shameless","qid":"tvSeries","y":2011,"yr":"2011-2003"}
        ]}
        """#
        let candidates = try IMDbSuggestionClient.parseCandidates(from: Data(json.utf8))
        #expect(candidates.map(\.endYear) == [2018, 1990, nil, nil])
    }

    @Test("Movie years come from release metadata, including nested labels and bidirectional text")
    func releaseLabels() {
        let schema = #"<script type="application/ld+json">{"@type":"Movie","name":"Sky","url":"https://www.netflix.com/title/123"}</script>"#
        let unrelated = "<ul><li>2017</li><li>Privacy</li></ul>"
        let duration = "<ul><li><span>2020</span></li><li>1h 34m</li></ul>"
        let rating = "<ul><li>2022</li><li>\u{2068}13+\u{2069}</li></ul>"
        #expect(NetflixPosterMetadata.parse(schema + unrelated, id: "123")?.year == nil)
        #expect(NetflixPosterMetadata.parse(schema + unrelated + duration, id: "123")?.year == 2020)
        #expect(NetflixPosterMetadata.parse(schema + rating, id: "123")?.year == 2022)
    }

    @Test("Only a matching episode schema may identify its parent series")
    func metadata() throws {
        let body = #"""
            <script type="application/ld+json">
            {"@type":"TVEpisode","url":"https://www.netflix.com/title/567","partOfSeries":{
              "@type":"TVSeries","name":"Pearl","url":"https://www.netflix.com/us/title/789",
              "alternateName":"Perle"}}
            </script>
            """#
        let info = try #require(NetflixPosterMetadata.parse(body, id: "567", episode: true))
        #expect(info.id == "789" && info.title == "Pearl" && info.type == "tv" && info.year == nil)
        #expect(info.originalTitle == "Perle")
        #expect(NetflixPosterMetadata.parse(body, id: "567") == nil)
        #expect(NetflixPosterMetadata.parse(body, id: "222", episode: true) == nil)
        #expect(NetflixPosterMetadata.parse(body.replacingOccurrences(of: ".com/us/", with: ".com.example/us/"),
                                            id: "567", episode: true) == nil)
    }

    @Test("Metadata is tied to the card ID and distinguishes release year from platform dates")
    func sameTitle() throws {
        let schema = #"""
        <ul><li class="year">2010</li><li>13+</li></ul>
        <script type="application/ld+json">
        {"@type":"Movie","name":"Inception","dateCreated":"2026-01-01","url":"https://www.netflix.com/title/123"}
        </script>
        """#
        let movie = try #require(NetflixPosterMetadata.parse(schema, id: "123"))
        #expect(movie.title == "Inception" && movie.type == "movie" && movie.year == 2010)
        #expect(NetflixPosterMetadata.parse(schema, id: "999") == nil)
        #expect(NetflixPosterMetadata.parse(schema.replacingOccurrences(of: ".com/", with: ".com.example/"), id: "123") == nil)
        let series = schema.replacingOccurrences(of: "Movie", with: "TVSeries")
        #expect(NetflixPosterMetadata.parse(series, id: "123")?.year == nil)
    }

    @Test("Opt-in persists, targets Netflix only, respects Secret mode and survives theme rebuilds")
    func configuration() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let prefs = WebChannelPreferencesStore(fileURL: file)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: file)
        }
        func pool() -> WebChannelSessionPool {
            WebChannelSessionPool(preferencesStore: prefs, observeSystemLifecycle: false,
                                  userDefaults: defaults, posterRatings: FixturePosters())
        }
        func blank(_ pool: WebChannelSessionPool, _ id: String) -> WKWebView {
            let channel = WebChannelDescriptor(id: id, name: "Fixture", homeURL: "about:blank", allowedHosts: [])
            pool.state(for: channel).currentURL = URL(string: "about:blank")
            return pool.webView(for: channel)
        }
        let source = try #require(NetflixPosterBridge.source)
        func scripts(_ view: WKWebView) -> [WKUserScript] {
            view.configuration.userContentController.userScripts.filter { $0.source == source }
        }
        let first = pool()
        defer { first.releaseAllSessions() }
        let netflix = blank(first, WebChannelCatalog.netflixID)
        let prime = blank(first, WebChannelCatalog.primeVideoID)
        #expect(!first.netflixPosterRatingsEnabled && scripts(netflix).isEmpty)
        first.netflixPosterRatingsEnabled = true
        first.refreshDarkThemeScripts()
        let installed = scripts(netflix)
        try #require(installed.count == 1)
        #expect(installed[0].isForMainFrameOnly && installed[0].injectionTime == .atDocumentEnd)
        #expect(scripts(prime).isEmpty)
        let next = pool()
        defer { next.releaseAllSessions() }
        #expect(next.netflixPosterRatingsEnabled)
        next.isChannelSecretProvider = { _ in true }
        #expect(scripts(blank(next, WebChannelCatalog.netflixID)).isEmpty)
        first.netflixPosterRatingsEnabled = false
        #expect(scripts(netflix).isEmpty)
        #expect(!pool().netflixPosterRatingsEnabled)
    }

    private func wait(_ view: WKWebView, _ condition: String, at location: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while true {
            let result = try await view.callAsyncJavaScript("""
                const badges = document.querySelectorAll('.scena-netflix-poster-rating');
                const badge = badges[0];
                return Boolean(\(condition));
                """, contentWorld: .page)
            if result as? Bool == true { return }
            try #require(ContinuousClock.now < deadline, "Timed out waiting for \(condition)", sourceLocation: location)
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @Test("Isolated WebKit badges follow reused posters, skip distant rows and leave playback alone")
    func liveToggle() async throws {
        let id = UUID()
        let suite = id.uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let prefs = WebChannelPreferencesStore(fileURL: path)
        let resolver = FixturePosters()
        let pool = WebChannelSessionPool(preferencesStore: prefs, observeSystemLifecycle: false,
                                         userDefaults: defaults, posterRatings: resolver)
        defer {
            pool.releaseAllSessions()
            WKWebsiteDataStore.remove(forIdentifier: id) { _ in }
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: path)
        }
        let channel = WebChannelDescriptor(id: WebChannelCatalog.netflixID, name: "Fixture", homeURL: "about:blank",
                                           allowedHosts: ["netflix.com"], isolatedDataStoreID: id)
        try #require(prefs.setUseIsolatedProfile(true, for: channel.id))
        let view = pool.webView(for: channel)
        view.frame = CGRect(x: 0, y: 0, width: 1024, height: 576)
        let html = """
            <!doctype html><meta charset="UTF-8">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
            <style>.boxart-container {width:220px;height:124px}</style>
            <div class="title-card-container"><div class="title-card">
              <a href="/watch/123" aria-label="Arrival"><div class="boxart-container"></div></a>
            </div></div>
            <div class="title-card" style="margin-top:4000px">
              <a href="/watch/999" aria-label="Offscreen"><div class="boxart-container"></div></a>
            </div>
            """
        view.loadHTMLString(html, baseURL: URL(string: "https://www.netflix.com/browse"))
        try await wait(view, "document.readyState === 'complete' && document.querySelector('a')")
        pool.netflixPosterRatingsEnabled = true
        try await wait(view, "badges.length === 1 && badge.dataset.verified === 'true' && badge.textContent.includes('825.3K')")
        #expect(await resolver.ids == ["123"])
        try await wait(view, """
            !window.__scenaNetflixPosterRatings && !window.webkit?.messageHandlers?.scenaNetflixPosterRatings &&
            badge.getAttribute('aria-label').includes('IMDb') && badge.closest('a').pathname === '/watch/123'
            """)
        pool.refreshDarkThemeScripts()
        _ = try await view.callAsyncJavaScript("""
            const a = document.querySelector('a');
            a.href = '/title/456'; a.setAttribute('aria-label', '疑犯追踪');
            """, contentWorld: .page)
        try await wait(view, "badges.length === 1 && badge.dataset.verified === 'false' && badge.textContent.includes('1.9M')")
        #expect(await resolver.ids == ["123", "456"])
        await pool.refreshNetflixPosterRatings()
        try await wait(view, "badge?.textContent.includes('1.9M')")
        try #require(prefs.setSecret(true, for: channel.id))
        pool.releaseSessionIfStoreChanged(for: channel)
        try await wait(view, "badges.length === 0")
        try #require(prefs.setSecret(false, for: channel.id))
        pool.releaseSessionIfStoreChanged(for: channel)
        try await wait(view, "badges.length === 1")
        pool.markChannelInactive(channel.id)
        try await wait(view, "badges.length === 0")
        pool.markChannelActive(channel.id)
        try await wait(view, "badges.length === 1")
        _ = try await view.callAsyncJavaScript("history.pushState({}, '', '/watch/456')", contentWorld: .page)
        try await wait(view, "badges.length === 0")
        _ = try await view.callAsyncJavaScript("history.pushState({}, '', '/browse')", contentWorld: .page)
        try await wait(view, "badges.length === 1")
        pool.netflixPosterRatingsEnabled = false
        try await wait(view, "badges.length === 0")
        pool.netflixPosterRatingsEnabled = true
        try await wait(view, "badges.length === 1")
        _ = try await view.callAsyncJavaScript("""
            document.body.innerHTML = `
                <div data-videoid="123">
                  <div data-uia="standard-card" aria-label="Arrival"><div class="boxart-container"></div></div>
                </div>
                <a href="/browse?jbv=456" aria-label="疑犯追踪" style="display:block;width:220px;height:124px">
                  <img alt="Season 1">
                </a>
                <a href="/browse?jbv=123" aria-label="Arrival">More info</a>`;
            """, contentWorld: .page)
        try await wait(view, "badges.length === 2 && badge.dataset.verified === 'true'")
        _ = try await view.callAsyncJavaScript("document.querySelector('[data-videoid]').dataset.videoid = '987'",
                                              contentWorld: .page)
        try await wait(view, "badges.length === 2 && badge.dataset.state === 'unavailable' && badges[1].dataset.verified === 'false'")
    }

    private func page(_ html: String, path: String = "/browse", host: String = "www.netflix.com") async throws
        -> (WKWebView, NetflixPosterBridge, FixturePosters) {
        let resolver = FixturePosters()
        let bridge = NetflixPosterBridge(provider: resolver) { _ in true }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        bridge.install(in: config.userContentController)
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 720), configuration: config)
        view.loadHTMLString("""
            <!doctype html><meta charset="UTF-8">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
            <style>main{display:flex;flex-wrap:wrap} .title-card,.boxart-container {width:224px;height:126px;position:relative}</style>
            <main>\(html)</main>
            """, baseURL: URL(string: "https://\(host)\(path)"))
        try await wait(view, "document.readyState === 'complete' && document.querySelector('main')")
        return (view, bridge, resolver)
    }

    @Test("Localized billboards extract the movie year, preserve title boundaries and reject conflicting IDs")
    func localizedBillboards() async throws {
        let (view, _, resolver) = try await page("""
            <section data-uia="billboard" aria-label="精选内容：《神秘河流》，电影">
              <div data-uia="attributes-elements">电影 · 剧情片 · 2003 · 2小时 17分钟 · 16+</div>
              <div data-uia="billboard-actions"><button data-title-id="101" data-videoid="202">播放</button></div>
            </section>
            <section data-uia="billboard" aria-label="精選內容：《神秘河》，《神秘河》，電影">
              <span data-uia="attributes-elements">電影</span>
              <div data-uia="attributes-elements"><bdi>\u{2068}2003\u{2069}</bdi><div>2小時 17分鐘</div></div>
              <div data-uia="billboard-actions"><a href="/watch/60031232">播放</a><a href="?jbv=60031232">詳情</a></div>
            </section>
            """)
        try await wait(view, "badges.length === 2 && badges[0].dataset.state === 'unavailable' && badges[1].textContent.includes('7.9')")
        let queries = await resolver.queries
        #expect(queries.contains(.init(id: "", title: "神秘河流", year: 2003, type: "movie")))
        #expect(queries.contains(.init(id: "60031232", title: "神秘河", year: 2003, type: "movie")))
    }

    @Test("Autoplay video IDs cannot replace a featured movie or a real title link")
    func billboardAutoplay() async throws {
        let (view, _, resolver) = try await page("""
            <section data-uia="billboard" aria-label="精选内容：《搏击俱乐部》">
              <div data-uia="attributes-elements">电影 • 惊悚 • 1999 • 2小时 19分钟 • 16+</div>
              <div data-uia="billboard-actions"><button>播放</button><button>详情</button></div>
            </section>
            <section data-uia="billboard" aria-label="Featured content: Arrival">
              <video data-videoid="91000"></video>
              <div data-uia="billboard-trailer" data-videoid="91003"><a href="/watch/91004">Trailer</a></div>
              <div data-uia="billboard-actions"><a href="/title/123">Details</a></div>
            </section>
            """)
        let scores = """
            badges.length === 2 && badge.dataset.imdbId === 'tt0137523' && badge.textContent.includes('8.8') &&
            badges[1].dataset.imdbId === 'tt2543164'
            """
        try await wait(view, scores)
        for change in [
            "root.insertAdjacentHTML('afterbegin', '<video data-videoid=\"91001\"></video>')",
            "root.querySelector('video').dataset.videoid = '91002'",
            "root.querySelector('video').remove()"
        ] {
            _ = try await view.callAsyncJavaScript("const root = document.querySelector('section'); " + change,
                                                  contentWorld: .page)
            // Allow the mutation observer to process the trailer before checking for a second lookup.
            try await Task.sleep(for: .milliseconds(150))
            try await wait(view, scores)
            #expect(await resolver.ids.sorted() == ["", "123"])
        }
    }

    @Test("A late detail match repairs an ID-less banner through the local cache without a reload")
    func recheckBillboard() async throws {
        let (view, _, resolver) = try await page("""
            <section data-uia="billboard" aria-label="精选内容：《神秘河》">
              <div data-uia="attributes-elements"><span>电影</span><span>2003</span><span>2小时 17分钟</span></div>
              <div data-uia="billboard-actions"><button>播放</button><button>详情</button></div>
            </section>
            """)
        try await wait(view, "badge?.dataset.state === 'unavailable'")
        _ = try await view.callAsyncJavaScript("""
            document.body.insertAdjacentHTML('beforeend', `
              <div class="previewModal--wrapper detail-modal" data-videoid="60031232">
                <div class="previewModal--info"><h1>神秘河</h1></div>
              </div>`);
            """, contentWorld: .page)
        try await wait(view, """
            badges.length === 1 && badge.dataset.imdbId === 'tt0327056' && badge.closest('[data-uia=billboard]') &&
            !document.querySelector('.detail-modal .scena-netflix-poster-wrap') &&
            badge.nextElementSibling.hidden && badge.textContent.includes('539.6K')
            """)
        _ = try await view.callAsyncJavaScript("document.querySelector('.detail-modal').remove()", contentWorld: .page)
        try await wait(view, "badges.length === 1 && badge.dataset.verified === 'true' && badge.textContent.includes('7.9')")
        #expect(await resolver.ids == ["", "60031232"])
    }

    @Test("A toolbar hit rechecks unresolved posters and ID-less series banners in one local batch")
    func toolbarRecheck() async throws {
        let (view, bridge, resolver) = try await page("""
            <section data-uia="billboard" aria-label="Featured content: Twin, Series">
              <div data-uia="attributes-elements"><span>节目</span><span>2018</span><span>2季</span></div>
              <video data-videoid="91919"></video>
              <div data-uia="billboard-actions"><button>Details</button></div>
            </section>
            <div class="title-card" data-type="tv" data-year="2018" data-videoid="555" aria-label="Twin"></div>
            <div class="title-card" data-videoid="456" aria-label="疑犯追踪"></div>
            <div class="title-card" data-videoid="123" aria-label="Arrival"></div>
            """)
        try await wait(view, """
            badges.length === 4 && badge.dataset.state === 'unavailable' && badges[1].dataset.state === 'unavailable' &&
            badges[2].dataset.verified === 'false' && badges[3].dataset.verified === 'true'
            """)
        let initial = await resolver.queries
        #expect(initial.map(\.id).sorted() == ["", "123", "456", "555"])
        #expect(initial.first { $0.id.isEmpty }?.year == 2018)
        #expect(initial.first { $0.id == "555" }?.year == nil)
        let count = await resolver.cacheBatches.count
        await resolver.populateToolbarCache()
        bridge.recheck(view)
        try await wait(view, """
            badges.length === 4 && badge.textContent.includes('8.3 (14K)') && badge.nextElementSibling.hidden &&
            badges[1].dataset.state === 'unavailable' && badges[2].dataset.verified === 'true' &&
            badges[3].dataset.imdbId === 'tt2543164'
            """)
        let batches = await resolver.cacheBatches
        #expect(batches.count == count + 1)
        #expect(batches.last?.map(\.id).sorted() == ["", "456", "555"])
        #expect(await resolver.queries == initial)
    }

    @Test("Posters and banners show score and votes without hover, and only the matching poster upgrades")
    func hoverEnrichment() async throws {
        let (view, _, resolver) = try await page("""
            <div class="title-card" id="one"><a href="/watch/101" aria-label="Example"><div class="boxart-container"></div></a></div>
            <div class="title-card" id="two"><a href="/watch/102" aria-label="Example"><div class="boxart-container"></div></a></div>
            <div data-uia="billboard" data-videoid="123" aria-label="Featured content: Arrival">
              <div data-uia="attributes-elements"><span>Movie</span><span>2016</span></div>
              <div data-uia="billboard-actions"></div>
            </div>
            """)
        try await wait(view, """
            badges.length === 3 && [...badges].every(b => b.dataset.state === 'ready') &&
            [...badges].every((b,i) => b.textContent.includes(i < 2 ? '8.6 (2.1M)' : '8.1 (825.3K)') &&
              [b, b.querySelector('span')].every(node => node.getBoundingClientRect().width > 0 &&
                getComputedStyle(node).visibility === 'visible' && getComputedStyle(node).opacity === '1')) &&
            document.querySelector('[data-kind=billboard] button')?.title.includes('2016') &&
            document.querySelectorAll('[data-verified=false]').length === 2
            """)
        _ = try await view.callAsyncJavaScript("""
            document.querySelector('#one').dispatchEvent(new MouseEvent('mouseover',{bubbles:true}));
            document.body.insertAdjacentHTML('afterbegin',`
              <div class="previewModal--wrapper mini-modal">
                <div class="previewModal--player_container"><img alt="Example"></div>
                <div class="previewModal--metadatAndControls-container">
                  <span data-uia="makeover-content-type-genre">Movie | Drama</span>
                  <span data-uia="makeover-metadata">2020 • 2h</span>
                </div>
              </div>`);
            """, contentWorld: .page)
        try await wait(view, """
            document.querySelector('#one [data-verified=true]') && document.querySelector('#two [data-verified=false]') &&
            !document.querySelector('.mini-modal .scena-netflix-poster-wrap') && badges.length === 3 &&
            [...badges].every(b => b.textContent.includes('('))
            """)
        // The pointer can move between identically named posters before Netflix
        // replaces the first preview. Those hints still belong to the first ID.
        _ = try await view.callAsyncJavaScript("""
            document.querySelector('#two').dispatchEvent(new MouseEvent('mouseover', {bubbles:true}))
            """, contentWorld: .page)
        try await Task.sleep(for: .milliseconds(150))
        let upgraded = await resolver.queries.filter { $0.year == 2020 }
        #expect(upgraded.map(\.id) == ["101"])
    }

    @Test("Details enrich a featured title with one lookup and no second badge")
    func detailEnrichesBillboard() async throws {
        let (view, _, resolver) = try await page("""
            <section data-uia="billboard" data-title-id="101" aria-label="Featured content: Example">
              <div data-uia="attributes-elements">Movie</div>
              <div data-uia="billboard-actions"><button>Details</button></div>
            </section>
            """)
        try await wait(view, "badge?.dataset.verified === 'false' && badge.textContent.includes('8.6 (2.1M)')")
        _ = try await view.callAsyncJavaScript("""
            document.body.insertAdjacentHTML('beforeend', `
              <div class="previewModal--wrapper detail-modal" data-title-id="101">
                <h1>Example</h1><div data-uia="videoMetadata--container">Movie • 2020 • 2h</div>
                <div class="previewModal--player_container"><a href="/watch/9999">Watch trailer</a></div>
              </div>`);
            """, contentWorld: .page)
        try await wait(view, """
            badges.length === 1 && badge.closest('[data-uia=billboard]') && badge.dataset.verified === 'true' &&
            badge.textContent.includes('8.6 (2.1M)') && !document.querySelector('.detail-modal .scena-netflix-poster-wrap')
            """)
        let queries = await resolver.queries
        #expect(queries.map(\.id) == ["101", "101"])
        #expect(queries.last?.year == 2020)
    }

    @Test("Series detail and episodes ignore later seasons and the episode Play link")
    func episodeDetail() async throws {
        let (view, _, resolver) = try await page("""
            <div class="previewModal--wrapper detail-modal">
              <div class="previewModal--player_container"><img alt="Example"><a href="/watch/9999">Play</a></div>
              <div data-uia="videoMetadata--container">2025 • 5 Seasons</div>
            </div>
            <div data-uia="episodic-card" data-videoid="202" data-year="2025" aria-label="Example"><div class="boxart-container"></div></div>
            <div class="title-card" data-type="tv" data-year="2025" data-videoid="303" aria-label="Example"></div>
            """, path: "/browse?jbv=100")
        try await wait(view, """
            badges.length === 2 && [...badges].every(b => b.dataset.state === 'ready') &&
            !document.querySelector('.detail-modal .scena-netflix-poster-wrap')
            """)
        let queries = await resolver.queries
        #expect(Set(queries.map(\.id)) == ["100", "202", "303"])
        #expect(queries.allSatisfy { $0.year == nil && $0.type == "tv" })
        #expect(queries.first { $0.id == "202" }?.episode == true)
    }

    @Test("Cached titles bypass pending work, temporary failures retry and status badges stay distinct")
    func statesAndRetry() async throws {
        let (view, _, resolver) = try await page("""
            <div class="title-card" data-videoid="100" aria-label="Retry"></div>
            <div class="title-card" data-videoid="101" aria-label="Throttled"></div>
            <div class="title-card" data-videoid="102" aria-label="Unrated"></div>
            <div class="title-card" data-videoid="103" aria-label="Missing"></div>
            <div class="title-card" data-videoid="333" aria-label="Cached"></div>
            """)
        try await wait(view, """
            ['retry','limit','unrated','unavailable','ready'].every(state => [...badges].some(b => b.dataset.state === state))
            """)
        try await wait(view, "badge.dataset.state === 'ready' && badge.textContent.includes('7.5')")
        let ids = await resolver.ids
        #expect(!ids.contains("333"))
        #expect(ids.filter { $0 == "100" }.count == 2)
        #expect(ids.filter { $0 == "101" }.count == 1)
    }

    @Test("A recycled poster cannot receive a previous title's delayed score")
    func recycledPoster() async throws {
        let (view, _, resolver) = try await page("""
          <div class="title-card" data-videoid="301" aria-label="Slow"></div>
          """)
        let deadline = ContinuousClock.now + .seconds(4)
        while await resolver.ids.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(await resolver.ids == ["301"])
        _ = try await view.callAsyncJavaScript("""
            const node = document.querySelector('.title-card');
            node.dataset.videoid = '123'; node.setAttribute('aria-label', 'Arrival')
            """, contentWorld: .page)
        try await wait(view, "badges.length === 1 && badge.textContent.includes('8.1')")
        try await Task.sleep(for: .milliseconds(750))
        try await wait(view, "badges.length === 1 && badge.textContent.includes('8.1')")
    }

    @Test("A missing index produces just one hint and no false score")
    func missingIndex() async throws {
        let (view, bridge, resolver) = try await page("""
            <div class="title-card" data-videoid="201" aria-label="No index"></div>
            <div class="title-card" data-videoid="202" aria-label="No index"></div>
            """)
        try await wait(view, "badges.length === 1 && badge.dataset.state === 'missingIndex'")
        #expect(Set(await resolver.ids) == ["201", "202"])
        var requests = 0
        bridge.openIndexSettings = { requests += 1 }
        _ = try await view.callAsyncJavaScript("""
            await window.webkit.messageHandlers.scenaNetflixPosterRatings.postMessage(
                {action:'indexSettings',id:'201',title:'No index'})
            """, contentWorld: NetflixPosterBridge.world)
        #expect(requests == 1)
    }

    @Test("Only trusted UI interactions can open IMDb or initiate a native correction")
    func actions() async throws {
        let (view, bridge, resolver) = try await page("""
           <div class="title-card" data-videoid="123" aria-label="Arrival"></div>
           """)
        var urls: [URL] = []
        var edits = 0
        bridge.openIMDb = { urls.append($0) }
        bridge.editMatch = { _, title, current, hasOverride in
            #expect(title == "Arrival")
            #expect(current == (hasOverride ? "tt1234567" : "tt2543164"))
            edits += 1
            return hasOverride ? .automatic : .save("tt1234567")
        }
        try await wait(view, "badge?.dataset.state === 'ready' && badge.tagName === 'BUTTON'")
        _ = try await view.callAsyncJavaScript("""
            const b = document.querySelector('.scena-netflix-poster-rating');
            b.click(); b.dispatchEvent(new MouseEvent('contextmenu', {bubbles:true}));
            document.querySelector('.scena-netflix-poster-edit').click()
            """, contentWorld: .page)
        try await Task.sleep(for: .milliseconds(100))
        #expect(urls.isEmpty && edits == 0)
        // Exercise the actual native dispatcher from its isolated world with no external launch.
        func message(_ action: String, _ id: String = "123", _ imdb: String = "tt2543164",
                     _ title: String = "Arrival") async throws {
            _ = try await view.callAsyncJavaScript("""
                await window.webkit.messageHandlers.scenaNetflixPosterRatings.postMessage({action,id,imdbID,title})
                """, arguments: ["action":action, "id":id, "imdbID":imdb, "title":title], contentWorld: NetflixPosterBridge.world)
        }
        try await message("open")
        try await message("search", "123", "", "A & B #2")
        try await message("open", "123", "https://example.org/tt1234567")
        try await message("editMatch", "")
        try await message("editMatch", "../123")
        #expect(urls.count == 2 && edits == 0)
        #expect(urls.first?.absoluteString == "https://www.imdb.com/title/tt2543164/")
        let search = try #require(urls.last.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
        #expect(search.host == "www.imdb.com" && search.queryItems?.first?.value == "A & B #2")
        try await message("editMatch")
        #expect(await resolver.override(for: "123") == "tt1234567")
        try await message("editMatch")
        #expect(await resolver.override(for: "123") == nil)
        #expect(edits == 2)
    }
}

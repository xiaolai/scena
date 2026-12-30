import Foundation
@testable import StreamingChannelsPlugin
import Testing
import WebChannelCore
import WebKit

@MainActor
@Suite("Netflix bilingual subtitles in WebKit", .serialized)
struct NetflixSubtitleTests {
    @Test("Opt-in survives a new pool and theme refreshes install one Netflix-only main-frame script")
    func sessionIntegration() throws {
        let name = "ScenaNetflixTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = WebChannelPreferencesStore(
            fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(name)
        )
        func makePool() -> WebChannelSessionPool {
            WebChannelSessionPool(preferencesStore: preferences, observeSystemLifecycle: false, userDefaults: defaults)
        }
        func blankView(_ pool: WebChannelSessionPool, _ id: String) -> WKWebView {
            let channel = WebChannelDescriptor(id: id, name: "Test", homeURL: "about:blank", allowedHosts: [])
            pool.state(for: channel).currentURL = URL(string: "about:blank")
            return pool.webView(for: channel)
        }
        let source = try #require(NetflixSubtitles.source)
        func scripts(_ view: WKWebView) -> [WKUserScript] {
            view.configuration.userContentController.userScripts.filter { $0.source == source }
        }

        let pool = makePool()
        defer { pool.releaseAllSessions() }
        let netflix = blankView(pool, WebChannelCatalog.netflixID)
        let other = blankView(pool, WebChannelCatalog.primeVideoID)
        #expect(!pool.netflixBilingualSubtitlesEnabled)
        #expect(scripts(netflix).isEmpty)

        pool.netflixBilingualSubtitlesEnabled = true
        let installed = scripts(netflix)
        try #require(installed.count == 1)
        #expect(installed[0].injectionTime == .atDocumentStart)
        #expect(installed[0].isForMainFrameOnly)
        pool.applyDarkThemePreference(false, persist: false)
        pool.refreshDarkThemeScripts()
        #expect(scripts(netflix).count == 1)
        #expect(scripts(other).isEmpty)
        let reopened = makePool()
        defer { reopened.releaseAllSessions() }
        #expect(reopened.netflixBilingualSubtitlesEnabled)
        let newView = blankView(reopened, WebChannelCatalog.netflixID)
        #expect(scripts(newView).count == 1)

        pool.netflixBilingualSubtitlesEnabled = false
        pool.refreshDarkThemeScripts()
        #expect(scripts(netflix).isEmpty)
        #expect(!makePool().netflixBilingualSubtitlesEnabled)
    }

    @Test("A live toggle uses the current player, ignores stale layers and reports status to Swift")
    func liveToggle() async throws {
        let id = UUID()
        let suite = "ScenaNetflixTests-\(id)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: path)
        }
        let channel = WebChannelDescriptor(id: WebChannelCatalog.netflixID, name: "Fixture",
            homeURL: "about:blank", allowedHosts: ["netflix.com"], isolatedDataStoreID: id)
        let prefs = WebChannelPreferencesStore(fileURL: path)
        try #require(prefs.setUseIsolatedProfile(true, for: channel.id))
        let pool = WebChannelSessionPool(preferencesStore: prefs, observeSystemLifecycle: false, userDefaults: defaults)
        defer {
            pool.releaseAllSessions()
            WKWebsiteDataStore.remove(forIdentifier: id) { _ in }
        }
        let view = pool.webView(for: channel)
        view.frame = CGRect(x: 0, y: 0, width: 1024, height: 576)
        view.loadHTMLString("""
            <!doctype html>
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
            <video hidden></video><div class="player-timedtext">Other player</div>
            <main class="watch-video"><video></video>
            <div class="player-timedtext" hidden>Old episode</div>
            <div class="player-timedtext">当前字幕</div></main>
            """, baseURL: URL(string: "https://www.netflix.com/watch/123"))
        try await wait(view, "document.readyState === 'complete' && document.querySelector('main video')")
        _ = try await view.callAsyncJavaScript(Self.fixture, contentWorld: .page)
        try await run(view, "p.getTimedTextTrackList = () => [p.track('current')];")
        for _ in 0..<2 {
            pool.netflixBilingualSubtitlesEnabled = true
            try await wait(view, """
                p.zh?.textContent === '当前字幕' && p.en.textContent === 'First line' &&
                getComputedStyle(p.native).opacity === '1'
                """)
            #expect(pool.netflixSubtitlePhase == .ready)
            pool.netflixBilingualSubtitlesEnabled = false
            try await wait(view, "!window.scenaNetflixSubtitles && !p.block")
            #expect(pool.netflixSubtitlePhase == .idle)
        }
    }

    private static let fixture = #"""
        window.testPlayer = {
            playing: 123, requests: [], parse: JSON.parse, stringify: JSON.stringify, json: Response.prototype.json,
            getMovieId() { return this.playing; },
            get native() { return document.querySelector('.player-timedtext'); },
            get en() { return document.getElementById('scena-english-subtitle'); },
            get zh() { return document.getElementById('scena-chinese-subtitle'); },
            get block() { return document.getElementById('scena-bilingual-subtitles'); },
            get phase() { return window.scenaNetflixSubtitles?.phase; },
            get video() { return document.querySelector('video'); },
            seek(seconds) {
                Object.defineProperty(this.video, 'currentTime', {configurable:true, value:seconds});
                this.video.dispatchEvent(new Event('seeked'));
                this.video.dispatchEvent(new Event('timeupdate'));
            },
            track(path, profile = 'webvtt-lssdh-ios8') {
                const url = path.includes('://') ? path : 'https://example.nflxvideo.net/' + path;
                return {bcp47:'en-US', ttDownloadables:{[profile]:{urls:[{url}]}}};
            },
            manifest(movieId, ...tracks) {
                return JSON.stringify({result:{movieId, timedtexttracks:tracks}});
            },
            offer(id, ...tracks) { JSON.parse(this.manifest(id, ...tracks)); },
            vtt: 'WEBVTT\n\n00:00:00.000 --> 00:00:03.000\nFirst line\n\n00:00:05.000 --> 00:00:09.000\n<i>Next</i> line\n'
        };
        window.netflix = {appContext:{state:{playerApp:{getAPI:() => ({videoPlayer:{
            getAllPlayerSessionIds:() => ['watch-1'], getVideoPlayerBySessionId:() => testPlayer
        }})}}}};
        window.fetch = async (url, init) => {
            testPlayer.requests.push({url:String(url), ...init});
            if (testPlayer.respond) return await testPlayer.respond(String(url));
            return new Response(testPlayer.vtt);
        };
        """#

    // Use the real document-start script, but an ephemeral page with no network access.
    // The fixture owns both the video clock and the order in which episodes arrive.
    private func page(host: String = "www.netflix.com") async throws -> WKWebView {
        let source = try #require(NetflixSubtitles.source)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        for script in [Self.fixture, source] {
            config.userContentController.addUserScript(
                WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true)
            )
        }
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 576), configuration: config)
        view.loadHTMLString("""
            <!doctype html>
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
            <style>body {margin:0} main, video {width:100vw; height:100vh}
            .player-timedtext {position:absolute; bottom:20px; white-space:pre-line}</style>
            <main><video></video><div class="player-timedtext">第一行</div></main>
            """, baseURL: URL(string: "https://\(host)/watch/123"))
        try await wait(view, "document.readyState === 'complete' && window.testPlayer?.native")
        return view
    }

    private func run(_ view: WKWebView, _ body: String) async throws {
        _ = try await view.callAsyncJavaScript("const p = testPlayer; " + body, contentWorld: .page)
    }

    /// Poll a condition rather than guessing how quickly a background WebKit process will draw.
    private func wait(_ view: WKWebView, _ condition: String, at location: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            let satisfied = try await view.callAsyncJavaScript(
                "const p = window.testPlayer; return Boolean(\(condition));", contentWorld: .page
            )
            if satisfied as? Bool == true { return }
            try #require(ContinuousClock.now < deadline, "Timed out waiting for \(condition)", sourceLocation: location)
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @Test("A paused video can seek both ways and caption replacements keep a stable two-row layout")
    func stableOverlay() async throws {
        let view = try await page()
        try await run(view, "p.seek(1); p.offer(123, p.track('first'));")
        try await wait(view, """
            p.video.paused && p.phase === 'ready' && p.zh?.textContent === '第一行' &&
            p.en?.textContent === 'First line' && getComputedStyle(p.native).opacity === '0' &&
            p.en.getBoundingClientRect().top >= p.zh.getBoundingClientRect().bottom &&
            p.block.getBoundingClientRect().height > 0
            """)
        try await run(view, """
            p.top = p.block.getBoundingClientRect().top;
            p.native.textContent = '';
            p.seek(4);
            """)
        try await wait(view, """
            p.block && !p.en.textContent && !p.zh.textContent && getComputedStyle(p.native).opacity === '0'
            """)
        try await run(view, #"""
            const fresh = p.native.cloneNode(false);
            fresh.textContent = '第二行\n第三行';
            p.native.replaceWith(fresh);
            p.seek(6);
            """#)
        try await wait(view, """
            p.en?.textContent === 'Next line' && p.zh.textContent.includes('第三行') &&
            Math.abs(p.top - p.block.getBoundingClientRect().top) < 1 &&
            getComputedStyle(p.native).opacity === '0' && !p.native.style.cssText
            """)
        try await run(view, "p.seek(1);")
        try await wait(view, "p.en?.textContent === 'First line' && p.requests.length === 1")
        try await run(view, "window.scenaNetflixSubtitles.stop(); p.offer(123, p.track('after-stop'));")
        try await wait(view, """
            !p.block && getComputedStyle(p.native).opacity === '1' && p.requests.length === 1 &&
            JSON.parse === p.parse && JSON.stringify === p.stringify && Response.prototype.json === p.json
            """)
    }

    @Test("A canvas caption is mirrored, while an unsupported drawing keeps native rendering")
    func imageCaption() async throws {
        let view = try await page()
        try await run(view, """
            const image = document.createElement('canvas');
            image.width = 120;
            image.height = 24;
            image.getContext('2d', {willReadFrequently:true}).fillRect(0, 0, 120, 24);
            p.native.replaceChildren(image);
            p.seek(1);
            p.offer(123, p.track('english'));
            """)
        try await wait(view, """
            p.zh?.querySelector('canvas')?.width === 120 && p.zh.firstChild.height === 24 &&
            p.native.firstChild !== p.zh.firstChild && p.en?.textContent === 'First line' &&
            getComputedStyle(p.native).opacity === '0'
            """)
        try await run(view, """
            p.native.replaceChildren(document.createElementNS('http://www.w3.org/2000/svg', 'svg'));
            """)
        try await wait(view, "!p.block && getComputedStyle(p.native).opacity === '1'")
        try await run(view, "p.native.textContent = '第三行';")
        try await wait(view, "p.zh?.textContent === '第三行' && p.en?.textContent === 'First line'")
    }

    @Test("A resumed episode wins over the route and autoplay discards an older pending response")
    func latestEpisodeWins() async throws {
        let view = try await page()
        try await run(view, """
            p.playing = 456;
            p.respond = url => url.endsWith('/slow')
                ? new Promise(resolve => { p.finishOld = () => resolve(new Response(p.vtt)); })
                : new Response(p.vtt.replace('First line', 'New episode'));
            p.seek(1);
            p.offer(123, p.track('series'));
            p.offer(456, p.track('slow'));
            p.offer(789, p.track('next'));
            """)
        try await wait(view, "p.finishOld && p.requests.length === 1 && p.requests[0].url.endsWith('/slow')")
        try await run(view, "p.playing = 789; p.seek(1);")
        try await wait(view, "p.en?.textContent === 'New episode' && p.requests.length === 2")
        try await run(view, "p.finishOld(); p.seek(6);")
        try await wait(view, "p.en?.textContent === 'Next line'")
        try await run(view, "p.seek(1);")
        try await wait(view, "p.en?.textContent === 'New episode' && p.requests.length === 2")
    }

    @Test("Response.json TTML captions use the declared tick rate and preserve line breaks")
    func timedText() async throws {
        let view = try await page()
        try await run(view, """
            p.respond = () => new Response(
                '<tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttp="http://www.w3.org/ns/ttml#parameter" ttp:tickRate="100">' +
                '<body><div><p begin="100t" end="300t">Good<br/>morning</p></div></body></tt>'
            );
            p.seek(2);
            await new Response(p.manifest(123, p.track('timed', 'imsc1.1'))).json();
            """)
        try await wait(view, #"p.en?.textContent === 'Good\nmorning'"#)
        try await run(view, "p.seek(3.5);")
        try await wait(view, "p.en && !p.en.textContent")
    }

    @Test("Text profiles are additive and only approved English URLs receive credential-free requests")
    func requestBoundaries() async throws {
        let view = try await page()
        try await run(view, """
            const request = {url:'/licensedManifest', params:{profiles:['existing']}};
            p.sent = JSON.parse(JSON.stringify(request)).params.profiles;
            p.original = request.params.profiles;
            p.offer(123, p.track('https://example.nflxvideo.net.invalid/test'),
                p.track('http://example.nflxvideo.net/test'), p.track('https://example.nflxvideo.net:8443/test'),
                {...p.track('forced'), isForcedNarrative:true}, {...p.track('french'), bcp47:'fr'},
                p.track('accepted'));
            """)
        try await wait(view, """
            p.original.length === 1 && p.sent.includes('existing') && p.sent.some(s => /vtt|imsc|dfxp/i.test(s)) &&
            p.phase === 'ready' && p.requests.length === 1 && p.requests[0].url.endsWith('/accepted') &&
            p.requests[0].credentials === 'omit' && p.requests[0].redirect === 'error'
            """)
    }

    @Test("Missing English or unparseable captions leave Netflix's native captions visible")
    func nativeFallback() async throws {
        let view = try await page()
        try await run(view, "p.offer(123, {...p.track('french'), bcp47:'fr'});")
        try await wait(view, "p.phase === 'missing' && !p.requests.length && !p.block && getComputedStyle(p.native).opacity === '1'")
        try await run(view, """
            p.playing = 321;
            p.respond = () => new Response('invalid subtitle data');
            p.offer(321, p.track('invalid'));
            p.seek(1);
            """)
        try await wait(view, "p.phase === 'format' && !p.block && getComputedStyle(p.native).opacity === '1'")
    }

    @Test("Lookalike hosts leave the page and JSON methods untouched")
    func wrongHost() async throws {
        let view = try await page(host: "notnetflix.com")
        try await run(view, "p.offer(123, p.track('not-allowed'));")
        try await wait(view, """
            !window.scenaNetflixSubtitles && !p.requests.length && !p.block &&
            JSON.parse === p.parse && JSON.stringify === p.stringify && Response.prototype.json === p.json
            """)
    }
}

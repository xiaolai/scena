import AppKit
import Foundation
import JavaScriptCore
@testable import ScenaApp
import ScenaDesignSystem
@testable import StreamingChannelsPlugin
import Testing
@testable import WebChannelCore
import WebKit

private final class FullScreenTrackingWindow: NSWindow {
    var simulatedFullScreen: Bool = false

    override var styleMask: NSWindow.StyleMask {
        get {
            simulatedFullScreen ? super.styleMask.union(.fullScreen) : super.styleMask.subtracting(.fullScreen)
        }
        set {
            super.styleMask = newValue
        }
    }
}

@MainActor
private func runAsyncJS(_ body: String, in webView: WKWebView) async throws -> [String: Any]? {
    let jsonString: String? = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String?, Error>) in
        webView.callAsyncJavaScript(
            "const __r = await (async () => {\n\(body)\n})(); return JSON.stringify(__r ?? null);",
            arguments: [:],
            in: nil,
            in: .page
        ) { result in
            switch result {
            case .success(let value): cont.resume(returning: value as? String)
            case .failure(let error): cont.resume(throwing: error)
            }
        }
    }
    guard let data = jsonString?.data(using: .utf8) else { return nil }
    return try JSONSerialization.jsonObject(with: data) as? [String: Any]
}

@MainActor
private final class NavigationFinishWaiter: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?

    func loadAndWait(webView: WKWebView, html: String, baseURL: URL? = nil) async throws {
        webView.navigationDelegate = self
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.continuation = cont
            webView.loadHTMLString(html, baseURL: baseURL)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        continuation?.resume()
        continuation = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        continuation?.resume(throwing: error)
        continuation = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        continuation?.resume(throwing: error)
        continuation = nil
    }
}

@Suite("WebChannel DOM Fullscreen Shim & Window Coordination Tests")
struct WebChannelFullscreenTests {
    @Test("TheaterChromePolicy collapses chrome completely for isWebFullscreen only on .webChannel")
    func chromePolicyWebFullscreen() {
        let webFS = TheaterChromePolicy.resolve(
            TheaterChromeInput(
                route: .webChannel,
                isPlaying: false,
                isWebWatchRoute: false,
                pointerAtTopEdge: true,
                pointerIdleSeconds: 0,
                userSidebarOverride: true,
                sidebarOpen: true,
                inspectorVisible: true,
                isHUDInteractionLocked: true,
                isWebFullscreen: true
            )
        )
        #expect(webFS.isLightsDown)
        #expect(!webFS.effectiveSidebarVisible)
        #expect(webFS.chromeOpacity == ScenaTokens.Opacity.chromeHidden)
        #expect(webFS.isEdgeToEdge)
        #expect(!webFS.showsTopToolbarContent)
        #expect(webFS.fadesNativeTitlebar)

        // Non-webChannel routes are completely unaffected by isWebFullscreen.
        let lib = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .library, isPlaying: false, sidebarOpen: true, isWebFullscreen: true)
        )
        #expect(!lib.isLightsDown)
        #expect(lib.effectiveSidebarVisible)
        #expect(lib.chromeOpacity == ScenaTokens.Opacity.chromeVisible)
        #expect(!lib.isEdgeToEdge)
        #expect(lib.showsTopToolbarContent)

        let podcasts = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .podcasts, isPlaying: false, sidebarOpen: true, isWebFullscreen: true)
        )
        #expect(!podcasts.isLightsDown)
        #expect(podcasts.effectiveSidebarVisible)
        #expect(!podcasts.isEdgeToEdge)

        let cinema = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .cinema, isPlaying: false, pointerIdleSeconds: 0, userSidebarOverride: true, isWebFullscreen: true)
        )
        #expect(!cinema.isLightsDown)
        #expect(cinema.effectiveSidebarVisible)
        #expect(cinema.chromeOpacity == ScenaTokens.Opacity.chromeVisible)

        let wall = TheaterChromePolicy.resolve(
            TheaterChromeInput(route: .tubeWall, isPlaying: false, sidebarOpen: true, isWebFullscreen: true)
        )
        #expect(!wall.isLightsDown)
        #expect(wall.effectiveSidebarVisible)
        #expect(!wall.isEdgeToEdge)
    }

    @Test("WebChannelSessionPool disables native WebKit element fullscreen and injects shim for all frames")
    @MainActor
    func webViewConfigurationDisablesElementFullscreen() {
        let pool = WebChannelSessionPool(observeSystemLifecycle: false)
        let desc = WebChannelCatalog.netflix
        let webView = pool.webView(for: desc)
        webView.stopLoading()
        defer { pool.releaseAllSessions() }

        #expect(webView.configuration.preferences.isElementFullscreenEnabled == false)

        let scripts = webView.configuration.userContentController.userScripts
        let bridgeScript = scripts.first { $0.source.contains("__scenaFullscreenShimInstalled") }
        #expect(bridgeScript != nil)
        #expect(bridgeScript?.injectionTime == .atDocumentStart)
        #expect(bridgeScript?.isForMainFrameOnly == false)
    }

    @Test("handleMediaScriptMessage guards active channel, supports iframes, and cleans up on exit/inactive/release/commit")
    @MainActor
    func scriptMessageAndLifecycleContract() {
        let pool = WebChannelSessionPool(observeSystemLifecycle: false)
        let netflix = WebChannelCatalog.netflix
        let prime = WebChannelCatalog.primeVideo
        let _ = pool.webView(for: netflix)
        let _ = pool.webView(for: prime)
        pool.loadedWebView(for: netflix.id)?.stopLoading()
        pool.loadedWebView(for: prime.id)?.stopLoading()
        defer { pool.releaseAllSessions() }

        var events: [(String, Bool)] = []
        pool.onWebFullscreenChanged = { id, flag in
            events.append((id, flag))
        }

        // Prime is currently active; inactive Netflix cannot hijack fullscreen.
        #expect(pool.activeChannelID == prime.id)
        pool.handleMediaScriptMessage(["event": "fullscreen", "fullscreen": true], for: netflix.id, isMainFrame: true)
        #expect(pool.activeWebFullscreenChannelID == nil)
        #expect(events.isEmpty)

        // Active Prime enters main-frame fullscreen; duplicate true does not double-fire.
        pool.handleMediaScriptMessage(["event": "fullscreen", "fullscreen": true], for: prime.id, isMainFrame: true)
        pool.handleMediaScriptMessage(["event": "fullscreen", "fullscreen": true], for: prime.id, isMainFrame: true)
        #expect(pool.activeWebFullscreenChannelID == prime.id)
        #expect(!pool.activeWebFullscreenIsIframe)
        #expect(events.count == 1)
        #expect(events[0].0 == prime.id && events[0].1 == true)

        // Inactive Netflix sending false must NOT clear Prime's fullscreen state.
        pool.handleMediaScriptMessage(["event": "fullscreen", "fullscreen": false], for: netflix.id, isMainFrame: true)
        #expect(pool.activeWebFullscreenChannelID == prime.id)
        #expect(events.count == 1)

        // Active Prime exiting clears state and notifies once.
        pool.handleMediaScriptMessage(["event": "fullscreen", "fullscreen": false], for: prime.id, isMainFrame: true)
        #expect(pool.activeWebFullscreenChannelID == nil)
        #expect(events.count == 2)
        #expect(events[1].0 == prime.id && events[1].1 == false)

        // Iframe fullscreen (via isMainFrame: false and via synthetic isIframe: true) tracks iframe mode.
        pool.handleMediaScriptMessage(["event": "fullscreen", "fullscreen": true], for: prime.id, isMainFrame: false)
        #expect(pool.activeWebFullscreenChannelID == prime.id)
        #expect(pool.activeWebFullscreenIsIframe)
        pool.markChannelInactive(prime.id)
        #expect(pool.activeWebFullscreenChannelID == nil)
        #expect(!pool.activeWebFullscreenIsIframe)
        #expect(events.last?.0 == prime.id && events.last?.1 == false)

        // Re-enter via Netflix synthetic isIframe: true and verify releaseSession clears it.
        pool.markChannelActive(netflix.id)
        pool.handleMediaScriptMessage(["event": "fullscreen", "fullscreen": true, "isIframe": true], for: netflix.id, isMainFrame: true)
        #expect(pool.activeWebFullscreenChannelID == netflix.id)
        #expect(pool.activeWebFullscreenIsIframe)
        pool.releaseSession(for: netflix.id)
        #expect(pool.activeWebFullscreenChannelID == nil)
        #expect(!pool.activeWebFullscreenIsIframe)
        #expect(events.last?.0 == netflix.id && events.last?.1 == false)

        // Re-enter and verify clearWebFullscreenIfNeeded (onDidCommit) clears stale state.
        pool.markChannelActive(prime.id)
        pool.handleMediaScriptMessage(["event": "fullscreen", "fullscreen": true], for: prime.id, isMainFrame: true)
        #expect(pool.activeWebFullscreenChannelID == prime.id)
        pool.clearWebFullscreenIfNeeded(for: prime.id)
        #expect(pool.activeWebFullscreenChannelID == nil)
        #expect(events.last?.0 == prime.id && events.last?.1 == false)
    }

    @Test("AppModel tracks web fullscreen, toggles dark stage chrome, exits on route switch, and handles didExitFullScreen")
    @MainActor
    func appModelWebFullscreenCoordination() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scena-webfs-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let suiteName = "scena-webfs-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(arguments: ["scena", "--netflix", "--appearance", "light"], appSupportDir: tmp, userDefaults: defaults)
        defer { model.shutdown() }

        let window = FullScreenTrackingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("main")
        let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        window.contentView = hostView

        let netflixWebView = model.webChannelPool.webView(for: WebChannelCatalog.netflix)
        netflixWebView.stopLoading()
        hostView.addSubview(netflixWebView)

        var toggledWindows: [NSWindow?] = []
        model.fullScreenToggleHandler = { target in
            toggledWindows.append(target)
            if let tracked = target as? FullScreenTrackingWindow {
                tracked.simulatedFullScreen.toggle()
            }
        }

        // Entering fullscreen targets webView.window (preserving Display 2) and updates chrome + dark stage.
        model.webChannelPool.handleMediaScriptMessage(
            ["event": "fullscreen", "fullscreen": true],
            for: WebChannelCatalog.netflixID,
            isMainFrame: true
        )
        #expect(model.isWebChannelHTMLFullscreenActive)
        #expect(model.didEnterWindowFullScreenForWebChannel)
        #expect(model.webFullscreenWindow === window)
        #expect(toggledWindows.count == 1)
        #expect(toggledWindows[0] === window)
        #expect(model.usesDarkStageWindowAppearance)
        #expect(model.theaterChromeOutput.isEdgeToEdge)
        #expect(!model.theaterChromeOutput.effectiveSidebarVisible)
        #expect(model.theaterChromeOutput.chromeOpacity == 0.0)

        // Switching sidebar visibility programmatically during web fullscreen must not overwrite sidebarOpen.
        model.sidebarOpen = true
        model.syncSidebarVisibilityFromUser(false)
        #expect(model.sidebarOpen == true)

        // Native fullscreen exit notification clears flags and exits pool fullscreen without re-toggling window.
        NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: window)
        #expect(!model.isWebChannelHTMLFullscreenActive)
        #expect(!model.didEnterWindowFullScreenForWebChannel)
        #expect(model.webFullscreenWindow == nil)
        #expect(model.webChannelPool.activeWebFullscreenChannelID == nil)
        #expect(!model.usesDarkStageWindowAppearance)
        #expect(toggledWindows.count == 1)

        // Re-enter fullscreen while window is already native-fullscreen: must NOT toggle window on enter or exit.
        window.simulatedFullScreen = true
        model.webChannelPool.handleMediaScriptMessage(
            ["event": "fullscreen", "fullscreen": true],
            for: WebChannelCatalog.netflixID,
            isMainFrame: true
        )
        #expect(model.isWebChannelHTMLFullscreenActive)
        #expect(!model.didEnterWindowFullScreenForWebChannel)
        #expect(toggledWindows.count == 1)
        model.webChannelPool.handleMediaScriptMessage(
            ["event": "fullscreen", "fullscreen": false],
            for: WebChannelCatalog.netflixID,
            isMainFrame: true
        )
        #expect(!model.isWebChannelHTMLFullscreenActive)
        #expect(toggledWindows.count == 1)

        // Re-enter from windowed mode, then switch channel to Prime Video -> exits fullscreen & window cleanly.
        window.simulatedFullScreen = false
        model.webChannelPool.handleMediaScriptMessage(
            ["event": "fullscreen", "fullscreen": true],
            for: WebChannelCatalog.netflixID,
            isMainFrame: true
        )
        #expect(toggledWindows.count == 2)
        #expect(window.simulatedFullScreen)
        model.selectWebChannel(pluginID: WebChannelCatalog.primeVideoID)
        #expect(!model.isWebChannelHTMLFullscreenActive)
        #expect(model.webChannelPool.activeWebFullscreenChannelID == nil)
        #expect(toggledWindows.count == 3)
        #expect(!window.simulatedFullScreen)
    }

    @Test("WebChannelFullscreenShim JS compiles cleanly and guards duplicate install")
    func shimJavaScriptSyntaxCheck() {
        let context = JSContext()!
        var exceptionMessage: String?
        context.exceptionHandler = { _, exc in
            exceptionMessage = exc?.toString()
        }
        context.evaluateScript("""
            var window = this;
            var document = {
                nodeType: 9,
                documentElement: { nodeType: 1, classList: { add: function(){}, remove: function(){}, contains: function(){ return false; } }, appendChild: function(){} },
                head: { nodeType: 1, appendChild: function(){} },
                body: { nodeType: 1, classList: { add: function(){}, remove: function(){}, contains: function(){ return false; } } },
                getElementById: function(){ return null; },
                createElement: function(){ return { id: '', textContent: '' }; },
                querySelectorAll: function(){ return []; },
                addEventListener: function(){},
                dispatchEvent: function(){}
            };
        """)
        context.evaluateScript(WebChannelFullscreenShim.script)
        #expect(exceptionMessage == nil, "JS exception: \(exceptionMessage ?? "")")
        #expect(context.evaluateScript("window.__scenaFullscreenShimInstalled")?.toBool() == true)
        #expect(context.evaluateScript("document.fullscreenEnabled")?.toBool() == true)
        #expect(context.evaluateScript("document.webkitFullscreenEnabled")?.toBool() == true)
        #expect(context.evaluateScript("typeof window.__scenaMedia.exitFullscreenFromHost")?.toString() == "function")
        #expect(context.evaluateScript("typeof window.__scenaMedia.setIframeFullscreen")?.toString() == "function")
        #expect(context.evaluateScript("typeof window.__scenaMedia.isDOMFullscreen")?.toString() == "function")
        #expect(context.evaluateScript("window.__scenaMedia.isDOMFullscreen()")?.toBool() == false)
    }

    @Test("Headless WKWebView DOM fullscreen shim handles video swap, Escape, host exit, detach, and iframe expansion")
    @MainActor
    func headlessWKWebViewShimBehavior() async throws {
        let pool = WebChannelSessionPool(observeSystemLifecycle: false)
        let desc = WebChannelDescriptor(
            id: "com.test.fullscreen.shim",
            name: "Shim Test",
            homeURL: "https://example.com/",
            allowedHosts: ["example.com"]
        )
        let webView = pool.webView(for: desc)
        webView.stopLoading()
        webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        defer { pool.releaseAllSessions() }

        let waiter = NavigationFinishWaiter()
        let html = """
        <!doctype html>
        <html>
        <head><title>Shim Test</title></head>
        <body>
          <div id="ancestor" style="transform: translateZ(0); overflow: hidden;">
            <div id="player">
              <video id="ep1"></video>
            </div>
          </div>
          <iframe id="embed" src="about:blank" width="320" height="180"></iframe>
        </body>
        </html>
        """
        try await waiter.loadAndWait(webView: webView, html: html, baseURL: URL(string: "https://example.com/"))

        // Record fullscreenchange events and enter fullscreen on wrapper #player.
        let entered = try await runAsyncJS("""
            window.__fsEvents = 0;
            window.__wkFsEvents = 0;
            document.addEventListener('fullscreenchange', () => window.__fsEvents++);
            document.addEventListener('webkitfullscreenchange', () => window.__wkFsEvents++);
            const player = document.getElementById('player');
            await player.requestFullscreen();
            const anc = document.getElementById('ancestor');
            return {
                fsEl: document.fullscreenElement && document.fullscreenElement.id,
                wkFsEl: document.webkitFullscreenElement && document.webkitFullscreenElement.id,
                isFs: document.fullscreen,
                hasStyle: !!document.getElementById('__scena_fs_style'),
                hasTarget: player.classList.contains('__scena-fs-target'),
                hasAncestor: anc.classList.contains('__scena-fs-ancestor'),
                hasRoot: document.documentElement.classList.contains('__scena-fs-root'),
                fsEvents: window.__fsEvents,
                wkFsEvents: window.__wkFsEvents,
                isDomFs: window.__scenaMedia.isDOMFullscreen()
            };
        """, in: webView)
        #expect(entered?["fsEl"] as? String == "player")
        #expect(entered?["wkFsEl"] as? String == "player")
        #expect(entered?["isFs"] as? Bool == true)
        #expect(entered?["hasStyle"] as? Bool == true)
        #expect(entered?["hasTarget"] as? Bool == true)
        #expect(entered?["hasAncestor"] as? Bool == true)
        #expect(entered?["hasRoot"] as? Bool == true)
        #expect((entered?["fsEvents"] as? NSNumber)?.intValue == 1)
        #expect((entered?["wkFsEvents"] as? NSNumber)?.intValue == 1)
        #expect(entered?["isDomFs"] as? Bool == true)

        // Inner <video> swap (Netflix Ep1 -> Ep2) must keep wrapper #player fullscreen!
        let afterSwap = try await runAsyncJS("""
            const player = document.getElementById('player');
            const ep1 = document.getElementById('ep1');
            ep1.remove();
            const ep2 = document.createElement('video');
            ep2.id = 'ep2';
            player.appendChild(ep2);
            await new Promise(r => setTimeout(r, 20));
            return {
                fsEl: document.fullscreenElement && document.fullscreenElement.id,
                hasTarget: player.classList.contains('__scena-fs-target'),
                isDomFs: window.__scenaMedia.isDOMFullscreen()
            };
        """, in: webView)
        #expect(afterSwap?["fsEl"] as? String == "player")
        #expect(afterSwap?["hasTarget"] as? Bool == true)
        #expect(afterSwap?["isDomFs"] as? Bool == true)

        // Escape exits DOM fullscreen and removes classes.
        let afterEscape = try await webView.evaluateJavaScript("""
        (() => {
            const player = document.getElementById('player');
            const anc = document.getElementById('ancestor');
            player.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }));
            return {
                fsElNull: document.fullscreenElement === null,
                isFs: document.fullscreen,
                hasTarget: player.classList.contains('__scena-fs-target'),
                hasAncestor: anc.classList.contains('__scena-fs-ancestor'),
                hasRoot: document.documentElement.classList.contains('__scena-fs-root'),
                fsEvents: window.__fsEvents,
                isDomFs: window.__scenaMedia.isDOMFullscreen()
            };
        })()
        """) as? [String: Any]
        #expect(afterEscape?["fsElNull"] as? Bool == true)
        #expect(afterEscape?["isFs"] as? Bool == false)
        #expect(afterEscape?["hasTarget"] as? Bool == false)
        #expect(afterEscape?["hasAncestor"] as? Bool == false)
        #expect(afterEscape?["hasRoot"] as? Bool == false)
        #expect((afterEscape?["fsEvents"] as? NSNumber)?.intValue == 2)
        #expect(afterEscape?["isDomFs"] as? Bool == false)

        // Host exit clears active fullscreen without stalling.
        let afterHostExit = try await runAsyncJS("""
            const player = document.getElementById('player');
            await player.requestFullscreen();
            window.__scenaMedia.exitFullscreenFromHost();
            return {
                fsElNull: document.fullscreenElement === null,
                hasTarget: player.classList.contains('__scena-fs-target'),
                isDomFs: window.__scenaMedia.isDOMFullscreen()
            };
        """, in: webView)
        #expect(afterHostExit?["fsElNull"] as? Bool == true)
        #expect(afterHostExit?["hasTarget"] as? Bool == false)
        #expect(afterHostExit?["isDomFs"] as? Bool == false)

        // Detaching fsTarget itself gracefully exits fullscreen via MutationObserver.
        let afterDetach = try await runAsyncJS("""
            const temp = document.createElement('div');
            temp.id = 'temp-fs';
            document.body.appendChild(temp);
            await temp.requestFullscreen();
            temp.remove();
            await new Promise(r => setTimeout(r, 20));
            return {
                fsElNull: document.fullscreenElement === null,
                isDomFs: window.__scenaMedia.isDOMFullscreen(),
                hasRoot: document.documentElement.classList.contains('__scena-fs-root')
            };
        """, in: webView)
        #expect(afterDetach?["fsElNull"] as? Bool == true)
        #expect(afterDetach?["isDomFs"] as? Bool == false)
        #expect(afterDetach?["hasRoot"] as? Bool == false)

        // setIframeFullscreen expands and collapses the iframe cleanly in the top frame.
        let iframeState = try await webView.evaluateJavaScript("""
        (() => {
            const frame = document.getElementById('embed');
            window.__scenaMedia.setIframeFullscreen(true, null);
            const entered = frame.classList.contains('__scena-fs-target') && window.__scenaMedia.isDOMFullscreen();
            window.__scenaMedia.setIframeFullscreen(false);
            const exited = !frame.classList.contains('__scena-fs-target') && !window.__scenaMedia.isDOMFullscreen();
            return { entered, exited };
        })()
        """) as? [String: Any]
        #expect(iframeState?["entered"] as? Bool == true)
        #expect(iframeState?["exited"] as? Bool == true)
    }
}

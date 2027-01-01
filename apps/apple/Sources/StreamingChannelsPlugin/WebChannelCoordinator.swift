import AppKit
import Foundation
import Observation
import os
import ScenaDesignSystem
import SwiftUI
import WebChannelCore
import WebKit

@MainActor
final class WebChannelCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    static let maxWebContentCrashRetries = 2
    static let crashBudgetDecaySeconds: TimeInterval = 60
    private static let authLoginPathTokens = ["/login", "/signin", "/ap/signin", "/auth"]

    var descriptor: WebChannelDescriptor
    let state: WebChannelSessionState
    let extraAllowedHostsProvider: @MainActor (String) -> [String]
    let isVisibleProvider: @MainActor () -> Bool
    let isPlayingProvider: @MainActor () -> Bool
    let onNotice: @MainActor (String) -> Void
    let onDidCommit: (@MainActor (WKWebView) -> Void)?
    let onDidFinish: (@MainActor (WKWebView) -> Void)?
    let onRouteExternalURL: (@MainActor (_ url: URL, _ sourceChannelID: String) -> String?)?
    let onCreateAuthPopup: (@MainActor (WKWebViewConfiguration, WebChannelDescriptor, String?) -> WKWebView?)?
    private(set) var webContentCrashRecoveryCount: Int = 0
    private var lastHealthyLoadAt: Date?

    init(
        descriptor: WebChannelDescriptor,
        state: WebChannelSessionState,
        extraAllowedHostsProvider: @escaping @MainActor (String) -> [String] = { _ in [] },
        isVisibleProvider: @escaping @MainActor () -> Bool = { true },
        isPlayingProvider: @escaping @MainActor () -> Bool = { false },
        onNotice: @escaping @MainActor (String) -> Void,
        onDidCommit: (@MainActor (WKWebView) -> Void)? = nil,
        onDidFinish: (@MainActor (WKWebView) -> Void)? = nil,
        onRouteExternalURL: (@MainActor (_ url: URL, _ sourceChannelID: String) -> String?)? = nil,
        onCreateAuthPopup: (@MainActor (WKWebViewConfiguration, WebChannelDescriptor, String?) -> WKWebView?)? = nil
    ) {
        self.descriptor = descriptor
        self.state = state
        self.extraAllowedHostsProvider = extraAllowedHostsProvider
        self.isVisibleProvider = isVisibleProvider
        self.isPlayingProvider = isPlayingProvider
        self.onNotice = onNotice
        self.onDidCommit = onDidCommit
        self.onDidFinish = onDidFinish
        self.onRouteExternalURL = onRouteExternalURL
        self.onCreateAuthPopup = onCreateAuthPopup
    }

    func resetCrashRecoveryBudget() {
        webContentCrashRecoveryCount = 0
        state.webContentCrashCount = 0
    }

    func noteHealthyLoad(at date: Date = Date()) {
        lastHealthyLoadAt = date
    }

    static func isLikelyAuthLoginPage(url: URL?, statusCode: Int) -> Bool {
        guard statusCode == 401, let path = url?.path.lowercased() else {
            return false
        }
        return authLoginPathTokens.contains(where: { path.contains($0) })
    }

    func handleMainFrameHTTPResponse(statusCode: Int, url: URL?) {
        state.lastHTTPStatusCode = statusCode
        guard statusCode >= 400 else { return }
        guard !Self.isLikelyAuthLoginPage(url: url, statusCode: statusCode) else {
            webChannelLogger.info("Allowing auth response HTTP \(statusCode) for \(self.descriptor.id, privacy: .public) at \(url?.host ?? "unknown", privacy: .public)")
            return
        }
        let host = url?.host ?? descriptor.name
        let message = "\(descriptor.name) returned HTTP \(statusCode) from \(host). Click Reload to try again."
        webChannelLogger.error("Main-frame HTTP \(statusCode) for \(self.descriptor.id, privacy: .public) at \(host, privacy: .public)")
        state.lastError = message
    }

    @discardableResult
    func handleWebContentProcessTermination(now: Date = Date(), reload: () -> Void) -> Bool {
        if let healthyAt = lastHealthyLoadAt, now.timeIntervalSince(healthyAt) >= Self.crashBudgetDecaySeconds {
            resetCrashRecoveryBudget()
        }
        lastHealthyLoadAt = nil

        if !isVisibleProvider() && !isPlayingProvider() {
            webChannelLogger.info("Hidden WebContent process terminated for \(self.descriptor.id, privacy: .public); deferring reload until activation")
            state.isLoading = false
            state.needsReloadOnActivation = true
            return false
        }

        webContentCrashRecoveryCount += 1
        state.webContentCrashCount = webContentCrashRecoveryCount
        if webContentCrashRecoveryCount <= Self.maxWebContentCrashRetries {
            let attempt = webContentCrashRecoveryCount
            webChannelLogger.error("WebContent process terminated for \(self.descriptor.id, privacy: .public); auto-reloading \(attempt)/\(Self.maxWebContentCrashRetries)")
            state.isLoading = true
            state.lastError = nil
            onNotice("Reloading \(descriptor.name) after renderer restart (\(attempt)/\(Self.maxWebContentCrashRetries))…")
            reload()
            return true
        }
        webChannelLogger.error("WebContent process terminated repeatedly for \(self.descriptor.id, privacy: .public); halting auto-reload")
        state.isLoading = false
        state.lastError = "\(descriptor.name) stopped responding after repeated crashes. Click Reload to try again."
        return false
    }

    func handleNavigationDecision(
        _ decision: WebChannelNavigationDecision,
        url: URL,
        isMainFrame: Bool,
        navigationType: WKNavigationType
    ) -> WKNavigationActionPolicy {
        switch decision {
        case .allow:
            return .allow
        case .openExternally:
            if isMainFrame {
                if navigationType == .linkActivated {
                    if let routedName = onRouteExternalURL?(url, descriptor.id) {
                        onNotice(ScenaLocalized.webChannelOpenedIn(routedName))
                    } else {
                        NSWorkspace.shared.open(url)
                        onNotice(ScenaLocalized.webChannelOpenedExternalBrowser)
                    }
                } else {
                    let host = url.host ?? url.absoluteString
                    webChannelLogger.error("Blocked main-frame redirect for \(self.descriptor.id, privacy: .public) to \(host, privacy: .public)")
                    state.isLoading = false
                    state.lastBlockedHost = url.host
                    state.lastBlockedURL = url
                    state.lastError = ScenaLocalized.webChannelBlockedRedirect(host, channelName: descriptor.name)
                }
            }
            return .cancel
        case .block(let reason):
            if isMainFrame {
                webChannelLogger.error("Blocked main-frame navigation for \(self.descriptor.id, privacy: .public): \(reason, privacy: .public)")
                state.isLoading = false
                state.lastError = reason
            } else {
                webChannelLogger.warning("Blocked subframe navigation for \(self.descriptor.id, privacy: .public): \(reason, privacy: .public)")
            }
            return .cancel
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.shouldPerformDownload {
            webChannelLogger.warning("Blocked unsolicited download navigation for \(self.descriptor.id, privacy: .public)")
            decisionHandler(.cancel)
            return
        }
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }

        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let decision = WebChannelNavigationPolicy.decide(
            url: url,
            descriptor: descriptor,
            activeRegionID: state.activeRegionID,
            isMainFrame: isMainFrame,
            extraAllowedHosts: extraAllowedHostsProvider(descriptor.id)
        )
        decisionHandler(
            handleNavigationDecision(
                decision,
                url: url,
                isMainFrame: isMainFrame,
                navigationType: navigationAction.navigationType
            )
        )
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
    ) {
        if !navigationResponse.canShowMIMEType {
            webChannelLogger.warning("Blocked unsupported MIME download for \(self.descriptor.id, privacy: .public): \(navigationResponse.response.mimeType ?? "unknown", privacy: .public)")
            decisionHandler(.cancel)
            return
        }
        if navigationResponse.isForMainFrame,
           let httpResponse = navigationResponse.response as? HTTPURLResponse {
            handleMainFrameHTTPResponse(statusCode: httpResponse.statusCode, url: httpResponse.url)
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
        download.cancel { _ in }
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
        download.cancel { _ in }
    }

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping @MainActor (URL?) -> Void
    ) {
        webChannelLogger.warning("Denied download destination for \(self.descriptor.id, privacy: .public): \(suggestedFilename, privacy: .public)")
        completionHandler(nil)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        handleWebContentProcessTermination {
            webView.reload()
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        state.isLoading = true
        state.hasCommittedNavigation = false
        state.lastError = nil
        state.lastBlockedHost = nil
        state.lastBlockedURL = nil
        state.lastHTTPStatusCode = nil
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        state.hasCommittedNavigation = true
        state.nowPlayingTitle = nil
        state.nowPlayingArtist = nil
        state.nowPlayingArtworkURL = nil
        state.mediaCurrentTime = 0
        state.mediaDuration = 0
        onDidCommit?(webView)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        state.isLoading = false
        state.hasCommittedNavigation = true
        state.needsReloadOnActivation = false
        state.currentURL = webView.url
        if let title = webView.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            state.pageTitle = title
        }
        noteHealthyLoad()
        if let pendingY = state.pendingRestoreScrollY, pendingY > 0 {
            state.pendingRestoreScrollY = nil
            let targetY = Int(pendingY.rounded())
            webView.evaluateJavaScript("window.scrollTo(0, \(targetY));", completionHandler: nil)
        }
        onDidFinish?(webView)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleLoadError(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleLoadError(error)
    }

    private func handleLoadError(_ error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        // WebKit emits code 102 when a navigation policy delegate intentionally cancels a load.
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 {
            return
        }
        webChannelLogger.error("Load failed for \(self.descriptor.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
        state.isLoading = false
        state.lastError = error.localizedDescription
    }

    @discardableResult
    func handleCreateWebViewDecision(
        _ decision: WebChannelNavigationDecision,
        url: URL,
        navigationType: WKNavigationType,
        loadInPlace: () -> Void,
        openExternal: (URL) -> Void = { NSWorkspace.shared.open($0) },
        routeExternal: ((URL) -> String?)? = nil
    ) -> Bool {
        switch decision {
        case .allow:
            loadInPlace()
            return true
        case .openExternally:
            if navigationType == .linkActivated {
                if let routedName = routeExternal?(url) {
                    onNotice(ScenaLocalized.webChannelOpenedIn(routedName))
                    return true
                }
                openExternal(url)
                onNotice(ScenaLocalized.webChannelOpenedExternalBrowser)
                return true
            }
            let host = url.host ?? url.absoluteString
            webChannelLogger.error("Blocked popup navigation for \(self.descriptor.id, privacy: .public) to \(host, privacy: .public)")
            state.lastBlockedHost = url.host
            state.lastBlockedURL = url
            state.lastError = ScenaLocalized.webChannelBlockedPopup(host, channelName: descriptor.name)
            return false
        case .block(let reason):
            state.lastError = reason
            return false
        }
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let url = navigationAction.request.url else {
            return onCreateAuthPopup?(configuration, descriptor, state.activeRegionID)
        }
        if WebChannelNavigationPolicy.isAuthPopupRequest(url: url, descriptor: descriptor) {
            return onCreateAuthPopup?(configuration, descriptor, state.activeRegionID)
        }
        let decision = WebChannelNavigationPolicy.decide(
            url: url,
            descriptor: descriptor,
            activeRegionID: state.activeRegionID,
            isMainFrame: true,
            extraAllowedHosts: extraAllowedHostsProvider(descriptor.id)
        )
        handleCreateWebViewDecision(
            decision,
            url: url,
            navigationType: navigationAction.navigationType,
            loadInPlace: { webView.load(navigationAction.request) },
            routeExternal: { [weak self] targetURL in
                guard let self else { return nil }
                return self.onRouteExternalURL?(targetURL, self.descriptor.id)
            }
        )
        return nil
    }

    static func presentAlertSheet(
        alert: NSAlert,
        in window: NSWindow?,
        onResponse: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) {
        guard let window else {
            onResponse(.alertSecondButtonReturn)
            return
        }
        alert.beginSheetModal(for: window) { response in
            Task { @MainActor in
                onResponse(response)
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor () -> Void
    ) {
        guard let window = webView.window else {
            completionHandler()
            return
        }
        let alert = NSAlert()
        alert.messageText = descriptor.name
        alert.informativeText = message
        alert.addButton(withTitle: ScenaLocalized.panelOK)
        Self.presentAlertSheet(alert: alert, in: window) { _ in
            completionHandler()
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (Bool) -> Void
    ) {
        guard let window = webView.window else {
            completionHandler(false)
            return
        }
        let alert = NSAlert()
        alert.messageText = descriptor.name
        alert.informativeText = message
        alert.addButton(withTitle: ScenaLocalized.panelOK)
        alert.addButton(withTitle: ScenaLocalized.panelCancel)
        Self.presentAlertSheet(alert: alert, in: window) { response in
            completionHandler(response == .alertFirstButtonReturn)
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (String?) -> Void
    ) {
        guard let window = webView.window else {
            completionHandler(nil)
            return
        }
        let alert = NSAlert()
        alert.messageText = descriptor.name
        alert.informativeText = prompt
        alert.addButton(withTitle: ScenaLocalized.panelOK)
        alert.addButton(withTitle: ScenaLocalized.panelCancel)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = defaultText ?? ""
        alert.accessoryView = field
        alert.layout()
        alert.window.initialFirstResponder = field
        Self.presentAlertSheet(alert: alert, in: window) { response in
            if response == .alertFirstButtonReturn {
                completionHandler(field.stringValue)
            } else {
                completionHandler(nil)
            }
        }
    }
}

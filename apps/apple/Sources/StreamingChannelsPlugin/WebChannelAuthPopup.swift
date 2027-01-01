import AppKit
import Foundation
import Observation
import os
import ScenaDesignSystem
import SwiftUI
import WebChannelCore
import WebKit

extension WebChannelSessionPool {
    public func authPopup(id: UUID) -> WebChannelAuthPopup? {
        authPopupsByID[id]
    }

    public var activeAuthPopupCount: Int {
        authPopupsByID.count
    }

    public func closeAuthPopup(id: UUID) {
        guard let popup = authPopupsByID.removeValue(forKey: id) else { return }
        authPopupIDsByChannel[popup.channelID]?.remove(id)
        if authPopupIDsByChannel[popup.channelID]?.isEmpty == true {
            authPopupIDsByChannel.removeValue(forKey: popup.channelID)
        }
        popup.closeAndCleanup()
        if sessionsByID.count > maxLiveWebViews {
            evictSessionsToFit(targetMaxCount: maxLiveWebViews, excluding: activeChannelID)
        }
    }

    func closeAuthPopups(for channelID: String) {
        guard let ids = authPopupIDsByChannel.removeValue(forKey: channelID) else { return }
        for id in ids {
            authPopupsByID.removeValue(forKey: id)?.closeAndCleanup()
        }
        if sessionsByID.count > maxLiveWebViews {
            evictSessionsToFit(targetMaxCount: maxLiveWebViews, excluding: activeChannelID)
        }
    }

    func createAuthPopup(
        configuration: WKWebViewConfiguration,
        descriptor: WebChannelDescriptor,
        activeRegionID: String?,
        parentUserAgent: String? = nil
    ) -> WKWebView {
        let popupID = UUID()
        let controller = WebChannelAuthPopupController(
            configuration: configuration,
            descriptor: descriptor,
            activeRegionID: activeRegionID,
            parentUserAgent: parentUserAgent ?? explicitUserAgentOverride(for: descriptor),
            extraAllowedHostsProvider: { [weak self] channelID in
                self?.preferencesStore.extraAllowedHosts(for: channelID) ?? []
            },
            onNotice: { [weak self] msg in
                self?.showTransientNotice(msg, for: descriptor.id)
            },
            onCreateNestedPopup: { [weak self] nestedConfig, desc, regionID, ua in
                self?.createAuthPopup(
                    configuration: nestedConfig,
                    descriptor: desc,
                    activeRegionID: regionID,
                    parentUserAgent: ua
                )
            }
        ) { [weak self] in
            self?.closeAuthPopup(id: popupID)
        }
        let popup = WebChannelAuthPopup(
            id: popupID,
            channelID: descriptor.id,
            title: ScenaLocalized.webChannelSignInTitle(descriptor.name),
            controller: controller
        )
        authPopupsByID[popupID] = popup
        authPopupIDsByChannel[descriptor.id, default: []].insert(popupID)
        onOpenAuthPopupWindow?(popupID)
        return popup.webView
    }

}

@MainActor
@Observable
public final class WebChannelAuthPopup: Identifiable {
    public let id: UUID
    public let channelID: String
    public let title: String
    public var isClosed: Bool = false
    let controller: WebChannelAuthPopupController
    public var webView: WKWebView { controller.webView }

    fileprivate init(
        id: UUID,
        channelID: String,
        title: String,
        controller: WebChannelAuthPopupController
    ) {
        self.id = id
        self.channelID = channelID
        self.title = title
        self.controller = controller
    }

    fileprivate func closeAndCleanup() {
        guard !isClosed else { return }
        isClosed = true
        controller.closeAndCleanup()
    }
}

public struct WebChannelAuthPopupView: View {
    public let popup: WebChannelAuthPopup
    public let onClose: () -> Void
    @Environment(\.dismiss) private var dismiss

    public init(popup: WebChannelAuthPopup, onClose: @escaping () -> Void) {
        self.popup = popup
        self.onClose = onClose
    }

    public var body: some View {
        WebChannelPopupWebViewHost(webView: popup.webView)
            .frame(
                minWidth: ScenaTokens.Space.addChannelSheetWidth,
                idealWidth: ScenaTokens.Space.channelSettingsSheetWidth,
                minHeight: ScenaTokens.Space.channelSettingsSheetHeight,
                idealHeight: ScenaTokens.Space.settingsMinHeight
            )
            .navigationTitle(popup.title)
            .onChange(of: popup.isClosed) { _, closed in
                if closed {
                    dismiss()
                }
            }
            .onDisappear {
                onClose()
            }
    }
}

private struct WebChannelPopupWebViewHost: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: .zero)
        mount(into: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        mount(into: container)
    }

    static func dismantleNSView(_ container: NSView, coordinator: ()) {
        for subview in container.subviews {
            subview.removeFromSuperview()
        }
    }

    private func mount(into container: NSView) {
        guard webView.superview !== container else { return }
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.topAnchor.constraint(equalTo: container.topAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
    }
}

@MainActor
final class WebChannelAuthPopupController: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let descriptor: WebChannelDescriptor
    let activeRegionID: String?
    let extraAllowedHostsProvider: @MainActor (String) -> [String]
    let onNotice: (@MainActor (String) -> Void)?
    let onCreateNestedPopup: (@MainActor (WKWebViewConfiguration, WebChannelDescriptor, String?, String?) -> WKWebView?)?
    let webView: WKWebView
    private var onClose: (@MainActor () -> Void)?
    private var isClosed = false

    init(
        configuration: WKWebViewConfiguration,
        descriptor: WebChannelDescriptor,
        activeRegionID: String?,
        parentUserAgent: String? = nil,
        extraAllowedHostsProvider: @escaping @MainActor (String) -> [String],
        onNotice: (@MainActor (String) -> Void)? = nil,
        onCreateNestedPopup: (@MainActor (WKWebViewConfiguration, WebChannelDescriptor, String?, String?) -> WKWebView?)? = nil,
        onClose: @escaping @MainActor () -> Void
    ) {
        self.descriptor = descriptor
        self.activeRegionID = activeRegionID
        self.extraAllowedHostsProvider = extraAllowedHostsProvider
        self.onNotice = onNotice
        self.onCreateNestedPopup = onCreateNestedPopup
        self.onClose = onClose

        let popupWebView = WKWebView(frame: .zero, configuration: configuration)
        popupWebView.customUserAgent = parentUserAgent
        popupWebView.allowsBackForwardNavigationGestures = true
        self.webView = popupWebView

        super.init()
        popupWebView.navigationDelegate = self
        popupWebView.uiDelegate = self
    }

    func closeAndCleanup() {
        guard !isClosed else { return }
        isClosed = true
        let callback = onClose
        onClose = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
        callback?()
    }

    func webViewDidClose(_ webView: WKWebView) {
        closeAndCleanup()
    }

    private var isCurrentlyBlank: Bool {
        let raw = webView.url?.absoluteString.lowercased() ?? ""
        return raw.isEmpty || raw == "about:blank"
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.shouldPerformDownload {
            webChannelLogger.warning("Blocked unsolicited download navigation in auth popup for \(self.descriptor.id, privacy: .public)")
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
            activeRegionID: activeRegionID,
            isMainFrame: isMainFrame,
            allowCommonAuthHosts: true,
            extraAllowedHosts: extraAllowedHostsProvider(descriptor.id)
        )
        switch decision {
        case .allow:
            decisionHandler(.allow)
        case .openExternally:
            if isMainFrame && navigationAction.navigationType == .linkActivated {
                NSWorkspace.shared.open(url)
                if isCurrentlyBlank {
                    closeAndCleanup()
                }
            } else if isMainFrame && isCurrentlyBlank {
                onNotice?(ScenaLocalized.webChannelPopupBlocked(url.host ?? url.absoluteString))
                closeAndCleanup()
            }
            decisionHandler(.cancel)
        case .block:
            if isMainFrame {
                onNotice?(ScenaLocalized.webChannelPopupBlocked(url.host ?? url.absoluteString))
                if isCurrentlyBlank {
                    closeAndCleanup()
                }
            }
            decisionHandler(.cancel)
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
    ) {
        if !navigationResponse.canShowMIMEType {
            webChannelLogger.warning("Blocked unsupported MIME download in auth popup for \(self.descriptor.id, privacy: .public)")
            decisionHandler(.cancel)
            return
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
        webChannelLogger.warning("Denied auth popup download destination for \(self.descriptor.id, privacy: .public): \(suggestedFilename, privacy: .public)")
        completionHandler(nil)
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url,
           WebChannelNavigationPolicy.isAuthPopupRequest(url: url, descriptor: descriptor) {
            return onCreateNestedPopup?(configuration, descriptor, activeRegionID, webView.customUserAgent)
        }
        if let url = navigationAction.request.url {
            let decision = WebChannelNavigationPolicy.decide(
                url: url,
                descriptor: descriptor,
                activeRegionID: activeRegionID,
                isMainFrame: true,
                allowCommonAuthHosts: true,
                extraAllowedHosts: extraAllowedHostsProvider(descriptor.id)
            )
            switch decision {
            case .allow:
                webView.load(navigationAction.request)
            case .openExternally:
                if navigationAction.navigationType == .linkActivated {
                    NSWorkspace.shared.open(url)
                }
            case .block:
                onNotice?(ScenaLocalized.webChannelPopupBlocked(url.host ?? url.absoluteString))
            }
        }
        return nil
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
        WebChannelCoordinator.presentAlertSheet(alert: alert, in: window) { _ in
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
        WebChannelCoordinator.presentAlertSheet(alert: alert, in: window) { response in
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
        WebChannelCoordinator.presentAlertSheet(alert: alert, in: window) { response in
            completionHandler(response == .alertFirstButtonReturn ? field.stringValue : nil)
        }
    }
}


import AppKit
import ScenaDesignSystem
import SwiftUI
import WebChannelCore
import WebKit

/// Full-bleed streaming channel canvas hosted directly beneath Scena's single unified Liquid Glass toolbar.
public struct WebChannelStageView: View {
    public let descriptor: WebChannelDescriptor
    public let pluginDirectoryURL: URL?
    public let isEdgeToEdge: Bool
    @Bindable public var pool: WebChannelSessionPool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isFindFieldFocused: Bool
    @State private var isDebouncedLoadingVisible: Bool = false

    public init(
        descriptor: WebChannelDescriptor,
        pluginDirectoryURL: URL? = nil,
        isEdgeToEdge: Bool = false,
        pool: WebChannelSessionPool
    ) {
        self.descriptor = descriptor
        self.pluginDirectoryURL = pluginDirectoryURL
        self.isEdgeToEdge = isEdgeToEdge
        self.pool = pool
    }

    private var clearConfirmationBinding: Binding<Bool> {
        Binding(
            get: { pool.pendingClearSessionChannelID == descriptor.id },
            set: { isPresented in
                if !isPresented && pool.pendingClearSessionChannelID == descriptor.id {
                    pool.pendingClearSessionChannelID = nil
                }
            }
        )
    }

    public var body: some View {
        let sessionState = pool.state(for: descriptor)
        let showsInitialLoadingIndicator = sessionState.isLoading
            && !sessionState.hasCommittedNavigation
            && sessionState.estimatedProgress < Self.initialLoadingIndicatorThreshold
            && sessionState.lastError == nil

        ZStack(alignment: .top) {
            ScenaTokens.Palette.canvasBackground(for: colorScheme)
                .ignoresSafeArea()

            WebChannelWebViewHost(
                descriptor: descriptor,
                pluginDirectoryURL: pluginDirectoryURL,
                colorScheme: colorScheme,
                pool: pool
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea(edges: (isEdgeToEdge || pool.activeWebFullscreenChannelID == descriptor.id) ? .all : [])

            if isDebouncedLoadingVisible && showsInitialLoadingIndicator {
                Group {
                    if reduceMotion {
                        Text(ScenaLocalized.webChannelLoading(descriptor.name))
                            .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium))
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView()
                            .controlSize(.regular)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
                .allowsHitTesting(false)
                .accessibilityLabel(ScenaLocalized.webChannelLoading(descriptor.name))
            }

            VStack(spacing: ScenaTokens.Space.none) {
                progressTrack(state: sessionState)

                if sessionState.isFindBarVisible {
                    findBar(state: sessionState)
                }

                if let errorMessage = sessionState.lastError {
                    errorBanner(message: errorMessage, blockedHost: sessionState.lastBlockedHost)
                }

                Spacer(minLength: ScenaTokens.Space.none)

                if let notice = sessionState.statusNotice {
                    Text(notice)
                        .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, ScenaTokens.Space.md)
                        .padding(.vertical, ScenaTokens.Space.sm)
                        .adaptiveGlass(in: Capsule())
                        .padding(.bottom, ScenaTokens.Space.base)
                        .transition(.opacity)
                }
            }
        }
        .animation(reduceMotion ? nil : ScenaTokens.Motion.subtleSnap, value: isDebouncedLoadingVisible && showsInitialLoadingIndicator)
        .task(id: showsInitialLoadingIndicator) {
            guard showsInitialLoadingIndicator else {
                isDebouncedLoadingVisible = false
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(400))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            isDebouncedLoadingVisible = true
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            pool.markChannelActive(descriptor.id)
        }
        .onDisappear {
            pool.markChannelInactive(descriptor.id)
        }
        .onChange(of: colorScheme) { _, _ in
            pool.refreshDarkThemeScripts()
        }
        .confirmationDialog(
            ScenaLocalized.webChannelSignOutConfirmTitle,
            isPresented: clearConfirmationBinding,
            titleVisibility: .visible
        ) {
            Button(ScenaLocalized.webChannelSignOutConfirmAction, role: .destructive) {
                Task {
                    await pool.clearSession(for: descriptor)
                }
            }
            Button(ScenaLocalized.openURLCancel, role: .cancel) {}
        } message: {
            Text(ScenaLocalized.webChannelSignOutMessage(descriptor.name))
        }
    }

    private static let initialLoadingIndicatorThreshold: Double = 0.25

    private func progressTrack(state: WebChannelSessionState) -> some View {
        GeometryReader { proxy in
            if state.isLoading {
                let fraction = max(0, min(1, state.estimatedProgress))
                Rectangle()
                    .fill(Color.accentColor)
                    .frame(width: proxy.size.width * fraction, height: ScenaTokens.Space.webProgressHeight)
            } else {
                Color.clear
            }
        }
        .frame(height: ScenaTokens.Space.webProgressHeight)
        .animation(reduceMotion ? nil : ScenaTokens.Motion.subtleSnap, value: state.estimatedProgress)
        .allowsHitTesting(false)
    }

    private func findBar(state: WebChannelSessionState) -> some View {
        HStack {
            Spacer()
            HStack(spacing: ScenaTokens.Space.xs) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: ScenaTokens.FontSize.caption))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                TextField(
                    ScenaLocalized.webChannelFindPlaceholder,
                    text: Binding(
                        get: { state.findQuery },
                        set: {
                            state.findQuery = $0
                            state.findDidMiss = false
                        }
                    )
                )
                .textFieldStyle(.plain)
                .font(.system(size: ScenaTokens.FontSize.footnote))
                .focused($isFindFieldFocused)
                .onSubmit {
                    pool.performFind(for: descriptor.id, backwards: false)
                }

                if state.findDidMiss {
                    Text("0")
                        .font(.system(size: ScenaTokens.FontSize.caption, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.orange)
                        .accessibilityLabel(ScenaLocalized.a11yZeroMatches)
                }

                Button {
                    pool.performFind(for: descriptor.id, backwards: true)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(ScenaLocalized.a11yFindPrevious)
                .accessibilityLabel(ScenaLocalized.a11yFindPrevious)

                Button {
                    pool.performFind(for: descriptor.id, backwards: false)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(ScenaLocalized.a11yFindNext)
                .accessibilityLabel(ScenaLocalized.a11yFindNext)

                Button {
                    state.isFindBarVisible = false
                    state.findDidMiss = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .keyboardShortcut(.cancelAction)
                .help(ScenaLocalized.actionDismiss)
                .accessibilityLabel(ScenaLocalized.actionDismiss)
            }
            .padding(.horizontal, ScenaTokens.Space.sm)
            .padding(.vertical, ScenaTokens.Space.badgePadV)
            .frame(width: ScenaTokens.Space.webFindBarWidth)
            .adaptiveGlass(in: Capsule())
            .padding(.top, ScenaTokens.Space.sm)
            .padding(.trailing, ScenaTokens.Space.md)
            .onAppear {
                isFindFieldFocused = true
            }
        }
    }

    private func errorBanner(message: String, blockedHost: String?) -> some View {
        HStack(spacing: ScenaTokens.Space.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            Text(message)
                .font(.system(size: ScenaTokens.FontSize.caption))
                .foregroundStyle(.primary)
                .lineLimit(2)

            Spacer()

            if let blockedHost {
                Button(ScenaLocalized.webChannelAllowBlockedHost(blockedHost)) {
                    pool.allowBlockedHostAndReload(for: descriptor)
                }
                .adaptiveGlassButton()
                .controlSize(.small)
                .accessibilityLabel(ScenaLocalized.webChannelAllowHostAndReload)
            }

            Button(ScenaLocalized.webChannelReload) {
                pool.reloadOrStop(for: descriptor.id)
            }
            .buttonStyle(.borderless)
            .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium))

            Button {
                pool.clearError(for: descriptor.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: ScenaTokens.FontSize.caption))
                    .frame(width: ScenaTokens.Space.controlSm, height: ScenaTokens.Space.controlSm)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(ScenaLocalized.a11yDismissError)
            .accessibilityLabel(ScenaLocalized.a11yDismissError)
        }
        .padding(.horizontal, ScenaTokens.Space.md)
        .padding(.vertical, ScenaTokens.Space.xs)
        .background(ScenaTokens.Palette.cardSurface(for: colorScheme))
    }
}

private struct WebChannelWebViewHost: NSViewRepresentable {
    let descriptor: WebChannelDescriptor
    let pluginDirectoryURL: URL?
    let colorScheme: ColorScheme
    let pool: WebChannelSessionPool

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: .zero)
        container.wantsLayer = true
        mountPooledWebView(into: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        mountPooledWebView(into: container)
    }

    static func dismantleNSView(_ container: NSView, coordinator: ()) {
        // Detach without destroying the WKWebView so playback continues in WebChannelSessionPool.
        for subview in container.subviews {
            subview.removeFromSuperview()
        }
    }

    private func mountPooledWebView(into container: NSView) {
        let webView = pool.webView(for: descriptor, pluginDirectoryURL: pluginDirectoryURL)
        WebChannelSessionPool.configureBackground(
            for: webView,
            isDark: pool.preferDarkThemeOnWebChannels
        )
        guard webView.superview !== container else { return }
        if let existingWindow = webView.window,
           NSStringFromClass(type(of: existingWindow)).contains("FullScreen") {
            return
        }
        for existing in container.subviews where existing !== webView {
            existing.removeFromSuperview()
        }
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

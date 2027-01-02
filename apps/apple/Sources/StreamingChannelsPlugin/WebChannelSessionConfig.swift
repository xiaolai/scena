import AppKit
import Foundation
import Observation
import os
import ScenaDesignSystem
import SwiftUI
import WebChannelCore
import WebKit

extension WebChannelSessionPool {
    public func activeRegionID(for descriptor: WebChannelDescriptor) -> String? {
        resolvedRegionID(for: descriptor)
    }

    public func customUserAgentOverride(for channelID: String) -> String {
        preferencesStore.preference(for: channelID).customUserAgent ?? ""
    }

    public func explicitUserAgentOverride(for descriptor: WebChannelDescriptor) -> String? {
        let override = preferencesStore.preference(for: descriptor.id).customUserAgent
        return descriptor.explicitUserAgentOverride(override: override)
    }

    public func effectiveUserAgent(for descriptor: WebChannelDescriptor) -> String {
        let override = preferencesStore.preference(for: descriptor.id).customUserAgent
        return descriptor.effectiveUserAgent(override: override)
    }

    public static func darkThemeBootstrapScript(
        for descriptor: WebChannelDescriptor,
        isDark: Bool
    ) -> String? {
        guard isDark else { return nil }
        let config = descriptor.darkTheme
        if config?.colorScheme == "auto"
            && (config?.cookies.isEmpty ?? true)
            && (config?.localStorage.isEmpty ?? true) {
            return nil
        }

        func jsonLiteral<T: Encodable>(_ value: T, fallback: String) -> String {
            guard let data = try? JSONEncoder().encode(value),
                  let literal = String(data: data, encoding: .utf8) else {
                return fallback
            }
            return literal
        }

        let applyColorScheme = (config?.colorScheme ?? "dark") == "dark"
        let encodedCookies = jsonLiteral(config?.cookies ?? [], fallback: "[]")
        let encodedStorage = jsonLiteral(config?.localStorage ?? [:], fallback: "{}")
        let encodedPrimaryHosts = jsonLiteral(descriptor.primaryLinkHosts, fallback: "[]")

        return """
        (() => {
            try {
                const cookieHints = \(encodedCookies);
                const storageHints = \(encodedStorage);
                const primaryHosts = \(encodedPrimaryHosts);
                const applyColorScheme = \(applyColorScheme ? "true" : "false");

                function isPrimaryChannelHost() {
                    const host = (window.location && window.location.hostname || '').toLowerCase();
                    if (!host || !Array.isArray(primaryHosts) || primaryHosts.length === 0) { return false; }
                    return primaryHosts.some(p => {
                        const pattern = String(p || '').toLowerCase();
                        return pattern && (host === pattern || host.endsWith('.' + pattern));
                    });
                }

                function ensureColorScheme() {
                    if (!applyColorScheme) { return; }
                    if (document.documentElement) {
                        document.documentElement.style.colorScheme = 'dark';
                    }
                    const head = document.head || document.documentElement;
                    if (!head) { return; }
                    let meta = document.querySelector('meta[name="color-scheme"]');
                    if (!meta) {
                        meta = document.createElement('meta');
                        meta.setAttribute('name', 'color-scheme');
                        meta.setAttribute('data-scena-color-scheme', '1');
                        meta.setAttribute('content', 'dark');
                        head.appendChild(meta);
                    } else if (meta.getAttribute('data-scena-color-scheme') === '1') {
                        meta.setAttribute('content', 'dark');
                    }
                }

                function applyCookies() {
                    if (!isPrimaryChannelHost() || !Array.isArray(cookieHints) || cookieHints.length === 0) { return; }
                    const raw = document.cookie || '';
                    const pairs = raw.split(';').map(s => s.trim()).filter(Boolean);
                    for (const hint of cookieHints) {
                        if (!hint || !hint.name || !hint.value) { continue; }
                        const prefix = hint.name + '=';
                        const existing = pairs.find(p => p.startsWith(prefix));
                        const existingVal = existing ? existing.slice(prefix.length) : '';
                        const skips = Array.isArray(hint.skipIfContains) ? hint.skipIfContains : [];
                        if (existingVal && skips.some(tok => tok && existingVal.includes(tok))) {
                            continue;
                        }
                        if (hint.name === 'PREF' && existingVal && existingVal.includes('f6=')) {
                            continue;
                        }
                        if (existingVal && existingVal.includes(hint.value)) {
                            continue;
                        }
                        let nextVal = hint.value;
                        if (existingVal && hint.mergeSeparator) {
                            nextVal = existingVal + hint.mergeSeparator + hint.value;
                        }
                        document.cookie = hint.name + '=' + nextVal + '; path=/; max-age=31536000; SameSite=Lax; Secure';
                    }
                }

                function applyStorage() {
                    if (!isPrimaryChannelHost() || !storageHints || typeof storageHints !== 'object') { return; }
                    for (const [key, val] of Object.entries(storageHints)) {
                        try {
                            if (window.localStorage && window.localStorage.getItem(key) === null) {
                                window.localStorage.setItem(key, val);
                            }
                        } catch (e) {}
                    }
                }

                applyCookies();
                applyStorage();
                ensureColorScheme();
                if (!document.head && document.addEventListener) {
                    document.addEventListener('DOMContentLoaded', ensureColorScheme, { once: true });
                }
            } catch (e) {}
        })();
        """
    }

    public static func darkThemeCleanupScript(for descriptor: WebChannelDescriptor) -> String {
        func jsonLiteral<T: Encodable>(_ value: T, fallback: String) -> String {
            guard let data = try? JSONEncoder().encode(value),
                  let literal = String(data: data, encoding: .utf8) else {
                return fallback
            }
            return literal
        }
        let config = descriptor.darkTheme
        let encodedCookies = jsonLiteral(config?.cookies ?? [], fallback: "[]")
        let encodedStorage = jsonLiteral(config?.localStorage ?? [:], fallback: "{}")
        let encodedPrimaryHosts = jsonLiteral(descriptor.primaryLinkHosts, fallback: "[]")
        return """
        (() => {
            try {
                if (document.documentElement && document.documentElement.style.colorScheme === 'dark') {
                    document.documentElement.style.colorScheme = '';
                }
                const meta = document.querySelector('meta[data-scena-color-scheme="1"]');
                if (meta && meta.parentNode) { meta.parentNode.removeChild(meta); }
                const primaryHosts = \(encodedPrimaryHosts);
                const host = (window.location && window.location.hostname || '').toLowerCase();
                const isPrimary = host && Array.isArray(primaryHosts) && primaryHosts.some(p => {
                    const pattern = String(p || '').toLowerCase();
                    return pattern && (host === pattern || host.endsWith('.' + pattern));
                });
                if (!isPrimary) { return; }
                const storageHints = \(encodedStorage);
                for (const [key, val] of Object.entries(storageHints || {})) {
                    try {
                        if (window.localStorage && window.localStorage.getItem(key) === val) {
                            window.localStorage.removeItem(key);
                        }
                    } catch (e) {}
                }
                const cookieHints = \(encodedCookies);
                const raw = document.cookie || '';
                const pairs = raw.split(';').map(s => s.trim()).filter(Boolean);
                for (const hint of (cookieHints || [])) {
                    if (!hint || !hint.name || !hint.value) { continue; }
                    const prefix = hint.name + '=';
                    const existing = pairs.find(p => p.startsWith(prefix));
                    if (!existing) { continue; }
                    const val = existing.slice(prefix.length);
                    if (val === hint.value) {
                        document.cookie = hint.name + '=; path=/; max-age=0; SameSite=Lax; Secure';
                    } else if (hint.mergeSeparator) {
                        const parts = val.split(hint.mergeSeparator);
                        if (parts.includes(hint.value)) {
                            const filtered = parts.filter(part => part && part !== hint.value).join(hint.mergeSeparator);
                            if (filtered) {
                                document.cookie = hint.name + '=' + filtered + '; path=/; max-age=31536000; SameSite=Lax; Secure';
                            } else {
                                document.cookie = hint.name + '=; path=/; max-age=0; SameSite=Lax; Secure';
                            }
                        }
                    }
                }
            } catch (e) {}
        })();
        """
    }

    public struct DarkThemeCookieMutation: Equatable, Sendable {
        public enum Action: Equatable, Sendable {
            case set
            case delete
        }

        public let action: Action
        public let cookie: HTTPCookie

        public init(action: Action, cookie: HTTPCookie) {
            self.action = action
            self.cookie = cookie
        }

        public static func == (lhs: DarkThemeCookieMutation, rhs: DarkThemeCookieMutation) -> Bool {
            lhs.action == rhs.action
                && lhs.cookie.name == rhs.cookie.name
                && lhs.cookie.value == rhs.cookie.value
                && lhs.cookie.domain == rhs.cookie.domain
                && lhs.cookie.path == rhs.cookie.path
        }
    }

    private static func cookieDomainMatches(_ rawDomain: String, host: String) -> Bool {
        let normalizedHost = host.lowercased()
        let trimmed = rawDomain.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !normalizedHost.isEmpty else { return false }
        if trimmed.hasPrefix(".") {
            let bare = String(trimmed.dropFirst())
            guard !bare.isEmpty else { return false }
            return normalizedHost == bare || normalizedHost.hasSuffix(".\(bare)")
        }
        return normalizedHost == trimmed
    }

    public static func resolveDarkThemeCookieMutations(
        for descriptor: WebChannelDescriptor,
        targetURL: URL?,
        selectedRegionID: String? = nil,
        existingCookies: [HTTPCookie],
        enabled: Bool,
        now: Date = Date()
    ) -> [DarkThemeCookieMutation] {
        guard let hints = descriptor.darkTheme?.cookies, !hints.isEmpty else {
            return []
        }
        let primaryHosts = descriptor.primaryLinkHosts.compactMap {
            WebChannelNavigationPolicy.normalizeHostPattern($0)
        }
        guard !primaryHosts.isEmpty else { return [] }

        func primaryHostIfValid(_ url: URL?) -> String? {
            guard let url,
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http",
                  let host = url.host?.lowercased(),
                  !host.isEmpty,
                  primaryHosts.contains(where: { WebChannelNavigationPolicy.hostMatches(host: host, pattern: $0) }) else {
                return nil
            }
            return host
        }

        guard let candidateHost = primaryHostIfValid(targetURL)
            ?? primaryHostIfValid(descriptor.effectiveHomeURL(selectedRegionID: selectedRegionID)) else {
            return []
        }

        var mutations: [DarkThemeCookieMutation] = []
        for hint in hints where !hint.name.isEmpty && !hint.value.isEmpty {
            let matchingCookies = existingCookies.filter { cookie in
                cookie.name == hint.name
                    && cookieDomainMatches(cookie.domain, host: candidateHost)
                    && (cookie.path.isEmpty || cookie.path == "/")
            }

            if enabled {
                let existing = matchingCookies.first
                let existingVal = existing?.value ?? ""
                if !existingVal.isEmpty && hint.skipIfContains.contains(where: { !$0.isEmpty && existingVal.contains($0) }) {
                    continue
                }
                if hint.name == "PREF" && !existingVal.isEmpty && existingVal.contains("f6=") {
                    continue
                }
                if !existingVal.isEmpty && existingVal.contains(hint.value) {
                    continue
                }
                let nextVal: String
                if !existingVal.isEmpty, let sep = hint.mergeSeparator, !sep.isEmpty {
                    nextVal = existingVal + sep + hint.value
                } else {
                    nextVal = hint.value
                }
                var props: [HTTPCookiePropertyKey: Any] = [
                    .name: hint.name,
                    .value: nextVal,
                    .domain: existing?.domain ?? candidateHost,
                    .path: (existing?.path.isEmpty == false ? existing!.path : "/"),
                    .secure: "TRUE",
                    .expires: now.addingTimeInterval(31_536_000),
                    .sameSitePolicy: HTTPCookieStringPolicy.sameSiteLax
                ]
                if let existingProps = existing?.properties {
                    for (key, value) in existingProps where props[key] == nil {
                        props[key] = value
                    }
                }
                if let cookie = HTTPCookie(properties: props) {
                    mutations.append(DarkThemeCookieMutation(action: .set, cookie: cookie))
                }
            } else {
                for existing in matchingCookies {
                    if existing.value == hint.value {
                        mutations.append(DarkThemeCookieMutation(action: .delete, cookie: existing))
                    } else if let sep = hint.mergeSeparator, !sep.isEmpty {
                        let parts = existing.value.components(separatedBy: sep)
                        guard parts.contains(hint.value) else { continue }
                        let filtered = parts.filter { !$0.isEmpty && $0 != hint.value }.joined(separator: sep)
                        if filtered.isEmpty {
                            mutations.append(DarkThemeCookieMutation(action: .delete, cookie: existing))
                        } else {
                            var props = existing.properties ?? [:]
                            props[.name] = existing.name
                            props[.value] = filtered
                            props[.domain] = existing.domain
                            props[.path] = existing.path.isEmpty ? "/" : existing.path
                            if let updated = HTTPCookie(properties: props) {
                                mutations.append(DarkThemeCookieMutation(action: .set, cookie: updated))
                            }
                        }
                    }
                }
            }
        }
        return mutations
    }

    public func refreshDarkThemeScripts() {
        applyDarkThemePreference(preferencesStore.preferDarkThemeOnWebChannels, persist: false)
    }

    public func applyDarkThemePreference(_ enabled: Bool, persist: Bool = true) {
        if persist {
            preferencesStore.preferDarkThemeOnWebChannels = enabled
        }
        darkThemeApplyGeneration &+= 1
        let generation = darkThemeApplyGeneration
        for task in darkThemeCookieTasks.values {
            task.cancel()
        }
        darkThemeCookieTasks.removeAll()

        for (channelID, session) in sessionsByID {
            Self.configureBackground(for: session.webView, isDark: enabled)
            rebuildUserScripts(for: session, darkThemeEnabled: enabled)

            let toggleJS: String
            if enabled, let bootstrap = Self.darkThemeBootstrapScript(for: session.descriptor, isDark: true) {
                toggleJS = bootstrap
            } else {
                toggleJS = Self.darkThemeCleanupScript(for: session.descriptor)
            }
            darkThemeScriptEvaluator(session.webView, toggleJS)

            if let hints = session.descriptor.darkTheme?.cookies, !hints.isEmpty {
                let webView = session.webView
                let descriptor = session.descriptor
                let selectedRegionID = session.state.activeRegionID
                let liveURL = webView.url.flatMap { $0.absoluteString == "about:blank" ? nil : $0 }
                let targetURL = liveURL ?? session.state.currentURL
                let cookieStore = webView.configuration.websiteDataStore.httpCookieStore
                let fetch = darkThemeCookieFetch
                let apply = darkThemeCookieApply
                darkThemeCookieTasks[channelID] = Task { @MainActor [weak self] in
                    let existing = await fetch(cookieStore)
                    guard let self,
                          !Task.isCancelled,
                          self.darkThemeApplyGeneration == generation,
                          self.sessionsByID[channelID]?.webView === webView else {
                        return
                    }
                    let mutations = Self.resolveDarkThemeCookieMutations(
                        for: descriptor,
                        targetURL: targetURL,
                        selectedRegionID: selectedRegionID,
                        existingCookies: existing,
                        enabled: enabled
                    )
                    if !mutations.isEmpty {
                        await apply(cookieStore, mutations)
                    }
                    if self.darkThemeApplyGeneration == generation {
                        self.darkThemeCookieTasks.removeValue(forKey: channelID)
                    }
                }
            }
        }
    }

    func rebuildUserScripts(for session: CachedWebChannelSession, darkThemeEnabled: Bool) {
        let controller = session.webView.configuration.userContentController
        controller.removeAllUserScripts()
        controller.addUserScript(
            WKUserScript(
                source: Self.initialMuteUserScript(muted: mutedChannelIDs.contains(session.descriptor.id)),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )
        controller.addUserScript(
            WKUserScript(
                source: Self.mediaBridgeUserScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )
        if darkThemeEnabled,
           let script = Self.darkThemeBootstrapScript(for: session.descriptor, isDark: true) {
            controller.addUserScript(
                WKUserScript(
                    source: script,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true
                )
            )
        }
        if let pluginDir = session.pluginDirectoryURL {
            injectOptionalPluginAssets(
                descriptor: session.descriptor,
                pluginDirectoryURL: pluginDir,
                into: controller,
                state: session.state,
                reportErrors: false
            )
        }
    }

    public static func configureBackground(for webView: WKWebView, isDark: Bool = true) {
        let targetAppearanceName: NSAppearance.Name = isDark ? .darkAqua : .aqua
        let targetColor = isDark
            ? ScenaTokens.Palette.obsidianUnderPageNSColor
            : ScenaTokens.Palette.lightUnderPageNSColor
        if webView.appearance?.name == targetAppearanceName
            && webView.underPageBackgroundColor == targetColor {
            return
        }
        let drawsBGSetter = NSSelectorFromString("setDrawsBackground:")
        let privateDrawsBGSetter = NSSelectorFromString("_setDrawsBackground:")
        if webView.responds(to: drawsBGSetter) || webView.responds(to: privateDrawsBGSetter) {
            webView.setValue(false, forKey: "drawsBackground")
        }
        webView.underPageBackgroundColor = targetColor
        webView.appearance = NSAppearance(named: targetAppearanceName)
    }

    public func effectiveDataStoreID(for descriptor: WebChannelDescriptor) -> UUID {
        let isSecret = isChannelSecretProvider(descriptor.id) || preferencesStore.isSecret(for: descriptor.id)
        let isolated = preferencesStore.useIsolatedProfile(for: descriptor.id)
        return descriptor.effectiveDataStoreID(isSecret: isSecret, useIsolatedProfile: isolated)
    }

    public func isUsingIsolatedProfile(for channelID: String) -> Bool {
        preferencesStore.useIsolatedProfile(for: channelID)
    }

    public func isUsingSharedStore(for descriptor: WebChannelDescriptor) -> Bool {
        let resolved = effectiveDataStoreID(for: descriptor)
        return resolved == WebChannelDescriptor.sharedDefaultDataStoreID
            || resolved == WebChannelDescriptor.sharedSecretDataStoreID
    }

    @discardableResult
    public func setUseIsolatedProfile(_ isolated: Bool, for descriptor: WebChannelDescriptor) -> Bool {
        guard preferencesStore.setUseIsolatedProfile(isolated, for: descriptor.id) else {
            return false
        }
        releaseSession(for: descriptor.id)
        return true
    }

    public func releaseSessionIfStoreChanged(for descriptor: WebChannelDescriptor) {
        guard let existing = sessionsByID[descriptor.id] else { return }
        if existing.effectiveDataStoreID != effectiveDataStoreID(for: descriptor) {
            releaseSession(for: descriptor.id)
        }
    }


    func resolvedRegionID(for descriptor: WebChannelDescriptor) -> String? {
        let saved = preferencesStore.preference(for: descriptor.id).regionID
        return descriptor.activeRegion(selectedID: saved)?.id
    }

}

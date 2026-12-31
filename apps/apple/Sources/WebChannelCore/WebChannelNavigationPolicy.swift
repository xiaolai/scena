import Foundation
import RatingsCore

public enum WebChannelNavigationDecision: Equatable, Sendable {
    case allow
    case openExternally
    case block(reason: String)
}

public enum WebChannelNavigationPolicy {
    /// Common OAuth/SSO identity providers permitted across web channel sign-in flows.
    public static let commonAuthHosts: [String] = [
        "accounts.google.com",
        "accounts.youtube.com",
        "apis.google.com",
        "oauth2.googleapis.com",
        "gds.google.com",
        "consent.google.com",
        "myaccount.google.com",
        "ssl.gstatic.com",
        "gstatic.com",
        "appleid.apple.com",
        "idmsa.apple.com",
        "login.microsoftonline.com",
        "login.live.com"
    ]

    private static let authHostPrefixes: [String] = [
        "signin.", "ap.", "account.", "accounts.", "auth.", "login.", "passport.", "id.", "oauth.",
        "open.", "ptlogin2.", "xui.", "sso.", "secure."
    ]
    private static let authPathTokens: [String] = [
        "/signin", "/login", "/ap/signin", "/auth", "/oauth", "/sso", "/register",
        "/qrconnect", "/xlogin", "/connect"
    ]

    public static func isAuthPathOrSubdomain(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
        if authHostPrefixes.contains(where: { host.hasPrefix($0) }) || host.contains(".account.") {
            return true
        }
        let path = url.path.lowercased()
        return authPathTokens.contains(where: { path.contains($0) })
    }

    private static let amazonAuthGatewayHosts: Set<String> = [
        "amazon.com", "amazon.co.jp", "amazon.co.uk", "amazon.de", "amazon.ca", "amazon.com.au"
    ]

    private static func hasDotDotPathSegment(_ url: URL) -> Bool {
        let rawPath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? url.path
        let decodedRaw = rawPath.removingPercentEncoding ?? rawPath
        for candidate in [rawPath, decodedRaw, url.path] {
            if candidate.split(whereSeparator: { $0 == "/" || $0 == "\\" }).contains(where: { seg in
                let raw = String(seg)
                let decoded = raw.removingPercentEncoding ?? raw
                return raw == ".." || decoded == ".."
            }) {
                return true
            }
        }
        return false
    }

    /// Allows Amazon's path-scoped auth gateways (`/ap/`, `/ax/`) on regional retail hosts only for
    /// channels configured with Amazon SSO auth hosts, without opening retail pages like `/dp/`.
    public static func isScopedAmazonAuthURL(_ url: URL, descriptor: WebChannelDescriptor) -> Bool {
        guard url.scheme?.lowercased() == "https",
              var host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        while host.hasSuffix(".") { host.removeLast() }
        let bareHost = (host.hasPrefix("www.") && host.count > 4) ? String(host.dropFirst(4)) : host
        guard amazonAuthGatewayHosts.contains(bareHost),
              !hasDotDotPathSegment(url) else { return false }
        let lowerPath = url.path.lowercased()
        guard lowerPath.hasPrefix("/ap/") || lowerPath.hasPrefix("/ax/") else { return false }
        return descriptor.authHosts.contains { entry in
            let norm = normalizeHostPattern(entry) ?? entry.lowercased()
            return amazonAuthGatewayHosts.contains(where: { norm == $0 || norm.hasSuffix(".\($0)") })
        }
    }

    /// Allows Prime Video's path-scoped video routes (`/gp/video`, `/detail/`) on regional Amazon hosts
    /// without widening `allowedHosts` or `primaryLinkHosts` to retail commerce pages like `/dp/`.
    public static func isScopedPrimeVideoAmazonURL(_ url: URL, descriptor: WebChannelDescriptor) -> Bool {
        guard descriptor.id.lowercased() == WebChannelCatalog.primeVideoID,
              url.scheme?.lowercased() == "https",
              var host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        while host.hasSuffix(".") { host.removeLast() }
        let bareHost = (host.hasPrefix("www.") && host.count > 4) ? String(host.dropFirst(4)) : host
        guard amazonAuthGatewayHosts.contains(bareHost),
              !hasDotDotPathSegment(url) else { return false }
        let lowerPath = url.path.lowercased()
        return lowerPath == "/gp/video"
            || lowerPath.hasPrefix("/gp/video/")
            || lowerPath.hasPrefix("/detail/")
    }

    public static func isAuthPopupRequest(url: URL, descriptor: WebChannelDescriptor) -> Bool {
        let lowerAbsolute = url.absoluteString.lowercased()
        if lowerAbsolute == "about:blank" {
            return true
        }
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        if commonAuthHosts.contains(where: { hostMatches(host: host, pattern: $0) }) {
            return true
        }
        if isScopedAmazonAuthURL(url, descriptor: descriptor) {
            return true
        }
        guard descriptor.authHosts.contains(where: { hostMatches(host: host, pattern: $0) }) else {
            return false
        }
        return isAuthPathOrSubdomain(url)
    }

    public static func validatedHTTPSURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        return components.url
    }

    public static func normalizeHostPattern(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasPrefix("*.") {
            value.removeFirst(2)
        } else if value.hasPrefix(".") {
            value.removeFirst(1)
        }
        while value.hasSuffix(".") {
            value.removeLast()
        }
        guard !value.isEmpty,
              !value.contains("/"),
              !value.contains(":"),
              !value.contains("?"),
              !value.contains("#"),
              !value.contains("*"),
              !value.contains(where: \.isWhitespace) else {
            return nil
        }
        return value
    }

    public static func hostMatches(host: String, pattern: String) -> Bool {
        guard let normalizedPattern = normalizeHostPattern(pattern) else { return false }
        var normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while normalizedHost.hasSuffix(".") {
            normalizedHost.removeLast()
        }
        guard !normalizedHost.isEmpty else { return false }
        return normalizedHost == normalizedPattern || normalizedHost.hasSuffix(".\(normalizedPattern)")
    }

    public static func decide(
        url: URL,
        descriptor: WebChannelDescriptor,
        activeRegionID: String? = nil,
        isMainFrame: Bool = true,
        allowCommonAuthHosts: Bool = true,
        extraAllowedHosts: [String] = []
    ) -> WebChannelNavigationDecision {
        let bridge: ScenaCoreBridge
        do {
            bridge = try ScenaCoreBridge.requireShared()
        } catch {
            return .block(reason: "Core navigation policy unavailable: \(error.localizedDescription)")
        }
        guard let descData = try? JSONEncoder().encode(descriptor),
              let descObj = try? JSONSerialization.jsonObject(with: descData, options: []) as? [String: Any] else {
            return .block(reason: "Failed encoding channel descriptor.")
        }
        var payload: [String: Any] = [
            "url": url.absoluteString,
            "descriptor": descObj,
            "isMainFrame": isMainFrame,
            "allowCommonAuthHosts": allowCommonAuthHosts,
            "extraAllowedHosts": extraAllowedHosts
        ]
        if let activeRegionID { payload["activeRegionID"] = activeRegionID }
        guard let res = try? bridge.dispatch(op: "webchannel.decide_navigation", payload: payload),
              let decision = res["decision"] as? String else {
            return .block(reason: "Core navigation decision failed.")
        }
        switch decision {
        case "allow":
            return .allow
        case "openExternally":
            return .openExternally
        case "block":
            return .block(reason: (res["reason"] as? String) ?? "Blocked navigation.")
        default:
            return .block(reason: "Unknown navigation decision '\(decision)'.")
        }
    }

    /// Resolves an optional third-party plugin JS/CSS asset strictly inside `pluginDirectoryURL`.
    public static func validatedAssetURL(
        relativePath: String,
        pluginDirectoryURL: URL
    ) throws -> URL {
        try WebChannelDescriptor.validateRelativeAssetPathSyntax(relativePath)
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)

        let baseDir = pluginDirectoryURL.resolvingSymlinksInPath().standardizedFileURL
        let candidate = baseDir.appendingPathComponent(trimmed).resolvingSymlinksInPath().standardizedFileURL
        let basePrefix = baseDir.path.hasSuffix("/") ? baseDir.path : baseDir.path + "/"
        guard candidate.path.hasPrefix(basePrefix) else {
            throw WebChannelValidationError.assetOutsidePluginDirectory(relativePath)
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue else {
            throw WebChannelValidationError.assetNotFound(relativePath)
        }
        return candidate
    }
}

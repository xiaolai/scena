import Foundation
import RatingsCore

public enum WebChannelValidationError: Error, LocalizedError, Equatable, Sendable {
    case emptyChannelID
    case emptyChannelName
    case invalidHomeURL(String)
    case emptyAllowedHosts
    case invalidHostPattern(String)
    case invalidRegionPreset(String)
    case invalidAssetPath(String)
    case assetOutsidePluginDirectory(String)
    case assetNotFound(String)
    case invalidHistoryPattern(String)
    case invalidRecentlyEnjoyed(String)
    case invalidDarkTheme(String)
    case reservedDataStoreID(UUID)

    public var errorDescription: String? {
        switch self {
        case .emptyChannelID:
            return "Web channel descriptor requires a non-empty id."
        case .emptyChannelName:
            return "Web channel descriptor requires a non-empty name."
        case .invalidHomeURL(let raw):
            return "Web channel homeURL '\(raw)' must be a valid https:// URL with a host."
        case .emptyAllowedHosts:
            return "Web channel descriptor must declare at least one allowedHosts entry."
        case .invalidHostPattern(let raw):
            return "Invalid host pattern '\(raw)' in web channel descriptor."
        case .invalidRegionPreset(let detail):
            return "Invalid web channel region preset: \(detail)"
        case .invalidAssetPath(let path):
            return "Invalid web channel asset path '\(path)'."
        case .assetOutsidePluginDirectory(let path):
            return "Web channel asset path '\(path)' escapes the plugin directory."
        case .assetNotFound(let path):
            return "Web channel asset not found at '\(path)'."
        case .invalidHistoryPattern(let detail):
            return "Invalid web channel historyPatterns entry: \(detail)"
        case .invalidRecentlyEnjoyed(let detail):
            return "Invalid web channel recentlyEnjoyed config: \(detail)"
        case .invalidDarkTheme(let detail):
            return "Invalid web channel darkTheme config: \(detail)"
        case .reservedDataStoreID(let uuid):
            return "isolatedDataStoreID '\(uuid.uuidString)' is reserved for Scena shared profiles."
        }
    }
}

public struct WebChannelDarkThemeCookieHint: Codable, Sendable, Equatable {
    public let name: String
    public let value: String
    public let mergeSeparator: String?
    public let skipIfContains: [String]

    enum CodingKeys: String, CodingKey {
        case name
        case value
        case mergeSeparator
        case skipIfContains
    }

    public init(name: String, value: String, mergeSeparator: String? = nil, skipIfContains: [String] = []) {
        self.name = name
        self.value = value
        self.mergeSeparator = mergeSeparator
        self.skipIfContains = skipIfContains
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decode(String.self, forKey: .name)
        self.value = try container.decode(String.self, forKey: .value)
        self.mergeSeparator = try container.decodeIfPresent(String.self, forKey: .mergeSeparator)
        self.skipIfContains = try container.decodeIfPresent([String].self, forKey: .skipIfContains) ?? []
    }
}

public struct WebChannelDarkThemeConfig: Codable, Sendable, Equatable {
    public static let maxCookies = 4
    public static let maxLocalStorageEntries = 4
    public static let maxValueLength = 128

    public let colorScheme: String?
    public let cookies: [WebChannelDarkThemeCookieHint]
    public let localStorage: [String: String]

    enum CodingKeys: String, CodingKey {
        case colorScheme
        case cookies
        case localStorage
    }

    public init(
        colorScheme: String? = "dark",
        cookies: [WebChannelDarkThemeCookieHint] = [],
        localStorage: [String: String] = [:]
    ) {
        self.colorScheme = colorScheme
        self.cookies = cookies
        self.localStorage = localStorage
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.colorScheme = try container.decodeIfPresent(String.self, forKey: .colorScheme)
        self.cookies = try container.decodeIfPresent([WebChannelDarkThemeCookieHint].self, forKey: .cookies) ?? []
        self.localStorage = try container.decodeIfPresent([String: String].self, forKey: .localStorage) ?? [:]
    }
}

public enum WebChannelMediaKind: String, Codable, Sendable, CaseIterable, Equatable {
    case movieOrTV = "movie_or_tv"
    case video
    case music
    case podcast
    case audiobook
    case book

    public var isAudioOrBook: Bool {
        switch self {
        case .music, .podcast, .audiobook, .book:
            return true
        case .movieOrTV, .video:
            return false
        }
    }
}

public enum WebChannelCoverAspect: String, Codable, Sendable, CaseIterable, Equatable {
    case landscape
    case poster
    case square
}

public enum WebChannelCoverStrategy: String, Codable, Sendable, CaseIterable, Equatable {
    case mediaSession
    case urlTemplate
    case jsonLD
    case ogImage
    case domSelector
    case catalogEnrich
    case snapshot
}

public enum WebChannelCoverRefererPolicy: String, Codable, Sendable, CaseIterable, Equatable {
    case none
    case channelOrigin
}

public enum WebChannelCoverEnrichment: String, Codable, Sendable, CaseIterable, Equatable {
    case imdb
    case book
    case none
}

public struct WebChannelCoverURLTemplate: Codable, Sendable, Equatable {
    public let urlRegex: String
    public let template: String

    public init(urlRegex: String, template: String) {
        self.urlRegex = urlRegex
        self.template = template
    }
}

public struct WebChannelDOMSelectors: Codable, Sendable, Equatable {
    public static let empty = WebChannelDOMSelectors()

    public let title: [String]
    public let subtitle: [String]
    public let coverImage: [String]

    enum CodingKeys: String, CodingKey {
        case title
        case subtitle
        case coverImage
    }

    public init(title: [String] = [], subtitle: [String] = [], coverImage: [String] = []) {
        self.title = title
        self.subtitle = subtitle
        self.coverImage = coverImage
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.title = try container.decodeIfPresent([String].self, forKey: .title) ?? []
        self.subtitle = try container.decodeIfPresent([String].self, forKey: .subtitle) ?? []
        self.coverImage = try container.decodeIfPresent([String].self, forKey: .coverImage) ?? []
    }
}

public struct WebChannelRecentlyEnjoyedConfig: Codable, Sendable, Equatable {
    public static let maxStrategies = 8
    public static let maxURLTemplates = 4
    public static let maxSelectorsPerList = 8
    public static let maxSelectorLength = 160

    public let mediaKind: WebChannelMediaKind
    public let coverAspect: WebChannelCoverAspect
    public let drmProtected: Bool
    public let coverStrategies: [WebChannelCoverStrategy]
    public let coverURLTemplates: [WebChannelCoverURLTemplate]
    public let domSelectors: WebChannelDOMSelectors
    public let carryCoverAcrossRoutes: Bool
    public let refererPolicy: WebChannelCoverRefererPolicy
    public let enrichment: WebChannelCoverEnrichment

    enum CodingKeys: String, CodingKey {
        case mediaKind
        case coverAspect
        case drmProtected
        case coverStrategies
        case coverURLTemplates
        case domSelectors
        case carryCoverAcrossRoutes
        case refererPolicy
        case enrichment
    }

    public init(
        mediaKind: WebChannelMediaKind,
        coverAspect: WebChannelCoverAspect,
        drmProtected: Bool,
        coverStrategies: [WebChannelCoverStrategy],
        coverURLTemplates: [WebChannelCoverURLTemplate] = [],
        domSelectors: WebChannelDOMSelectors = .empty,
        carryCoverAcrossRoutes: Bool = false,
        refererPolicy: WebChannelCoverRefererPolicy = .none,
        enrichment: WebChannelCoverEnrichment = .none
    ) {
        self.mediaKind = mediaKind
        self.coverAspect = coverAspect
        self.drmProtected = drmProtected
        self.coverStrategies = coverStrategies
        self.coverURLTemplates = coverURLTemplates
        self.domSelectors = domSelectors
        self.carryCoverAcrossRoutes = carryCoverAcrossRoutes
        self.refererPolicy = refererPolicy
        self.enrichment = enrichment
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.mediaKind = try container.decode(WebChannelMediaKind.self, forKey: .mediaKind)
        self.coverAspect = try container.decode(WebChannelCoverAspect.self, forKey: .coverAspect)
        self.drmProtected = try container.decode(Bool.self, forKey: .drmProtected)
        self.coverStrategies = try container.decode([WebChannelCoverStrategy].self, forKey: .coverStrategies)
        self.coverURLTemplates = try container.decodeIfPresent([WebChannelCoverURLTemplate].self, forKey: .coverURLTemplates) ?? []
        self.domSelectors = try container.decodeIfPresent(WebChannelDOMSelectors.self, forKey: .domSelectors) ?? .empty
        self.carryCoverAcrossRoutes = try container.decodeIfPresent(Bool.self, forKey: .carryCoverAcrossRoutes) ?? false
        self.refererPolicy = try container.decodeIfPresent(WebChannelCoverRefererPolicy.self, forKey: .refererPolicy) ?? .none
        self.enrichment = try container.decodeIfPresent(WebChannelCoverEnrichment.self, forKey: .enrichment) ?? .none
    }

    public var allowsGenericImageFallback: Bool {
        !mediaKind.isAudioOrBook && (coverStrategies.contains(.ogImage) || coverStrategies.contains(.domSelector))
    }

    public static func defaultConfig(for category: WebChannelCategory) -> WebChannelRecentlyEnjoyedConfig {
        switch category {
        case .music:
            return WebChannelRecentlyEnjoyedConfig(
                mediaKind: .music,
                coverAspect: .square,
                drmProtected: false,
                coverStrategies: [.mediaSession, .ogImage],
                enrichment: .none
            )
        case .reading:
            return WebChannelRecentlyEnjoyedConfig(
                mediaKind: .book,
                coverAspect: .poster,
                drmProtected: false,
                coverStrategies: [.ogImage],
                carryCoverAcrossRoutes: true,
                enrichment: .book
            )
        case .international, .cn, .custom:
            return WebChannelRecentlyEnjoyedConfig(
                mediaKind: .video,
                coverAspect: .landscape,
                drmProtected: false,
                coverStrategies: [.mediaSession, .ogImage, .snapshot],
                enrichment: .none
            )
        }
    }
}

public struct WebChannelRegionPreset: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    public let homeURL: String
    public let allowedHosts: [String]

    public init(id: String, label: String, homeURL: String, allowedHosts: [String]) {
        self.id = id
        self.label = label
        self.homeURL = homeURL
        self.allowedHosts = allowedHosts
    }
}

public enum WebChannelCategory: String, CaseIterable, Codable, Sendable, Identifiable {
    case international
    case cn
    case music
    case reading
    case custom

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .international: return "International"
        case .cn: return "CN"
        case .music: return "Listening"
        case .reading: return "Reading"
        case .custom: return "Custom"
        }
    }

    public static func infer(id: String, homeURL: String, explicit: String? = nil) -> WebChannelCategory {
        if let explicit = explicit?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let parsed = WebChannelCategory(rawValue: explicit) {
            return parsed
        }
        let lowerID = id.lowercased()
        let host = URL(string: homeURL)?.host?.lowercased() ?? ""

        // Check audio/music/podcast keys before cnKeys and intlKeys so y.qq.com and music.youtube.com map to .music.
        let musicKeys = [
            "spotify", "music", "applemusic", "applepodcasts", "audible",
            "netease", "163.com", "qqmusic", "y.qq.com",
            "youtubemusic", "music.youtube.com", "ximalaya",
            "podcast", "tidal", "soundcloud"
        ]
        if musicKeys.contains(where: { lowerID.contains($0) || host.contains($0) }) {
            return .music
        }

        // Check reading keys before cnKeys and intlKeys so weread.qq.com and read.amazon.* map to .reading.
        let readingKeys = [
            "weread", "weread.qq.com", "kindle", "read.amazon.",
            "readmoo", "bookwalker", "hyread", "kobo"
        ]
        if readingKeys.contains(where: { lowerID.contains($0) || host.contains($0) }) {
            return .reading
        }

        let cnKeys = ["bilibili", "douyin", "iqiyi", "mgtv", "migu", "mini4k", "tencent", "qq.com", "xigua", "youku", "ixigua"]
        if cnKeys.contains(where: { lowerID.contains($0) || host.contains($0) }) {
            return .cn
        }

        let intlKeys = [
            "netflix", "primevideo", "amazon", "appletv", "tv.apple.com", "disneyplus",
            "hulu", "max", "hbomax", "paramountplus", "crunchyroll", "youtube", "twitch"
        ]
        if intlKeys.contains(where: { lowerID.contains($0) || host.contains($0) }) {
            return .international
        }

        return .custom
    }
}

public struct WebChannelDescriptor: Codable, Sendable, Equatable, Identifiable {
    public static let defaultSystemImage = "play.tv"
    public static let defaultSafariApplicationNameForUserAgent = "Version/26.0 Safari/605.1.15"
    public static let defaultSafariUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    public let id: String
    public let name: String
    public let systemImage: String
    public let homeURL: String
    public let allowedHosts: [String]
    public let authHosts: [String]
    public let regionPresets: [WebChannelRegionPreset]
    public let defaultRegionID: String?
    public let userAgent: String?
    public let isolatedDataStoreID: UUID
    public let userScriptPath: String?
    public let customCSSPath: String?
    public let historyPatterns: [String]
    public let category: String?
    public let recentlyEnjoyed: WebChannelRecentlyEnjoyedConfig?
    public let darkTheme: WebChannelDarkThemeConfig?

    public var resolvedCategory: WebChannelCategory {
        WebChannelCategory.infer(id: id, homeURL: homeURL, explicit: category)
    }

    public var resolvedRecentlyEnjoyed: WebChannelRecentlyEnjoyedConfig {
        if let recentlyEnjoyed {
            return recentlyEnjoyed
        }
        if let url = URL(string: homeURL), WebChannelCoverResolver.isKnownDRMHost(url) {
            return WebChannelRecentlyEnjoyedConfig(
                mediaKind: .movieOrTV,
                coverAspect: .poster,
                drmProtected: true,
                coverStrategies: [.jsonLD, .ogImage, .catalogEnrich],
                enrichment: .imdb
            )
        }
        return WebChannelRecentlyEnjoyedConfig.defaultConfig(for: resolvedCategory)
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case systemImage
        case homeURL
        case allowedHosts
        case authHosts
        case regionPresets
        case defaultRegionID
        case userAgent
        case isolatedDataStoreID
        case userScriptPath
        case customCSSPath
        case historyPatterns
        case category
        case recentlyEnjoyed
        case darkTheme
    }

    public init(
        id: String,
        name: String,
        systemImage: String = WebChannelDescriptor.defaultSystemImage,
        homeURL: String,
        allowedHosts: [String],
        authHosts: [String] = [],
        regionPresets: [WebChannelRegionPreset] = [],
        defaultRegionID: String? = nil,
        userAgent: String? = nil,
        isolatedDataStoreID: UUID? = nil,
        userScriptPath: String? = nil,
        customCSSPath: String? = nil,
        historyPatterns: [String] = [],
        category: String? = nil,
        recentlyEnjoyed: WebChannelRecentlyEnjoyedConfig? = nil,
        darkTheme: WebChannelDarkThemeConfig? = nil
    ) {
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        self.id = trimmedID
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedImage = systemImage.trimmingCharacters(in: .whitespacesAndNewlines)
        self.systemImage = trimmedImage.isEmpty ? Self.defaultSystemImage : trimmedImage
        self.homeURL = homeURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.allowedHosts = allowedHosts
        self.authHosts = authHosts
        self.regionPresets = regionPresets
        self.defaultRegionID = defaultRegionID
        let trimmedUA = userAgent?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.userAgent = (trimmedUA?.isEmpty == true) ? nil : trimmedUA
        self.isolatedDataStoreID = isolatedDataStoreID ?? Self.deterministicStoreUUID(for: trimmedID)
        let trimmedScript = userScriptPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.userScriptPath = (trimmedScript?.isEmpty == true) ? nil : trimmedScript
        let trimmedCSS = customCSSPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.customCSSPath = (trimmedCSS?.isEmpty == true) ? nil : trimmedCSS
        self.historyPatterns = historyPatterns
        let trimmedCategory = category?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.category = (trimmedCategory?.isEmpty == true) ? nil : trimmedCategory
        self.recentlyEnjoyed = recentlyEnjoyed
        self.darkTheme = darkTheme
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = try container.decodeIfPresent(String.self, forKey: .id) ?? ""
        let decodedName = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        let decodedImage = try container.decodeIfPresent(String.self, forKey: .systemImage) ?? Self.defaultSystemImage
        let decodedHomeURL = try container.decode(String.self, forKey: .homeURL)
        let decodedAllowedHosts = try container.decode([String].self, forKey: .allowedHosts)
        let decodedAuthHosts = try container.decodeIfPresent([String].self, forKey: .authHosts) ?? []
        let decodedPresets = try container.decodeIfPresent([WebChannelRegionPreset].self, forKey: .regionPresets) ?? []
        let decodedDefaultRegion = try container.decodeIfPresent(String.self, forKey: .defaultRegionID)
        let decodedUA = try container.decodeIfPresent(String.self, forKey: .userAgent)
        let decodedStoreID = try container.decodeIfPresent(UUID.self, forKey: .isolatedDataStoreID)
        let decodedScript = try container.decodeIfPresent(String.self, forKey: .userScriptPath)
        let decodedCSS = try container.decodeIfPresent(String.self, forKey: .customCSSPath)
        let decodedHistoryPatterns = try container.decodeIfPresent([String].self, forKey: .historyPatterns) ?? []
        let decodedCategory = try container.decodeIfPresent(String.self, forKey: .category)
        let decodedRecentlyEnjoyed = try container.decodeIfPresent(WebChannelRecentlyEnjoyedConfig.self, forKey: .recentlyEnjoyed)
        let decodedDarkTheme = try container.decodeIfPresent(WebChannelDarkThemeConfig.self, forKey: .darkTheme)

        self.init(
            id: decodedID,
            name: decodedName,
            systemImage: decodedImage,
            homeURL: decodedHomeURL,
            allowedHosts: decodedAllowedHosts,
            authHosts: decodedAuthHosts,
            regionPresets: decodedPresets,
            defaultRegionID: decodedDefaultRegion,
            userAgent: decodedUA,
            isolatedDataStoreID: decodedStoreID,
            userScriptPath: decodedScript,
            customCSSPath: decodedCSS,
            historyPatterns: decodedHistoryPatterns,
            category: decodedCategory,
            recentlyEnjoyed: decodedRecentlyEnjoyed,
            darkTheme: decodedDarkTheme
        )
    }

    /// Returns a copy with missing metadata filled from the owning plugin manifest.
    public func resolved(fallbackID: String, fallbackName: String, fallbackSystemImage: String? = nil) -> WebChannelDescriptor {
        let finalID = id.isEmpty ? fallbackID : id
        let finalName = name.isEmpty ? fallbackName : name
        let finalImage: String
        if systemImage == Self.defaultSystemImage, let fallbackSystemImage, !fallbackSystemImage.isEmpty {
            finalImage = fallbackSystemImage
        } else {
            finalImage = systemImage
        }
        return WebChannelDescriptor(
            id: finalID,
            name: finalName,
            systemImage: finalImage,
            homeURL: homeURL,
            allowedHosts: allowedHosts,
            authHosts: authHosts,
            regionPresets: regionPresets,
            defaultRegionID: defaultRegionID,
            userAgent: userAgent,
            isolatedDataStoreID: isolatedDataStoreID == Self.deterministicStoreUUID(for: id)
                ? Self.deterministicStoreUUID(for: finalID)
                : isolatedDataStoreID,
            userScriptPath: userScriptPath,
            customCSSPath: customCSSPath,
            historyPatterns: historyPatterns,
            category: category,
            recentlyEnjoyed: recentlyEnjoyed,
            darkTheme: darkTheme
        )
    }

    /// Deterministic shared persistent profile UUID used by default (non-secret, non-isolated) channels.
    public static let sharedDefaultDataStoreID: UUID = deterministicStoreUUID(for: "scena.profile:default")

    /// Deterministic shared persistent profile UUID isolated strictly for secret channels.
    public static let sharedSecretDataStoreID: UUID = deterministicStoreUUID(for: "scena.profile:secret")

    /// Resolves the active `WKWebsiteDataStore` UUID under the Unified Shared Profile contract:
    /// isolated override -> per-channel UUID; secret -> shared secret UUID; default -> shared SSO UUID.
    public func effectiveDataStoreID(isSecret: Bool, useIsolatedProfile: Bool) -> UUID {
        if useIsolatedProfile {
            return isolatedDataStoreID
        }
        if isSecret {
            return Self.sharedSecretDataStoreID
        }
        return Self.sharedDefaultDataStoreID
    }

    /// Deterministic RFC 4122 v5-formatted UUID derived via SHA-256 from the channel ID.
    /// Used for the per-channel isolated profile option and unique store-ID validation.
    public static func deterministicStoreUUID(for channelID: String) -> UUID {
        if let bridge = ScenaCoreBridge.shared,
           let res = try? bridge.dispatch(
               op: "webchannel.deterministic_uuid",
               payload: ["channelID": channelID]
           ),
           let uuidStr = res["uuid"] as? String,
           let parsed = UUID(uuidString: uuidStr) {
            return parsed
        }
        let normalized = "scena.webchannel:\(channelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
        var digest = PureSHA256.hash(Array(normalized.utf8))
        // RFC 4122 version 5 (0x5) and variant 1 (0b10xx) bit masks.
        digest[6] = (digest[6] & 0x0F) | 0x50
        digest[8] = (digest[8] & 0x3F) | 0x80
        let uuidBytes: uuid_t = (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        )
        return UUID(uuid: uuidBytes)
    }

    private static let multiTenantCDNHosts: [String] = [
        "cloudfront.net",
        "akamaized.net",
        "myqcloud.com"
    ]

    private static let excludedPrimaryLinkHosts: Set<String> = [
        "cloudfront.net",
        "akamaized.net",
        "myqcloud.com",
        "amazon.com",
        "amazon.co.uk",
        "amazon.co.jp",
        "amazon.de",
        "amazon.ca",
        "amazon.com.au",
        "media-amazon.com",
        "ssl-images-amazon.com",
        "google.com",
        "apple.com",
        "qq.com",
        "163.com",
        "microsoft.com",
        "akamaihd.net",
        "fastly.net",
        "googlevideo.com",
        "ytimg.com",
        "ggpht.com",
        "googleusercontent.com",
        "ttvnw.net",
        "jtvnw.net",
        "twitchcdn.net",
        "scdn.co",
        "spotifycdn.com",
        "mzstatic.com",
        "youtube-nocookie.com"
    ]

    /// Hosts eligible for cross-plugin sibling link routing (`homeURL`, `regionPresets[].homeURL`, and safe apexes).
    /// Excludes shared CDN/commerce parents (including `amazon.*`) and `commonAuthHosts` so `clearSession`
    /// never wipes sibling SSO data and unrelated links are never hijacked.
    /// Prime Video's regional `amazon.*` video routes are handled path-scoped in `longestMatchingPrimaryLinkHost`.
    public var primaryLinkHosts: [String] {
        var result: [String] = []
        let candidateURLs = [homeURL] + regionPresets.map(\.homeURL)
        for raw in candidateURLs {
            guard let url = WebChannelNavigationPolicy.validatedHTTPSURL(raw),
                  var host = url.host?.lowercased() else {
                continue
            }
            while host.hasSuffix(".") { host.removeLast() }
            guard !host.isEmpty else { continue }
            if WebChannelNavigationPolicy.commonAuthHosts.contains(where: {
                WebChannelNavigationPolicy.hostMatches(host: host, pattern: $0)
            }) {
                continue
            }
            if Self.multiTenantCDNHosts.contains(where: {
                WebChannelNavigationPolicy.hostMatches(host: host, pattern: $0)
            }) {
                continue
            }
            let strippedWWW = (host.hasPrefix("www.") && host.count > 4) ? String(host.dropFirst(4)) : host
            if Self.excludedPrimaryLinkHosts.contains(host) || Self.excludedPrimaryLinkHosts.contains(strippedWWW) {
                continue
            }
            if !result.contains(host) {
                result.append(host)
            }
            if strippedWWW != host && !result.contains(strippedWWW) {
                result.append(strippedWWW)
            }
        }
        return result
    }

    public func longestMatchingPrimaryLinkHost(for url: URL) -> String? {
        guard url.scheme?.lowercased() == "https",
              var host = url.host?.lowercased() else {
            return nil
        }
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return nil }
        if WebChannelNavigationPolicy.commonAuthHosts.contains(where: {
            WebChannelNavigationPolicy.hostMatches(host: host, pattern: $0)
        }) {
            return nil
        }
        if WebChannelNavigationPolicy.isAuthPopupRequest(url: url, descriptor: self)
            || WebChannelNavigationPolicy.isAuthPathOrSubdomain(url) {
            return nil
        }
        if let matched = primaryLinkHosts
            .filter({ WebChannelNavigationPolicy.hostMatches(host: host, pattern: $0) })
            .max(by: { $0.count < $1.count }) {
            return matched
        }
        // Route Prime Video regional amazon.* video links without placing shared amazon.* apexes in primaryLinkHosts.
        if WebChannelNavigationPolicy.isScopedPrimeVideoAmazonURL(url, descriptor: self) {
            return host
        }
        return nil
    }

    public func activeRegion(selectedID: String?) -> WebChannelRegionPreset? {
        guard !regionPresets.isEmpty else { return nil }
        if let selectedID, let match = regionPresets.first(where: { $0.id == selectedID }) {
            return match
        }
        if let defaultRegionID, let match = regionPresets.first(where: { $0.id == defaultRegionID }) {
            return match
        }
        return regionPresets.first
    }

    public func effectiveHomeURL(selectedRegionID: String?) -> URL? {
        let raw = activeRegion(selectedID: selectedRegionID)?.homeURL ?? homeURL
        return WebChannelNavigationPolicy.validatedHTTPSURL(raw)
    }

    public func effectiveAllowedHosts(selectedRegionID: String?) -> [String] {
        var combined = allowedHosts
        if let region = activeRegion(selectedID: selectedRegionID) {
            combined.append(contentsOf: region.allowedHosts)
        }
        return combined
    }

    public func explicitUserAgentOverride(override: String?) -> String? {
        if let trimmed = override?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            return trimmed
        }
        if let configured = userAgent?.trimmingCharacters(in: .whitespacesAndNewlines), !configured.isEmpty {
            return configured
        }
        return nil
    }

    public func effectiveUserAgent(override: String?) -> String {
        explicitUserAgentOverride(override: override) ?? Self.defaultSafariUserAgent
    }

    public func validated() throws -> WebChannelDescriptor {
        guard isolatedDataStoreID != Self.sharedDefaultDataStoreID,
              isolatedDataStoreID != Self.sharedSecretDataStoreID else {
            throw WebChannelValidationError.reservedDataStoreID(isolatedDataStoreID)
        }
        let bridge = try ScenaCoreBridge.requireShared()
        let encoded = try JSONEncoder().encode(self)
        guard let payload = try JSONSerialization.jsonObject(with: encoded, options: []) as? [String: Any] else {
            throw WebChannelValidationError.emptyChannelID
        }
        let res: [String: Any]
        do {
            res = try bridge.dispatch(op: "webchannel.validate_manifest", payload: payload)
        } catch let err as ScenaCoreError {
            switch err.code {
            case "emptyChannelID":
                throw WebChannelValidationError.emptyChannelID
            case "emptyChannelName":
                throw WebChannelValidationError.emptyChannelName
            case "invalidHomeURL":
                throw WebChannelValidationError.invalidHomeURL(homeURL)
            case "emptyAllowedHosts":
                throw WebChannelValidationError.emptyAllowedHosts
            case "invalidHostPattern":
                throw WebChannelValidationError.invalidHostPattern(err.message)
            case "invalidRegionPreset":
                throw WebChannelValidationError.invalidRegionPreset(err.message)
            case "invalidAssetPath":
                throw WebChannelValidationError.invalidAssetPath(err.message)
            case "assetOutsidePluginDirectory":
                throw WebChannelValidationError.assetOutsidePluginDirectory(err.message)
            case "invalidHistoryPattern":
                throw WebChannelValidationError.invalidHistoryPattern(err.message)
            case "invalidRecentlyEnjoyed":
                throw WebChannelValidationError.invalidRecentlyEnjoyed(err.message)
            case "invalidDarkTheme":
                throw WebChannelValidationError.invalidDarkTheme(err.message)
            case "reservedDataStoreID":
                throw WebChannelValidationError.reservedDataStoreID(isolatedDataStoreID)
            default:
                throw err
            }
        }
        guard let descDict = res["descriptor"] as? [String: Any],
              let descData = try? JSONSerialization.data(withJSONObject: descDict, options: []),
              let decoded = try? JSONDecoder().decode(WebChannelDescriptor.self, from: descData) else {
            throw WebChannelValidationError.emptyChannelID
        }
        return decoded
    }

    public static let maxHistoryPatterns = 16
    public static let maxHistoryPatternLength = 256
    public static let maxHistoryRegexLength = 200

    public static func validateHistoryPatterns(_ rawPatterns: [String]) throws -> [String] {
        let probe = WebChannelDescriptor(
            id: "com.scenaplayer.plugin.validation-probe",
            name: "Probe",
            homeURL: "https://example.com/",
            allowedHosts: ["example.com"],
            historyPatterns: rawPatterns
        )
        return try probe.validated().historyPatterns
    }

    /// Rejects obvious catastrophic backtracking patterns such as `(a+)+`, `(.*)*`, `([^/]+)+`, or `(.+){2,}`.
    public static func hasCatastrophicQuantifier(_ pattern: String) -> Bool {
        let chars = Array(pattern)
        var i = 0
        var inCharClass = false
        var groupHasQuantifier: [Bool] = []

        func parseQuantifier(startingAt start: Int) -> (isRepeating: Bool, nextIndex: Int) {
            guard start < chars.count else { return (false, start) }
            let ch = chars[start]
            if ch == "+" || ch == "*" {
                return (true, start + 1)
            }
            if ch == "{" {
                var j = start + 1
                var minStr = ""
                var maxStr = ""
                var sawComma = false
                while j < chars.count && chars[j] != "}" {
                    let c = chars[j]
                    if c == "," && !sawComma {
                        sawComma = true
                    } else if c.isNumber {
                        if sawComma { maxStr.append(c) } else { minStr.append(c) }
                    } else {
                        return (false, start)
                    }
                    j += 1
                }
                guard j < chars.count, chars[j] == "}", !minStr.isEmpty else {
                    return (false, start)
                }
                let minVal = Int(minStr) ?? 0
                if sawComma {
                    if maxStr.isEmpty {
                        return (true, j + 1)
                    }
                    let maxVal = Int(maxStr) ?? 0
                    return (maxVal >= 2, j + 1)
                }
                return (minVal >= 2, j + 1)
            }
            return (false, start)
        }

        while i < chars.count {
            let ch = chars[i]
            if ch == "\\" {
                i += 2
                continue
            }
            if inCharClass {
                if ch == "]" {
                    inCharClass = false
                }
                i += 1
                continue
            }
            if ch == "[" {
                inCharClass = true
                i += 1
                continue
            }
            if ch == "(" {
                groupHasQuantifier.append(false)
                i += 1
                continue
            }
            if ch == ")" {
                let innerHadQuantifier = groupHasQuantifier.popLast() ?? false
                let q = parseQuantifier(startingAt: i + 1)
                if q.isRepeating {
                    if innerHadQuantifier {
                        return true
                    }
                    if !groupHasQuantifier.isEmpty {
                        groupHasQuantifier[groupHasQuantifier.count - 1] = true
                    }
                    i = q.nextIndex
                    continue
                }
                if innerHadQuantifier, !groupHasQuantifier.isEmpty {
                    groupHasQuantifier[groupHasQuantifier.count - 1] = true
                }
                i += 1
                continue
            }
            let q = parseQuantifier(startingAt: i)
            if q.isRepeating {
                if !groupHasQuantifier.isEmpty {
                    groupHasQuantifier[groupHasQuantifier.count - 1] = true
                }
                i = q.nextIndex
                continue
            }
            i += 1
        }
        return false
    }

    public static func validateRelativeAssetPathSyntax(_ rawPath: String) throws {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else {
            throw WebChannelValidationError.invalidAssetPath(rawPath)
        }
        guard !trimmed.hasPrefix("/") else {
            throw WebChannelValidationError.assetOutsidePluginDirectory(rawPath)
        }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        if components.contains("..") {
            throw WebChannelValidationError.assetOutsidePluginDirectory(rawPath)
        }
    }
}

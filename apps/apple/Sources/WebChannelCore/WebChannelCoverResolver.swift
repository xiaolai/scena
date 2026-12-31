import Foundation
import RatingsCore

/// Pure, testable cover URL template, referer, and snapshot-policy resolver for streaming channels.
public enum WebChannelCoverResolver {
    public static let fairPlayDRMCinemaHosts: Set<String> = [
        "netflix.com",
        "primevideo.com",
        "tv.apple.com",
        "disneyplus.com",
        "hulu.com",
        "max.com",
        "hbomax.com",
        "paramountplus.com"
    ]

    private static func resolveViaCore(
        descriptor: WebChannelDescriptor?,
        url: URL,
        policy: WebChannelCoverRefererPolicy = .none,
        selectedRegionID: String? = nil,
        templates: [WebChannelCoverURLTemplate] = []
    ) -> [String: Any]? {
        guard let bridge = try? ScenaCoreBridge.requireShared() else { return nil }
        var payload: [String: Any] = [
            "url": url.absoluteString,
            "policy": policy.rawValue
        ]
        if let descriptor,
           let descData = try? JSONEncoder().encode(descriptor),
           let descObj = try? JSONSerialization.jsonObject(with: descData, options: []) as? [String: Any] {
            payload["descriptor"] = descObj
        }
        if let selectedRegionID { payload["selectedRegionID"] = selectedRegionID }
        if !templates.isEmpty {
            payload["templates"] = templates.map { ["urlRegex": $0.urlRegex, "template": $0.template] }
        }
        return try? bridge.dispatch(op: "webchannel.resolve_cover", payload: payload)
    }

    /// Returns `true` for known FairPlay/Widevine DRM cinema hosts where `WKWebView.takeSnapshot`
    /// captures gray checkerboards or solid-black frames instead of video content.
    public static func isKnownDRMHost(_ url: URL) -> Bool {
        guard let res = resolveViaCore(descriptor: nil, url: url),
              let isDRM = res["isKnownDRMHost"] as? Bool else {
            return true
        }
        return isDRM
    }

    /// Checks whether a live `WKWebView.takeSnapshot` capture is allowed for the descriptor/URL pair.
    /// Delegates strictly to Rust core; fails closed (`false`) if unavailable.
    public static func allowsWebViewSnapshot(for descriptor: WebChannelDescriptor?, url: URL) -> Bool {
        guard let res = resolveViaCore(descriptor: descriptor, url: url),
              let allowed = res["allowsWebViewSnapshot"] as? Bool else {
            return false
        }
        return allowed
    }

    /// Computes the origin `Referer` URL (`scheme://host/`) when `policy == .channelOrigin`.
    public static func refererURL(
        for descriptor: WebChannelDescriptor,
        policy: WebChannelCoverRefererPolicy,
        selectedRegionID: String? = nil
    ) -> URL? {
        guard policy == .channelOrigin,
              let home = descriptor.effectiveHomeURL(selectedRegionID: selectedRegionID),
              let res = resolveViaCore(descriptor: descriptor, url: home, policy: policy, selectedRegionID: selectedRegionID),
              let refStr = res["refererURL"] as? String else {
            return nil
        }
        return URL(string: refStr)
    }

    /// Evaluates declarative `coverURLTemplates` in order against an HTTPS `pageURL` via Rust core.
    public static func resolveTemplateCoverURL(
        for pageURL: URL,
        templates: [WebChannelCoverURLTemplate]
    ) -> URL? {
        guard pageURL.scheme?.lowercased() == "https",
              !templates.isEmpty,
              let res = resolveViaCore(descriptor: nil, url: pageURL, templates: templates),
              let tplStr = res["templateCoverURL"] as? String else {
            return nil
        }
        return URL(string: tplStr)
    }
}

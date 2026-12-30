import Foundation

/// Only an availability code crosses this bridge. Caption text and URLs stay in WebKit.
public enum NetflixSubtitlePhase: String, Sendable {
    case idle, waiting, ready, missing, format, network
}

enum NetflixSubtitles {
    static let defaultsKey = "netflixBilingualSubtitles"
    static let messageName = "scenaNetflixStatus"
    static let stopScript = "window.scenaNetflixSubtitles?.stop()"

    static let source: String? = {
        // A packaged application must use its own resources, even if a build tree exists nearby.
        let resources: Bundle
        if Bundle.main.bundleURL.pathExtension == "app" {
            guard let url = Bundle.main.url(forResource: "Scena_StreamingChannelsPlugin", withExtension: "bundle"),
                  let bundle = Bundle(url: url) else { return nil }
            resources = bundle
        } else {
            resources = .module
        }
        guard let url = resources.url(forResource: "NetflixSubtitles", withExtension: "js") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }()

    static func isPlaybackHost(_ host: String) -> Bool {
        host == "www.netflix.com" || host == "netflix.com"
    }
}

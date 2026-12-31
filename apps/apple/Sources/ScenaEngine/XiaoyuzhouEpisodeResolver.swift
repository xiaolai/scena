import Foundation
import RatingsCore

public struct XiaoyuzhouEpisode: Sendable, Equatable {
    public let episodeID: String
    public let pageURL: URL
    public let audioURL: URL
    public let title: String?
    public let artworkURL: URL?

    public init(episodeID: String, pageURL: URL, audioURL: URL, title: String?, artworkURL: URL?) {
        self.episodeID = episodeID
        self.pageURL = pageURL
        self.audioURL = audioURL
        self.title = title
        self.artworkURL = artworkURL
    }
}

public enum XiaoyuzhouResolverError: Error, LocalizedError, Equatable, Sendable {
    case insecureRedirect(String)
    case httpError(Int)
    case payloadTooLarge(Int)
    case missingAudioURL
    case insecureAudioURL(String)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .insecureRedirect(let raw): return "Refused insecure redirect to non-HTTPS URL ('\(raw)')."
        case .httpError(let code): return "Xiaoyuzhou returned HTTP \(code)."
        case .payloadTooLarge(let size): return "Xiaoyuzhou page exceeds 1 MB limit (\(size) bytes)."
        case .missingAudioURL: return "No audio stream URL found on Xiaoyuzhou episode page."
        case .insecureAudioURL(let raw): return "Refused non-HTTPS Xiaoyuzhou audio URL ('\(raw)')."
        case .invalidResponse: return "Received an invalid response from Xiaoyuzhou."
        }
    }
}

public enum XiaoyuzhouEpisodeResolver {
    public static let sourceID = "core.xiaoyuzhou"
    public static let maxHTMLBytes = 1_048_576

    private static let allowedHosts: Set<String> = ["xiaoyuzhoufm.com", "www.xiaoyuzhoufm.com"]
    private static let episodeIDPattern = try! NSRegularExpression(pattern: #"^/episode/([A-Za-z0-9_-]+)/?$"#)

    public static func episodeID(from url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.user == nil, components.password == nil,
              let host = components.host?.lowercased(), allowedHosts.contains(host) else {
            return nil
        }
        let path = components.path
        let range = NSRange(path.startIndex..<path.endIndex, in: path)
        guard let match = episodeIDPattern.firstMatch(in: path, range: range),
              let idRange = Range(match.range(at: 1), in: path) else {
            return nil
        }
        return String(path[idRange])
    }

    public static func resolve(_ url: URL, configuration: URLSessionConfiguration? = nil) async throws -> XiaoyuzhouEpisode? {
        guard let id = episodeID(from: url) else { return nil }
        let fetcher = CappedHTTPSFetcher(url: url, maxBytes: maxHTMLBytes, configuration: configuration)
        let data = try await withTaskCancellationHandler {
            try await fetcher.run()
        } onCancel: {
            fetcher.cancel()
        }
        let html = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        return try parseEpisode(html: html, pageURL: url, episodeID: id)
    }

    public static func parseEpisode(html: String, pageURL: URL, episodeID: String) throws -> XiaoyuzhouEpisode {
        if html.utf8.count > maxHTMLBytes {
            throw XiaoyuzhouResolverError.payloadTooLarge(html.utf8.count)
        }
        let bridge = try ScenaCoreBridge.requireShared()
        let data: [String: Any]
        do {
            data = try bridge.dispatch(op: "podcast.parse_xiaoyuzhou_html", payload: ["html": html])
        } catch let err as ScenaCoreError {
            switch err.code {
            case "missingAudioURL":
                throw XiaoyuzhouResolverError.missingAudioURL
            case "insecureAudioURL":
                throw XiaoyuzhouResolverError.insecureAudioURL(extractQuotedURL(from: err.message) ?? err.message)
            case "payloadTooLarge":
                throw XiaoyuzhouResolverError.payloadTooLarge(html.utf8.count)
            default:
                throw XiaoyuzhouResolverError.invalidResponse
            }
        }
        guard let rawAudio = data["audioUrl"] as? String, !rawAudio.isEmpty else {
            throw XiaoyuzhouResolverError.missingAudioURL
        }
        guard let audioURL = validatedHTTPSURL(rawAudio) else {
            throw XiaoyuzhouResolverError.insecureAudioURL(rawAudio)
        }
        let title = (data["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let artworkURL = (data["imageUrl"] as? String).flatMap { validatedHTTPSURL($0) }
        return XiaoyuzhouEpisode(episodeID: episodeID, pageURL: pageURL, audioURL: audioURL, title: title, artworkURL: artworkURL)
    }

    private static func extractQuotedURL(from message: String) -> String? {
        guard let start = message.range(of: "('"),
              let end = message.range(of: "')", range: start.upperBound..<message.endIndex) else {
            return nil
        }
        return String(message[start.upperBound..<end.lowerBound])
    }

    private static func validatedHTTPSURL(_ raw: String) -> URL? {
        guard let components = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty else {
            return nil
        }
        return components.url
    }
}

private final class CappedHTTPSFetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let url: URL
    private let maxBytes: Int
    private let configuration: URLSessionConfiguration
    private let lock = NSLock()
    private var buffer = Data()
    private var explicitError: Error?
    private var didFinish = false
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<Data, Error>?

    init(url: URL, maxBytes: Int, configuration: URLSessionConfiguration?) {
        self.url = url
        self.maxBytes = maxBytes
        if let configuration, let copy = configuration.copy() as? URLSessionConfiguration {
            self.configuration = copy
        } else {
            let ephemeral = URLSessionConfiguration.ephemeral
            ephemeral.timeoutIntervalForRequest = 15
            ephemeral.timeoutIntervalForResource = 30
            ephemeral.httpShouldSetCookies = false
            ephemeral.urlCache = nil
            self.configuration = ephemeral
        }
        super.init()
    }

    func run() async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            let created = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let dataTask = created.dataTask(with: request)
            lock.lock()
            if didFinish {
                lock.unlock()
                created.invalidateAndCancel()
                cont.resume(throwing: CancellationError())
                return
            }
            continuation = cont
            session = created
            task = dataTask
            lock.unlock()
            dataTask.resume()
        }
    }

    func cancel() {
        lock.lock()
        let active = task
        if explicitError == nil { explicitError = CancellationError() }
        lock.unlock()
        active?.cancel()
    }

    private func fail(_ error: Error, task: URLSessionTask) {
        lock.lock()
        if explicitError == nil { explicitError = error }
        lock.unlock()
        task.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let target = request.url, target.scheme?.lowercased() == "https", let host = target.host, !host.isEmpty else {
            fail(XiaoyuzhouResolverError.insecureRedirect(request.url?.absoluteString ?? ""), task: task)
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            lock.lock(); if explicitError == nil { explicitError = XiaoyuzhouResolverError.httpError(http.statusCode) }; lock.unlock()
            completionHandler(.cancel); return
        }
        if response.expectedContentLength > Int64(maxBytes) {
            lock.lock(); if explicitError == nil { explicitError = XiaoyuzhouResolverError.payloadTooLarge(Int(response.expectedContentLength)) }; lock.unlock()
            completionHandler(.cancel); return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let projected = buffer.count + data.count
        if projected > maxBytes {
            if explicitError == nil { explicitError = XiaoyuzhouResolverError.payloadTooLarge(projected) }
            lock.unlock()
            dataTask.cancel()
            return
        }
        buffer.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard !didFinish else { lock.unlock(); return }
        didFinish = true
        let cont = continuation; let active = self.session
        let recorded = explicitError; let data = buffer
        continuation = nil; self.session = nil; self.task = nil
        lock.unlock()
        active?.invalidateAndCancel()
        if let recorded { cont?.resume(throwing: recorded) }
        else if let error { cont?.resume(throwing: error) }
        else { cont?.resume(returning: data) }
    }
}

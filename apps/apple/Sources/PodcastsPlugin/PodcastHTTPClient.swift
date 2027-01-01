import Foundation

public enum PodcastHTTPError: Error, LocalizedError, Equatable, Sendable {
    case insecureRedirect(String)
    case httpError(Int)
    case payloadTooLarge(Int)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .insecureRedirect(let raw):
            return "Refused insecure redirect to non-HTTPS URL ('\(raw)')."
        case .httpError(let status):
            return "HTTP \(status)"
        case .payloadTooLarge(let size):
            return "Podcast response exceeds the size limit (\(size) bytes)."
        case .invalidResponse:
            return "Received an invalid network response."
        }
    }
}

public enum PodcastHTTPClient {
    /// Hardened HTTPS-only fetcher with redirect scheme enforcement, HTTP status rejection,
    /// and pre-buffer streaming byte cap (prevents unbounded RAM usage before XML parsing).
    public static func fetchData(
        from url: URL,
        maxBytes: Int = PodcastFeedParser.maxFeedBytes,
        configuration: URLSessionConfiguration? = nil,
        allowHTTP: Bool = false
    ) async throws -> Data {
        guard PodcastFeedParser.validatedFeedURL(url.absoluteString, allowHTTP: allowHTTP) != nil else {
            throw PodcastFeedError.insecureScheme(url.absoluteString)
        }
        let fetcher = PodcastCappedDataFetcher(url: url, maxBytes: maxBytes, configuration: configuration, allowHTTP: allowHTTP)
        return try await withTaskCancellationHandler {
            try await fetcher.run()
        } onCancel: {
            fetcher.cancel()
        }
    }

    /// Synchronous wrapper over the exact same hardened HTTPS-only (or opt-in HTTP), redirect-checked,
    /// size-capped fetcher for headless CLI invocations prior to AppKit startup.
    public static func fetchDataBlocking(
        from url: URL,
        maxBytes: Int = PodcastFeedParser.maxFeedBytes,
        configuration: URLSessionConfiguration? = nil,
        allowHTTP: Bool = false
    ) throws -> Data {
        guard PodcastFeedParser.validatedFeedURL(url.absoluteString, allowHTTP: allowHTTP) != nil else {
            throw PodcastFeedError.insecureScheme(url.absoluteString)
        }
        let fetcher = PodcastCappedDataFetcher(url: url, maxBytes: maxBytes, configuration: configuration, allowHTTP: allowHTTP)
        return try fetcher.runBlocking()
    }
}

private final class PodcastCappedDataFetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let url: URL
    private let maxBytes: Int
    private let configuration: URLSessionConfiguration
    private let allowHTTP: Bool
    private let lock = NSLock()
    private var buffer = Data()
    private var explicitError: Error?
    private var didFinish = false
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<Data, Error>?
    private var semaphore: DispatchSemaphore?
    private var blockingResult: Result<Data, Error>?

    init(url: URL, maxBytes: Int, configuration: URLSessionConfiguration?, allowHTTP: Bool = false) {
        self.url = url
        self.maxBytes = max(1, maxBytes)
        self.allowHTTP = allowHTTP
        if let configuration, let copy = configuration.copy() as? URLSessionConfiguration {
            self.configuration = copy
        } else {
            let ephemeral = URLSessionConfiguration.ephemeral
            ephemeral.timeoutIntervalForRequest = 20
            ephemeral.timeoutIntervalForResource = 60
            ephemeral.httpShouldSetCookies = false
            ephemeral.urlCache = nil
            self.configuration = ephemeral
        }
        super.init()
    }

    func run() async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            let createdSession = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let dataTask = createdSession.dataTask(with: request)
            lock.lock()
            if didFinish {
                lock.unlock()
                createdSession.invalidateAndCancel()
                cont.resume(throwing: CancellationError())
                return
            }
            self.continuation = cont
            self.session = createdSession
            self.task = dataTask
            lock.unlock()
            dataTask.resume()
        }
    }

    func runBlocking() throws -> Data {
        let sem = DispatchSemaphore(value: 0)
        let createdSession = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let dataTask = createdSession.dataTask(with: request)
        lock.lock()
        self.semaphore = sem
        self.session = createdSession
        self.task = dataTask
        lock.unlock()
        dataTask.resume()
        sem.wait()
        lock.lock()
        let result = blockingResult ?? .failure(PodcastHTTPError.invalidResponse)
        lock.unlock()
        return try result.get()
    }

    func cancel() {
        lock.lock()
        let currentTask = task
        if explicitError == nil {
            explicitError = CancellationError()
        }
        lock.unlock()
        currentTask?.cancel()
    }

    private func recordErrorAndCancel(_ error: Error, task: URLSessionTask) {
        lock.lock()
        if explicitError == nil {
            explicitError = error
        }
        lock.unlock()
        task.cancel()
    }

    private func complete(with result: Result<Data, Error>) {
        lock.lock()
        guard !didFinish else {
            lock.unlock()
            return
        }
        didFinish = true
        let cont = continuation
        let sem = semaphore
        let activeSession = session
        continuation = nil
        semaphore = nil
        session = nil
        task = nil
        if sem != nil {
            blockingResult = result
        }
        lock.unlock()

        activeSession?.invalidateAndCancel()
        if let cont {
            cont.resume(with: result)
        }
        sem?.signal()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let target = request.url,
              PodcastFeedParser.validatedFeedURL(target.absoluteString, allowHTTP: allowHTTP) != nil else {
            let raw = request.url?.absoluteString ?? ""
            recordErrorAndCancel(PodcastHTTPError.insecureRedirect(raw), task: task)
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            lock.lock()
            if explicitError == nil {
                explicitError = PodcastHTTPError.httpError(http.statusCode)
            }
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > Int64(maxBytes) {
            lock.lock()
            if explicitError == nil {
                explicitError = PodcastHTTPError.payloadTooLarge(Int(response.expectedContentLength))
            }
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let projected = buffer.count + data.count
        if projected > maxBytes {
            if explicitError == nil {
                explicitError = PodcastHTTPError.payloadTooLarge(projected)
            }
            lock.unlock()
            dataTask.cancel()
            return
        }
        buffer.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let recorded = explicitError
        let data = buffer
        lock.unlock()

        if let recorded {
            complete(with: .failure(recorded))
        } else if let error {
            complete(with: .failure(error))
        } else {
            complete(with: .success(data))
        }
    }
}

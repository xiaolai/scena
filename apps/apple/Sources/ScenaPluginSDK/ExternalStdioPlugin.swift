import Darwin
import Foundation
import Observation
import SwiftUI
import ScenaDesignSystem

public struct JSONRPCRequest<Params: Encodable & Sendable>: Encodable, Sendable {
    public let jsonrpc: String
    public let id: Int
    public let method: String
    public let params: Params

    public init(id: Int = 1, method: String, params: Params) {
        self.jsonrpc = "2.0"
        self.id = id
        self.method = method
        self.params = params
    }
}

public struct MediaInspectParams: Encodable, Sendable, Equatable {
    public let path: String
    public let duration: Double

    public init(path: String, duration: Double) {
        self.path = path
        self.duration = duration
    }
}

public struct URLResolveParams: Encodable, Sendable, Equatable {
    public let url: String
    public let maxHeight: Int

    public init(url: String, maxHeight: Int = 1080) {
        self.url = url
        self.maxHeight = maxHeight
    }
}

public struct ExternalOverlayMarker: Codable, Sendable, Equatable {
    public let time: Double
    public let normalizedX: Double
    public let intensity: Double
    public let label: String

    public init(time: Double, normalizedX: Double, intensity: Double, label: String) {
        self.time = time
        self.normalizedX = normalizedX
        self.intensity = intensity
        self.label = label
    }
}

public struct ExternalTimelineOverlay: Codable, Sendable, Equatable {
    public let kind: String
    public let points: [Double]
    public let markers: [ExternalOverlayMarker]?

    public init(kind: String, points: [Double], markers: [ExternalOverlayMarker]? = nil) {
        self.kind = kind
        self.points = points
        self.markers = markers
    }
}

public struct ExternalMetadataRow: Codable, Sendable, Equatable {
    public let label: String
    public let value: String
    public let openURL: String?

    public init(label: String, value: String, openURL: String? = nil) {
        self.label = label
        self.value = value
        self.openURL = openURL
    }
}

public struct ExternalInspectorItem: Codable, Sendable, Equatable {
    public let label: String
    public let title: String?
    public let detail: String?
    public let intensity: Double?
    public let seekTo: Double?

    public init(
        label: String,
        title: String? = nil,
        detail: String? = nil,
        intensity: Double? = nil,
        seekTo: Double? = nil
    ) {
        self.label = label
        self.title = title
        self.detail = detail
        self.intensity = intensity
        self.seekTo = seekTo
    }
}

public struct ExternalInspectorSection: Codable, Sendable, Equatable {
    public let title: String
    public let kind: String
    public let caption: String?
    public let rows: [ExternalMetadataRow]?
    public let items: [ExternalInspectorItem]?

    public init(
        title: String,
        kind: String,
        caption: String? = nil,
        rows: [ExternalMetadataRow]? = nil,
        items: [ExternalInspectorItem]? = nil
    ) {
        self.title = title
        self.kind = kind
        self.caption = caption
        self.rows = rows
        self.items = items
    }

    public var hasContent: Bool {
        if let rows, !rows.isEmpty { return true }
        if let items, !items.isEmpty { return true }
        return false
    }
}

public struct ExternalInspectorPayload: Codable, Sendable, Equatable {
    public let title: String
    public let systemImage: String?
    public let caption: String?
    public let items: [ExternalInspectorItem]?
    public let sections: [ExternalInspectorSection]?

    public init(
        title: String,
        systemImage: String? = nil,
        caption: String? = nil,
        items: [ExternalInspectorItem]? = nil,
        sections: [ExternalInspectorSection]? = nil
    ) {
        self.title = title
        self.systemImage = systemImage
        self.caption = caption
        self.items = items
        self.sections = sections
    }

    public var hasDisplayableContent: Bool {
        if let sections, sections.contains(where: \.hasContent) {
            return true
        }
        if let items, !items.isEmpty {
            return true
        }
        return false
    }
}

public struct MediaInspectResult: Codable, Sendable, Equatable {
    public let overlay: ExternalTimelineOverlay?
    public let inspector: ExternalInspectorPayload?

    public init(overlay: ExternalTimelineOverlay? = nil, inspector: ExternalInspectorPayload? = nil) {
        self.overlay = overlay
        self.inspector = inspector
    }
}

public struct ResolvedMediaResult: Codable, Sendable, Equatable {
    public let streamURL: String
    public let title: String?
    public let duration: Double?
    public let thumbnailURL: String?
    public let httpHeaders: [String: String]?
    public let overlay: ExternalTimelineOverlay?
    public let inspector: ExternalInspectorPayload?

    public init(
        streamURL: String,
        title: String? = nil,
        duration: Double? = nil,
        thumbnailURL: String? = nil,
        httpHeaders: [String: String]? = nil,
        overlay: ExternalTimelineOverlay? = nil,
        inspector: ExternalInspectorPayload? = nil
    ) {
        self.streamURL = streamURL
        self.title = title
        self.duration = duration
        self.thumbnailURL = thumbnailURL
        self.httpHeaders = httpHeaders
        self.overlay = overlay
        self.inspector = inspector
    }
}

public struct JSONRPCErrorObject: Codable, Sendable, Equatable {
    public let code: Int?
    public let message: String

    public init(code: Int? = nil, message: String) {
        self.code = code
        self.message = message
    }
}

public struct JSONRPCResponse<Result: Decodable & Sendable>: Decodable, Sendable {
    public let jsonrpc: String?
    public let id: Int?
    public let result: Result?
    public let error: JSONRPCErrorObject?
}

public enum ExternalPluginError: Error, LocalizedError, Equatable {
    case missingExecutable
    case executableOutsidePluginDirectory(String)
    case executableNotFound(String)
    case executableNotExecutable(String)
    case timeout(TimeInterval)
    case cancelled
    case launchFailed(String)
    case nonZeroExit(Int32, String)
    case invalidResponse(String)
    case rpcError(String)

    public var errorDescription: String? {
        switch self {
        case .missingExecutable:
            return "Plugin manifest does not declare an executablePath."
        case .executableOutsidePluginDirectory(let path):
            return "Plugin executable path '\(path)' escapes the plugin directory."
        case .executableNotFound(let path):
            return "Plugin executable not found at '\(path)'."
        case .executableNotExecutable(let path):
            return "Plugin executable at '\(path)' is not executable."
        case .timeout(let seconds):
            return "Plugin timed out after \(Int(seconds.rounded()))s."
        case .cancelled:
            return "Plugin request was cancelled."
        case .launchFailed(let message):
            return "Failed to launch plugin process: \(message)"
        case .nonZeroExit(let status, let stderr):
            return stderr.isEmpty
                ? "Plugin exited with status \(status)."
                : "Plugin exited with status \(status): \(stderr)"
        case .invalidResponse(let detail):
            return "Invalid JSON-RPC response from plugin: \(detail)"
        case .rpcError(let message):
            return "Plugin RPC error: \(message)"
        }
    }
}

@MainActor
@Observable
public final class ExternalPluginState {
    public var overlay: ExternalTimelineOverlay?
    public var inspector: ExternalInspectorPayload?
    public var isInspecting: Bool = false
    public var errorMessage: String?

    public init() {}
}

final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

private struct InspectionCacheKey: Hashable {
    let path: String
    let mtime: Date?
    let sidecarMtime: Date?
    let sidecarSize: Int64?
    let durationTenths: Int
}

/// Real external JSON-RPC 2.0 stdio plugin host executing `media.inspect` and `url.resolve` off the main thread.
@MainActor
public final class ExternalStdioPlugin: ScenaPlugin {
    public static let defaultTimeout: TimeInterval = 3.0
    public static let defaultURLResolveTimeout: TimeInterval = 35.0
    nonisolated static let maxStdoutBytes = 4 * 1024 * 1024
    nonisolated static let maxStderrBytes = 64 * 1024
    nonisolated static let subprocessQueue = DispatchQueue(
        label: "com.scenaplayer.subprocess.stdio",
        qos: .utility,
        attributes: .concurrent
    )
    nonisolated static let pipeReadChunkBytes = 65536
    private static let maxCachedResolutions = 16
    private static let maxCachedInspections = 64

    public let manifest: PluginManifest
    public let manifestURL: URL
    public let pluginDirectoryURL: URL
    public let timeout: TimeInterval
    public let urlResolveTimeout: TimeInterval
    public let state = ExternalPluginState()

    private weak var context: PluginHostContext?
    private var requestGeneration: Int = 0
    private var sidecarInspectID: Int = 100_000
    private var inspectionTask: Task<Void, Never>?
    private var inspectionCancelFlag: CancellationFlag?
    private var activeResolveFlags: [UUID: CancellationFlag] = [:]
    private var resolvedCache: [String: (overlay: ExternalTimelineOverlay?, inspector: ExternalInspectorPayload?)] = [:]
    private var resolvedCacheOrder: [String] = []
    private var inspectionCache: [InspectionCacheKey: MediaInspectResult] = [:]
    private var inspectionCacheOrder: [InspectionCacheKey] = []

    public init(
        manifest: PluginManifest,
        manifestURL: URL,
        pluginDirectoryURL: URL? = nil,
        timeout: TimeInterval = ExternalStdioPlugin.defaultTimeout,
        urlResolveTimeout: TimeInterval = ExternalStdioPlugin.defaultURLResolveTimeout
    ) {
        self.manifest = manifest
        self.manifestURL = manifestURL
        self.pluginDirectoryURL = pluginDirectoryURL ?? manifestURL.deletingLastPathComponent()
        self.timeout = max(0.1, timeout)
        self.urlResolveTimeout = max(0.1, urlResolveTimeout)
    }

    public func activate(context: PluginHostContext) throws {
        self.context = context
        _ = try Self.resolveExecutableURL(
            executablePath: manifest.executablePath,
            pluginDirectoryURL: pluginDirectoryURL
        )
        state.errorMessage = nil
        context.reportError(nil)
    }

    public func deactivate() {
        requestGeneration += 1
        inspectionCancelFlag?.cancel()
        inspectionCancelFlag = nil
        inspectionTask?.cancel()
        inspectionTask = nil
        for flag in activeResolveFlags.values {
            flag.cancel()
        }
        activeResolveFlags.removeAll()
        state.overlay = nil
        state.inspector = nil
        state.isInspecting = false
        state.errorMessage = nil
        context = nil
    }

    public func mediaDidChange(url: URL?) {
        requestGeneration += 1
        let generation = requestGeneration
        inspectionCancelFlag?.cancel()
        inspectionCancelFlag = nil
        inspectionTask?.cancel()
        inspectionTask = nil

        guard manifest.capabilities.contains(.playerOverlay) || manifest.capabilities.contains(.inspectorPane) else {
            state.overlay = nil
            state.inspector = nil
            state.isInspecting = false
            state.errorMessage = nil
            context?.reportError(nil)
            return
        }

        guard let url else {
            state.overlay = nil
            state.inspector = nil
            state.isInspecting = false
            state.errorMessage = nil
            context?.reportError(nil)
            return
        }

        if let cached = resolvedCache[url.absoluteString] {
            state.overlay = cached.overlay
            state.inspector = cached.inspector
            state.isInspecting = false
            state.errorMessage = nil
            context?.reportError(nil)
            return
        }

        if !url.isFileURL {
            // Remote streams without cached url.resolve payloads have no local sidecar path to inspect.
            state.overlay = nil
            state.inspector = nil
            state.isInspecting = false
            state.errorMessage = nil
            context?.reportError(nil)
            return
        }

        let execURL: URL
        do {
            execURL = try Self.resolveExecutableURL(
                executablePath: manifest.executablePath,
                pluginDirectoryURL: pluginDirectoryURL
            )
        } catch {
            applyError(error.localizedDescription)
            return
        }

        let duration = context?.playbackSnapshot.duration ?? 0
        let pluginDir = pluginDirectoryURL
        let pluginID = manifest.id
        let requestID = generation
        let timeoutSeconds = timeout

        state.overlay = nil
        state.inspector = nil
        state.errorMessage = nil
        state.isInspecting = true

        let cancelFlag = CancellationFlag()
        inspectionCancelFlag = cancelFlag
        let task = Task { @MainActor [weak self] in
            let outcome = await withCheckedContinuation { continuation in
                Self.subprocessQueue.async {
                    let result = Self.invokeMediaInspect(
                        executableURL: execURL,
                        workingDirectoryURL: pluginDir,
                        pluginID: pluginID,
                        requestID: requestID,
                        mediaPath: url.path,
                        duration: duration,
                        timeout: timeoutSeconds,
                        cancellationFlag: cancelFlag
                    )
                    continuation.resume(returning: result)
                }
            }
            guard !Task.isCancelled && !cancelFlag.isCancelled else { return }
            guard let self, self.requestGeneration == generation else { return }
            self.state.isInspecting = false
            self.inspectionTask = nil
            self.inspectionCancelFlag = nil
            switch outcome {
            case .success(let result):
                self.state.overlay = Self.sanitizeOverlay(result.overlay)
                self.state.inspector = Self.sanitizeInspector(result.inspector)
                self.state.errorMessage = nil
                self.context?.reportError(nil)
            case .failure(let error):
                if error == .cancelled { return }
                self.applyError(error.localizedDescription)
            }
        }
        inspectionTask = task
    }

    /// Side-effect-free inspection query for multi-tile plugins (does not overwrite main Cinema player HUD/Inspector state).
    public func inspectMedia(url: URL, duration: Double) async -> MediaInspectResult? {
        guard manifest.capabilities.contains(.playerOverlay) else { return nil }
        if let cachedResolved = resolvedCache[url.absoluteString] {
            return MediaInspectResult(overlay: cachedResolved.overlay, inspector: cachedResolved.inspector)
        }
        guard url.isFileURL else { return nil }
        let standardizedURL = url.standardizedFileURL
        let standardizedPath = standardizedURL.path
        let sidecarPath = standardizedURL.deletingPathExtension().appendingPathExtension("info.json").path
        let durationTenths = Int((max(0, duration) * 10).rounded())
        let cacheKey = await withCheckedContinuation { continuation in
            Self.subprocessQueue.async {
                let fm = FileManager.default
                let mtime = (try? fm.attributesOfItem(atPath: standardizedPath)[.modificationDate]) as? Date
                let sidecarAttrs = try? fm.attributesOfItem(atPath: sidecarPath)
                let sidecarMtime = sidecarAttrs?[.modificationDate] as? Date
                let sidecarSize = (sidecarAttrs?[.size] as? NSNumber)?.int64Value
                continuation.resume(returning: InspectionCacheKey(
                    path: standardizedPath,
                    mtime: mtime,
                    sidecarMtime: sidecarMtime,
                    sidecarSize: sidecarSize,
                    durationTenths: durationTenths
                ))
            }
        }
        if let cached = inspectionCache[cacheKey] {
            inspectionCacheOrder.removeAll { $0 == cacheKey }
            inspectionCacheOrder.append(cacheKey)
            return cached
        }
        guard let execURL = try? Self.resolveExecutableURL(
            executablePath: manifest.executablePath,
            pluginDirectoryURL: pluginDirectoryURL
        ) else {
            return nil
        }
        sidecarInspectID += 1
        let requestID = sidecarInspectID
        let pluginDir = pluginDirectoryURL
        let pluginID = manifest.id
        let timeoutSeconds = timeout
        let cancelFlag = CancellationFlag()

        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Self.subprocessQueue.async {
                    let result = Self.invokeMediaInspect(
                        executableURL: execURL,
                        workingDirectoryURL: pluginDir,
                        pluginID: pluginID,
                        requestID: requestID,
                        mediaPath: standardizedPath,
                        duration: duration,
                        timeout: timeoutSeconds,
                        cancellationFlag: cancelFlag
                    )
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            cancelFlag.cancel()
        }

        guard case .success(let raw) = outcome else { return nil }
        let sanitized = MediaInspectResult(
            overlay: Self.sanitizeOverlay(raw.overlay),
            inspector: Self.sanitizeInspector(raw.inspector)
        )
        inspectionCache[cacheKey] = sanitized
        inspectionCacheOrder.removeAll { $0 == cacheKey }
        inspectionCacheOrder.append(cacheKey)
        while inspectionCacheOrder.count > Self.maxCachedInspections {
            let evicted = inspectionCacheOrder.removeFirst()
            inspectionCache.removeValue(forKey: evicted)
        }
        return sanitized
    }

    public func resolveURL(_ url: URL, maxHeight: Int = 1080) async throws -> ResolvedMediaResult? {
        guard manifest.capabilities.contains(.urlResolver) else { return nil }
        guard let validatedInput = Self.validatedHTTPURL(url.absoluteString) else {
            throw ExternalPluginError.invalidResponse("Only http:// and https:// URLs are supported.")
        }

        let execURL = try Self.resolveExecutableURL(
            executablePath: manifest.executablePath,
            pluginDirectoryURL: pluginDirectoryURL
        )

        sidecarInspectID += 1
        let requestID = sidecarInspectID
        let pluginDir = pluginDirectoryURL
        let pluginID = manifest.id
        let timeoutSeconds = urlResolveTimeout
        let clampedHeight = max(144, min(4320, maxHeight))

        let resolveToken = UUID()
        let cancelFlag = CancellationFlag()
        activeResolveFlags[resolveToken] = cancelFlag
        defer { activeResolveFlags.removeValue(forKey: resolveToken) }

        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Self.subprocessQueue.async {
                    let result = Self.invokeURLResolve(
                        executableURL: execURL,
                        workingDirectoryURL: pluginDir,
                        pluginID: pluginID,
                        requestID: requestID,
                        urlString: validatedInput.absoluteString,
                        maxHeight: clampedHeight,
                        timeout: timeoutSeconds,
                        cancellationFlag: cancelFlag
                    )
                    continuation.resume(returning: result)
                }
            }
        } onCancel: {
            cancelFlag.cancel()
        }

        try Task.checkCancellation()

        switch outcome {
        case .success(let raw):
            guard let sanitized = Self.sanitizeResolvedMedia(raw) else {
                throw ExternalPluginError.invalidResponse("Resolved streamURL must be a valid http:// or https:// URL.")
            }
            cacheResolvedPayload(
                for: sanitized.streamURL,
                overlay: sanitized.overlay,
                inspector: sanitized.inspector
            )
            return sanitized
        case .failure(.cancelled):
            throw CancellationError()
        case .failure(let error):
            throw error
        }
    }

    private func cacheResolvedPayload(
        for streamURL: String,
        overlay: ExternalTimelineOverlay?,
        inspector: ExternalInspectorPayload?
    ) {
        resolvedCache[streamURL] = (overlay: overlay, inspector: inspector)
        resolvedCacheOrder.removeAll { $0 == streamURL }
        resolvedCacheOrder.append(streamURL)
        while resolvedCacheOrder.count > Self.maxCachedResolutions {
            let evicted = resolvedCacheOrder.removeFirst()
            resolvedCache.removeValue(forKey: evicted)
        }
    }

    /// Awaits any in-flight `media.inspect` subprocess call (used by deterministic tests).
    public func waitForPendingInspection() async {
        while let task = inspectionTask {
            await task.value
        }
    }

    public func makePlayerOverlayView() -> AnyView? {
        guard manifest.capabilities.contains(.playerOverlay) else { return nil }
        guard let overlay = state.overlay,
              overlay.kind == "timelineCurve",
              overlay.points.count >= 2 else {
            return nil
        }
        return AnyView(
            TimelineCurveOverlayView(
                overlay: overlay,
                accessibilityTitle: manifest.name
            ) { [weak self] fraction in
                guard let self else { return }
                let duration = self.context?.playbackSnapshot.duration ?? 0
                if duration > 0 {
                    self.context?.seek(to: fraction * duration)
                }
            }
        )
    }

    public func makeInspectorPane() -> PluginInspectorPane? {
        guard manifest.capabilities.contains(.inspectorPane) else { return nil }
        return PluginInspectorPane(
            id: "\(manifest.id).inspector",
            pluginID: manifest.id,
            title: state.inspector?.title ?? manifest.name,
            systemImage: state.inspector?.systemImage ?? "sidebar.trailing",
            view: AnyView(
                ExternalInspectorPaneView(
                    manifest: manifest,
                    state: state,
                    onSeekTime: { [weak self] seconds in
                        self?.context?.seek(to: seconds)
                    },
                    onSeekFraction: { [weak self] fraction in
                        guard let self else { return }
                        let duration = self.context?.playbackSnapshot.duration ?? 0
                        if duration > 0 {
                            self.context?.seek(to: fraction * duration)
                        }
                    }
                )
            )
        )
    }

    private func applyError(_ message: String) {
        state.overlay = nil
        state.inspector = nil
        state.isInspecting = false
        state.errorMessage = message
        context?.reportError(message)
    }

    public nonisolated static func resolveExecutableURL(
        executablePath: String?,
        pluginDirectoryURL: URL
    ) throws -> URL {
        guard let raw = executablePath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              !raw.contains("\0") else {
            throw ExternalPluginError.missingExecutable
        }
        guard !raw.hasPrefix("/") else {
            throw ExternalPluginError.executableOutsidePluginDirectory(raw)
        }

        let baseDir = pluginDirectoryURL.resolvingSymlinksInPath().standardizedFileURL
        let candidate = baseDir.appendingPathComponent(raw).resolvingSymlinksInPath().standardizedFileURL
        let basePrefix = baseDir.path.hasSuffix("/") ? baseDir.path : baseDir.path + "/"
        guard candidate.path.hasPrefix(basePrefix) else {
            throw ExternalPluginError.executableOutsidePluginDirectory(raw)
        }

        var isDir: ObjCBool = false
        let fm = FileManager.default
        guard fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue else {
            throw ExternalPluginError.executableNotFound(raw)
        }
        guard fm.isExecutableFile(atPath: candidate.path) else {
            throw ExternalPluginError.executableNotExecutable(raw)
        }
        return candidate
    }

    public nonisolated static func validatedHTTPURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        return components.url
    }

    nonisolated private static func sanitizeOverlay(_ overlay: ExternalTimelineOverlay?) -> ExternalTimelineOverlay? {
        guard let overlay, overlay.kind == "timelineCurve" else { return nil }
        let clampedPoints = overlay.points
            .filter(\.isFinite)
            .map { max(0, min(1, $0)) }
        guard clampedPoints.count >= 2 else { return nil }
        let clampedMarkers = overlay.markers?.compactMap { marker -> ExternalOverlayMarker? in
            guard marker.time.isFinite, marker.normalizedX.isFinite, marker.intensity.isFinite else {
                return nil
            }
            return ExternalOverlayMarker(
                time: max(0, marker.time),
                normalizedX: max(0, min(1, marker.normalizedX)),
                intensity: max(0, min(1, marker.intensity)),
                label: marker.label
            )
        }
        return ExternalTimelineOverlay(kind: overlay.kind, points: clampedPoints, markers: clampedMarkers)
    }

    nonisolated private static func sanitizeInspectorItem(_ item: ExternalInspectorItem) -> ExternalInspectorItem {
        let clampedIntensity = item.intensity.flatMap { $0.isFinite ? max(0, min(1, $0)) : nil }
        let clampedSeek = item.seekTo.flatMap { $0.isFinite ? max(0, $0) : nil }
        return ExternalInspectorItem(
            label: item.label,
            title: item.title,
            detail: item.detail,
            intensity: clampedIntensity,
            seekTo: clampedSeek
        )
    }

    nonisolated private static func sanitizeInspector(_ inspector: ExternalInspectorPayload?) -> ExternalInspectorPayload? {
        guard let inspector else { return nil }
        let cleanItems = inspector.items?.map(sanitizeInspectorItem)
        let cleanSections = inspector.sections?.compactMap { section -> ExternalInspectorSection? in
            switch section.kind {
            case "metadata":
                let cleanRows = section.rows?.compactMap { row -> ExternalMetadataRow? in
                    let label = row.label.trimmingCharacters(in: .whitespacesAndNewlines)
                    let value = row.value.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !label.isEmpty, !value.isEmpty else { return nil }
                    let validOpenURL = row.openURL.flatMap { validatedHTTPURL($0)?.absoluteString }
                    return ExternalMetadataRow(label: label, value: value, openURL: validOpenURL)
                }
                guard let cleanRows, !cleanRows.isEmpty else { return nil }
                return ExternalInspectorSection(
                    title: section.title,
                    kind: section.kind,
                    caption: section.caption,
                    rows: cleanRows
                )
            case "timelineList", "intensityList":
                let sectionItems = section.items?.map(sanitizeInspectorItem)
                guard let sectionItems, !sectionItems.isEmpty else { return nil }
                return ExternalInspectorSection(
                    title: section.title,
                    kind: section.kind,
                    caption: section.caption,
                    items: sectionItems
                )
            default:
                return nil
            }
        }
        return ExternalInspectorPayload(
            title: inspector.title,
            systemImage: inspector.systemImage,
            caption: inspector.caption,
            items: cleanItems,
            sections: cleanSections?.isEmpty == true ? nil : cleanSections
        )
    }

    nonisolated private static func sanitizeResolvedMedia(_ raw: ResolvedMediaResult) -> ResolvedMediaResult? {
        guard let validURL = validatedHTTPURL(raw.streamURL) else { return nil }
        let cleanTitle = raw.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDuration = raw.duration.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let cleanThumb: String? = raw.thumbnailURL.flatMap { candidate in
            guard let url = validatedHTTPURL(candidate),
                  url.scheme?.lowercased() == "https" else {
                return nil
            }
            return url.absoluteString
        }
        let cleanHeaders: [String: String]? = raw.httpHeaders.flatMap { headers in
            var filtered: [String: String] = [:]
            for (k, v) in headers {
                let key = k.trimmingCharacters(in: .whitespacesAndNewlines)
                let val = v.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty, !val.isEmpty,
                      !key.contains("\r"), !key.contains("\n"),
                      !val.contains("\r"), !val.contains("\n") else {
                    continue
                }
                filtered[key] = val
            }
            return filtered.isEmpty ? nil : filtered
        }
        return ResolvedMediaResult(
            streamURL: validURL.absoluteString,
            title: cleanTitle?.isEmpty == true ? nil : cleanTitle,
            duration: cleanDuration,
            thumbnailURL: cleanThumb,
            httpHeaders: cleanHeaders,
            overlay: sanitizeOverlay(raw.overlay),
            inspector: sanitizeInspector(raw.inspector)
        )
    }

}

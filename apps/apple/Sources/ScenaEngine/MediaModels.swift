import Foundation
import QuartzCore
import RatingsCore

public enum BackendKind: String, Sendable, Codable, CaseIterable {
    case avFoundation = "AVFoundation"
    case libmpv = "libmpv"
}

public enum MediaTrackKind: String, Sendable, Codable {
    case video
    case audio
    case subtitle
    case other
}

public struct MediaTrack: Identifiable, Sendable, Equatable {
    public let id: String
    public let kind: MediaTrackKind
    public let title: String
    public let language: String?
    public let codec: String?
    public let isDefault: Bool

    public init(
        id: String,
        kind: MediaTrackKind,
        title: String,
        language: String? = nil,
        codec: String? = nil,
        isDefault: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.language = language
        self.codec = codec
        self.isDefault = isDefault
    }
}

public struct MediaInfo: Sendable, Equatable {
    public let url: URL
    public let title: String
    public let container: String
    public let duration: Double
    public let resolutionWidth: Int?
    public let resolutionHeight: Int?
    public let fileSizeBytes: Int64?
    public let artist: String?
    public let album: String?
    public let sampleRateHz: Double?
    public let bitRateBps: Double?
    public let channelCount: Int?
    public let audioCodec: String?

    public init(
        url: URL,
        title: String,
        container: String,
        duration: Double,
        resolutionWidth: Int? = nil,
        resolutionHeight: Int? = nil,
        fileSizeBytes: Int64? = nil,
        artist: String? = nil,
        album: String? = nil,
        sampleRateHz: Double? = nil,
        bitRateBps: Double? = nil,
        channelCount: Int? = nil,
        audioCodec: String? = nil
    ) {
        self.url = url
        self.title = title
        self.container = container
        self.duration = duration
        self.resolutionWidth = resolutionWidth
        self.resolutionHeight = resolutionHeight
        self.fileSizeBytes = fileSizeBytes
        self.artist = artist
        self.album = album
        self.sampleRateHz = sampleRateHz
        self.bitRateBps = bitRateBps
        self.channelCount = channelCount
        self.audioCodec = audioCodec
    }

    public var resolutionLabel: String? {
        guard let w = resolutionWidth, let h = resolutionHeight, w > 0, h > 0 else { return nil }
        return "\(w) × \(h)"
    }

    public var audioSpecLabel: String? {
        var parts: [String] = []
        if let audioCodec, !audioCodec.isEmpty {
            parts.append(audioCodec)
        } else if !container.isEmpty {
            parts.append(container)
        }
        if let sampleRateHz, sampleRateHz.isFinite, sampleRateHz > 0 {
            let kHz = sampleRateHz / 1000.0
            if abs(kHz.rounded() - kHz) < 0.05 {
                parts.append("\(Int(kHz.rounded())) kHz")
            } else {
                parts.append(String(format: "%.1f kHz", kHz))
            }
        }
        if let channelCount, channelCount > 0 {
            parts.append(channelCount == 1 ? "Mono" : (channelCount == 2 ? "Stereo" : "\(channelCount) ch"))
        }
        if let bitRateBps, bitRateBps.isFinite, bitRateBps >= 1000 {
            parts.append("\(Int((bitRateBps / 1000.0).rounded())) kbps")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

public enum PlaybackFormatSupport {
    public static let audioOnlyExtensions: Set<String> = [
        "m4a", "m4b", "mp3", "aac", "wav", "caf", "aiff", "flac", "alac"
    ]

    public static let avFoundationVideoExtensions: Set<String> = [
        "mp4", "mov", "m4v"
    ]

    public static let avFoundationExtensions: Set<String> = avFoundationVideoExtensions.union(audioOnlyExtensions)

    public static let libmpvPreferredExtensions: Set<String> = [
        "mkv", "webm", "avi", "flv", "wmv", "ogv", "ts", "m2ts", "mpg", "mpeg"
    ]

    public static let allSupportedExtensions: Set<String> = avFoundationExtensions.union(libmpvPreferredExtensions)

    public static var playableExtensions: Set<String> {
        LibMPVBackend.supportsVideoRendering ? allSupportedExtensions : avFoundationExtensions
    }

    public static func isAudioOnlyExtension(_ ext: String) -> Bool {
        audioOnlyExtensions.contains(ext.lowercased())
    }

    public static func isPlayableInApp(url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext.isEmpty { return true }
        return playableExtensions.contains(ext)
    }

    public static func preferredBackend(for url: URL) -> BackendKind {
        let ext = url.pathExtension.lowercased()
        if libmpvPreferredExtensions.contains(ext) {
            return .libmpv
        }
        return .avFoundation
    }
}

public enum TimeFormatter {
    public static func clockString(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}

public enum PlaybackRatePreset {
    public static let minRate: Double = 0.25
    public static let maxRate: Double = 4.0
    public static let all: [Double] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0, 4.0]

    public static func clamp(_ rate: Double) -> Double {
        guard rate.isFinite else { return 1.0 }
        return max(minRate, min(maxRate, rate))
    }

    public static func label(for rate: Double) -> String {
        if rate.rounded() == rate {
            return "\(Int(rate))×"
        }
        let formatted = String(format: "%.2f", rate)
        let trimmed = formatted
            .replacingOccurrences(of: #"0+$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\.$"#, with: "", options: .regularExpression)
        return "\(trimmed)×"
    }
}

public struct MediaChapter: Identifiable, Sendable, Equatable {
    public let id: Int
    public let title: String
    public let startTime: Double
    public let endTime: Double

    public init(id: Int, title: String, startTime: Double, endTime: Double) {
        self.id = id
        self.title = title
        self.startTime = max(0, startTime.isFinite ? startTime : 0)
        self.endTime = max(self.startTime, endTime.isFinite ? endTime : self.startTime)
    }

    public func contains(time: Double) -> Bool {
        time >= startTime && time < endTime
    }
}

public enum AspectMode: String, CaseIterable, Codable, Sendable, Identifiable {
    case fit
    case fill
    case r16x9
    case r4x3
    case r21x9
    case r235x1

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .fit: return "Fit"
        case .fill: return "Fill"
        case .r16x9: return "16:9"
        case .r4x3: return "4:3"
        case .r21x9: return "21:9"
        case .r235x1: return "2.35:1"
        }
    }

    public var targetRatio: Double? {
        switch self {
        case .fit, .fill: return nil
        case .r16x9: return 16.0 / 9.0
        case .r4x3: return 4.0 / 3.0
        case .r21x9: return 21.0 / 9.0
        case .r235x1: return 2.35
        }
    }
}

public struct VideoTransform: Equatable, Codable, Sendable {
    public static let minZoom: Double = 1.0
    public static let maxZoom: Double = 2.0
    public static let identity = VideoTransform()

    public var aspect: AspectMode
    public var zoom: Double {
        didSet { zoom = Self.clampZoom(zoom) }
    }
    public var quarterTurns: Int {
        didSet { quarterTurns = Self.normalizeQuarterTurns(quarterTurns) }
    }
    public var flipH: Bool
    public var flipV: Bool

    public init(
        aspect: AspectMode = .fit,
        zoom: Double = 1.0,
        quarterTurns: Int = 0,
        flipH: Bool = false,
        flipV: Bool = false
    ) {
        self.aspect = aspect
        self.zoom = Self.clampZoom(zoom)
        self.quarterTurns = Self.normalizeQuarterTurns(quarterTurns)
        self.flipH = flipH
        self.flipV = flipV
    }

    public var isIdentity: Bool {
        aspect == .fit && abs(zoom - 1.0) < 0.001 && quarterTurns == 0 && !flipH && !flipV
    }

    public mutating func rotateClockwise() {
        quarterTurns = Self.normalizeQuarterTurns(quarterTurns + 1)
    }

    public mutating func reset() {
        self = .identity
    }

    public static func clampZoom(_ value: Double) -> Double {
        guard value.isFinite else { return 1.0 }
        return max(minZoom, min(maxZoom, value))
    }

    public static func normalizeQuarterTurns(_ value: Int) -> Int {
        let rem = value % 4
        return rem < 0 ? rem + 4 : rem
    }

    /// Computes a compositor-only `CATransform3D` for `AVPlayerLayer` (zero pixel copy).
    public func caTransform(naturalAspectRatio: Double?) -> CATransform3D {
        var transform = CATransform3DIdentity
        let signX: CGFloat = flipH ? -1.0 : 1.0
        let signY: CGFloat = flipV ? -1.0 : 1.0

        var aspectScaleX: CGFloat = 1.0
        var aspectScaleY: CGFloat = 1.0
        if let target = aspect.targetRatio,
           let natural = naturalAspectRatio,
           natural.isFinite, natural > 0.05 {
            let ratioFactor = target / natural
            if ratioFactor >= 1.0 {
                aspectScaleX = CGFloat(ratioFactor)
            } else {
                aspectScaleY = CGFloat(1.0 / ratioFactor)
            }
        }

        let z = CGFloat(Self.clampZoom(zoom))
        transform = CATransform3DScale(transform, aspectScaleX * z * signX, aspectScaleY * z * signY, 1.0)
        if quarterTurns != 0 {
            let radians = -CGFloat(quarterTurns) * (.pi / 2.0)
            transform = CATransform3DRotate(transform, radians, 0, 0, 1)
        }
        return transform
    }
}

public struct ABLoopRange: Equatable, Sendable {
    public static let minimumSpanSeconds: Double = 0.2

    public private(set) var pointA: Double?
    public private(set) var pointB: Double?

    public init(pointA: Double? = nil, pointB: Double? = nil) {
        self.pointA = pointA.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        if let a = self.pointA, let b = pointB, b.isFinite, b > a + Self.minimumSpanSeconds {
            self.pointB = b
        } else {
            self.pointB = nil
        }
    }

    public var isActive: Bool {
        guard let a = pointA, let b = pointB else { return false }
        return b > a + Self.minimumSpanSeconds
    }

    @discardableResult
    public mutating func setA(_ seconds: Double) -> Bool {
        guard seconds.isFinite, seconds >= 0 else { return false }
        pointA = seconds
        if let b = pointB, b <= seconds + Self.minimumSpanSeconds {
            pointB = nil
        }
        return true
    }

    /// Requires `pointA` to exist and `B > A + 0.2s`.
    @discardableResult
    public mutating func setB(_ seconds: Double) -> Bool {
        guard let a = pointA, seconds.isFinite, seconds > a + Self.minimumSpanSeconds else {
            return false
        }
        pointB = seconds
        return true
    }

    public mutating func clear() {
        pointA = nil
        pointB = nil
    }

    public func shouldLoop(at currentTime: Double) -> Bool {
        guard isActive, let b = pointB else { return false }
        return currentTime >= b
    }
}

public enum StreamStartupProfile: String, Sendable, Equatable, Codable {
    case localFile
    case remoteShortForm
    case remoteLongForm
}

public struct StreamStartupPlan: Sendable, Equatable {
    public let profile: StreamStartupProfile
    public let waitToMinimizeStalling: Bool
    public let initialCachePauseWaitSeconds: Double
    public let preferredForwardBufferSeconds: Double
    public let mpvCacheEnabled: Bool
    public let mpvHLSBitrate: String
    public let warmStartBitrateBps: Double?

    public init(
        profile: StreamStartupProfile,
        waitToMinimizeStalling: Bool,
        initialCachePauseWaitSeconds: Double,
        preferredForwardBufferSeconds: Double,
        mpvCacheEnabled: Bool,
        mpvHLSBitrate: String,
        warmStartBitrateBps: Double?
    ) {
        self.profile = profile
        self.waitToMinimizeStalling = waitToMinimizeStalling
        self.initialCachePauseWaitSeconds = initialCachePauseWaitSeconds
        self.preferredForwardBufferSeconds = preferredForwardBufferSeconds
        self.mpvCacheEnabled = mpvCacheEnabled
        self.mpvHLSBitrate = mpvHLSBitrate
        self.warmStartBitrateBps = warmStartBitrateBps
    }
}

public enum StreamStartupPolicy {
    public static let startupWaitCapSeconds: Double = 1.2
    public static let spinnerDelayMilliseconds: Int = 400
    public static let bandwidthDecayTTLSeconds: TimeInterval = 86_400
    public static let ewmaAlpha: Double = 0.30
    public static let warmStartSafetyFactor: Double = 0.70
    public static let minWarmStartBitrateBps: Double = 2_500_000
    public static let maxWarmStartBitrateBps: Double = 35_000_000
    public static let maxValidSampleBitrateBps: Double = 2_000_000_000
    public static let highBitrateMaxThresholdBps: Double = 12_000_000
    public static let nextQueuePreconnectLeadSeconds: Double = 30.0
    public static let bandwidthPersistIntervalSeconds: TimeInterval = 5.0
    public static let globalBandwidthKey: String = "__global__"

    public static func shouldRecordCacheSpeedSample(
        pausedForCache: Bool,
        hasObservedBufferState: Bool,
        bufferPercent: Int,
        bitsPerSecond: Double
    ) -> Bool {
        guard bitsPerSecond.isFinite, bitsPerSecond > 0, bitsPerSecond <= maxValidSampleBitrateBps else {
            return false
        }
        return pausedForCache || (hasObservedBufferState && bufferPercent < 100)
    }

    public static func shouldReleaseStartupBufferWait(
        elapsedSeconds: Double,
        isRemote: Bool,
        didEmitFirstFrame: Bool,
        pausedForCache: Bool,
        alreadyReleased: Bool
    ) -> Bool {
        guard isRemote, !alreadyReleased, elapsedSeconds.isFinite, elapsedSeconds >= startupWaitCapSeconds else {
            return false
        }
        return pausedForCache || !didEmitFirstFrame
    }

    public static func warmStartBitrate(from estimatedBitrateBps: Double?) -> Double? {
        guard let estimate = estimatedBitrateBps, estimate.isFinite, estimate > 0 else {
            return nil
        }
        let scaled = estimate * warmStartSafetyFactor
        return max(minWarmStartBitrateBps, min(maxWarmStartBitrateBps, scaled))
    }

    public static func resolve(
        url: URL,
        isShortForm: Bool = false,
        estimatedBitrateBps: Double? = nil
    ) -> StreamStartupPlan {
        if url.isFileURL {
            return StreamStartupPlan(
                profile: .localFile,
                waitToMinimizeStalling: false,
                initialCachePauseWaitSeconds: 0,
                preferredForwardBufferSeconds: 0,
                mpvCacheEnabled: false,
                mpvHLSBitrate: "max",
                warmStartBitrateBps: nil
            )
        }

        let warmStart = warmStartBitrate(from: estimatedBitrateBps)
        if isShortForm {
            let hlsBitrate = warmStart.map { String(Int($0.rounded())) } ?? "max"
            return StreamStartupPlan(
                profile: .remoteShortForm,
                waitToMinimizeStalling: false,
                initialCachePauseWaitSeconds: 0,
                preferredForwardBufferSeconds: 2.0,
                mpvCacheEnabled: true,
                mpvHLSBitrate: hlsBitrate,
                warmStartBitrateBps: warmStart
            )
        }

        let hlsBitrate: String
        if let warmStart {
            hlsBitrate = warmStart >= highBitrateMaxThresholdBps
                ? "max"
                : String(Int(warmStart.rounded()))
        } else {
            hlsBitrate = "max"
        }
        return StreamStartupPlan(
            profile: .remoteLongForm,
            waitToMinimizeStalling: true,
            initialCachePauseWaitSeconds: startupWaitCapSeconds,
            preferredForwardBufferSeconds: 6.0,
            mpvCacheEnabled: true,
            mpvHLSBitrate: hlsBitrate,
            warmStartBitrateBps: warmStart
        )
    }
}

public final class BandwidthMemoryStore: @unchecked Sendable {
    public struct Sample: Codable, Equatable, Sendable {
        public let ewmaBps: Double
        public let updatedAtEpochSec: TimeInterval

        public init(ewmaBps: Double, updatedAtEpochSec: TimeInterval) {
            self.ewmaBps = ewmaBps
            self.updatedAtEpochSec = updatedAtEpochSec
        }
    }

    public static let defaultStorageKey = "scena.stream.bandwidthMemory.v1"

    private let lock = NSLock()
    private let userDefaults: UserDefaults?
    private let storageKey: String
    private var samples: [String: Sample] = [:]
    private var isDirty: Bool = false
    private var hasPersistedOnce: Bool = false
    private var lastPersistEpochSec: TimeInterval = 0
    public private(set) var persistWriteCount: Int = 0

    public init(userDefaults: UserDefaults? = .standard, storageKey: String = BandwidthMemoryStore.defaultStorageKey) {
        self.userDefaults = userDefaults
        self.storageKey = storageKey
        self.samples = Self.load(from: userDefaults, key: storageKey)
    }

    public func recordSample(
        host: String?,
        bitsPerSecond: Double,
        now: TimeInterval = Date().timeIntervalSince1970,
        isPrivate: Bool = false
    ) {
        guard !isPrivate,
              now.isFinite,
              bitsPerSecond.isFinite,
              bitsPerSecond > 0,
              bitsPerSecond <= StreamStartupPolicy.maxValidSampleBitrateBps else {
            return
        }

        lock.lock()
        defer { lock.unlock() }

        updateEntryLocked(key: StreamStartupPolicy.globalBandwidthKey, sampleBps: bitsPerSecond, now: now)
        if let normalizedHost = Self.normalizeHost(host) {
            updateEntryLocked(key: normalizedHost, sampleBps: bitsPerSecond, now: now)
        }
        isDirty = true
        let shouldPersistNow = !hasPersistedOnce
            || now < lastPersistEpochSec
            || (now - lastPersistEpochSec) >= StreamStartupPolicy.bandwidthPersistIntervalSeconds
        if shouldPersistNow {
            persistLocked(now: now)
        }
    }

    public func flush(now: TimeInterval = Date().timeIntervalSince1970) {
        lock.lock()
        defer { lock.unlock() }
        guard isDirty else { return }
        persistLocked(now: now)
    }

    public func estimatedBitrateBps(
        for host: String?,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> Double? {
        guard now.isFinite else { return nil }
        lock.lock()
        defer { lock.unlock() }

        if let normalizedHost = Self.normalizeHost(host),
           let entry = samples[normalizedHost],
           Self.isFresh(entry, now: now) {
            return entry.ewmaBps
        }
        if let global = samples[StreamStartupPolicy.globalBandwidthKey],
           Self.isFresh(global, now: now) {
            return global.ewmaBps
        }
        return nil
    }

    private func updateEntryLocked(key: String, sampleBps: Double, now: TimeInterval) {
        let nextEWMA: Double
        let existing = samples[key].flatMap { Self.isFresh($0, now: now) ? $0 : nil }
        let previousBps = existing?.ewmaBps ?? 0
        // Match StreamStartupPolicy.ewmaAlpha exactly on a 1s step through Rust bandwidth.record_sample
        // (falling back to bandwidth.estimate_bps if record_sample fails).
        let halfLifeSeconds = -1.0 / log2(1.0 - StreamStartupPolicy.ewmaAlpha)
        let history: [ScenaBandwidthSample] = existing.map {
            [Self.makeCoreSample(bitsPerSecond: $0.ewmaBps, timestampEpochSeconds: 0.0)]
        } ?? []
        let newSample = Self.makeCoreSample(
            bitsPerSecond: sampleBps,
            timestampEpochSeconds: existing == nil ? 0.0 : 1.0
        )
        if let bridge = ScenaCoreBridge.shared,
           let recorded = try? bridge.recordBandwidthSample(
               samples: history,
               newSample: newSample,
               maxSamples: 32,
               halfLifeSeconds: halfLifeSeconds
           ),
           recorded.ewmaBps.isFinite,
           recorded.ewmaBps > 0 {
            nextEWMA = recorded.ewmaBps
        } else if let bridge = ScenaCoreBridge.shared,
                  let estimate = try? bridge.estimateBandwidthBps(
                      previousBps: previousBps,
                      elapsedSeconds: 1.0,
                      halfLifeSeconds: halfLifeSeconds,
                      sampleBytes: UInt64(max(0, (sampleBps / 8.0).rounded())),
                      sampleDurationSeconds: 1.0
                  ),
                  estimate.estimatedBps.isFinite,
                  estimate.estimatedBps > 0 {
            nextEWMA = estimate.estimatedBps
        } else if let existing {
            let alpha = StreamStartupPolicy.ewmaAlpha
            nextEWMA = alpha * sampleBps + (1.0 - alpha) * existing.ewmaBps
        } else {
            nextEWMA = sampleBps
        }
        samples[key] = Sample(ewmaBps: nextEWMA, updatedAtEpochSec: now)
    }

    private static func makeCoreSample(bitsPerSecond: Double, timestampEpochSeconds: Double) -> ScenaBandwidthSample {
        let safeBps = max(0, bitsPerSecond)
        if safeBps <= StreamStartupPolicy.maxValidSampleBitrateBps {
            return ScenaBandwidthSample(
                bytes: UInt64((safeBps * 125.0).rounded()),
                durationSeconds: 1000.0,
                timestampEpochSeconds: timestampEpochSeconds
            )
        }
        return ScenaBandwidthSample(
            bytes: UInt64(min(Double(UInt64.max), (safeBps / 8.0).rounded())),
            durationSeconds: 1.0,
            timestampEpochSeconds: timestampEpochSeconds
        )
    }

    private func persistLocked(now: TimeInterval) {
        guard let userDefaults,
              let data = try? JSONEncoder().encode(samples) else {
            return
        }
        userDefaults.set(data, forKey: storageKey)
        isDirty = false
        hasPersistedOnce = true
        lastPersistEpochSec = now
        persistWriteCount += 1
    }

    private static func load(from userDefaults: UserDefaults?, key: String) -> [String: Sample] {
        guard let data = userDefaults?.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: Sample].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private static func isFresh(_ sample: Sample, now: TimeInterval) -> Bool {
        guard sample.ewmaBps.isFinite, sample.ewmaBps > 0, sample.updatedAtEpochSec.isFinite else {
            return false
        }
        let age = now - sample.updatedAtEpochSec
        return age >= 0 && age < StreamStartupPolicy.bandwidthDecayTTLSeconds
    }

    private static func normalizeHost(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }
}

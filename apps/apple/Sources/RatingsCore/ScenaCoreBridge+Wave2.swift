import Foundation

public struct ScenaBandwidthEstimate: Sendable, Equatable {
    public let estimatedBps: Double
    public let sampleBps: Double
    public let alpha: Double

    public init(estimatedBps: Double, sampleBps: Double, alpha: Double) {
        self.estimatedBps = estimatedBps
        self.sampleBps = sampleBps
        self.alpha = alpha
    }
}

public struct ScenaBandwidthSample: Codable, Sendable, Equatable {
    public let bytes: UInt64
    public let durationSeconds: Double
    public let timestampEpochSeconds: Double

    public init(bytes: UInt64, durationSeconds: Double, timestampEpochSeconds: Double) {
        self.bytes = bytes
        self.durationSeconds = durationSeconds
        self.timestampEpochSeconds = timestampEpochSeconds
    }

    var jsonDictionary: [String: Any] {
        [
            "bytes": NSNumber(value: bytes),
            "durationSeconds": durationSeconds,
            "timestampEpochSeconds": timestampEpochSeconds
        ]
    }
}

public struct ScenaBandwidthRecordResult: Sendable, Equatable {
    public let samples: [ScenaBandwidthSample]
    public let sampleBps: Double
    public let ewmaBps: Double
    public let sampleCount: Int

    public init(
        samples: [ScenaBandwidthSample],
        sampleBps: Double,
        ewmaBps: Double,
        sampleCount: Int
    ) {
        self.samples = samples
        self.sampleBps = sampleBps
        self.ewmaBps = ewmaBps
        self.sampleCount = sampleCount
    }
}

public struct ScenaReleaseURLValidation: Sendable, Equatable {
    public let valid: Bool
    public let normalizedURL: String?
    public let reason: String?

    public init(valid: Bool, normalizedURL: String?, reason: String?) {
        self.valid = valid
        self.normalizedURL = normalizedURL
        self.reason = reason
    }
}

extension ScenaCoreBridge {
    /// Compares two semantic version strings via Rust core `update.compare_semver`.
    /// Returns `-1` if `lhs < rhs`, `0` if equal, or `1` if `lhs > rhs`.
    public func compareSemver(lhs: String, rhs: String) throws -> Int {
        let res = try dispatch(
            op: "update.compare_semver",
            payload: ["lhs": lhs, "rhs": rhs]
        )
        guard let order = (res["order"] as? NSNumber)?.intValue else {
            throw ScenaCoreError(code: "invalidResponse", message: "update.compare_semver missing order")
        }
        return order
    }

    /// Validates a GitHub release URL via Rust core `update.validate_release_url`.
    public func validateReleaseURL(_ rawURL: String) throws -> ScenaReleaseURLValidation {
        let res = try dispatch(
            op: "update.validate_release_url",
            payload: ["url": rawURL]
        )
        let valid = (res["valid"] as? Bool) ?? false
        return ScenaReleaseURLValidation(
            valid: valid,
            normalizedURL: res["normalizedUrl"] as? String,
            reason: res["reason"] as? String
        )
    }

    /// Computes a half-life-decayed EWMA bandwidth estimate via Rust core `bandwidth.estimate_bps`.
    public func estimateBandwidthBps(
        previousBps: Double,
        elapsedSeconds: Double,
        halfLifeSeconds: Double,
        sampleBytes: UInt64,
        sampleDurationSeconds: Double
    ) throws -> ScenaBandwidthEstimate {
        let res = try dispatch(
            op: "bandwidth.estimate_bps",
            payload: [
                "previousBps": previousBps,
                "elapsedSeconds": elapsedSeconds,
                "halfLifeSeconds": halfLifeSeconds,
                "sampleBytes": NSNumber(value: sampleBytes),
                "sampleDurationSeconds": sampleDurationSeconds
            ]
        )
        guard let estimatedBps = (res["estimatedBps"] as? NSNumber)?.doubleValue,
              let sampleBps = (res["sampleBps"] as? NSNumber)?.doubleValue,
              let alpha = (res["alpha"] as? NSNumber)?.doubleValue else {
            throw ScenaCoreError(code: "invalidResponse", message: "bandwidth.estimate_bps missing numeric fields")
        }
        return ScenaBandwidthEstimate(
            estimatedBps: estimatedBps,
            sampleBps: sampleBps,
            alpha: alpha
        )
    }

    /// Appends a bandwidth sample to bounded history and computes half-life-decayed EWMA bps
    /// via Rust core `bandwidth.record_sample`.
    public func recordBandwidthSample(
        samples: [ScenaBandwidthSample],
        newSample: ScenaBandwidthSample,
        maxSamples: Int = 32,
        halfLifeSeconds: Double = 10.0
    ) throws -> ScenaBandwidthRecordResult {
        let res = try dispatch(
            op: "bandwidth.record_sample",
            payload: [
                "samples": samples.map(\.jsonDictionary),
                "newSample": newSample.jsonDictionary,
                "maxSamples": maxSamples,
                "halfLifeSeconds": halfLifeSeconds
            ]
        )
        guard let rawSamples = res["samples"] as? [[String: Any]],
              let sampleBps = (res["sampleBps"] as? NSNumber)?.doubleValue,
              let ewmaBps = (res["ewmaBps"] as? NSNumber)?.doubleValue,
              let sampleCount = (res["sampleCount"] as? NSNumber)?.intValue else {
            throw ScenaCoreError(code: "invalidResponse", message: "bandwidth.record_sample missing required fields")
        }
        let decodedSamples = try rawSamples.map { entry -> ScenaBandwidthSample in
            guard let bytes = (entry["bytes"] as? NSNumber)?.uint64Value,
                  let durationSeconds = (entry["durationSeconds"] as? NSNumber)?.doubleValue,
                  let timestampEpochSeconds = (entry["timestampEpochSeconds"] as? NSNumber)?.doubleValue else {
                throw ScenaCoreError(code: "invalidResponse", message: "bandwidth.record_sample returned malformed sample")
            }
            return ScenaBandwidthSample(
                bytes: bytes,
                durationSeconds: durationSeconds,
                timestampEpochSeconds: timestampEpochSeconds
            )
        }
        return ScenaBandwidthRecordResult(
            samples: decodedSamples,
            sampleBps: sampleBps,
            ewmaBps: ewmaBps,
            sampleCount: sampleCount
        )
    }
}

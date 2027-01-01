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
}

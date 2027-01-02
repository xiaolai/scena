import Foundation
import RatingsCore

public enum AudioEQPreset: String, CaseIterable, Codable, Sendable, Identifiable {
    case flat
    case dialogue
    case cinema
    case lateNight
    case bassBoost
    case trebleLift
    case music
    case custom

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .flat: return "Flat"
        case .dialogue: return "Dialogue / Voice"
        case .cinema: return "Cinema"
        case .lateNight: return "Late Night"
        case .bassBoost: return "Bass Boost"
        case .trebleLift: return "Treble Lift"
        case .music: return "Music"
        case .custom: return "Custom"
        }
    }

    /// 10-band gains in dB for `[31.25, 62.5, 125, 250, 500, 1k, 2k, 4k, 8k, 16k]` Hz (canonical Rust core).
    public var gainsDB: [Double] {
        if self == .custom { return [0, 0, 0, 0, 0, 0, 0, 0, 0, 0] }
        let bridge = try! ScenaCoreBridge.requireShared()
        guard let res = try? bridge.dispatch(op: "dsp.presets", payload: ["preset": rawValue]),
              let bands = res["selectedBands"] as? [NSNumber],
              bands.count == 10 else {
            fatalError("dsp.presets failed in Rust core for preset '\(rawValue)'")
        }
        return bands.map(\.doubleValue)
    }

    public static func buildLavfiFilter(
        bands: [Double],
        enabled: Bool = true,
        mode: String = "single_graph",
        boostPct: Double? = nil,
        lateNightCompressor: Bool = false,
        voiceClarity: Bool = false
    ) -> String {
        let bridge = try! ScenaCoreBridge.requireShared()
        var payload: [String: Any] = [
            "bands": bands,
            "enabled": enabled,
            "mode": mode,
            "lateNightCompressor": lateNightCompressor,
            "voiceClarity": voiceClarity
        ]
        if let boostPct { payload["boostPct"] = boostPct }
        guard let res = try? bridge.dispatch(op: "dsp.build_lavfi", payload: payload),
              let filter = res["filter"] as? String else {
            fatalError("dsp.build_lavfi failed in Rust core")
        }
        return filter
    }
}

public struct AudioDSPSettings: Codable, Equatable, Sendable {
    public static let bandFrequencies: [Double] = [31.25, 62.5, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    public static let bandLabels: [String] = ["31", "63", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]
    public static let bandCount = 10
    public static let bandQ = 1.414
    public static let minGainDB = -12.0
    public static let maxGainDB = 12.0
    public static let minVolume = 0.0
    public static let maxVolume = 2.0
    public static let minDelayMs = -5000
    public static let maxDelayMs = 5000
    public static let delayStepMs = 50

    public var volume: Double { didSet { volume = Self.clampVolume(volume) } }
    public var delayMs: Int { didSet { delayMs = Self.clampDelayMs(delayMs) } }
    public var eqEnabled: Bool
    public var eqPreset: AudioEQPreset
    public var eqBandsDB: [Double]

    public init(
        volume: Double = 0.85,
        delayMs: Int = 0,
        eqEnabled: Bool = false,
        eqPreset: AudioEQPreset = .flat,
        eqBandsDB: [Double]? = nil
    ) {
        self.volume = Self.clampVolume(volume)
        self.delayMs = Self.clampDelayMs(delayMs)
        self.eqEnabled = eqEnabled
        self.eqPreset = eqPreset
        self.eqBandsDB = Self.normalizedBands(eqBandsDB ?? eqPreset.gainsDB)
    }

    public static func clampVolume(_ value: Double) -> Double {
        guard value.isFinite else { return 1.0 }
        return max(minVolume, min(maxVolume, value))
    }

    public static func clampDelayMs(_ value: Int) -> Int {
        max(minDelayMs, min(maxDelayMs, value))
    }

    public static func clampGainDB(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return max(minGainDB, min(maxGainDB, value))
    }

    public static func normalizedBands(_ values: [Double]) -> [Double] {
        var result = Array(repeating: 0.0, count: bandCount)
        for idx in 0..<min(bandCount, values.count) {
            result[idx] = clampGainDB(values[idx])
        }
        return result
    }

    public var hasActiveEQ: Bool {
        eqEnabled && eqBandsDB.contains { abs($0) >= 0.01 }
    }

    public var isBoosted: Bool {
        volume > 1.001
    }

    public var hasLateNightCompressor: Bool {
        eqPreset == .lateNight
    }

    public var isBypassed: Bool {
        !isBoosted && delayMs == 0 && !hasActiveEQ && !hasLateNightCompressor
    }

    public var playerVolume: Float {
        Float(min(1.0, max(0.0, volume)))
    }

    public var preampGain: Float {
        isBoosted ? Float(min(Self.maxVolume, volume)) : 1.0
    }
}

public struct BiquadCoeffs: Sendable, Equatable {
    public let b0: Double
    public let b1: Double
    public let b2: Double
    public let a1: Double
    public let a2: Double

    public static let identity = BiquadCoeffs(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)

    /// RBJ Audio EQ Cookbook peaking filter, normalized by `a0`.
    public static func peakingEQ(
        sampleRate: Double,
        frequency: Double,
        q: Double = AudioDSPSettings.bandQ,
        gainDB: Double
    ) -> BiquadCoeffs {
        guard sampleRate.isFinite, sampleRate > 0,
              frequency.isFinite, frequency > 1, frequency < sampleRate * 0.49,
              q.isFinite, q > 0,
              gainDB.isFinite, abs(gainDB) >= 0.01 else {
            return .identity
        }
        let a = pow(10.0, gainDB / 40.0)
        let omega = 2.0 * .pi * frequency / sampleRate
        let sinW = sin(omega)
        let cosW = cos(omega)
        let alpha = sinW / (2.0 * q)
        let a0 = 1.0 + alpha / a
        guard abs(a0) > 1e-12 else { return .identity }
        return BiquadCoeffs(
            b0: (1.0 + alpha * a) / a0,
            b1: (-2.0 * cosW) / a0,
            b2: (1.0 - alpha * a) / a0,
            a1: (-2.0 * cosW) / a0,
            a2: (1.0 - alpha / a) / a0
        )
    }
}

public enum AudioDSPMath {
    public static let maxSupportedChannels = 8
    public static let limiterThreshold: Float = 0.95
    public static let limiterKnee: Float = 0.05
    public static let limiterHeadroom: Float = 0.0499
    public static let compressorThresholdDB: Float = -20.0
    public static let compressorThresholdLinear: Float = 0.1
    public static let compressorRatio: Float = 4.0
    public static let compressorAttackMs: Double = 5.0
    public static let compressorReleaseMs: Double = 100.0

    @inline(__always)
    public static func shouldBypassForChannelCount(_ channelCount: Int, maxChannels: Int = maxSupportedChannels) -> Bool {
        channelCount > maxChannels
    }

    public static func compressorCoeff(sampleRate: Double, timeMs: Double) -> Float {
        let sr = sampleRate > 0 ? sampleRate : 48_000.0
        let tc = max(0.0001, timeMs / 1000.0)
        return Float(exp(-1.0 / (tc * sr)))
    }

    /// Soft-knee `tanhf` limiter above `0.95`: strictly bounded in `[-0.9999, 0.9999]` (true `< 1.0` headroom).
    @inline(__always)
    public static func softLimit(_ sample: Float) -> Float {
        let mag = abs(sample)
        guard mag > limiterThreshold else { return sample }
        let sign: Float = sample < 0 ? -1.0 : 1.0
        let over = mag - limiterThreshold
        return sign * (limiterThreshold + limiterHeadroom * tanhf(over / limiterKnee))
    }

    /// Processes a single float buffer in place without allocating memory.
    /// Used identically by both the RT `MTAudioProcessingTap` callback and unit tests.
    public static func processChannel(
        samples: UnsafeMutablePointer<Float>,
        frameCount: Int,
        stride: Int,
        channelIndex: Int,
        preampGain: Float,
        applyEQ: Bool,
        coeffs: UnsafePointer<BiquadCoeffs>,
        z1: UnsafeMutablePointer<Double>,
        z2: UnsafeMutablePointer<Double>,
        delaySamples: Int,
        ringBuffer: UnsafeMutablePointer<Float>?,
        ringCapacity: Int,
        writeCursor: Int,
        applyCompressor: Bool = false,
        compAttackCoeff: Float = 0,
        compReleaseCoeff: Float = 0,
        compEnv: UnsafeMutablePointer<Float>? = nil
    ) {
        let bandCount = AudioDSPSettings.bandCount
        let zBase = channelIndex * bandCount
        let useDelay = delaySamples > 0 && ringBuffer != nil && ringCapacity > delaySamples
        let useBoost = preampGain > 1.001
        let useCompressor = applyCompressor && compEnv != nil
        var envState: Float = useCompressor ? compEnv![channelIndex] : 0

        for frame in 0..<frameCount {
            let idx = frame * stride
            var x = samples[idx]

            if useDelay, let ring = ringBuffer {
                let chBase = channelIndex * ringCapacity
                let w = (writeCursor + frame) % ringCapacity
                var r = w - delaySamples
                if r < 0 { r += ringCapacity }
                ring[chBase + w] = x
                x = ring[chBase + r]
            }

            if applyEQ {
                var y = Double(x)
                for b in 0..<bandCount {
                    let c = coeffs[b]
                    let s1 = z1[zBase + b]
                    let s2 = z2[zBase + b]
                    let out = c.b0 * y + s1
                    z1[zBase + b] = c.b1 * y - c.a1 * out + s2
                    z2[zBase + b] = c.b2 * y - c.a2 * out
                    y = out
                }
                x = Float(y)
            }

            if useCompressor {
                let absX = abs(x)
                let coeff = absX > envState ? compAttackCoeff : compReleaseCoeff
                envState = coeff * envState + (1.0 - coeff) * absX
                if envState > compressorThresholdLinear {
                    let envDB = 20.0 * log10f(max(envState, 1e-9))
                    let overDB = envDB - compressorThresholdDB
                    if overDB > 0 {
                        let gainDB = -overDB * (1.0 - 1.0 / compressorRatio)
                        x *= powf(10.0, gainDB / 20.0)
                    }
                }
            }

            if useBoost {
                x = softLimit(x * preampGain)
            } else if (applyEQ || useCompressor) && abs(x) > limiterThreshold {
                x = softLimit(x)
            }

            samples[idx] = x
        }

        if useCompressor {
            compEnv![channelIndex] = envState
        }
    }
}

/// Persists Audio DSP preferences with corrupt-file sidecar backup.
public enum AudioDSPSettingsStore {
    public static func fileURL(appSupportDir: URL) -> URL {
        appSupportDir.appendingPathComponent("audio-dsp.json")
    }

    public static func load(appSupportDir: URL, defaultVolume: Double = 0.85) -> AudioDSPSettings {
        let url = fileURL(appSupportDir: appSupportDir)
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            return AudioDSPSettings(volume: defaultVolume)
        }
        do {
            let data = try Data(contentsOf: url)
            var decoded = try JSONDecoder().decode(AudioDSPSettings.self, from: data)
            if let bridge = try? ScenaCoreBridge.requireShared(),
               let res = try? bridge.dispatch(
                   op: "preferences.validate",
                   payload: [
                       "preferences": [
                           "volume": decoded.volume,
                           "audioDelayMs": decoded.delayMs,
                           "audioEQPreset": decoded.eqPreset.rawValue
                       ]
                   ]
               ),
               let norm = res["normalized"] as? [String: Any] {
                if let vol = (norm["volume"] as? NSNumber)?.doubleValue { decoded.volume = vol }
                if let delay = (norm["audioDelayMs"] as? NSNumber)?.intValue { decoded.delayMs = delay }
                if let preset = (norm["audioEQPreset"] as? String).flatMap(AudioEQPreset.init(rawValue:)) {
                    decoded.eqPreset = preset
                }
            }
            return decoded
        } catch {
            preserveCorruptBackup(at: url)
            return AudioDSPSettings(volume: defaultVolume)
        }
    }

    public static func save(_ settings: AudioDSPSettings, appSupportDir: URL) {
        let url = fileURL(appSupportDir: appSupportDir)
        do {
            try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(settings)
            try data.write(to: url, options: .atomic)
        } catch {
            return
        }
    }

    private static func preserveCorruptBackup(at fileURL: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let backup = fileURL.deletingLastPathComponent().appendingPathComponent("audio-dsp.corrupt.\(stamp).json")
        try? fm.copyItem(at: fileURL, to: backup)
    }
}

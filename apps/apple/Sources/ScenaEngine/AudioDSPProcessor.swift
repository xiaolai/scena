import AVFoundation
import CoreMedia
import Foundation
import MediaToolbox
import os

/// Pure C-pointer RT context accessed strictly inside `MTAudioProcessingTapProcessCallback`
/// with zero ARC, zero Swift actors, zero ObjC messaging, zero allocations, and trylock-only reads.
struct AudioDSPRTState {
    static let maxChannels = AudioDSPMath.maxSupportedChannels
    var lock = os_unfair_lock()
    var owner: UnsafeMutableRawPointer?
    var sampleRate: Double = 48000
    var channelCount: Int = 2
    var exceedsMaxChannels: Bool = false
    var isNonInterleaved: Bool = true
    var activeCoeffsIndex: Int = 0
    var pendingCoeffsIndex: Int = 0
    var coeffsA: UnsafeMutablePointer<BiquadCoeffs>
    var coeffsB: UnsafeMutablePointer<BiquadCoeffs>
    var desiredBandsDB: UnsafeMutablePointer<Double>
    var desiredEQEnabled: Bool = false
    var desiredCompressorEnabled: Bool = false
    var desiredDelayMs: Int = 0
    var z1: UnsafeMutablePointer<Double>
    var z2: UnsafeMutablePointer<Double>
    var compEnv: UnsafeMutablePointer<Float>
    var pendingPreampGain: Float = 1.0
    var pendingApplyEQ: Bool = false
    var pendingApplyCompressor: Bool = false
    var pendingCompAttackCoeff: Float = 0
    var pendingCompReleaseCoeff: Float = 0
    var pendingDelaySamples: Int = 0
    var pendingBypassed: Bool = true
    var pendingFlushFlag: Int32 = 0
    var pendingCompResetFlag: Int32 = 0

    var activePreampGain: Float = 1.0
    var activeApplyEQ: Bool = false
    var activeApplyCompressor: Bool = false
    var activeCompAttackCoeff: Float = 0
    var activeCompReleaseCoeff: Float = 0
    var activeDelaySamples: Int = 0
    var activeBypassed: Bool = true
    var activeFlushSeen: Int32 = 0
    var activeCompResetSeen: Int32 = 0

    var ringBuffer: UnsafeMutablePointer<Float>?
    var ringCapacity: Int = 0
    var ringWriteCursor: Int = 0
}

private func recomputeLocked(_ rt: UnsafeMutablePointer<AudioDSPRTState>) {
    let sr = rt.pointee.sampleRate > 0 ? rt.pointee.sampleRate : 48000
    let nextIdx = rt.pointee.activeCoeffsIndex == 0 ? 1 : 0
    let dst = nextIdx == 0 ? rt.pointee.coeffsA : rt.pointee.coeffsB
    var anyActiveEQ = false
    for band in 0..<AudioDSPSettings.bandCount {
        let gain = rt.pointee.desiredEQEnabled ? rt.pointee.desiredBandsDB[band] : 0.0
        if abs(gain) >= 0.01 { anyActiveEQ = true }
        dst[band] = BiquadCoeffs.peakingEQ(
            sampleRate: sr,
            frequency: AudioDSPSettings.bandFrequencies[band],
            gainDB: gain
        )
    }
    rt.pointee.pendingCoeffsIndex = nextIdx
    rt.pointee.pendingApplyEQ = anyActiveEQ
    rt.pointee.pendingApplyCompressor = rt.pointee.desiredCompressorEnabled
    rt.pointee.pendingCompAttackCoeff = AudioDSPMath.compressorCoeff(
        sampleRate: sr,
        timeMs: AudioDSPMath.compressorAttackMs
    )
    rt.pointee.pendingCompReleaseCoeff = AudioDSPMath.compressorCoeff(
        sampleRate: sr,
        timeMs: AudioDSPMath.compressorReleaseMs
    )
    let maxSamples = max(0, rt.pointee.ringCapacity - 1)
    let desiredSamples = Int((sr * Double(rt.pointee.desiredDelayMs) / 1000.0).rounded())
    rt.pointee.pendingDelaySamples = max(0, min(maxSamples, desiredSamples))
}

final class AudioDSPState: @unchecked Sendable {
    let rt: UnsafeMutablePointer<AudioDSPRTState>

    init(initialSettings: AudioDSPSettings) {
        let bandCount = AudioDSPSettings.bandCount
        let coeffsA = UnsafeMutablePointer<BiquadCoeffs>.allocate(capacity: bandCount)
        let coeffsB = UnsafeMutablePointer<BiquadCoeffs>.allocate(capacity: bandCount)
        let desiredBands = UnsafeMutablePointer<Double>.allocate(capacity: bandCount)
        coeffsA.initialize(repeating: .identity, count: bandCount)
        coeffsB.initialize(repeating: .identity, count: bandCount)
        desiredBands.initialize(repeating: 0, count: bandCount)
        let zCount = AudioDSPRTState.maxChannels * bandCount
        let z1 = UnsafeMutablePointer<Double>.allocate(capacity: zCount)
        let z2 = UnsafeMutablePointer<Double>.allocate(capacity: zCount)
        let compEnv = UnsafeMutablePointer<Float>.allocate(capacity: AudioDSPRTState.maxChannels)
        z1.initialize(repeating: 0, count: zCount)
        z2.initialize(repeating: 0, count: zCount)
        compEnv.initialize(repeating: 0, count: AudioDSPRTState.maxChannels)

        rt = UnsafeMutablePointer<AudioDSPRTState>.allocate(capacity: 1)
        rt.initialize(
            to: AudioDSPRTState(
                lock: os_unfair_lock(),
                owner: nil,
                sampleRate: 48000,
                channelCount: 2,
                exceedsMaxChannels: false,
                isNonInterleaved: true,
                activeCoeffsIndex: 0,
                pendingCoeffsIndex: 0,
                coeffsA: coeffsA,
                coeffsB: coeffsB,
                desiredBandsDB: desiredBands,
                desiredEQEnabled: initialSettings.eqEnabled,
                desiredCompressorEnabled: initialSettings.hasLateNightCompressor,
                desiredDelayMs: initialSettings.delayMs,
                z1: z1,
                z2: z2,
                compEnv: compEnv,
                pendingPreampGain: initialSettings.preampGain,
                pendingApplyEQ: initialSettings.hasActiveEQ,
                pendingApplyCompressor: initialSettings.hasLateNightCompressor,
                pendingCompAttackCoeff: AudioDSPMath.compressorCoeff(sampleRate: 48000, timeMs: AudioDSPMath.compressorAttackMs),
                pendingCompReleaseCoeff: AudioDSPMath.compressorCoeff(sampleRate: 48000, timeMs: AudioDSPMath.compressorReleaseMs),
                pendingDelaySamples: 0,
                pendingBypassed: initialSettings.isBypassed,
                pendingFlushFlag: 0,
                pendingCompResetFlag: 0,
                activePreampGain: initialSettings.preampGain,
                activeApplyEQ: initialSettings.hasActiveEQ,
                activeApplyCompressor: initialSettings.hasLateNightCompressor,
                activeCompAttackCoeff: AudioDSPMath.compressorCoeff(sampleRate: 48000, timeMs: AudioDSPMath.compressorAttackMs),
                activeCompReleaseCoeff: AudioDSPMath.compressorCoeff(sampleRate: 48000, timeMs: AudioDSPMath.compressorReleaseMs),
                activeDelaySamples: 0,
                activeBypassed: initialSettings.isBypassed,
                activeFlushSeen: 0,
                activeCompResetSeen: 0,
                ringBuffer: nil,
                ringCapacity: 0,
                ringWriteCursor: 0
            )
        )
        applySettings(initialSettings)
    }

    deinit {
        if let ring = rt.pointee.ringBuffer {
            ring.deinitialize(count: rt.pointee.ringCapacity * AudioDSPRTState.maxChannels)
            ring.deallocate()
        }
        let bandCount = AudioDSPSettings.bandCount
        rt.pointee.coeffsA.deinitialize(count: bandCount)
        rt.pointee.coeffsA.deallocate()
        rt.pointee.coeffsB.deinitialize(count: bandCount)
        rt.pointee.coeffsB.deallocate()
        rt.pointee.desiredBandsDB.deinitialize(count: bandCount)
        rt.pointee.desiredBandsDB.deallocate()
        let zCount = AudioDSPRTState.maxChannels * bandCount
        rt.pointee.z1.deinitialize(count: zCount)
        rt.pointee.z1.deallocate()
        rt.pointee.z2.deinitialize(count: zCount)
        rt.pointee.z2.deallocate()
        rt.pointee.compEnv.deinitialize(count: AudioDSPRTState.maxChannels)
        rt.pointee.compEnv.deallocate()
        rt.deinitialize(count: 1)
        rt.deallocate()
    }

    func applySettings(_ settings: AudioDSPSettings) {
        os_unfair_lock_lock(&rt.pointee.lock)
        if rt.pointee.desiredCompressorEnabled != settings.hasLateNightCompressor {
            rt.pointee.pendingCompResetFlag &+= 1
        }
        rt.pointee.desiredEQEnabled = settings.eqEnabled
        rt.pointee.desiredCompressorEnabled = settings.hasLateNightCompressor
        rt.pointee.desiredDelayMs = settings.delayMs
        for band in 0..<AudioDSPSettings.bandCount {
            rt.pointee.desiredBandsDB[band] = band < settings.eqBandsDB.count ? settings.eqBandsDB[band] : 0.0
        }
        rt.pointee.pendingPreampGain = settings.preampGain
        rt.pointee.pendingBypassed = settings.isBypassed
        recomputeLocked(rt)
        os_unfair_lock_unlock(&rt.pointee.lock)
    }

    func requestFlush() {
        os_unfair_lock_lock(&rt.pointee.lock)
        rt.pointee.pendingFlushFlag &+= 1
        os_unfair_lock_unlock(&rt.pointee.lock)
    }
}

private func scenaTapInit(
    tap: MTAudioProcessingTap,
    clientInfo: UnsafeMutableRawPointer?,
    tapStorageOut: UnsafeMutablePointer<UnsafeMutableRawPointer?>
) {
    guard let clientInfo else {
        tapStorageOut.pointee = nil
        return
    }
    let state = Unmanaged<AudioDSPState>.fromOpaque(clientInfo).takeUnretainedValue()
    state.rt.pointee.owner = clientInfo
    tapStorageOut.pointee = UnsafeMutableRawPointer(state.rt)
}

private func scenaTapFinalize(tap: MTAudioProcessingTap) {
    let storage = MTAudioProcessingTapGetStorage(tap)
    let rt = storage.assumingMemoryBound(to: AudioDSPRTState.self)
    if let owner = rt.pointee.owner {
        rt.pointee.owner = nil
        Unmanaged<AudioDSPState>.fromOpaque(owner).release()
    }
}

private func scenaTapPrepare(
    tap: MTAudioProcessingTap,
    maxFrames: CMItemCount,
    processingFormat: UnsafePointer<AudioStreamBasicDescription>
) {
    let storage = MTAudioProcessingTapGetStorage(tap)
    let rt = storage.assumingMemoryBound(to: AudioDSPRTState.self)
    let fmt = processingFormat.pointee
    let sr = fmt.mSampleRate > 0 ? min(192_000, fmt.mSampleRate) : 48_000
    let rawChannels = Int(fmt.mChannelsPerFrame)
    let exceedsMax = AudioDSPMath.shouldBypassForChannelCount(rawChannels, maxChannels: AudioDSPRTState.maxChannels)
    let channels = max(1, min(AudioDSPRTState.maxChannels, rawChannels))
    let isNonInterleaved = (fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
    // Pre-allocate up to 5.0 seconds per channel outside the RT callback.
    let capacity = Int(ceil(sr * 5.0)) + max(1024, Int(maxFrames))
    let totalFloats = capacity * AudioDSPRTState.maxChannels

    let ring = UnsafeMutablePointer<Float>.allocate(capacity: totalFloats)
    ring.initialize(repeating: 0, count: totalFloats)

    os_unfair_lock_lock(&rt.pointee.lock)
    if let oldRing = rt.pointee.ringBuffer {
        oldRing.deinitialize(count: rt.pointee.ringCapacity * AudioDSPRTState.maxChannels)
        oldRing.deallocate()
    }
    rt.pointee.ringBuffer = ring
    rt.pointee.ringCapacity = capacity
    rt.pointee.ringWriteCursor = 0
    rt.pointee.sampleRate = sr
    rt.pointee.channelCount = channels
    rt.pointee.exceedsMaxChannels = exceedsMax
    rt.pointee.isNonInterleaved = isNonInterleaved
    rt.pointee.z1.initialize(repeating: 0, count: AudioDSPRTState.maxChannels * AudioDSPSettings.bandCount)
    rt.pointee.z2.initialize(repeating: 0, count: AudioDSPRTState.maxChannels * AudioDSPSettings.bandCount)
    rt.pointee.compEnv.initialize(repeating: 0, count: AudioDSPRTState.maxChannels)
    recomputeLocked(rt)
    os_unfair_lock_unlock(&rt.pointee.lock)
}

private func scenaTapUnprepare(tap: MTAudioProcessingTap) {
    let storage = MTAudioProcessingTapGetStorage(tap)
    let rt = storage.assumingMemoryBound(to: AudioDSPRTState.self)
    os_unfair_lock_lock(&rt.pointee.lock)
    if let ring = rt.pointee.ringBuffer {
        ring.deinitialize(count: rt.pointee.ringCapacity * AudioDSPRTState.maxChannels)
        ring.deallocate()
        rt.pointee.ringBuffer = nil
    }
    rt.pointee.ringCapacity = 0
    rt.pointee.ringWriteCursor = 0
    rt.pointee.exceedsMaxChannels = false
    rt.pointee.z1.initialize(repeating: 0, count: AudioDSPRTState.maxChannels * AudioDSPSettings.bandCount)
    rt.pointee.z2.initialize(repeating: 0, count: AudioDSPRTState.maxChannels * AudioDSPSettings.bandCount)
    rt.pointee.compEnv.initialize(repeating: 0, count: AudioDSPRTState.maxChannels)
    os_unfair_lock_unlock(&rt.pointee.lock)
}

func syncAudioDSPRTSnapshot(_ rt: UnsafeMutablePointer<AudioDSPRTState>) {
    // Non-blocking snapshot read: if main thread is updating, keep previous parameters.
    guard os_unfair_lock_trylock(&rt.pointee.lock) else { return }
    let prevApplyCompressor = rt.pointee.activeApplyCompressor
    rt.pointee.activeCoeffsIndex = rt.pointee.pendingCoeffsIndex
    rt.pointee.activePreampGain = rt.pointee.pendingPreampGain
    rt.pointee.activeApplyEQ = rt.pointee.pendingApplyEQ
    rt.pointee.activeApplyCompressor = rt.pointee.pendingApplyCompressor
    rt.pointee.activeCompAttackCoeff = rt.pointee.pendingCompAttackCoeff
    rt.pointee.activeCompReleaseCoeff = rt.pointee.pendingCompReleaseCoeff
    rt.pointee.activeDelaySamples = rt.pointee.pendingDelaySamples
    rt.pointee.activeBypassed = rt.pointee.pendingBypassed
    let flushFlag = rt.pointee.pendingFlushFlag
    let compResetFlag = rt.pointee.pendingCompResetFlag
    os_unfair_lock_unlock(&rt.pointee.lock)

    if flushFlag != rt.pointee.activeFlushSeen {
        rt.pointee.activeFlushSeen = flushFlag
        rt.pointee.activeCompResetSeen = compResetFlag
        if let ring = rt.pointee.ringBuffer, rt.pointee.ringCapacity > 0 {
            memset(ring, 0, rt.pointee.ringCapacity * AudioDSPRTState.maxChannels * MemoryLayout<Float>.size)
        }
        rt.pointee.ringWriteCursor = 0
        memset(rt.pointee.z1, 0, AudioDSPRTState.maxChannels * AudioDSPSettings.bandCount * MemoryLayout<Double>.size)
        memset(rt.pointee.z2, 0, AudioDSPRTState.maxChannels * AudioDSPSettings.bandCount * MemoryLayout<Double>.size)
        memset(rt.pointee.compEnv, 0, AudioDSPRTState.maxChannels * MemoryLayout<Float>.size)
    } else if compResetFlag != rt.pointee.activeCompResetSeen || rt.pointee.activeApplyCompressor != prevApplyCompressor {
        rt.pointee.activeCompResetSeen = compResetFlag
        memset(rt.pointee.compEnv, 0, AudioDSPRTState.maxChannels * MemoryLayout<Float>.size)
    }
}

private func scenaTapProcess(
    tap: MTAudioProcessingTap,
    numberFrames: CMItemCount,
    flags: MTAudioProcessingTapFlags,
    bufferListInOut: UnsafeMutablePointer<AudioBufferList>,
    numberFramesOut: UnsafeMutablePointer<CMItemCount>,
    flagsOut: UnsafeMutablePointer<MTAudioProcessingTapFlags>
) {
    var sourceFrames: CMItemCount = 0
    let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut, flagsOut, nil, &sourceFrames)
    guard status == noErr, sourceFrames > 0 else {
        numberFramesOut.pointee = 0
        return
    }
    numberFramesOut.pointee = sourceFrames

    let storage = MTAudioProcessingTapGetStorage(tap)
    let rt = storage.assumingMemoryBound(to: AudioDSPRTState.self)

    syncAudioDSPRTSnapshot(rt)

    let buffers = UnsafeMutableAudioBufferListPointer(bufferListInOut)
    let runtimeChannels = rt.pointee.isNonInterleaved ? buffers.count : Int(buffers.first?.mNumberChannels ?? 0)
    // Bypass cleanly for >8-channel spatial tracks so channels >= 8 never drift out of phase/level.
    if rt.pointee.activeBypassed
        || rt.pointee.exceedsMaxChannels
        || AudioDSPMath.shouldBypassForChannelCount(runtimeChannels, maxChannels: AudioDSPRTState.maxChannels) {
        return
    }

    let coeffsPtr = UnsafePointer(rt.pointee.activeCoeffsIndex == 0 ? rt.pointee.coeffsA : rt.pointee.coeffsB)
    let frameCount = Int(sourceFrames)
    let delaySamples = rt.pointee.activeDelaySamples
    let ringCap = rt.pointee.ringCapacity
    let writeCursor = rt.pointee.ringWriteCursor

    if rt.pointee.isNonInterleaved {
        let chCount = buffers.count
        for ch in 0..<chCount {
            guard let raw = buffers[ch].mData else { continue }
            AudioDSPMath.processChannel(
                samples: raw.assumingMemoryBound(to: Float.self),
                frameCount: frameCount,
                stride: 1,
                channelIndex: ch,
                preampGain: rt.pointee.activePreampGain,
                applyEQ: rt.pointee.activeApplyEQ,
                coeffs: coeffsPtr,
                z1: rt.pointee.z1,
                z2: rt.pointee.z2,
                delaySamples: delaySamples,
                ringBuffer: rt.pointee.ringBuffer,
                ringCapacity: ringCap,
                writeCursor: writeCursor,
                applyCompressor: rt.pointee.activeApplyCompressor,
                compAttackCoeff: rt.pointee.activeCompAttackCoeff,
                compReleaseCoeff: rt.pointee.activeCompReleaseCoeff,
                compEnv: rt.pointee.compEnv
            )
        }
    } else if let first = buffers.first, let raw = first.mData {
        let chCount = max(1, Int(first.mNumberChannels))
        let base = raw.assumingMemoryBound(to: Float.self)
        for ch in 0..<chCount {
            AudioDSPMath.processChannel(
                samples: base.advanced(by: ch),
                frameCount: frameCount,
                stride: chCount,
                channelIndex: ch,
                preampGain: rt.pointee.activePreampGain,
                applyEQ: rt.pointee.activeApplyEQ,
                coeffs: coeffsPtr,
                z1: rt.pointee.z1,
                z2: rt.pointee.z2,
                delaySamples: delaySamples,
                ringBuffer: rt.pointee.ringBuffer,
                ringCapacity: ringCap,
                writeCursor: writeCursor,
                applyCompressor: rt.pointee.activeApplyCompressor,
                compAttackCoeff: rt.pointee.activeCompAttackCoeff,
                compReleaseCoeff: rt.pointee.activeCompReleaseCoeff,
                compEnv: rt.pointee.compEnv
            )
        }
    }

    if delaySamples > 0 && ringCap > delaySamples {
        rt.pointee.ringWriteCursor = (writeCursor + frameCount) % ringCap
    }
    _ = flags
}

@MainActor
public final class AudioDSPProcessor {
    private var state: AudioDSPState?
    private weak var attachedItem: AVPlayerItem?
    private var attachedTrackID: CMPersistentTrackID?
    private var settings: AudioDSPSettings

    public init(initialSettings: AudioDSPSettings = AudioDSPSettings()) {
        self.settings = initialSettings
    }

    public static func isTappableURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext != "m3u8" && ext != "m3u" && ext != "mpd"
    }

    public func detach() {
        attachedItem?.audioMix = nil
        attachedItem = nil
        attachedTrackID = nil
        state = nil
    }

    public func rebind(to item: AVPlayerItem, audioTrack: AVAssetTrack) {
        if attachedItem === item && attachedTrackID == audioTrack.trackID, let state {
            state.applySettings(settings)
            return
        }
        detach()
        _ = attachIfNeeded(to: item, audioTrack: audioTrack)
    }

    public func flushDelayBuffer() {
        state?.requestFlush()
    }

    public func updateSettings(_ next: AudioDSPSettings, item: AVPlayerItem?, audioTrack: AVAssetTrack?) {
        self.settings = next
        if let state, attachedItem === item {
            state.applySettings(next)
            return
        }
        if !next.isBypassed, let item, let audioTrack {
            _ = attachIfNeeded(to: item, audioTrack: audioTrack)
        }
    }

    /// Lazily attaches `MTAudioProcessingTap` only when DSP is active (0% tap overhead in bypassed playback).
    @discardableResult
    public func attachIfNeeded(to item: AVPlayerItem, audioTrack: AVAssetTrack) -> Bool {
        if attachedItem === item, attachedTrackID == audioTrack.trackID, let state {
            state.applySettings(settings)
            return true
        }
        if settings.isBypassed {
            return true
        }
        let dspState = AudioDSPState(initialSettings: settings)
        let retained = Unmanaged.passRetained(dspState)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: retained.toOpaque(),
            init: scenaTapInit,
            finalize: scenaTapFinalize,
            prepare: scenaTapPrepare,
            unprepare: scenaTapUnprepare,
            process: scenaTapProcess
        )
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault,
            &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects,
            &tap
        )
        guard status == noErr, let tap else {
            retained.release()
            return false
        }
        let params = AVMutableAudioMixInputParameters(track: audioTrack)
        params.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        item.audioMix = mix
        self.attachedItem = item
        self.attachedTrackID = audioTrack.trackID
        self.state = dspState
        return true
    }
}

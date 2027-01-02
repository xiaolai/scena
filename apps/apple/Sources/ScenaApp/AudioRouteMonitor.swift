import CoreAudio
import Foundation
import RatingsCore
import ScenaEngine

public struct AudioOutputRouteSnapshot: Equatable, Sendable {
    public let uid: String?
    public let transport: ScenaAudioTransport

    public init(uid: String? = nil, transport: ScenaAudioTransport = .unknown) {
        self.uid = uid
        self.transport = transport
    }
}

public struct AudioRouteEvaluationContext: Equatable, Sendable {
    public var selectedDeviceUID: String?
    public var selectedDeviceStillPresent: Bool?
    public var isAnyMediaPlaying: Bool
    public var activeWebChannelPlaying: Bool
    public var usingLibmpv: Bool

    public init(
        selectedDeviceUID: String? = nil,
        selectedDeviceStillPresent: Bool? = nil,
        isAnyMediaPlaying: Bool = true,
        activeWebChannelPlaying: Bool = false,
        usingLibmpv: Bool = false
    ) {
        self.selectedDeviceUID = selectedDeviceUID
        self.selectedDeviceStillPresent = selectedDeviceStillPresent
        self.isAnyMediaPlaying = isAnyMediaPlaying
        self.activeWebChannelPlaying = activeWebChannelPlaying
        self.usingLibmpv = usingLibmpv
    }
}

public protocol AudioOutputRouteReading: Sendable {
    func currentOutputRoute() -> AudioOutputRouteSnapshot
}

/// Delegates all CoreAudio route-change and daemon-restart decisions to Rust core `audio_session.evaluate_route_change`.
public enum AudioRouteTransitionPolicy {
    public static func evaluate(
        previous: AudioOutputRouteSnapshot,
        current: AudioOutputRouteSnapshot,
        eventKind: ScenaAudioRouteEventKind = .defaultChanged,
        affectedDeviceUID: String? = nil,
        context: AudioRouteEvaluationContext = AudioRouteEvaluationContext()
    ) -> ScenaEvaluateRouteChangeResponse {
        let request = ScenaEvaluateRouteChangeRequest(
            prevDeviceUid: previous.uid,
            prevTransport: previous.transport,
            newDeviceUid: current.uid,
            newTransport: current.transport,
            selectedDeviceUid: context.selectedDeviceUID,
            selectedDeviceStillPresent: context.selectedDeviceStillPresent,
            affectedDeviceUid: affectedDeviceUID,
            eventKind: eventKind,
            isAnyMediaPlaying: context.isAnyMediaPlaying,
            activeWebChannelPlaying: context.activeWebChannelPlaying,
            usingLibmpv: context.usingLibmpv
        )
        do {
            return try ScenaCoreBridge.requireShared().evaluateAudioRouteChange(request)
        } catch {
            return ScenaEvaluateRouteChangeResponse(
                shouldAutoPause: false,
                reason: "core_unavailable",
                commands: eventKind == .serviceRestarted ? [.reregisterListeners] : [.noop]
            )
        }
    }
}

public final class CoreAudioOutputRouteReader: AudioOutputRouteReading, @unchecked Sendable {
    public init() {}

    public func currentOutputRoute() -> AudioOutputRouteSnapshot {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        ) == noErr, deviceID != kAudioObjectUnknown else {
            return AudioOutputRouteSnapshot(uid: nil, transport: .unknown)
        }

        var uid: String?
        var cfValue: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var uidAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(deviceID, &uidAddr, 0, nil, &uidSize, &cfValue) == noErr,
           let value = cfValue?.takeRetainedValue() {
            uid = value as String
        }

        var transport: UInt32 = 0
        var transportSize = UInt32(MemoryLayout<UInt32>.size)
        var transportAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            deviceID,
            &transportAddr,
            0,
            nil,
            &transportSize,
            &transport
        ) == noErr else {
            return AudioOutputRouteSnapshot(uid: uid, transport: .unknown)
        }
        return AudioOutputRouteSnapshot(
            uid: uid,
            transport: CoreAudioOutputDeviceLister.classifyTransport(transport)
        )
    }
}

/// Event-driven CoreAudio default-output-device and `coreaudiod` restart monitor (zero polling timers).
@MainActor
public final class AudioRouteMonitor {
    private let reader: any AudioOutputRouteReading
    private let contextProvider: @MainActor () -> AudioRouteEvaluationContext
    private let onRouteDecision: @MainActor (ScenaEvaluateRouteChangeResponse) -> Void
    private var lastRoute: AudioOutputRouteSnapshot
    private var isListening = false
    private var defaultOutputListenerBlock: AudioObjectPropertyListenerBlock?
    private var serviceRestartedListenerBlock: AudioObjectPropertyListenerBlock?
    private var serviceRestartDebounceTask: Task<Void, Never>?

    public init(
        reader: any AudioOutputRouteReading = CoreAudioOutputRouteReader(),
        contextProvider: @escaping @MainActor () -> AudioRouteEvaluationContext = { AudioRouteEvaluationContext() },
        onRouteDecision: @escaping @MainActor (ScenaEvaluateRouteChangeResponse) -> Void
    ) {
        self.reader = reader
        self.contextProvider = contextProvider
        self.onRouteDecision = onRouteDecision
        self.lastRoute = reader.currentOutputRoute()
    }

    public func start() {
        guard !isListening else { return }
        isListening = true
        lastRoute = reader.currentOutputRoute()
        registerListeners()
    }

    public func stop() {
        serviceRestartDebounceTask?.cancel()
        serviceRestartDebounceTask = nil
        guard isListening else { return }
        isListening = false
        removeListeners()
    }

    public func reregisterListeners() {
        guard isListening else { return }
        removeListeners()
        registerListeners()
    }

    private func registerListeners() {
        var defaultAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let defaultBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.evaluateRouteChange()
            }
        }
        defaultOutputListenerBlock = defaultBlock
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddress,
            DispatchQueue.main,
            defaultBlock
        )

        var restartAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyServiceRestarted,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let restartBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.scheduleServiceRestartRecovery()
            }
        }
        serviceRestartedListenerBlock = restartBlock
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &restartAddress,
            DispatchQueue.main,
            restartBlock
        )
    }

    private func removeListeners() {
        if let block = defaultOutputListenerBlock {
            var defaultAddress = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &defaultAddress,
                DispatchQueue.main,
                block
            )
            defaultOutputListenerBlock = nil
        }
        if let block = serviceRestartedListenerBlock {
            var restartAddress = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyServiceRestarted,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &restartAddress,
                DispatchQueue.main,
                block
            )
            serviceRestartedListenerBlock = nil
        }
    }

    private func scheduleServiceRestartRecovery() {
        serviceRestartDebounceTask?.cancel()
        serviceRestartDebounceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(200))
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.isListening else { return }
            self.serviceRestartDebounceTask = nil
            self.reregisterListeners()
            self.evaluateRouteChange(eventKind: .serviceRestarted)
        }
    }

    @discardableResult
    public func evaluateRouteChange(
        nextRoute: AudioOutputRouteSnapshot? = nil,
        eventKind: ScenaAudioRouteEventKind = .defaultChanged,
        affectedDeviceUID: String? = nil
    ) -> ScenaEvaluateRouteChangeResponse {
        let current = nextRoute ?? reader.currentOutputRoute()
        let previous = lastRoute
        defer {
            if eventKind != .deviceRemoved, current.transport != .unknown || current.uid != nil {
                lastRoute = current
            }
        }
        let response = AudioRouteTransitionPolicy.evaluate(
            previous: previous,
            current: current,
            eventKind: eventKind,
            affectedDeviceUID: affectedDeviceUID,
            context: contextProvider()
        )
        onRouteDecision(response)
        return response
    }

    isolated deinit {
        stop()
    }
}

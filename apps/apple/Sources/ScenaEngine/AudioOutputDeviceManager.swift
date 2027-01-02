import CoreAudio
import Foundation
import Observation
import RatingsCore

public typealias AudioOutputDeviceTransport = ScenaAudioTransport

public struct AudioOutputDevice: Codable, Equatable, Identifiable, Sendable {
    public let uid: String
    public let name: String
    public let transport: ScenaAudioTransport
    public let isDefault: Bool

    public var id: String { uid }

    public init(
        uid: String,
        name: String,
        transport: ScenaAudioTransport = .unknown,
        isDefault: Bool = false
    ) {
        self.uid = uid
        self.name = name
        self.transport = transport
        self.isDefault = isDefault
    }
}

public protocol AudioOutputDeviceListing: Sendable {
    func outputDevices() -> [AudioOutputDevice]
    func defaultOutputDeviceUID() -> String?
}

public final class CoreAudioOutputDeviceLister: AudioOutputDeviceListing, @unchecked Sendable {
    public init() {}

    public static func classifyTransport(_ transportType: UInt32) -> ScenaAudioTransport {
        switch transportType {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return .bluetooth
        case kAudioDeviceTransportTypeDisplayPort,
             kAudioDeviceTransportTypeHDMI,
             kAudioDeviceTransportTypeThunderbolt:
            return .display
        case kAudioDeviceTransportTypeUSB:
            return .usb
        case kAudioDeviceTransportTypeAirPlay:
            return .airPlay
        case kAudioDeviceTransportTypeBuiltIn:
            return .builtIn
        case kAudioDeviceTransportTypeVirtual,
             kAudioDeviceTransportTypeAggregate,
             kAudioDeviceTransportTypeAutoAggregate:
            return .virtual
        default:
            return .unknown
        }
    }

    public func defaultOutputDeviceUID() -> String? {
        guard let deviceID = defaultOutputDeviceID() else { return nil }
        return stringProperty(deviceID: deviceID, selector: kAudioDevicePropertyDeviceUID)
    }

    public func outputDevices() -> [AudioOutputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else {
            return []
        }

        let defaultID = defaultOutputDeviceID()
        var results: [AudioOutputDevice] = []
        results.reserveCapacity(deviceIDs.count)

        for deviceID in deviceIDs where deviceID != kAudioObjectUnknown {
            guard hasOutputStreams(deviceID: deviceID),
                  let uid = stringProperty(deviceID: deviceID, selector: kAudioDevicePropertyDeviceUID),
                  !uid.isEmpty else {
                continue
            }
            let name = stringProperty(deviceID: deviceID, selector: kAudioDevicePropertyDeviceNameCFString) ?? uid
            let transport = transportKind(deviceID: deviceID)
            results.append(
                AudioOutputDevice(
                    uid: uid,
                    name: name,
                    transport: transport,
                    isDefault: deviceID == defaultID
                )
            )
        }

        return results.sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault {
                return lhs.isDefault
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private func defaultOutputDeviceID() -> AudioDeviceID? {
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
            return nil
        }
        return deviceID
    }

    private func hasOutputStreams(deviceID: AudioDeviceID) -> Bool {
        var size: UInt32 = 0
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size)
        return status == noErr && size > 0
    }

    private func stringProperty(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var cfValue: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfValue) == noErr,
              let value = cfValue?.takeRetainedValue() else {
            return nil
        }
        return value as String
    }

    private func transportKind(deviceID: AudioDeviceID) -> ScenaAudioTransport {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport) == noErr else {
            return .unknown
        }
        return Self.classifyTransport(transport)
    }
}

/// Event-driven CoreAudio output device enumerator and selection manager (zero polling).
@MainActor
@Observable
public final class AudioOutputDeviceManager {
    public private(set) var devices: [AudioOutputDevice] = []
    public private(set) var selectedDeviceUID: String?
    public var onStaleDeviceFallback: (@MainActor (String) -> Void)?

    @ObservationIgnored
    private let lister: any AudioOutputDeviceListing
    @ObservationIgnored
    private var isListening = false
    @ObservationIgnored
    private var devicesListenerBlock: AudioObjectPropertyListenerBlock?
    @ObservationIgnored
    private var defaultDeviceListenerBlock: AudioObjectPropertyListenerBlock?
    @ObservationIgnored
    private var serviceRestartedListenerBlock: AudioObjectPropertyListenerBlock?
    @ObservationIgnored
    private var serviceRestartDebounceTask: Task<Void, Never>?

    public init(lister: any AudioOutputDeviceListing = CoreAudioOutputDeviceLister()) {
        self.lister = lister
        self.devices = lister.outputDevices()
    }

    isolated deinit {
        stop()
    }

    public func start() {
        guard !isListening else { return }
        isListening = true
        refreshDevices()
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
        refreshDevices()
    }

    private func registerListeners() {
        let devicesBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refreshDevices()
            }
        }
        let defaultBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refreshDevices()
            }
        }
        let restartBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.scheduleServiceRestartRecovery()
            }
        }
        devicesListenerBlock = devicesBlock
        defaultDeviceListenerBlock = defaultBlock
        serviceRestartedListenerBlock = restartBlock

        var devicesAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &devicesAddress,
            DispatchQueue.main,
            devicesBlock
        )

        var defaultAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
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
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &restartAddress,
            DispatchQueue.main,
            restartBlock
        )
    }

    private func removeListeners() {
        if let block = devicesListenerBlock {
            var devicesAddress = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &devicesAddress,
                DispatchQueue.main,
                block
            )
            devicesListenerBlock = nil
        }

        if let block = defaultDeviceListenerBlock {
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
            defaultDeviceListenerBlock = nil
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
        }
    }

    public static func isValidSelection(uid: String?, in devices: [AudioOutputDevice]) -> Bool {
        guard let uid, !uid.isEmpty else { return true }
        return devices.contains(where: { $0.uid == uid })
    }

    public func isDevicePresentLive(uid: String) -> Bool {
        guard !uid.isEmpty else { return false }
        return lister.outputDevices().contains(where: { $0.uid == uid })
    }

    public func refreshDevices() {
        let updated = lister.outputDevices()
        if devices != updated {
            devices = updated
        }
        if let selected = selectedDeviceUID, !updated.contains(where: { $0.uid == selected }) {
            selectedDeviceUID = nil
            onStaleDeviceFallback?(selected)
        }
    }

    @discardableResult
    public func restorePersistedSelection(_ rawUID: String?) -> Bool {
        let updated = lister.outputDevices()
        devices = updated
        guard let rawUID, !rawUID.isEmpty else {
            selectedDeviceUID = nil
            return true
        }
        if updated.contains(where: { $0.uid == rawUID }) {
            selectedDeviceUID = rawUID
            return true
        }
        selectedDeviceUID = nil
        onStaleDeviceFallback?(rawUID)
        return false
    }

    @discardableResult
    public func selectDevice(uid: String?) -> Bool {
        let normalized = (uid?.isEmpty == false) ? uid : nil
        guard let normalized else {
            selectedDeviceUID = nil
            return true
        }
        if devices.contains(where: { $0.uid == normalized }) {
            selectedDeviceUID = normalized
            return true
        }
        selectedDeviceUID = nil
        onStaleDeviceFallback?(normalized)
        return false
    }

    public func resolvedDisplayName(for uid: String?, defaultLabel: String = "System Default") -> String {
        guard let uid, !uid.isEmpty else { return defaultLabel }
        return devices.first(where: { $0.uid == uid })?.name ?? defaultLabel
    }
}

import Foundation
import Testing
@testable import ScenaApp
@testable import ScenaEngine

private final class MockOutputDeviceLister: AudioOutputDeviceListing, @unchecked Sendable {
    var stubDevices: [AudioOutputDevice]
    var stubDefaultUID: String?

    init(devices: [AudioOutputDevice], defaultUID: String? = nil) {
        self.stubDevices = devices
        self.stubDefaultUID = defaultUID
    }

    func outputDevices() -> [AudioOutputDevice] {
        stubDevices
    }

    func defaultOutputDeviceUID() -> String? {
        stubDefaultUID
    }
}

@Suite("Per-App Audio Output Device Manager Tests")
struct AudioOutputDeviceTests {
    @Test("Selection validates against enumerated devices and falls back on hot-unplug")
    @MainActor
    func selectionAndHotUnplugFallback() {
        let builtIn = AudioOutputDevice(uid: "builtin-speakers", name: "Mac mini Speakers", transport: .builtIn, isDefault: true)
        let dac = AudioOutputDevice(uid: "usb-dac-01", name: "Focusrite USB DAC", transport: .usb, isDefault: false)
        let lister = MockOutputDeviceLister(devices: [builtIn, dac], defaultUID: builtIn.uid)
        let manager = AudioOutputDeviceManager(lister: lister)

        var fallbackUIDs: [String] = []
        manager.onStaleDeviceFallback = { fallbackUIDs.append($0) }

        #expect(manager.devices.count == 2)
        #expect(manager.selectedDeviceUID == nil)

        #expect(manager.selectDevice(uid: dac.uid) == true)
        #expect(manager.selectedDeviceUID == dac.uid)
        #expect(manager.resolvedDisplayName(for: dac.uid) == "Focusrite USB DAC")

        // Unplug DAC -> manager falls back cleanly to System Default (nil)
        lister.stubDevices = [builtIn]
        manager.refreshDevices()
        #expect(manager.selectedDeviceUID == nil)
        #expect(fallbackUIDs == [dac.uid])
        #expect(manager.resolvedDisplayName(for: dac.uid) == "System Default")

        // Selecting a missing UID fails closed to nil
        #expect(manager.selectDevice(uid: "ghost-device") == false)
        #expect(manager.selectedDeviceUID == nil)
        #expect(fallbackUIDs == [dac.uid, "ghost-device"])

        // Persisted stale UID on launch falls back cleanly
        #expect(manager.restorePersistedSelection("old-reboot-dac") == false)
        #expect(manager.selectedDeviceUID == nil)
        #expect(fallbackUIDs.last == "old-reboot-dac")
    }

    @Test("System Default selection is always valid and compatible with AudioRouteTransitionPolicy")
    @MainActor
    func systemDefaultAndRoutePolicy() {
        let lister = MockOutputDeviceLister(devices: [])
        let manager = AudioOutputDeviceManager(lister: lister)
        #expect(AudioOutputDeviceManager.isValidSelection(uid: nil, in: []))
        #expect(manager.selectDevice(uid: nil) == true)
        #expect(manager.selectedDeviceUID == nil)

        // Ensure route disconnect policy delegates to Rust core (bluetooth -> builtIn pauses; builtIn -> bluetooth never pauses)
        let btDrop = AudioRouteTransitionPolicy.evaluate(
            previous: AudioOutputRouteSnapshot(uid: "bt-1", transport: .bluetooth),
            current: AudioOutputRouteSnapshot(uid: "builtin", transport: .builtIn)
        )
        #expect(btDrop.shouldAutoPause == true)
        #expect(btDrop.commands.contains(.autoPauseAll))

        let btConnect = AudioRouteTransitionPolicy.evaluate(
            previous: AudioOutputRouteSnapshot(uid: "builtin", transport: .builtIn),
            current: AudioOutputRouteSnapshot(uid: "bt-1", transport: .bluetooth)
        )
        #expect(btConnect.shouldAutoPause == false)

        let session = PlaybackSession()
        session.setAudioOutputDevice(uid: nil)
        #expect(session.selectedAudioOutputDeviceUID == nil)
    }

    @Test("CoreAudio lister returns unique non-empty UIDs without crashing")
    func coreAudioEnumerationSmoke() {
        let devices = CoreAudioOutputDeviceLister().outputDevices()
        let uids = devices.map(\.uid)
        #expect(Set(uids).count == uids.count)
        #expect(uids.allSatisfy { !$0.isEmpty })
    }
}

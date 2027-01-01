import AppKit
import Foundation
import Observation
import RatingsCore
import Sparkle

/// Validated Sparkle feed configuration extracted from the app bundle Info.plist.
public struct UpdateFeedConfiguration: Equatable, Sendable {
    public let feedURL: URL
    public let publicEDKey: String

    public static func validate(
        infoDictionary: [String: Any]?,
        isBundledApp: Bool,
        isRunningTests: Bool
    ) -> UpdateFeedConfiguration? {
        guard isBundledApp, !isRunningTests, let info = infoDictionary else {
            return nil
        }
        guard let rawFeed = info["SUFeedURL"] as? String else {
            return nil
        }
        let feed = rawFeed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !feed.isEmpty,
              let url = URL(string: feed),
              url.scheme?.lowercased() == "https",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        guard let rawKey = info["SUPublicEDKey"] as? String,
              !rawKey.isEmpty,
              rawKey == rawKey.trimmingCharacters(in: .whitespacesAndNewlines),
              let keyData = Data(base64Encoded: rawKey),
              keyData.count == 32 else {
            return nil
        }
        return UpdateFeedConfiguration(feedURL: url, publicEDKey: rawKey)
    }
}

/// Manages Sparkle 2.11.0 auto-updates with gentle reminders and quit-protection handoff.
@MainActor
@Observable
public final class SparkleUpdaterController: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var canCheckObservation: NSKeyValueObservation?
    @ObservationIgnored private var autoCheckObservation: NSKeyValueObservation?
    @ObservationIgnored private var autoDownloadObservation: NSKeyValueObservation?

    public private(set) var isEnabled: Bool = false
    public private(set) var canCheckForUpdates: Bool = false
    public private(set) var availableUpdateVersion: String?
    private var autoCheckValue: Bool = false
    private var autoDownloadValue: Bool = false

    public var automaticallyChecksForUpdates: Bool {
        get { autoCheckValue }
        set {
            autoCheckValue = newValue
            controller?.updater.automaticallyChecksForUpdates = newValue
        }
    }

    public var automaticallyDownloadsUpdates: Bool {
        get { autoDownloadValue }
        set {
            autoDownloadValue = newValue
            controller?.updater.automaticallyDownloadsUpdates = newValue
        }
    }

    public static var isRunningUnderTests: Bool {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil || env["XCTestSessionIdentifier"] != nil {
            return true
        }
        if NSClassFromString("XCTestCase") != nil {
            return true
        }
        let processName = ProcessInfo.processInfo.processName.lowercased()
        return processName.contains("testing-helper") || processName.hasSuffix("xctest")
    }

    public override init() {
        super.init()
    }

    public func startIfConfigured() {
        guard !isEnabled else { return }
        let isBundledApp = Bundle.main.bundleURL.pathExtension == "app"
        guard UpdateFeedConfiguration.validate(
            infoDictionary: Bundle.main.infoDictionary,
            isBundledApp: isBundledApp,
            isRunningTests: Self.isRunningUnderTests
        ) != nil else {
            isEnabled = false
            canCheckForUpdates = false
            return
        }

        let updaterController = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: self,
            userDriverDelegate: self
        )
        self.controller = updaterController
        let updater = updaterController.updater

        canCheckObservation = updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] _, change in
            guard let canCheck = change.newValue else { return }
            Task { @MainActor [weak self] in
                self?.canCheckForUpdates = canCheck
            }
        }
        autoCheckObservation = updater.observe(\.automaticallyChecksForUpdates, options: [.initial, .new]) { [weak self] _, change in
            guard let value = change.newValue else { return }
            Task { @MainActor [weak self] in
                self?.autoCheckValue = value
            }
        }
        autoDownloadObservation = updater.observe(\.automaticallyDownloadsUpdates, options: [.initial, .new]) { [weak self] _, change in
            guard let value = change.newValue else { return }
            Task { @MainActor [weak self] in
                self?.autoDownloadValue = value
            }
        }

        updaterController.startUpdater()
        isEnabled = true
        autoCheckValue = updater.automaticallyChecksForUpdates
        autoDownloadValue = updater.automaticallyDownloadsUpdates
        canCheckForUpdates = updater.canCheckForUpdates
    }

    public func checkForUpdates() {
        guard isEnabled, let controller else { return }
        NSApp?.unhide(nil)
        NSApp?.activate(ignoringOtherApps: true)
        ScenaAppDelegate.cancelQuitProtectionArm()
        controller.checkForUpdates(nil)
    }

    // MARK: - SPUStandardUserDriverDelegate (Gentle Reminders)

    nonisolated public var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated public func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        false
    }

    nonisolated public func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        guard !handleShowingUpdate else { return }
        let version = update.displayVersionString
        Task { @MainActor [weak self] in
            self?.availableUpdateVersion = version
        }
    }

    nonisolated public func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        Task { @MainActor [weak self] in
            self?.availableUpdateVersion = nil
        }
    }

    nonisolated public func standardUserDriverWillFinishUpdateSession() {
        Task { @MainActor [weak self] in
            self?.availableUpdateVersion = nil
        }
    }

    // MARK: - SPUUpdaterDelegate (Quit-Protection Handoff)

    public func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        ScenaAppDelegate.cancelQuitProtectionArm()
    }

    public func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        ScenaAppDelegate.cancelQuitProtectionArm()
    }

    public static func isNewerVersion(_ candidate: String, than current: String) -> Bool {
        guard let bridge = ScenaCoreBridge.shared,
              let order = try? bridge.compareSemver(lhs: candidate, rhs: current) else {
            return false
        }
        return order > 0
    }

    public static func validatedReleasePageURL(_ rawURL: String) -> URL? {
        guard let bridge = ScenaCoreBridge.shared,
              let res = try? bridge.validateReleaseURL(rawURL),
              res.valid,
              let normalized = res.normalizedURL else {
            return nil
        }
        return URL(string: normalized)
    }
}

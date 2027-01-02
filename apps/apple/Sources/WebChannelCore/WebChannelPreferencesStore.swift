import Foundation

public struct WebChannelPreference: Codable, Sendable, Equatable {
    public var regionID: String?
    public var customUserAgent: String?
    public var extraAllowedHosts: [String]?
    public var isSecret: Bool?
    public var useIsolatedProfile: Bool?

    public init(
        regionID: String? = nil,
        customUserAgent: String? = nil,
        extraAllowedHosts: [String]? = nil,
        isSecret: Bool? = nil,
        useIsolatedProfile: Bool? = nil
    ) {
        self.regionID = regionID
        self.customUserAgent = customUserAgent
        self.extraAllowedHosts = extraAllowedHosts
        self.isSecret = isSecret
        self.useIsolatedProfile = useIsolatedProfile
    }
}

private struct PersistedWebChannelsEnvelope: Codable {
    var channels: [String: WebChannelPreference]
    var preferDarkThemeOnWebChannels: Bool?
    var allowBackgroundVideoAudio: Bool?
    var mutedChannelIDs: [String]?
}

/// JSON-backed preferences store persisted at `~/Library/Application Support/Scena/web-channels.json`.
public final class WebChannelPreferencesStore: @unchecked Sendable {
    public let fileURL: URL

    private let lock = NSLock()
    private var entries: [String: WebChannelPreference] = [:]
    private var _preferDarkThemeOnWebChannels: Bool = true
    private var _allowBackgroundVideoAudio: Bool = false
    private var _mutedChannelIDs: Set<String> = []
    private var didFailCorruptLoadWithoutBackup: Bool = false

    public var preferDarkThemeOnWebChannels: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _preferDarkThemeOnWebChannels
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _preferDarkThemeOnWebChannels = newValue
            saveLocked()
        }
    }

    public var allowBackgroundVideoAudio: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _allowBackgroundVideoAudio
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _allowBackgroundVideoAudio = newValue
            saveLocked()
        }
    }

    public var mutedChannelIDs: Set<String> {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _mutedChannelIDs
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            let normalized = Set(newValue.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
            if _mutedChannelIDs != normalized {
                _mutedChannelIDs = normalized
                saveLocked()
            }
        }
    }

    public func isMuted(for channelID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return _mutedChannelIDs.contains(channelID)
    }

    public func setMuted(_ muted: Bool, for channelID: String) {
        let cleaned = channelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        let changed: Bool
        if muted {
            changed = _mutedChannelIDs.insert(cleaned).inserted
        } else {
            changed = _mutedChannelIDs.remove(cleaned) != nil
        }
        if changed {
            saveLocked()
        }
    }

    public static func defaultFileURL() -> URL {
        if let override = ProcessInfo.processInfo.environment["SCENA_SUPPORT_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
                .appendingPathComponent("web-channels.json")
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base
            .appendingPathComponent("Scena", isDirectory: true)
            .appendingPathComponent("web-channels.json")
    }

    public init(fileURL: URL = WebChannelPreferencesStore.defaultFileURL()) {
        self.fileURL = fileURL
        loadLocked()
    }

    public func preference(for channelID: String) -> WebChannelPreference {
        lock.lock()
        defer { lock.unlock() }
        return entries[channelID] ?? WebChannelPreference()
    }

    public func allPreferences() -> [String: WebChannelPreference] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    public func setRegionID(_ regionID: String?, for channelID: String) {
        lock.lock()
        defer { lock.unlock() }
        var pref = entries[channelID] ?? WebChannelPreference()
        let cleaned = regionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        pref.regionID = (cleaned?.isEmpty == true) ? nil : cleaned
        storeOrPruneLocked(pref, for: channelID)
        saveLocked()
    }

    public func setCustomUserAgent(_ userAgent: String?, for channelID: String) {
        lock.lock()
        defer { lock.unlock() }
        var pref = entries[channelID] ?? WebChannelPreference()
        let cleaned = userAgent?.trimmingCharacters(in: .whitespacesAndNewlines)
        pref.customUserAgent = (cleaned?.isEmpty == true) ? nil : cleaned
        storeOrPruneLocked(pref, for: channelID)
        saveLocked()
    }

    public func resetUserAgent(for channelID: String) {
        setCustomUserAgent(nil, for: channelID)
    }

    public func extraAllowedHosts(for channelID: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries[channelID]?.extraAllowedHosts ?? []
    }

    public func addExtraAllowedHost(_ rawHost: String, for channelID: String) {
        guard let normalized = WebChannelNavigationPolicy.normalizeHostPattern(rawHost) else { return }
        lock.lock()
        defer { lock.unlock() }
        var pref = entries[channelID] ?? WebChannelPreference()
        var hosts = pref.extraAllowedHosts ?? []
        if !hosts.contains(normalized) {
            hosts.append(normalized)
            hosts.sort()
        }
        pref.extraAllowedHosts = hosts.isEmpty ? nil : hosts
        storeOrPruneLocked(pref, for: channelID)
        saveLocked()
    }

    public func isSecret(for channelID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries[channelID]?.isSecret == true
    }

    @discardableResult
    public func setSecret(_ secret: Bool, for channelID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let previous = entries[channelID]
        var pref = previous ?? WebChannelPreference()
        pref.isSecret = secret ? true : nil
        storeOrPruneLocked(pref, for: channelID)
        if saveLocked() {
            return true
        }
        if let previous {
            entries[channelID] = previous
        } else {
            entries.removeValue(forKey: channelID)
        }
        return false
    }

    public func useIsolatedProfile(for channelID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries[channelID]?.useIsolatedProfile == true
    }

    @discardableResult
    public func setUseIsolatedProfile(_ isolated: Bool, for channelID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let previous = entries[channelID]
        var pref = previous ?? WebChannelPreference()
        pref.useIsolatedProfile = isolated ? true : nil
        storeOrPruneLocked(pref, for: channelID)
        if saveLocked() {
            return true
        }
        if let previous {
            entries[channelID] = previous
        } else {
            entries.removeValue(forKey: channelID)
        }
        return false
    }

    public func resetPreferences(for channelID: String) {
        lock.lock()
        defer { lock.unlock() }
        entries.removeValue(forKey: channelID)
        saveLocked()
    }

    private func storeOrPruneLocked(_ pref: WebChannelPreference, for channelID: String) {
        let hasExtraHosts = !(pref.extraAllowedHosts?.isEmpty ?? true)
        if pref.regionID == nil && pref.customUserAgent == nil && !hasExtraHosts && pref.isSecret != true && pref.useIsolatedProfile != true {
            entries.removeValue(forKey: channelID)
        } else {
            entries[channelID] = pref
        }
    }

    private func loadLocked() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            entries = [:]
            _preferDarkThemeOnWebChannels = true
            _allowBackgroundVideoAudio = false
            _mutedChannelIDs = []
            didFailCorruptLoadWithoutBackup = false
            return
        }
        guard let data = try? Data(contentsOf: fileURL) else {
            let backedUp = CorruptFileBackup.preserve(at: fileURL) != nil
            didFailCorruptLoadWithoutBackup = !backedUp
            entries = [:]
            _preferDarkThemeOnWebChannels = true
            _allowBackgroundVideoAudio = false
            _mutedChannelIDs = []
            return
        }
        if let envelope = try? JSONDecoder().decode(PersistedWebChannelsEnvelope.self, from: data) {
            didFailCorruptLoadWithoutBackup = false
            entries = envelope.channels
            _preferDarkThemeOnWebChannels = envelope.preferDarkThemeOnWebChannels ?? true
            _allowBackgroundVideoAudio = envelope.allowBackgroundVideoAudio ?? false
            _mutedChannelIDs = Set((envelope.mutedChannelIDs ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
            return
        }
        if let legacy = try? JSONDecoder().decode([String: WebChannelPreference].self, from: data) {
            didFailCorruptLoadWithoutBackup = false
            entries = legacy
            _preferDarkThemeOnWebChannels = true
            _allowBackgroundVideoAudio = false
            _mutedChannelIDs = []
            return
        }
        let backedUp = CorruptFileBackup.preserve(at: fileURL) != nil
        didFailCorruptLoadWithoutBackup = !backedUp
        entries = [:]
        _preferDarkThemeOnWebChannels = true
        _allowBackgroundVideoAudio = false
        _mutedChannelIDs = []
    }

    @discardableResult
    private func saveLocked() -> Bool {
        guard !didFailCorruptLoadWithoutBackup else { return false }
        let dir = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let payload = PersistedWebChannelsEnvelope(
                channels: entries,
                preferDarkThemeOnWebChannels: _preferDarkThemeOnWebChannels,
                allowBackgroundVideoAudio: _allowBackgroundVideoAudio,
                mutedChannelIDs: _mutedChannelIDs.isEmpty ? nil : _mutedChannelIDs.sorted()
            )
            let data = try encoder.encode(payload)
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

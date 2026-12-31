import Foundation
import Observation
import RatingsCore

/// Canonical macOS web channel catalog owning built-in + user `Channels/` discovery,
/// read-only legacy `Plugins/` fallback, and `channels-state.json` persistence delegated
/// to the shared Rust `core/` `channels_state.*` ops under cross-process `flock`.
@MainActor
@Observable
public final class WebChannelCatalogStore {
    public static let stateFileName = "channels-state.json"
    public static let stateErrorKey = "com.scenaplayer.channels.state"
    public static let defaultReservedPluginIDs: Set<String> = [
        "com.scenaplayer.plugin.library", "com.scenaplayer.plugin.podcasts",
        "com.scenaplayer.plugin.tubewall", "com.scenaplayer.plugin.webchannels",
        "com.scenaplayer.plugin.ytdlp"
    ]

    public let appSupportDir: URL
    public let channelsDir: URL
    public let legacyPluginsDir: URL
    public let stateFileURL: URL
    public let stateLockFileURL: URL
    public let legacyPluginsStateFileURL: URL
    public var reservedPluginIDs: Set<String>

    public private(set) var channels: [DiscoveredWebChannel] = []
    public private(set) var disabledChannelIDs: Set<String> = []
    public private(set) var pinnedChannelIDs: [String] = []
    public private(set) var channelOrder: [String] = []
    public private(set) var migratedFromPluginsState: Bool = false
    public private(set) var channelErrors: [String: String] = [:]
    public private(set) var revision: Int = 0
    public private(set) var lastCorruptBackupURL: URL?

    private var channelsByID: [String: DiscoveredWebChannel] = [:]
    private var didFailCorruptStateWithoutBackup: Bool = false
    private var didLoadStateFromDisk: Bool = false
    private var stateFileCorruptRecovered: Bool = false

    public init(appSupportDir: URL, reservedPluginIDs: Set<String> = WebChannelCatalogStore.defaultReservedPluginIDs) {
        self.appSupportDir = appSupportDir
        self.channelsDir = appSupportDir.appendingPathComponent("Channels", isDirectory: true)
        self.legacyPluginsDir = appSupportDir.appendingPathComponent("Plugins", isDirectory: true)
        self.stateFileURL = appSupportDir.appendingPathComponent(Self.stateFileName)
        self.stateLockFileURL = appSupportDir.appendingPathComponent(".channels-state.lock")
        self.legacyPluginsStateFileURL = appSupportDir.appendingPathComponent("plugins-state.json")
        self.reservedPluginIDs = reservedPluginIDs
        loadState()
        _ = discoverAllChannels()
        migrateFromLegacyPluginsStateIfNeeded()
    }

    public func ensureDirectories() {
        try? FileManager.default.createDirectory(at: channelsDir, withIntermediateDirectories: true)
    }

    // MARK: - Queries

    public var orderedChannels: [DiscoveredWebChannel] {
        _ = revision
        return ordered(channels)
    }

    public var enabledChannels: [DiscoveredWebChannel] {
        orderedChannels.filter { isChannelEnabled($0.id) }
    }

    public func channel(id: String) -> DiscoveredWebChannel? {
        channelsByID[id] ?? channels.first { $0.descriptor.id == id }
    }

    public func descriptor(for id: String) -> WebChannelDescriptor? { channel(id: id)?.descriptor }
    public func directoryURL(for id: String) -> URL? { channel(id: id)?.directoryURL }

    public func isChannelEnabled(_ id: String) -> Bool {
        guard let resolvedID = channel(id: id)?.id ?? WebChannelCatalogValidation.nonEmpty(id) else { return false }
        guard let bridge = try? ScenaCoreBridge.requireShared() else { return false }
        let state: [String: Any] = [
            "schemaVersion": 1,
            "masterEnabled": true,
            "enabledIds": [],
            "disabledIds": Array(disabledChannelIDs),
            "secretIds": [],
            "pinnedIds": pinnedChannelIDs,
            "channelOrder": channelOrder,
            "extraAllowedHosts": [:],
            "customChannels": [],
            "migratedFromPluginsState": migratedFromPluginsState
        ]
        guard let res = try? bridge.dispatch(
            op: "channels_state.effective_enabled",
            payload: [
                "state": state,
                "channelId": resolvedID,
                "isSecretRevealed": false
            ]
        ), let enabled = res["enabled"] as? Bool else {
            return false
        }
        return enabled
    }

    public func isChannelPinned(_ id: String) -> Bool {
        pinnedChannelIDs.contains(channel(id: id)?.id ?? id)
    }

    public func ordered(_ items: [DiscoveredWebChannel]) -> [DiscoveredWebChannel] {
        Self.orderedItems(items, channelOrder: channelOrder, pinnedIDs: pinnedChannelIDs)
    }

    private static func orderedItems(
        _ items: [DiscoveredWebChannel], channelOrder: [String], pinnedIDs: [String]
    ) -> [DiscoveredWebChannel] {
        let orderLookup = Dictionary(uniqueKeysWithValues: channelOrder.enumerated().map { ($0.element, $0.offset) })
        let pinnedSet = Set(pinnedIDs)
        let pinLookup = Dictionary(uniqueKeysWithValues: pinnedIDs.enumerated().map { ($0.element, $0.offset) })
        return items.enumerated().sorted { lhs, rhs in
            let lPinned = pinnedSet.contains(lhs.element.id), rPinned = pinnedSet.contains(rhs.element.id)
            if lPinned != rPinned { return lPinned }
            if lPinned, let li = pinLookup[lhs.element.id], let ri = pinLookup[rhs.element.id], li != ri { return li < ri }
            let lOrder = orderLookup[lhs.element.id] ?? Int.max, rOrder = orderLookup[rhs.element.id] ?? Int.max
            return lOrder != rOrder ? lOrder < rOrder : lhs.offset < rhs.offset
        }.map(\.element)
    }

    // MARK: - State Mutations

    public func setChannelEnabledThrowing(_ id: String, enabled: Bool) throws {
        guard let resolved = channel(id: id) else { throw WebChannelCatalogError.channelNotFound(id) }
        try mutateStateAndSave(enabled ? ["enableIds": [resolved.id]] : ["disableIds": [resolved.id]])
    }

    @discardableResult
    public func setChannelEnabled(_ id: String, enabled: Bool) -> Bool {
        do { try setChannelEnabledThrowing(id, enabled: enabled); return true }
        catch { recordStateError(error); return false }
    }

    public func togglePinChannel(_ id: String) {
        guard let resolved = channel(id: id) else { return }
        do {
            try mutateStateAndSave { state in
                let pins = state["pinnedIds"] as? [String] ?? []
                return pins.contains(resolved.id) ? ["unpinIds": [resolved.id]] : ["pinIds": [resolved.id]]
            }
        } catch { recordStateError(error) }
    }

    public func moveChannel(id: String, offset: Int) {
        guard channel(id: id) != nil else { return }
        do {
            try mutateStateAndSave { state in
                let freshOrder = state["channelOrder"] as? [String] ?? []
                let freshPins = state["pinnedIds"] as? [String] ?? []
                let allIDs = Self.orderedItems(channels, channelOrder: freshOrder, pinnedIDs: freshPins).map(\.id)
                guard let currentIndex = allIDs.firstIndex(of: id) else { return [:] }
                let targetIndex = max(0, min(allIDs.count - 1, currentIndex + offset))
                guard targetIndex != currentIndex else { return [:] }
                var updated = allIDs
                updated.insert(updated.remove(at: currentIndex), at: targetIndex)
                var delta: [String: Any] = ["channelOrder": updated]
                if let pIdx = freshPins.firstIndex(of: id), freshPins.count > 1 {
                    let newPinIndex = max(0, min(freshPins.count - 1, pIdx + offset))
                    if newPinIndex != pIdx {
                        var nextPins = freshPins
                        nextPins.insert(nextPins.remove(at: pIdx), at: newPinIndex)
                        delta["pinnedIds"] = nextPins
                    }
                }
                return delta
            }
        } catch { recordStateError(error) }
    }

    public func reorderChannels(from source: IndexSet, to destination: Int, within ids: [String]) {
        let movingIDs = source.sorted().compactMap { ids.indices.contains($0) ? ids[$0] : nil }
        guard !movingIDs.isEmpty else { return }
        let movingSet = Set(movingIDs), subset = Set(ids)
        let anchorID = ids[max(0, min(ids.count, destination))...].first { !movingSet.contains($0) }
        do {
            try mutateStateAndSave { state in
                let freshOrder = state["channelOrder"] as? [String] ?? []
                let freshPins = state["pinnedIds"] as? [String] ?? []
                let currentAll = Self.orderedItems(channels, channelOrder: freshOrder, pinnedIDs: freshPins).map(\.id)
                let movingInOrder = movingIDs.filter { currentAll.contains($0) }
                guard !movingInOrder.isEmpty else { return [:] }
                var nextOrder = currentAll.filter { !movingSet.contains($0) }
                let insertIdx = anchorID.flatMap { nextOrder.firstIndex(of: $0) }
                    ?? nextOrder.lastIndex(where: { subset.contains($0) }).map { $0 + 1 }
                    ?? nextOrder.endIndex
                nextOrder.insert(contentsOf: movingInOrder, at: insertIdx)
                return nextOrder == currentAll ? [:] : ["channelOrder": nextOrder]
            }
        } catch { recordStateError(error) }
    }

    // MARK: - Reload & CRUD

    @discardableResult
    public func reload() -> Set<String> {
        loadState()
        let previous = channelsByID, current = discoverAllChannels()
        migrateFromLegacyPluginsStateIfNeeded()
        var changed = Set(previous.compactMap { id, prev in current[id] != prev ? id : nil })
        changed.formUnion(current.keys.filter { previous[$0] == nil })
        revision += 1
        return changed
    }

    @discardableResult
    public func addChannel(
        name: String, homeURL: String, systemImage: String = WebChannelDescriptor.defaultSystemImage,
        allowedHosts: [String] = [], authHosts: [String] = [], historyPatterns: [String] = [], summary: String? = nil
    ) throws -> DiscoveredWebChannel {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw WebChannelCatalogError.invalidChannelName }
        guard let validatedHome = WebChannelNavigationPolicy.validatedHTTPSURL(homeURL) else { throw WebChannelCatalogError.invalidHomeURL }
        let slug = Self.channelSlug(from: trimmedName)
        let channelID = "com.scenaplayer.plugin.\(slug.replacingOccurrences(of: "-", with: ""))"
        guard !hasReservedOrChannelIDCaseInsensitive(channelID) else { throw WebChannelCatalogError.duplicateChannelID(channelID) }
        var mergedAllowed: [String] = []
        if let host = validatedHome.host?.lowercased(), !host.isEmpty {
            mergedAllowed.append((host.hasPrefix("www.") && host.count > 4) ? String(host.dropFirst(4)) : host)
        }
        for rawHost in allowedHosts {
            let h = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
            if !h.isEmpty, !mergedAllowed.contains(where: { $0.lowercased() == h.lowercased() }) { mergedAllowed.append(h) }
        }
        let descriptor = try WebChannelDescriptor(
            id: channelID, name: trimmedName,
            systemImage: WebChannelCatalogValidation.nonEmpty(systemImage) ?? WebChannelDescriptor.defaultSystemImage,
            homeURL: validatedHome.absoluteString, allowedHosts: mergedAllowed,
            authHosts: authHosts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty },
            historyPatterns: historyPatterns.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        ).validated()
        if let conflict = conflictingDataStoreID(descriptor.isolatedDataStoreID, excluding: channelID) {
            throw WebChannelCatalogError.duplicateDataStoreID(descriptor.isolatedDataStoreID, conflict)
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let manifestData = try encoder.encode(EncodedChannelManifest(
            id: channelID, name: trimmedName, version: "1.0.0",
            summary: WebChannelCatalogValidation.nonEmpty(summary) ?? "External streaming channel for \(trimmedName)",
            capabilities: ["webChannel"], permissions: ["network.outbound"], author: "User", webChannel: descriptor
        ))
        return try validateAndPersistChannel(manifestData: manifestData, baseSlug: slug, copyFrom: nil, canonicalSourceName: nil)
    }

    @discardableResult
    public func importChannel(from sourceURL: URL) throws -> DiscoveredWebChannel {
        let src = try WebChannelCatalogValidation.resolveImportSource(sourceURL, channelsDir: channelsDir, legacyPluginsDir: legacyPluginsDir)
        let data = try Data(contentsOf: src.manifestURL)
        guard WebChannelCatalogValidation.isStrictWebChannelJSON(data: data) else {
            throw WebChannelCatalogError.invalidManifestImport("Manifest does not define a valid 'webChannel' object or declares an executable.")
        }
        let candidate = try WebChannelCatalogValidation.decodeChannel(
            data: data, manifestURL: src.manifestURL, directoryURL: src.isDir ? src.resolvedSource : nil, isLegacyFallback: false
        )
        guard !hasReservedOrChannelIDCaseInsensitive(candidate.id),
              !hasReservedOrChannelIDCaseInsensitive(candidate.descriptor.id) else {
            throw WebChannelCatalogError.duplicateChannelID(candidate.id)
        }
        if let conflict = conflictingDataStoreID(candidate.descriptor.isolatedDataStoreID, excluding: candidate.id) {
            throw WebChannelCatalogError.duplicateDataStoreID(candidate.descriptor.isolatedDataStoreID, conflict)
        }
        if !src.isDir, (candidate.descriptor.userScriptPath != nil || candidate.descriptor.customCSSPath != nil) {
            throw WebChannelCatalogError.invalidManifestImport("Manifest references local script or CSS assets; import the channel folder instead.")
        }
        let slugSource = WebChannelCatalogValidation.nonEmpty(candidate.name)
            ?? (candidate.id.split(separator: ".").last.map(String.init) ?? candidate.id)
        return try validateAndPersistChannel(
            manifestData: data, baseSlug: Self.channelSlug(from: slugSource),
            copyFrom: src.isDir ? src.resolvedSource : nil, canonicalSourceName: src.canonicalName
        )
    }

    public func isRemovableChannel(_ id: String) -> Bool {
        guard let ch = channel(id: id), !ch.isBuiltIn, let dir = ch.directoryURL, let m = ch.manifestURL else { return false }
        return WebChannelCatalogValidation.validatedRemovableDirectory(
            directoryURL: dir, manifestURL: m, channelsDir: channelsDir, legacyPluginsDir: legacyPluginsDir
        ) != nil
    }

    public func removeChannel(id: String) throws {
        guard let ch = channel(id: id) else { throw WebChannelCatalogError.channelNotFound(id) }
        guard !ch.isBuiltIn, let dir = ch.directoryURL, let m = ch.manifestURL else { throw WebChannelCatalogError.notRemovableChannel(id) }
        guard let safeDir = WebChannelCatalogValidation.validatedRemovableDirectory(
            directoryURL: dir, manifestURL: m, channelsDir: channelsDir, legacyPluginsDir: legacyPluginsDir
        ) else { throw WebChannelCatalogError.unsafeChannelPath(id) }
        if WebChannelCatalogValidation.itemOrSymlinkExists(at: safeDir) { try FileManager.default.removeItem(at: safeDir) }
        _ = discoverAllChannels()
        try? mutateStateAndSave(["removeChannelIds": [ch.id]])
    }

    nonisolated public static func isWebChannelManifestURL(_ sourceURL: URL) -> Bool {
        WebChannelCatalogValidation.isWebChannelManifestURL(sourceURL)
    }

    nonisolated public static func channelSlug(from raw: String) -> String {
        WebChannelCatalogValidation.channelSlug(from: raw)
    }

    // MARK: - Core-Delegated State Persistence

    private func validateAndPersistChannel(
        manifestData: Data, baseSlug: String, copyFrom: URL?, canonicalSourceName: String?
    ) throws -> DiscoveredWebChannel {
        try WebChannelCatalogValidation.validateViaCore(
            manifestData: manifestData,
            existingIDs: channels.flatMap { [$0.id, $0.descriptor.id] },
            existingStoreIDs: channels.map { $0.descriptor.isolatedDataStoreID.uuidString },
            reservedPluginIDs: Array(reservedPluginIDs)
        )
        ensureDirectories()
        let targetDir = WebChannelCatalogValidation.availableChannelDirectory(baseSlug: baseSlug, in: channelsDir)
        var createdDirectory = false
        do {
            let installed = try WebChannelCatalogValidation.installManifest(
                data: manifestData, targetDir: targetDir, copyFromDirectory: copyFrom,
                canonicalSourceName: canonicalSourceName, createdDirectory: &createdDirectory
            )
            try mutateStateAndSave(["enableIds": [installed.id]])
            _ = discoverAllChannels()
            return channelsByID[installed.id] ?? installed
        } catch {
            if createdDirectory, WebChannelCatalogValidation.itemOrSymlinkExists(at: targetDir) {
                try? FileManager.default.removeItem(at: targetDir)
            }
            throw (error as? WebChannelCatalogError) ?? WebChannelCatalogError.invalidManifestImport(error.localizedDescription)
        }
    }

    @discardableResult
    private func discoverAllChannels() -> [String: DiscoveredWebChannel] {
        let result = WebChannelCatalogDiscovery.discoverAll(
            channelsDir: channelsDir, legacyPluginsDir: legacyPluginsDir, reservedPluginIDs: reservedPluginIDs
        )
        var nextErrors = result.errors
        if let stateMsg = channelErrors[Self.stateErrorKey] { nextErrors[Self.stateErrorKey] = stateMsg }
        channels = result.channels; channelsByID = result.byID; channelErrors = nextErrors
        return result.byID
    }

    private func recordStateError(_ error: Error) {
        channelErrors[Self.stateErrorKey] = "Failed to save channels-state.json: \(error.localizedDescription)"
    }

    private func applyStateDict(_ state: [String: Any]) {
        disabledChannelIDs = Set(state["disabledIds"] as? [String] ?? [])
        pinnedChannelIDs = state["pinnedIds"] as? [String] ?? []
        channelOrder = state["channelOrder"] as? [String] ?? []
        migratedFromPluginsState = state["migratedFromPluginsState"] as? Bool ?? false
    }

    private func loadState() {
        do {
            let res = try ScenaCoreBridge.requireShared().dispatch(
                op: "channels_state.load", payload: ["filePath": stateFileURL.path, "autoMigrate": false]
            )
            didLoadStateFromDisk = res["exists"] as? Bool ?? false
            let stateDict = res["state"] as? [String: Any] ?? [:]
            if res["unsupportedFutureSchema"] as? Bool == true {
                didFailCorruptStateWithoutBackup = true; stateFileCorruptRecovered = false
                applyStateDict(stateDict)
                channelErrors[Self.stateErrorKey] = (res["error"] as? String) ?? "Unsupported future channels-state.json schema."
            } else if res["corrupt"] as? Bool == true {
                let ok = res["backupSucceeded"] as? Bool ?? false
                lastCorruptBackupURL = (res["backupPath"] as? String).map(URL.init(fileURLWithPath:))
                didFailCorruptStateWithoutBackup = !ok; stateFileCorruptRecovered = ok
                applyStateDict(stateDict)
                channelErrors[Self.stateErrorKey] = lastCorruptBackupURL.map {
                    "Recovered from corrupt channels-state.json (backup saved to \($0.lastPathComponent))."
                } ?? "Failed to parse channels-state.json and backup failed; refusing to overwrite."
            } else {
                didFailCorruptStateWithoutBackup = false; stateFileCorruptRecovered = false
                applyStateDict(stateDict); channelErrors.removeValue(forKey: Self.stateErrorKey)
            }
        } catch {
            didFailCorruptStateWithoutBackup = true
            channelErrors[Self.stateErrorKey] = "Failed to load channels-state.json via core: \(error.localizedDescription)"
        }
    }

    private func migrateFromLegacyPluginsStateIfNeeded() {
        guard !migratedFromPluginsState, !didFailCorruptStateWithoutBackup, !stateFileCorruptRecovered else { return }
        guard didLoadStateFromDisk || FileManager.default.fileExists(atPath: legacyPluginsStateFileURL.path) else {
            migratedFromPluginsState = true; return
        }
        do {
            let bridge = try ScenaCoreBridge.requireShared()
            try WebChannelCatalogValidation.withFileLock(at: stateLockFileURL, parentDir: appSupportDir) {
                let res = try bridge.dispatch(op: "channels_state.load", payload: [
                    "filePath": stateFileURL.path, "legacyPluginsStatePath": legacyPluginsStateFileURL.path,
                    "knownChannelIds": channels.map(\.id), "autoMigrate": true
                ])
                let corrupt = res["corrupt"] as? Bool ?? false, future = res["unsupportedFutureSchema"] as? Bool ?? false
                let exists = res["exists"] as? Bool ?? false
                var stateDict = res["state"] as? [String: Any] ?? [:]
                if future || corrupt {
                    didFailCorruptStateWithoutBackup = future || !(res["backupSucceeded"] as? Bool ?? false)
                    stateFileCorruptRecovered = corrupt && (res["backupSucceeded"] as? Bool ?? false)
                    lastCorruptBackupURL = (res["backupPath"] as? String).map(URL.init(fileURLWithPath:))
                    migratedFromPluginsState = true
                    channelErrors[Self.stateErrorKey] = (res["error"] as? String) ?? "Failed to read channels-state.json."
                    return
                }
                if exists && (stateDict["migratedFromPluginsState"] as? Bool == true) {
                    applyStateDict(stateDict); didLoadStateFromDisk = true; channelErrors.removeValue(forKey: Self.stateErrorKey); return
                }
                if exists, let legacyData = try? Data(contentsOf: legacyPluginsStateFileURL),
                   let legacy = try? JSONDecoder().decode(LegacyPluginsStateSnapshot.self, from: legacyData) {
                    let known = Set(channels.map(\.id))
                    var mergedOrder = stateDict["channelOrder"] as? [String] ?? []
                    for id in (legacy.channelOrder ?? []).map(WebChannelCatalogValidation.migrateLegacyID) where known.contains(id) && !mergedOrder.contains(id) {
                        mergedOrder.append(id)
                    }
                    let delta: [String: Any] = [
                        "disableIds": (legacy.disabledIds ?? []).map(WebChannelCatalogValidation.migrateLegacyID).filter { known.contains($0) },
                        "pinIds": (legacy.pinnedChannelIds ?? []).map(WebChannelCatalogValidation.migrateLegacyID).filter { known.contains($0) },
                        "channelOrder": mergedOrder,
                        "migratedFromPluginsState": true
                    ]
                    let merged = try bridge.dispatch(op: "channels_state.merge_delta", payload: ["state": stateDict, "delta": delta])
                    stateDict = merged["state"] as? [String: Any] ?? stateDict
                } else { stateDict["migratedFromPluginsState"] = true }
                _ = try bridge.dispatch(op: "channels_state.save_atomic", payload: ["filePath": stateFileURL.path, "state": stateDict])
                applyStateDict(stateDict); didLoadStateFromDisk = true; stateFileCorruptRecovered = false
                channelErrors.removeValue(forKey: Self.stateErrorKey)
            }
        } catch { recordStateError(error) }
    }

    private func mutateStateAndSave(_ delta: [String: Any]) throws {
        try mutateStateAndSave { _ in delta }
    }

    private func mutateStateAndSave(_ buildDelta: ([String: Any]) -> [String: Any]) throws {
        guard !didFailCorruptStateWithoutBackup else {
            throw NSError(domain: "com.scenaplayer.channels", code: 2, userInfo: [NSLocalizedDescriptionKey: "Corrupt channels-state.json backup failed; refusing to overwrite."])
        }
        let bridge = try ScenaCoreBridge.requireShared()
        try WebChannelCatalogValidation.withFileLock(at: stateLockFileURL, parentDir: appSupportDir) {
            let loaded = try bridge.dispatch(op: "channels_state.load", payload: ["filePath": stateFileURL.path, "autoMigrate": false])
            if loaded["unsupportedFutureSchema"] as? Bool == true {
                throw NSError(domain: "com.scenaplayer.channels", code: 3, userInfo: [NSLocalizedDescriptionKey: "Refusing to overwrite newer channels-state.json schema."])
            }
            let corrupt = loaded["corrupt"] as? Bool ?? false
            if corrupt {
                lastCorruptBackupURL = (loaded["backupPath"] as? String).map(URL.init(fileURLWithPath:))
                guard loaded["backupSucceeded"] as? Bool ?? false else {
                    didFailCorruptStateWithoutBackup = true
                    throw NSError(domain: "com.scenaplayer.channels", code: 2, userInfo: [NSLocalizedDescriptionKey: "Corrupt channels-state.json backup failed; refusing to overwrite."])
                }
            }
            let baseState = loaded["state"] as? [String: Any] ?? [:]
            var effectiveDelta = buildDelta(baseState)
            if effectiveDelta.isEmpty && !corrupt {
                applyStateDict(baseState); didLoadStateFromDisk = true; stateFileCorruptRecovered = false
                channelErrors.removeValue(forKey: Self.stateErrorKey); return
            }
            if corrupt { effectiveDelta["migratedFromPluginsState"] = true }
            let merged = try bridge.dispatch(op: "channels_state.merge_delta", payload: ["state": baseState, "delta": effectiveDelta])
            let nextState = merged["state"] as? [String: Any] ?? baseState
            _ = try bridge.dispatch(op: "channels_state.save_atomic", payload: ["filePath": stateFileURL.path, "state": nextState, "allowReplaceCorrupt": corrupt])
            applyStateDict(nextState); didLoadStateFromDisk = true; stateFileCorruptRecovered = false
            channelErrors.removeValue(forKey: Self.stateErrorKey); revision += 1
        }
    }

    private func isReservedPluginID(_ id: String) -> Bool {
        reservedPluginIDs.contains { $0.lowercased() == id.lowercased() }
    }

    private func hasReservedOrChannelIDCaseInsensitive(_ id: String) -> Bool {
        isReservedPluginID(id) || channels.contains { $0.id.lowercased() == id.lowercased() || $0.descriptor.id.lowercased() == id.lowercased() }
    }

    private func conflictingDataStoreID(_ storeID: UUID, excluding excludedID: String?) -> String? {
        if storeID == WebChannelDescriptor.sharedDefaultDataStoreID || storeID == WebChannelDescriptor.sharedSecretDataStoreID {
            return "reserved shared profile"
        }
        return channels.first { ch in
            (excludedID == nil || ch.id.lowercased() != excludedID!.lowercased()) && ch.descriptor.isolatedDataStoreID == storeID
        }?.id
    }
}

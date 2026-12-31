import AppKit
import Foundation
import Observation
import RatingsCore
import ScenaDesignSystem
import WebChannelCore

public enum ExternalManifestError: Error, LocalizedError, Equatable {
    case missingWebChannelDescriptor

    public var errorDescription: String? {
        switch self {
        case .missingWebChannelDescriptor:
            return "Manifest declares capability 'webChannel' but omits the 'webChannel' configuration object."
        }
    }
}

public enum ExternalPluginManagementError: Error, LocalizedError, Equatable {
    case invalidPluginName
    case invalidHomeURL
    case duplicatePluginID(String)
    case duplicateWebChannelID(String, String)
    case duplicateDataStoreID(UUID, String)
    case notExternalPlugin(String)
    case pluginNotFound(String)
    case unsafePluginPath(String)
    case invalidManifestImport(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPluginName:
            return "Enter a non-empty channel name."
        case .invalidHomeURL:
            return "Home URL must be a valid https:// URL with a host."
        case .duplicatePluginID(let id):
            return "A plugin with ID '\(id)' is already installed."
        case .duplicateWebChannelID(let channelID, let conflictID):
            return "Web channel ID '\(channelID)' conflicts with existing plugin '\(conflictID)'."
        case .duplicateDataStoreID(let storeID, let conflictID):
            return "isolatedDataStoreID '\(storeID.uuidString)' conflicts with existing plugin '\(conflictID)'."
        case .notExternalPlugin(let id):
            return "Built-in plugin '\(id)' cannot be removed."
        case .pluginNotFound(let id):
            return "Plugin '\(id)' was not found."
        case .unsafePluginPath(let id):
            return "Plugin '\(id)' directory is outside the Plugins folder and cannot be removed safely."
        case .invalidManifestImport(let detail):
            return "Invalid plugin manifest: \(detail)"
        }
    }
}

private struct PluginsStateFile: Codable {
    var enabledIds: [String]
    var disabledIds: [String]?
    var pinnedChannelIds: [String]?
    var channelOrder: [String]?
}

@MainActor
@Observable
public final class PluginManager {
    public let appSupportDir: URL
    public let pluginsDir: URL
    public let bundledPluginsDir: URL?
    public let settingsDir: URL
    public let stateFileURL: URL

    public internal(set) var registeredManifests: [PluginManifest] = []
    public internal(set) var enabledIDs: Set<String> = []
    public internal(set) var disabledIDs: Set<String> = []
    public internal(set) var pluginErrors: [String: String] = [:]
    public internal(set) var revision: Int = 0

    // Preserved verbatim when re-encoding plugins-state.json so legacy channel ordering is never stripped.
    var legacyPinnedChannelIDs: [String]?
    var legacyChannelOrder: [String]?

    var pluginsByID: [String: any ScenaPlugin] = [:]
    var manifestPathsByID: [String: String] = [:]
    var activeIDs: Set<String> = []
    var activeContextsByID: [String: PluginHostContext] = [:]
    var didFailCorruptStateWithoutBackup: Bool = false

    private let snapshotProvider: @MainActor () -> PlaybackSnapshot
    private let actions: PluginHostActions

    public static func defaultAppSupportDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment["SCENA_SUPPORT_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent("Scena", isDirectory: true)
    }

    public static func defaultBundledPluginsDirectory() -> URL? {
        Bundle.main.resourceURL?.appendingPathComponent("Plugins", isDirectory: true)
    }

    public init(
        appSupportDir: URL = PluginManager.defaultAppSupportDirectory(),
        bundledPluginsDir: URL? = PluginManager.defaultBundledPluginsDirectory(),
        snapshotProvider: @escaping @MainActor () -> PlaybackSnapshot = { PlaybackSnapshot() },
        actions: PluginHostActions = PluginHostActions()
    ) {
        self.appSupportDir = appSupportDir
        self.pluginsDir = appSupportDir.appendingPathComponent("Plugins", isDirectory: true)
        self.bundledPluginsDir = bundledPluginsDir
        self.settingsDir = appSupportDir.appendingPathComponent("plugin-settings", isDirectory: true)
        self.stateFileURL = appSupportDir.appendingPathComponent("plugins-state.json")
        self.snapshotProvider = snapshotProvider
        self.actions = actions

        loadPersistedState()
    }

    public func ensureDirectories() {
        let fm = FileManager.default
        try? fm.createDirectory(at: pluginsDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: settingsDir, withIntermediateDirectories: true)
    }

    public static let watchSectionID = "core.watch"
    public static let streamingSectionID = "core.streaming"

    public static let builtInDefaultPluginIDs: Set<String> = Set(
        ScenaTokens.Defaults.enabledPluginIds
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    ).union(["com.scenaplayer.plugin.webchannels"])

    public static func channelSidebarID(for pluginID: String) -> String {
        "\(pluginID).channel"
    }

    public func register(_ plugin: any ScenaPlugin) {
        let manifest = plugin.manifest
        pluginsByID[manifest.id] = plugin
        if !registeredManifests.contains(where: { $0.id == manifest.id }) {
            registeredManifests.append(manifest)
        } else if let idx = registeredManifests.firstIndex(where: { $0.id == manifest.id }) {
            registeredManifests[idx] = manifest
        }
        let autoEnableByDefault = Self.builtInDefaultPluginIDs.contains(manifest.id)
            || manifest.kind == .externalStdio
            || manifest.capabilities.contains(.webChannel)
        if autoEnableByDefault && !disabledIDs.contains(manifest.id) {
            enabledIDs.insert(manifest.id)
        }
        if enabledIDs.contains(manifest.id) && !disabledIDs.contains(manifest.id) {
            activatePlugin(plugin)
        }
        revision += 1
    }

    public func setPluginEnabled(_ id: String, enabled: Bool) {
        guard let plugin = pluginsByID[id] else { return }
        if enabled {
            disabledIDs.remove(id)
            enabledIDs.insert(id)
            activatePlugin(plugin)
        } else {
            enabledIDs.remove(id)
            disabledIDs.insert(id)
            deactivatePlugin(plugin)
        }
        savePersistedState()
        revision += 1
    }

    public func isEnabled(_ id: String) -> Bool {
        enabledIDs.contains(id) && activeIDs.contains(id)
    }

    public func hasActiveCapability(_ capability: PluginCapability) -> Bool {
        _ = revision
        return activePlugins.contains { $0.manifest.capabilities.contains(capability) }
    }

    public var activePlugins: [any ScenaPlugin] {
        _ = revision
        return registeredManifests.compactMap { manifest in
            guard activeIDs.contains(manifest.id) else { return nil }
            return pluginsByID[manifest.id]
        }
    }

    public var mediaSourcePlugins: [any ScenaPlugin] {
        activePlugins.filter { $0.manifest.capabilities.contains(.mediaSource) }
    }

    public var workspaceStagePlugins: [any ScenaPlugin] {
        activePlugins.filter { $0.manifest.capabilities.contains(.workspaceStage) }
    }

    public var settingsTabs: [PluginSettingsTab] {
        activePlugins
            .filter { $0.manifest.capabilities.contains(.settingsPane) }
            .compactMap { $0.makeSettingsTab() }
    }

    public var sidebarSections: [SidebarSectionContribution] {
        var watchItems: [SidebarNavItem] = []
        for plugin in activePlugins {
            if plugin.manifest.capabilities.contains(.mediaSource) ||
                plugin.manifest.capabilities.contains(.workspaceStage) {
                let contributed = plugin.makeSidebarSections()
                if !contributed.isEmpty {
                    watchItems.append(contentsOf: contributed.flatMap(\.items))
                } else if plugin.manifest.capabilities.contains(.workspaceStage) {
                    watchItems.append(
                        SidebarNavItem(
                            id: "\(plugin.manifest.id).stage",
                            title: plugin.manifest.name,
                            systemImage: plugin.manifest.capabilities.first(where: { $0 == .workspaceStage })?.systemImage ?? "square.grid.3x3.fill",
                            onSelect: {}
                        )
                    )
                }
            }
        }

        var result: [SidebarSectionContribution] = []
        if !watchItems.isEmpty {
            result.append(
                SidebarSectionContribution(
                    id: Self.watchSectionID,
                    pluginID: Self.watchSectionID,
                    title: ScenaLocalized.navWatch,
                    items: watchItems
                )
            )
        }

        var channelItems: [SidebarNavItem] = []
        for plugin in activePlugins where plugin.manifest.capabilities.contains(.webChannel) {
            let contributed = plugin.makeSidebarSections()
            channelItems.append(contentsOf: contributed.flatMap(\.items))
        }
        if !channelItems.isEmpty {
            result.append(
                SidebarSectionContribution(
                    id: Self.streamingSectionID,
                    pluginID: Self.streamingSectionID,
                    title: ScenaLocalized.navChannels,
                    items: channelItems
                )
            )
        }

        return result
    }

    public func workspaceStagePlugin(forSidebarItemID id: String) -> (any ScenaPlugin)? {
        for plugin in workspaceStagePlugins {
            let contributed = plugin.makeSidebarSections()
            if contributed.contains(where: { section in section.items.contains(where: { $0.id == id }) }) {
                return plugin
            }
            if id == "\(plugin.manifest.id).stage" {
                return plugin
            }
        }
        return nil
    }

    public func inspectMedia(url: URL, duration: Double) async -> MediaInspectResult? {
        for plugin in overlayPlugins {
            if let result = await plugin.inspectMedia(url: url, duration: duration),
               result.overlay != nil || result.inspector != nil {
                return result
            }
        }
        return nil
    }

    public func libraryFolders() -> [URL] {
        var seen = Set<String>()
        var folders: [URL] = []
        for plugin in mediaSourcePlugins {
            for url in plugin.providedLibraryFolders() {
                let key = url.standardizedFileURL.path
                if seen.insert(key).inserted {
                    folders.append(url.standardizedFileURL)
                }
            }
        }
        return folders
    }

    public func libraryItems() -> [URL] {
        var seen = Set<String>()
        var items: [URL] = []
        for plugin in mediaSourcePlugins {
            for url in plugin.providedLibraryItems() {
                let key = url.standardizedFileURL.path
                if seen.insert(key).inserted {
                    items.append(url.standardizedFileURL)
                }
            }
        }
        return items
    }

    public func sidebarItem(id: String) -> SidebarNavItem? {
        for section in sidebarSections {
            if let match = section.items.first(where: { $0.id == id }) {
                return match
            }
        }
        return nil
    }

    public var overlayPlugins: [any ScenaPlugin] {
        activePlugins.filter { $0.manifest.capabilities.contains(.playerOverlay) }
    }

    public var urlResolverPlugins: [any ScenaPlugin] {
        activePlugins.filter { $0.manifest.capabilities.contains(.urlResolver) }
    }

    public func resolveURL(
        _ url: URL,
        maxHeight: Int = 1080
    ) async throws -> (plugin: any ScenaPlugin, resolved: ResolvedMediaResult)? {
        guard ExternalStdioPlugin.validatedHTTPURL(url.absoluteString) != nil else {
            return nil
        }
        var firstError: Error?
        for plugin in urlResolverPlugins {
            do {
                if let resolved = try await plugin.resolveURL(url, maxHeight: maxHeight) {
                    return (plugin: plugin, resolved: resolved)
                }
            } catch {
                if error is CancellationError {
                    throw error
                }
                if firstError == nil {
                    firstError = error
                }
            }
        }
        if let firstError {
            throw firstError
        }
        return nil
    }

    public var inspectorPanes: [PluginInspectorPane] {
        activePlugins
            .filter { $0.manifest.capabilities.contains(.inspectorPane) }
            .compactMap { $0.makeInspectorPane() }
    }

    public func notifyMediaChanged(url: URL?) {
        for plugin in activePlugins {
            plugin.mediaDidChange(url: url)
        }
    }

    public func notifyPlaybackPosition(url: URL, time: Double, duration: Double) {
        for plugin in activePlugins {
            plugin.playbackPositionDidUpdate(url: url, time: time, duration: duration)
        }
    }

    public func pluginSummaryRecords() -> [PluginSummaryRecord] {
        _ = revision
        return registeredManifests.map { manifest in
            PluginSummaryRecord(
                id: manifest.id,
                name: manifest.name,
                version: manifest.version,
                kind: manifest.kind,
                capabilities: manifest.capabilities,
                enabled: activeIDs.contains(manifest.id),
                author: manifest.author,
                summary: manifest.summary,
                error: pluginErrors[manifest.id],
                manifestPath: manifestPathsByID[manifest.id]
            )
        }
    }

    public func revealPluginsFolder() {
        ensureDirectories()
        NSWorkspace.shared.open(pluginsDir)
    }

    public func plugin(id: String) -> (any ScenaPlugin)? {
        pluginsByID[id]
    }

    private func makePluginHostContext(for id: String) -> PluginHostContext {
        var pluginActions = actions
        pluginActions.reportError = { [weak self] message in
            guard let self else { return }
            if let message, !message.isEmpty {
                self.pluginErrors[id] = message
            } else {
                self.pluginErrors.removeValue(forKey: id)
            }
            self.revision += 1
        }
        pluginActions.inspectMedia = { [weak self] url, duration in
            guard let self else { return nil }
            return await self.inspectMedia(url: url, duration: duration)
        }
        pluginActions.resolveURL = { [weak self] url, maxHeight in
            guard let self else { return nil }
            return try await self.resolveURL(url, maxHeight: maxHeight)?.resolved
        }
        pluginActions.libraryFolders = { [weak self] in
            guard let self else { return [] }
            return self.libraryFolders()
        }
        pluginActions.libraryItems = { [weak self] in
            guard let self else { return [] }
            return self.libraryItems()
        }
        return PluginHostContext(
            pluginID: id,
            settingsDirectoryURL: settingsDir,
            snapshotProvider: snapshotProvider,
            actions: pluginActions
        )
    }

    func activatePluginThrowing(_ plugin: any ScenaPlugin) throws {
        let id = plugin.manifest.id
        guard !activeIDs.contains(id) else { return }
        let context = makePluginHostContext(for: id)
        try plugin.activate(context: context)
        activeContextsByID[id] = context
        activeIDs.insert(id)
        pluginErrors.removeValue(forKey: id)
        if let currentURL = snapshotProvider().currentURL {
            plugin.mediaDidChange(url: currentURL)
        }
    }

    func activatePlugin(_ plugin: any ScenaPlugin) {
        let id = plugin.manifest.id
        guard !activeIDs.contains(id) else { return }
        do {
            try activatePluginThrowing(plugin)
        } catch {
            pluginErrors[id] = error.localizedDescription
            activeContextsByID.removeValue(forKey: id)
            enabledIDs.remove(id)
            activeIDs.remove(id)
        }
    }

    func deactivatePlugin(_ plugin: any ScenaPlugin) {
        let id = plugin.manifest.id
        guard activeIDs.contains(id) else { return }
        plugin.deactivate()
        activeContextsByID.removeValue(forKey: id)
        activeIDs.remove(id)
    }

    private static func migrateLegacyPluginID(_ id: String) -> String {
        if id.hasPrefix("com.scena.plugin.") {
            return "com.scenaplayer.plugin." + id.dropFirst("com.scena.plugin.".count)
        }
        return id
    }

    private func migrateLegacyPluginSettingsIfNeeded() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: settingsDir, includingPropertiesForKeys: nil) else {
            return
        }
        for file in files {
            let name = file.lastPathComponent
            guard name.hasPrefix("com.scena.plugin."), name.hasSuffix(".json") else { continue }
            let migratedName = "com.scenaplayer.plugin." + name.dropFirst("com.scena.plugin.".count)
            let dest = settingsDir.appendingPathComponent(migratedName)
            guard !fm.fileExists(atPath: dest.path) else { continue }
            try? fm.moveItem(at: file, to: dest)
        }
    }

    private func loadPersistedState() {
        migrateLegacyPluginSettingsIfNeeded()
        // Capture legacy WebChannel ordering fields verbatim before delegating registry load to Rust core.
        var savedPinned: [String]?
        var savedOrder: [String]?
        var rawFileExists = FileManager.default.fileExists(atPath: stateFileURL.path)
        if rawFileExists,
           let rawData = try? Data(contentsOf: stateFileURL),
           let rawObj = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any] {
            savedPinned = rawObj["pinnedChannelIds"] as? [String]
            savedOrder = rawObj["channelOrder"] as? [String]
        }
        guard let bridge = try? ScenaCoreBridge.requireShared(),
              let res = try? bridge.dispatch(op: "plugins.registry_load", payload: ["filePath": stateFileURL.path]) else {
            enabledIDs = Self.builtInDefaultPluginIDs
            disabledIDs = []
            legacyPinnedChannelIDs = savedPinned
            legacyChannelOrder = savedOrder
            didFailCorruptStateWithoutBackup = false
            return
        }
        let exists = (res["exists"] as? Bool) ?? rawFileExists
        rawFileExists = exists
        if !exists {
            enabledIDs = Self.builtInDefaultPluginIDs
            disabledIDs = []
            legacyPinnedChannelIDs = nil
            legacyChannelOrder = nil
            didFailCorruptStateWithoutBackup = false
            return
        }
        if (res["corrupt"] as? Bool) == true {
            let backupPath = res["backupPath"] as? String
            didFailCorruptStateWithoutBackup = (backupPath == nil)
            if let backupPath {
                let name = URL(fileURLWithPath: backupPath).lastPathComponent
                pluginErrors["com.scenaplayer.host.state"] = "Recovered from corrupt plugins-state.json (backup saved to \(name))."
            } else {
                pluginErrors["com.scenaplayer.host.state"] = "Failed to parse plugins-state.json and backup failed; refusing to overwrite."
            }
            enabledIDs = Self.builtInDefaultPluginIDs
            disabledIDs = []
            legacyPinnedChannelIDs = nil
            legacyChannelOrder = nil
            if backupPath != nil {
                savePersistedState()
            }
            return
        }
        let reg = (res["registry"] as? [String: Any]) ?? [:]
        let rawEnabled = (reg["enabledIds"] as? [String]) ?? []
        let rawDisabled = (reg["disabledIds"] as? [String]) ?? []
        didFailCorruptStateWithoutBackup = false
        let migratedEnabled = rawEnabled.map(Self.migrateLegacyPluginID)
        let migratedDisabled = rawDisabled.map(Self.migrateLegacyPluginID)
        enabledIDs = Set(migratedEnabled)
        disabledIDs = Set(migratedDisabled)
        enabledIDs.subtract(disabledIDs)
        legacyPinnedChannelIDs = savedPinned
        legacyChannelOrder = savedOrder
        if migratedEnabled != rawEnabled || migratedDisabled != rawDisabled {
            savePersistedState()
        }
    }

    func savePersistedState() {
        guard !didFailCorruptStateWithoutBackup else { return }
        do {
            try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
            let bridge = try ScenaCoreBridge.requireShared()
            let registry: [String: Any] = [
                "schemaVersion": 1,
                "enabledIds": enabledIDs.sorted(),
                "disabledIds": disabledIDs.sorted(),
                "paths": manifestPathsByID
            ]
            let res = try bridge.dispatch(
                op: "plugins.registry_save",
                payload: ["filePath": stateFileURL.path, "registry": registry]
            )
            // Preserve legacy pinnedChannelIds/channelOrder verbatim when present in the original state file.
            if legacyPinnedChannelIDs != nil || legacyChannelOrder != nil {
                var merged = (res["registry"] as? [String: Any]) ?? registry
                if let legacyPinnedChannelIDs { merged["pinnedChannelIds"] = legacyPinnedChannelIDs }
                if let legacyChannelOrder { merged["channelOrder"] = legacyChannelOrder }
                let data = try JSONSerialization.data(withJSONObject: merged, options: [.prettyPrinted, .sortedKeys])
                try data.write(to: stateFileURL, options: .atomic)
            }
        } catch {
            pluginErrors["com.scenaplayer.host.state"] = "Failed to save plugins-state.json: \(error.localizedDescription)"
        }
    }

    nonisolated public static func decodeExternalManifest(
        data: Data,
        pluginDirectoryURL: URL? = nil
    ) throws -> PluginManifest {
        struct RawExternalManifest: Codable {
            let id: String
            let name: String
            let version: String
            let summary: String?
            let capabilities: [PluginCapability]
            let permissions: [String]?
            let author: String?
            let executablePath: String?
            let executable: String?
            let webChannel: WebChannelDescriptor?
        }

        let raw = try JSONDecoder().decode(RawExternalManifest.self, from: data)
        let declaresWebChannel = raw.capabilities.contains(.webChannel) || raw.webChannel != nil

        if declaresWebChannel {
            guard let rawChannel = raw.webChannel else {
                throw ExternalManifestError.missingWebChannelDescriptor
            }
            let resolvedChannel = rawChannel.resolved(
                fallbackID: raw.id,
                fallbackName: raw.name
            )
            let validatedChannel = try resolvedChannel.validated()
            if let pluginDirectoryURL {
                if let scriptPath = validatedChannel.userScriptPath {
                    _ = try WebChannelNavigationPolicy.validatedAssetURL(
                        relativePath: scriptPath,
                        pluginDirectoryURL: pluginDirectoryURL
                    )
                }
                if let cssPath = validatedChannel.customCSSPath {
                    _ = try WebChannelNavigationPolicy.validatedAssetURL(
                        relativePath: cssPath,
                        pluginDirectoryURL: pluginDirectoryURL
                    )
                }
            }
            var caps = raw.capabilities
            if !caps.contains(.webChannel) {
                caps.append(.webChannel)
            }
            return PluginManifest(
                id: raw.id,
                name: raw.name,
                version: raw.version,
                summary: raw.summary ?? "External streaming web channel",
                kind: .externalWebChannel,
                capabilities: caps,
                permissions: raw.permissions ?? ["network.outbound"],
                author: raw.author ?? "Third-party",
                executablePath: nil,
                webChannel: validatedChannel
            )
        }

        let execCandidate = raw.executablePath ?? raw.executable
        return PluginManifest(
            id: raw.id,
            name: raw.name,
            version: raw.version,
            summary: raw.summary ?? "External JSON-RPC plugin",
            kind: .externalStdio,
            capabilities: raw.capabilities,
            permissions: raw.permissions ?? [],
            author: raw.author ?? "Third-party",
            executablePath: execCandidate,
            webChannel: nil
        )
    }
}

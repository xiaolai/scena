import Foundation
import RatingsCore
import WebChannelCore

extension PluginManager {
    public func discoverExternalPlugins() {
        _ = discoverExternalPlugins(refreshChangedExternal: false)
    }

    @discardableResult
    private func discoverExternalPlugins(refreshChangedExternal: Bool) -> [String: String] {
        var pathToID: [String: String] = [:]
        var seenExternalIDsLower: [String: String] = [:]
        scanExternalPluginsDirectory(
            pluginsDir,
            isBundledFallback: false,
            refreshChangedExternal: refreshChangedExternal,
            pathToID: &pathToID,
            seenExternalIDsLower: &seenExternalIDsLower
        )
        if let bundledPluginsDir {
            scanExternalPluginsDirectory(
                bundledPluginsDir,
                isBundledFallback: true,
                refreshChangedExternal: refreshChangedExternal,
                pathToID: &pathToID,
                seenExternalIDsLower: &seenExternalIDsLower
            )
        }
        return pathToID
    }

    private func scanExternalPluginsDirectory(
        _ rootDir: URL,
        isBundledFallback: Bool,
        refreshChangedExternal: Bool,
        pathToID: inout [String: String],
        seenExternalIDsLower: inout [String: String]
    ) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootDir.path) else { return }
        // Run Rust core discovery first for canonical manifest validation and path-escape checks.
        var rustErrorsByDir: [String: (code: String, message: String)] = [:]
        if let bridge = try? ScenaCoreBridge.requireShared(),
           let res = try? bridge.dispatch(
            op: "plugins.discover_stdio",
            payload: [
                "pluginsDir": rootDir.path,
                "disabledIds": Array(disabledIDs)
            ]
           ),
           let errRows = res["errors"] as? [[String: Any]] {
            for row in errRows {
                guard let path = row["path"] as? String,
                      let code = row["code"] as? String,
                      let message = row["message"] as? String else { continue }
                let dirPath = URL(fileURLWithPath: path).deletingLastPathComponent().path
                rustErrorsByDir[dirPath] = (code, message)
            }
        }
        guard let entries = try? fm.contentsOfDirectory(
            at: rootDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        for dir in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let manifestURL = manifestNamesCandidate(in: dir)
            guard let manifestURL else { continue }
            if WebChannelCatalogStore.isWebChannelManifestURL(manifestURL) {
                // Per-site web channels are owned strictly by WebChannelsPlugin / WebChannelCatalogStore.
                continue
            }
            let fallbackID = "external.\(dir.lastPathComponent)"
            if let rustErr = rustErrorsByDir[dir.path],
               rustErr.code == "executableOutsidePluginDir" {
                pluginErrors[fallbackID] = "Invalid plugin.json: \(rustErr.message)"
                continue
            }
            do {
                let data = try Data(contentsOf: manifestURL)
                let manifest = try Self.decodeExternalManifest(data: data, pluginDirectoryURL: dir)
                if manifest.capabilities.contains(.webChannel) || manifest.webChannel != nil {
                    continue
                }
                let lowerID = manifest.id.lowercased()
                if let firstPath = seenExternalIDsLower[lowerID] {
                    if !isBundledFallback {
                        pluginErrors[fallbackID] = "Duplicate external plugin ID '\(manifest.id)' conflicts with '\(firstPath)'."
                    }
                    continue
                }
                if let existingEntry = pluginsByID.first(where: { $0.key.lowercased() == lowerID }) {
                    let existingID = existingEntry.key
                    let existing = existingEntry.value
                    if isBundledFallback {
                        continue
                    }
                    if existing.manifest.kind == .inProcess {
                        pluginErrors[fallbackID] = "External plugin conflicts with built-in plugin '\(existingID)'."
                        continue
                    }
                    if existingID != manifest.id {
                        pluginErrors[fallbackID] = "External plugin ID '\(manifest.id)' conflicts (case-insensitive) with '\(existingID)'."
                        continue
                    }
                    if let existingPath = manifestPathsByID[existingID],
                       existingPath != manifestURL.path,
                       fm.fileExists(atPath: existingPath) {
                        pluginErrors[fallbackID] = "Duplicate external plugin ID '\(manifest.id)' conflicts with '\(existingPath)'."
                        continue
                    }
                }
                if let existing = pluginsByID[manifest.id] {
                    seenExternalIDsLower[lowerID] = manifestURL.path
                    pathToID[manifestURL.path] = manifest.id
                    if existing.manifest == manifest && manifestPathsByID[manifest.id] == manifestURL.path {
                        continue
                    }
                    if refreshChangedExternal && existing.manifest != manifest {
                        deactivatePlugin(existing)
                    }
                }
                seenExternalIDsLower[lowerID] = manifestURL.path
                pathToID[manifestURL.path] = manifest.id
                manifestPathsByID[manifest.id] = manifestURL.path
                let plugin = Self.makeExternalPlugin(
                    manifest: manifest,
                    manifestURL: manifestURL,
                    pluginDirectoryURL: dir
                )
                register(plugin)
            } catch {
                pluginErrors[fallbackID] = "Invalid plugin.json: \(error.localizedDescription)"
            }
        }
    }

    public func isRemovableExternalPlugin(_ id: String) -> Bool {
        guard let plugin = pluginsByID[id], plugin.manifest.kind != .inProcess else {
            return false
        }
        return externalPluginDirectory(for: id) != nil
    }

    public func externalPluginDirectory(for id: String) -> URL? {
        guard let manifestPath = manifestPathsByID[id], !manifestPath.isEmpty else {
            return nil
        }
        let pluginsBase = pluginsDir.resolvingSymlinksInPath().standardizedFileURL
        let pluginsBasePrefix = pluginsBase.path.hasSuffix("/") ? pluginsBase.path : pluginsBase.path + "/"
        let parentRaw = URL(fileURLWithPath: manifestPath).deletingLastPathComponent()

        if let attrs = try? FileManager.default.attributesOfItem(atPath: parentRaw.path),
           (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
            return nil
        }

        let parentResolved = parentRaw.resolvingSymlinksInPath().standardizedFileURL
        let dirName = parentResolved.lastPathComponent
        guard !dirName.isEmpty,
              dirName != ".",
              dirName != "..",
              parentResolved.path != pluginsBase.path,
              parentResolved.path.hasPrefix(pluginsBasePrefix),
              parentResolved.deletingLastPathComponent().path == pluginsBase.path else {
            return nil
        }
        return parentResolved
    }

    @discardableResult
    public func importExternalPlugin(from sourceURL: URL) throws -> PluginManifest {
        let fm = FileManager.default
        let resolvedSource = sourceURL.resolvingSymlinksInPath().standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolvedSource.path, isDirectory: &isDir) else {
            throw ExternalPluginManagementError.invalidManifestImport("Selected path does not exist.")
        }

        let isDirectoryImport = isDir.boolValue
        let sourceManifestURL: URL
        if isDirectoryImport {
            sourceManifestURL = resolvedSource.appendingPathComponent("plugin.json")
            var manifestIsDir: ObjCBool = false
            guard fm.fileExists(atPath: sourceManifestURL.path, isDirectory: &manifestIsDir), !manifestIsDir.boolValue else {
                throw ExternalPluginManagementError.invalidManifestImport("Selected folder does not contain a plugin.json file.")
            }
            let pluginsBase = pluginsDir.resolvingSymlinksInPath().standardizedFileURL
            let sourcePrefix = resolvedSource.path.hasSuffix("/") ? resolvedSource.path : resolvedSource.path + "/"
            if pluginsBase.path == resolvedSource.path || pluginsBase.path.hasPrefix(sourcePrefix) {
                throw ExternalPluginManagementError.invalidManifestImport("Cannot import the Plugins directory itself.")
            }
            let ytDlpDir = pluginsBase.appendingPathComponent("yt-dlp", isDirectory: true)
            if resolvedSource.path == ytDlpDir.path || resolvedSource.path.hasPrefix(ytDlpDir.path + "/") {
                throw ExternalPluginManagementError.invalidManifestImport("Cannot import from the managed yt-dlp directory.")
            }
        } else {
            guard resolvedSource.lastPathComponent == "plugin.json" || resolvedSource.pathExtension.lowercased() == "json" else {
                throw ExternalPluginManagementError.invalidManifestImport("Select a plugin.json manifest or a plugin folder.")
            }
            sourceManifestURL = resolvedSource
        }

        let data: Data
        let validatedManifest: PluginManifest
        let manifest: PluginManifest
        do {
            data = try Data(contentsOf: sourceManifestURL)
            manifest = try Self.decodeExternalManifest(
                data: data,
                pluginDirectoryURL: isDirectoryImport ? resolvedSource : nil
            )
        } catch {
            throw ExternalPluginManagementError.invalidManifestImport(error.localizedDescription)
        }
        validatedManifest = manifest
        if manifest.kind == .externalWebChannel || manifest.capabilities.contains(.webChannel) || manifest.webChannel != nil {
            throw ExternalPluginManagementError.invalidManifestImport("Web channel manifests must be imported via WebChannelCatalogStore into Channels/.")
        }

        let trimmedID = validatedManifest.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw ExternalPluginManagementError.invalidManifestImport("Manifest requires a non-empty id.")
        }
        guard !hasPluginIDCaseInsensitive(trimmedID) else {
            throw ExternalPluginManagementError.duplicatePluginID(trimmedID)
        }

        if !isDirectoryImport {
            if let wc = validatedManifest.webChannel, (wc.userScriptPath != nil || wc.customCSSPath != nil) {
                throw ExternalPluginManagementError.invalidManifestImport(
                    "Manifest references local script or CSS assets; import the plugin folder instead."
                )
            }
            if validatedManifest.kind == .externalStdio, validatedManifest.executablePath != nil {
                throw ExternalPluginManagementError.invalidManifestImport(
                    "Manifest references an executable; import the plugin folder instead."
                )
            }
        }

        let slugSource = validatedManifest.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (trimmedID.split(separator: ".").last.map(String.init) ?? trimmedID)
            : validatedManifest.name
        let baseSlug = Self.pluginSlug(from: slugSource)

        ensureDirectories()
        let targetDir = availablePluginDirectory(baseSlug: baseSlug)
        let targetManifestURL = targetDir.appendingPathComponent("plugin.json")

        do {
            if isDirectoryImport {
                try fm.copyItem(at: resolvedSource, to: targetDir)
            } else {
                try fm.createDirectory(at: targetDir, withIntermediateDirectories: false)
                try data.write(to: targetManifestURL, options: .atomic)
            }
            let copiedData = try Data(contentsOf: targetManifestURL)
            return try installAndActivateExternalPlugin(
                data: copiedData,
                targetDir: targetDir,
                targetManifestURL: targetManifestURL
            )
        } catch {
            if Self.itemOrSymlinkExists(at: targetDir) {
                try? fm.removeItem(at: targetDir)
            }
            if let mgmt = error as? ExternalPluginManagementError {
                throw mgmt
            }
            throw ExternalPluginManagementError.invalidManifestImport(error.localizedDescription)
        }
    }

    public func removeExternalPlugin(id: String) throws {
        guard let plugin = pluginsByID[id] else {
            throw ExternalPluginManagementError.pluginNotFound(id)
        }
        guard plugin.manifest.kind != .inProcess else {
            throw ExternalPluginManagementError.notExternalPlugin(id)
        }
        guard let pluginDir = externalPluginDirectory(for: id) else {
            throw ExternalPluginManagementError.unsafePluginPath(id)
        }

        deactivatePlugin(plugin)
        if Self.itemOrSymlinkExists(at: pluginDir) {
            try FileManager.default.removeItem(at: pluginDir)
        }

        pluginsByID.removeValue(forKey: id)
        registeredManifests.removeAll { $0.id == id }
        manifestPathsByID.removeValue(forKey: id)
        enabledIDs.remove(id)
        disabledIDs.remove(id)
        activeIDs.remove(id)
        activeContextsByID.removeValue(forKey: id)
        pluginErrors.removeValue(forKey: id)
        pluginErrors.removeValue(forKey: "external.\(pluginDir.lastPathComponent)")
        savePersistedState()
        revision += 1
    }

    public func reloadExternalPlugins() {
        var changed = false

        let externalIDs = registeredManifests
            .filter { $0.kind != .inProcess }
            .map(\.id)

        for id in externalIDs {
            let shouldDropBeforeScan: Bool
            if let path = manifestPathsByID[id], FileManager.default.fileExists(atPath: path) {
                let dirURL = URL(fileURLWithPath: path).deletingLastPathComponent()
                if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                   let decoded = try? Self.decodeExternalManifest(data: data, pluginDirectoryURL: dirURL) {
                    shouldDropBeforeScan = (decoded.id != id)
                } else {
                    shouldDropBeforeScan = false
                }
            } else {
                shouldDropBeforeScan = true
            }
            if shouldDropBeforeScan {
                removeStaleExternalEntry(id: id)
                changed = true
            }
        }

        let staleExternalErrorKeys = pluginErrors.keys.filter { $0.hasPrefix("external.") }
        for key in staleExternalErrorKeys {
            pluginErrors.removeValue(forKey: key)
            changed = true
        }

        let discoveredPathToID = discoverExternalPlugins(refreshChangedExternal: true)

        // Drop stale entries whose plugin directory changed its manifest ID or became invalid/duplicate on reload.
        let remainingExternalIDs = registeredManifests
            .filter { $0.kind != .inProcess }
            .map(\.id)
        for id in remainingExternalIDs {
            guard let oldPath = manifestPathsByID[id] else { continue }
            if discoveredPathToID[oldPath] != id {
                removeStaleExternalEntry(id: id)
                changed = true
            }
        }

        if changed {
            revision += 1
        }
    }

    private func removeStaleExternalEntry(id: String) {
        if let plugin = pluginsByID[id] {
            deactivatePlugin(plugin)
        }
        pluginsByID.removeValue(forKey: id)
        registeredManifests.removeAll { $0.id == id }
        manifestPathsByID.removeValue(forKey: id)
        activeIDs.remove(id)
        activeContextsByID.removeValue(forKey: id)
        pluginErrors.removeValue(forKey: id)
    }

    private func installAndActivateExternalPlugin(
        data: Data,
        targetDir: URL,
        targetManifestURL: URL
    ) throws -> PluginManifest {
        let manifest = try Self.decodeExternalManifest(data: data, pluginDirectoryURL: targetDir)
        if let conflict = pluginsByID.keys.first(where: { $0.lowercased() == manifest.id.lowercased() && $0 != manifest.id }) {
            throw ExternalPluginManagementError.duplicatePluginID(conflict)
        }
        let plugin = Self.makeExternalPlugin(
            manifest: manifest,
            manifestURL: targetManifestURL,
            pluginDirectoryURL: targetDir
        )
        let id = manifest.id
        let previousPlugin = pluginsByID[id]
        let previousManifestIndex = registeredManifests.firstIndex(where: { $0.id == id })
        let previousManifest = previousManifestIndex.map { registeredManifests[$0] }
        let previousManifestPath = manifestPathsByID[id]
        let wasEnabled = enabledIDs.contains(id)
        let wasDisabled = disabledIDs.contains(id)

        pluginsByID[id] = plugin
        if let idx = previousManifestIndex {
            registeredManifests[idx] = manifest
        } else {
            registeredManifests.append(manifest)
        }
        manifestPathsByID[id] = targetManifestURL.path
        disabledIDs.remove(id)
        enabledIDs.insert(id)

        do {
            try activatePluginThrowing(plugin)
        } catch {
            if let previousPlugin {
                pluginsByID[id] = previousPlugin
            } else {
                pluginsByID.removeValue(forKey: id)
            }
            if let previousManifest, let idx = previousManifestIndex {
                registeredManifests[idx] = previousManifest
            } else {
                registeredManifests.removeAll { $0.id == id }
            }
            if let previousManifestPath {
                manifestPathsByID[id] = previousManifestPath
            } else {
                manifestPathsByID.removeValue(forKey: id)
            }
            if wasEnabled { enabledIDs.insert(id) } else { enabledIDs.remove(id) }
            if wasDisabled { disabledIDs.insert(id) } else { disabledIDs.remove(id) }
            activeIDs.remove(id)
            activeContextsByID.removeValue(forKey: id)
            pluginErrors.removeValue(forKey: id)
            throw error
        }

        pluginErrors.removeValue(forKey: "external.\(targetDir.lastPathComponent)")
        savePersistedState()
        revision += 1
        return manifest
    }

    private func hasPluginIDCaseInsensitive(_ id: String) -> Bool {
        let lower = id.lowercased()
        return pluginsByID.keys.contains { $0.lowercased() == lower }
            || registeredManifests.contains { $0.id.lowercased() == lower }
    }

    private func availablePluginDirectory(baseSlug: String) -> URL {
        let sanitized = baseSlug.isEmpty ? "plugin" : baseSlug
        var suffix = 1
        while true {
            let candidateName = suffix == 1 ? sanitized : "\(sanitized)-\(suffix)"
            let candidateURL = pluginsDir.appendingPathComponent(candidateName, isDirectory: true)
            if candidateName.lowercased() != "yt-dlp" && !Self.itemOrSymlinkExists(at: candidateURL) {
                return candidateURL
            }
            suffix += 1
        }
    }

    private static func itemOrSymlinkExists(at url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }

    private static func pluginSlug(from raw: String) -> String {
        let folded = raw.folding(
            options: [.diacriticInsensitive, .caseInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
        var result = ""
        var pendingHyphen = false
        for scalar in folded.unicodeScalars {
            if (scalar.value >= 97 && scalar.value <= 122) || (scalar.value >= 48 && scalar.value <= 57) {
                if pendingHyphen && !result.isEmpty {
                    result.append("-")
                }
                result.unicodeScalars.append(scalar)
                pendingHyphen = false
            } else if scalar.value >= 65 && scalar.value <= 90 {
                if pendingHyphen && !result.isEmpty {
                    result.append("-")
                }
                if let lowered = UnicodeScalar(scalar.value + 32) {
                    result.unicodeScalars.append(lowered)
                }
                pendingHyphen = false
            } else {
                pendingHyphen = true
            }
        }
        if result.isEmpty {
            let shortHash = WebChannelDescriptor.deterministicStoreUUID(for: raw)
                .uuidString
                .replacingOccurrences(of: "-", with: "")
                .prefix(8)
                .lowercased()
            return "channel-\(shortHash)"
        }
        return result
    }

    private func manifestNamesCandidate(in dir: URL) -> URL? {
        let manifestURL = dir.appendingPathComponent("plugin.json")
        return FileManager.default.fileExists(atPath: manifestURL.path) ? manifestURL : nil
    }

    private static func makeExternalPlugin(
        manifest: PluginManifest,
        manifestURL: URL,
        pluginDirectoryURL: URL
    ) -> any ScenaPlugin {
        ExternalStdioPlugin(
            manifest: manifest,
            manifestURL: manifestURL,
            pluginDirectoryURL: pluginDirectoryURL
        )
    }

}

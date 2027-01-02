import Foundation
import LibraryPlugin
import PodcastsPlugin
import RatingsCore
import StreamingChannelsPlugin
import TubeWallPlugin
import ScenaDesignSystem
import ScenaEngine
import ScenaPluginSDK

import WebChannelCore

private struct RemovedPluginReport: Codable, Sendable {
    let id: String
    let removed: Bool
}

public struct ChannelSummaryRecord: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let version: String
    public let homeURL: String
    public let category: String
    public let enabled: Bool
    public let pinned: Bool
    public let builtIn: Bool
    public let legacyFallback: Bool
    public let removable: Bool
}

private struct ChannelToggleReport: Codable, Sendable {
    let id: String
    let enabled: Bool
}

public enum ScenaVersion {
    public static let number = "0.3.3"
    public static let build = "13"
    public static let display = "\(ScenaLocalized.appName) \(number) (\(build))"
}

public struct DoctorReport: Codable, Sendable {
    public let app: String
    public let version: String
    public let architecture: String
    public let macOSVersion: String
    public let supportDirectory: String
    public let pluginsDirectory: String
    public let avFoundationAvailable: Bool
    public let libmpv: LibMPVAvailability
    public let registeredPlugins: Int
    public let enabledPlugins: Int
    public let pluginErrors: [String: String]
    public let nowPlayingSupported: Bool
    public let audioDSPSupported: Bool
    public let playbackRateRange: [Double]
    public let volumeBoostMax: Double
    public let screenshotDirectory: String
}

@MainActor
public enum CLIRunner {
    /// Returns an exit code when a headless CLI flag was handled; returns `nil` to launch the GUI.
    public static func runIfRequested(arguments: [String]) -> Int32? {
        let args = Array(arguments.dropFirst())
        let parsedCLI = (try? ScenaCoreBridge.requireShared().dispatch(
            op: "cli.parse_args",
            payload: ["args": args, "stripProgramName": false]
        )) ?? [:]
        let parsedAction = parsedCLI["action"] as? String
        if parsedAction == "version" || args.contains("--version") || args.contains("-v") {
            print(ScenaVersion.display)
            return 0
        }
        if parsedAction == "help" || args.contains("--help") || args.contains("-h") {
            printHelp()
            return 0
        }
        let wantsJSON = (parsedCLI["wantsJson"] as? Bool) ?? args.contains("--json")
        if let subcommandExit = handleSubcommandIfRequested(args: args, wantsJSON: wantsJSON) {
            return subcommandExit
        }
        if let diagnosticsExit = CLIDiagnosticsRunner.handleIfRequested(
            args: args,
            wantsJSON: wantsJSON,
            makeManager: { makeBootstrapPluginManager() },
            architecture: currentArch()
        ) {
            return diagnosticsExit
        }
        if let ratingsExit = CLIRatingsRunner.handleIfRequested(args: args, wantsJSON: wantsJSON) {
            return ratingsExit
        }
        if let addIdx = args.firstIndex(of: "--add-channel") {
            guard addIdx + 2 < args.count else {
                fputs("ERROR: --add-channel requires <name> <https-url>\n", stderr)
                return 2
            }
            let name = args[addIdx + 1]
            let homeURL = args[addIdx + 2]
            guard !name.hasPrefix("--"), !homeURL.hasPrefix("--") else {
                fputs("ERROR: --add-channel requires <name> <https-url>\n", stderr)
                return 2
            }
            let icon = optionValue(after: "--icon", in: args) ?? WebChannelDescriptor.defaultSystemImage
            let hosts = splitCSVOption(optionValue(after: "--hosts", in: args))
            let authHosts = splitCSVOption(optionValue(after: "--auth-hosts", in: args))
            let history = splitCSVOption(optionValue(after: "--history", in: args))
            let summary = optionValue(after: "--summary", in: args)
            let (_, webChannels) = makeBootstrapHost()
            do {
                let channel = try webChannels.catalogStore.addChannel(
                    name: name,
                    homeURL: homeURL,
                    systemImage: icon,
                    allowedHosts: hosts,
                    authHosts: authHosts,
                    historyPatterns: history,
                    summary: summary
                )
                if wantsJSON {
                    printJSON(makeChannelRecord(channel, store: webChannels.catalogStore))
                } else {
                    print("Added \(channel.name) (\(channel.id))")
                }
                return 0
            } catch {
                fputs("ERROR: \(error.localizedDescription)\n", stderr)
                return 1
            }
        }
        if let importIdx = args.firstIndex(of: "--import-plugin") {
            guard importIdx + 1 < args.count, !args[importIdx + 1].hasPrefix("--") else {
                fputs("ERROR: --import-plugin requires <path>\n", stderr)
                return 2
            }
            let sourceURL = URL(fileURLWithPath: args[importIdx + 1])
            let (manager, webChannels) = makeBootstrapHost()
            do {
                if WebChannelCatalogStore.isWebChannelManifestURL(sourceURL) {
                    let channel = try webChannels.catalogStore.importChannel(from: sourceURL)
                    if wantsJSON {
                        printJSON(makeChannelRecord(channel, store: webChannels.catalogStore))
                    } else {
                        print("Imported web channel \(channel.name) (\(channel.id)) into Channels/")
                    }
                    return 0
                }
                let manifest = try manager.importExternalPlugin(from: sourceURL)
                webChannels.catalogStore.reservedPluginIDs = WebChannelCatalogStore.defaultReservedPluginIDs
                    .union(manager.registeredManifests.map(\.id))
                if wantsJSON {
                    if let record = manager.pluginSummaryRecords().first(where: { $0.id == manifest.id }) {
                        printJSON(record)
                    } else {
                        printJSON(manifest)
                    }
                } else {
                    print("Imported \(manifest.name) (\(manifest.id))")
                }
                return 0
            } catch {
                fputs("ERROR: \(error.localizedDescription)\n", stderr)
                return 1
            }
        }
        if let removeIdx = args.firstIndex(of: "--remove-plugin") {
            guard removeIdx + 1 < args.count, !args[removeIdx + 1].hasPrefix("--") else {
                fputs("ERROR: --remove-plugin requires <id>\n", stderr)
                return 2
            }
            let id = args[removeIdx + 1]
            let (manager, webChannels) = makeBootstrapHost()
            do {
                if manager.plugin(id: id) != nil {
                    try manager.removeExternalPlugin(id: id)
                } else if webChannels.catalogStore.channel(id: id) != nil {
                    try webChannels.removeChannel(id: id)
                } else {
                    try manager.removeExternalPlugin(id: id)
                }
                if wantsJSON {
                    printJSON(RemovedPluginReport(id: id, removed: true))
                } else {
                    print("Removed \(id)")
                }
                return 0
            } catch {
                fputs("ERROR: \(error.localizedDescription)\n", stderr)
                return 1
            }
        }
        if args.contains("--audio-devices") {
            let devices = CoreAudioOutputDeviceLister().outputDevices()
            if wantsJSON {
                printJSON(devices)
            } else if devices.isEmpty {
                print("No audio output devices found.")
            } else {
                for dev in devices {
                    let marker = dev.isDefault ? " [default]" : ""
                    print("\(dev.name) (\(dev.transport.rawValue))\(marker) — \(dev.uid)")
                }
            }
            return 0
        }
        if args.contains("--podcasts-list") {
            let store = PodcastStore(
                storageDirectory: PodcastStore.defaultDirectory(appSupportDir: PluginManager.defaultAppSupportDirectory())
            )
            if let recoveryWarning = store.lastError {
                fputs("WARNING: \(recoveryWarning)\n", stderr)
            }
            if let fixtureIdx = args.firstIndex(of: "--podcast-fixture"), fixtureIdx + 1 < args.count {
                let fixtureURL = URL(fileURLWithPath: args[fixtureIdx + 1])
                do {
                    _ = try store.previewFixtureFeed(from: fixtureURL)
                } catch {
                    fputs("ERROR: \(error.localizedDescription)\n", stderr)
                    return 1
                }
            }
            let records = store.summaryRecords()
            if wantsJSON {
                printJSON(records)
            } else if records.isEmpty {
                print("No podcasts subscribed.")
            } else {
                for r in records {
                    print("\(r.title) — \(r.episodeCount) episodes (\(r.unplayedCount) unplayed) [\(r.feedURL)]")
                }
            }
            return 0
        }
        if let subIdx = args.firstIndex(of: "--subscribe-podcast") {
            guard subIdx + 1 < args.count, !args[subIdx + 1].hasPrefix("--") else {
                fputs("ERROR: --subscribe-podcast requires <https-rss-url>\n", stderr)
                return 2
            }
            let rawURL = args[subIdx + 1]
            guard let url = PodcastFeedParser.validatedHTTPSURL(rawURL) else {
                fputs("ERROR: \(PodcastFeedError.insecureScheme(rawURL).localizedDescription)\n", stderr)
                return 1
            }
            let data: Data
            do {
                data = try PodcastHTTPClient.fetchDataBlocking(from: url, maxBytes: PodcastFeedParser.maxFeedBytes)
            } catch {
                fputs("ERROR: \(error.localizedDescription) fetching \(url.absoluteString)\n", stderr)
                return 1
            }
            let store = PodcastStore(
                storageDirectory: PodcastStore.defaultDirectory(appSupportDir: PluginManager.defaultAppSupportDirectory())
            )
            do {
                let parsed = try PodcastFeedParser.parse(data: data, feedURL: url.absoluteString)
                _ = try store.addAndRefreshParsedShow(parsed)
                if wantsJSON {
                    printJSON(PodcastSummaryRecord(
                        id: parsed.id,
                        title: parsed.title,
                        author: parsed.author,
                        feedURL: parsed.feedURL,
                        episodeCount: parsed.episodes.count,
                        unplayedCount: parsed.unplayedCount
                    ))
                } else {
                    print("Subscribed to \(parsed.title) (\(parsed.episodes.count) episodes)")
                }
                return 0
            } catch {
                fputs("ERROR: \(error.localizedDescription)\n", stderr)
                return 1
            }
        }
        if let opmlIdx = args.firstIndex(of: "--import-opml") {
            guard opmlIdx + 1 < args.count, !args[opmlIdx + 1].hasPrefix("--") else {
                fputs("ERROR: --import-opml requires <path>\n", stderr)
                return 2
            }
            let fileURL = URL(fileURLWithPath: args[opmlIdx + 1])
            let store = PodcastStore(
                storageDirectory: PodcastStore.defaultDirectory(appSupportDir: PluginManager.defaultAppSupportDirectory())
            )
            do {
                let count = try store.importOPML(from: fileURL)
                if wantsJSON {
                    struct OPMLImportReport: Codable, Sendable {
                        let imported: Int
                        let totalShows: Int
                    }
                    printJSON(OPMLImportReport(imported: count, totalShows: store.shows.count))
                } else {
                    print("Imported \(count) podcast subscription(s) (total \(store.shows.count)).")
                }
                return 0
            } catch {
                fputs("ERROR: \(error.localizedDescription)\n", stderr)
                return 1
            }
        }
        if args.contains("--plugins") {
            let manager = makeBootstrapPluginManager()
            let records = manager.pluginSummaryRecords()
            if wantsJSON {
                printJSON(records)
            } else {
                for r in records {
                    let state = r.enabled ? "enabled" : "disabled"
                    let caps = r.capabilities.map(\.rawValue).joined(separator: ",")
                    print("[\(state)] \(r.id) v\(r.version) (\(r.kind.rawValue)) caps=[\(caps)] — \(r.name)")
                    if let err = r.error {
                        print("  error: \(err)")
                    }
                }
            }
            return 0
        }
        if args.contains("--icon-presence-check") {
            let renderer = ScenaIconRenderer(resourcesURL: resolvedIconResourcesURL(from: args))
            let diag = renderer.diagnostics()
            if wantsJSON {
                printJSON(diag)
            } else {
                print("Icon Presence: \(diag.valid ? "PASS" : "FAIL")")
                print("Sprite Strip: \(diag.spriteStripPath ?? "missing") (\(diag.spriteStripWidth)x\(diag.spriteStripHeight), \(diag.slicedFrameCount)/\(diag.expectedFrameCount) frames)")
                print("Dock Tile: \(diag.dockFrameCount) frames (\(diag.dockPixelWidth)x\(diag.dockPixelHeight)px, idleMatchesFrame0=\(diag.dockIdleMatchesFrameZero))")
                print("Tray Icon: \(diag.trayFrameCount) frames (\(diag.trayPixelWidth)x\(diag.trayPixelHeight)px, isTemplate=\(diag.trayIsTemplate), idleMatchesFrame0=\(diag.trayIdleMatchesFrameZero))")
                print("System Gates: reduceMotion=\(diag.reduceMotionActive) lowPowerMode=\(diag.lowPowerModeActive) wouldAnimateWhenPlaying=\(diag.wouldAnimateWhenPlaying)")
            }
            return diag.valid ? 0 : 1
        }
        if let dumpIdx = args.firstIndex(of: "--dump-icon-frames") {
            guard dumpIdx + 1 < args.count else {
                fputs("ERROR: --dump-icon-frames requires an output directory\n", stderr)
                return 2
            }
            let outDir = URL(fileURLWithPath: args[dumpIdx + 1], isDirectory: true)
            let renderer = ScenaIconRenderer(resourcesURL: resolvedIconResourcesURL(from: args))
            do {
                let files = try renderer.exportPreviewFrames(to: outDir)
                if wantsJSON {
                    printJSON(files.map(\.path))
                } else {
                    for url in files {
                        print(url.path)
                    }
                }
                return 0
            } catch {
                fputs("ERROR: Failed to export icon frames: \(error.localizedDescription)\n", stderr)
                return 1
            }
        }
        if let scanIdx = args.firstIndex(of: "--library-scan") {
            guard scanIdx + 1 < args.count, !args[scanIdx + 1].hasPrefix("--") else {
                fputs("ERROR: --library-scan requires <dir>\n", stderr)
                return 2
            }
            let dirURL = URL(fileURLWithPath: args[scanIdx + 1], isDirectory: true)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDir), isDir.boolValue else {
                fputs("ERROR: --library-scan directory not found: \(dirURL.path)\n", stderr)
                return 1
            }
            let entries = LibraryStore.scanCLI(directory: dirURL)
            if wantsJSON {
                printJSON(entries)
            } else if entries.isEmpty {
                print("No supported media files found in \(dirURL.path).")
            } else {
                for entry in entries {
                    let ep = entry.episode.map { String(format: " S%02dE%02d", entry.season ?? 1, $0) } ?? ""
                    let yr = entry.year.map { " (\($0))" } ?? ""
                    print("[\(entry.kind.rawValue)] \(entry.title)\(yr)\(ep) — \(entry.fileName)")
                }
            }
            return 0
        }
        if parsedAction == "doctor" || args.contains("--doctor") {
            let manager = makeBootstrapPluginManager()
            let records = manager.pluginSummaryRecords()
            let mpv = LibMPVLoader.probe()
            let osVer = ProcessInfo.processInfo.operatingSystemVersion
            let osVersionText = "\(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"
            let arch = currentArch()
            let coreBridge = try? ScenaCoreBridge.requireShared()
            let report = DoctorReport(
                app: "scena",
                version: ScenaVersion.number,
                architecture: arch,
                macOSVersion: osVersionText,
                supportDirectory: manager.appSupportDir.path,
                pluginsDirectory: manager.pluginsDir.path,
                avFoundationAvailable: true,
                libmpv: mpv,
                registeredPlugins: records.count,
                enabledPlugins: records.filter(\.enabled).count,
                pluginErrors: manager.pluginErrors,
                nowPlayingSupported: true,
                audioDSPSupported: true,
                playbackRateRange: [PlaybackRatePreset.minRate, PlaybackRatePreset.maxRate],
                volumeBoostMax: AudioDSPSettings.maxVolume,
                screenshotDirectory: FrameScreenshotExporter.defaultOutputDirectory().path
            )
            if wantsJSON {
                if let coreBridge,
                   let envelope = try? coreBridge.dispatch(
                    op: "cli.doctor_report",
                    payload: [
                        "platform": "macos",
                        "app": "scena",
                        "version": ScenaVersion.number,
                        "architecture": arch,
                        "osVersion": osVersionText,
                        "coreOk": true,
                        "coreAbiVersion": Int(ScenaCoreBridge.expectedAbiVersion),
                        "corePath": coreBridge.libraryPath,
                        "supportDirectory": manager.appSupportDir.path,
                        "pluginsDirectory": manager.pluginsDir.path,
                        "registeredPlugins": records.count,
                        "enabledPlugins": records.filter(\.enabled).count,
                        "pluginErrors": manager.pluginErrors,
                        "playbackBackend": [
                            "avFoundationAvailable": true,
                            "libmpvAvailable": mpv.available,
                            "libmpvClientAPIVersion": mpv.clientAPIVersion ?? "",
                            "libmpvPath": mpv.loadedPath ?? ""
                        ],
                        "extras": [
                            "nowPlayingSupported": true,
                            "audioDSPSupported": true,
                            "playbackRateRange": [PlaybackRatePreset.minRate, PlaybackRatePreset.maxRate],
                            "volumeBoostMax": AudioDSPSettings.maxVolume,
                            "screenshotDirectory": FrameScreenshotExporter.defaultOutputDirectory().path
                        ]
                    ]
                   ),
                   let data = try? JSONSerialization.data(withJSONObject: envelope, options: [.prettyPrinted, .sortedKeys]),
                   let str = String(data: data, encoding: .utf8) {
                    print(str)
                } else {
                    printJSON(report)
                }
            } else {
                print("\(ScenaVersion.display) [\(report.architecture), macOS \(report.macOSVersion)]")
                print("AVFoundation: available")
                print("libmpv: \(mpv.available ? "available (\(mpv.clientAPIVersion ?? "?") at \(mpv.loadedPath ?? ""))" : "unavailable")")
                print("Plugins: \(report.enabledPlugins)/\(report.registeredPlugins) enabled")
                print("Support Dir: \(report.supportDirectory)")
                print("Plugins Dir: \(report.pluginsDirectory)")
            }
            return 0
        }
        return nil
    }

    private static func optionValue(after flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else {
            return nil
        }
        let value = args[idx + 1]
        return value.hasPrefix("--") ? nil : value
    }

    private static func splitCSVOption(_ raw: String?) -> [String] {
        guard let raw else { return [] }
        return raw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func resolvedIconResourcesURL(from args: [String]) -> URL? {
        if let idx = args.firstIndex(of: "--resources-dir"), idx + 1 < args.count {
            return URL(fileURLWithPath: args[idx + 1], isDirectory: true)
        }
        return ScenaIconRenderer.defaultResourcesURL()
    }

    private static func makeBootstrapHost() -> (PluginManager, WebChannelsPlugin) {
        let manager = PluginManager()
        manager.ensureDirectories()
        let webChannels = WebChannelsPlugin(appSupportDir: manager.appSupportDir)
        webChannels.catalogStore.ensureDirectories()
        manager.register(LibraryPlugin())
        manager.register(PodcastsPlugin(storageDirectory: PodcastStore.defaultDirectory(appSupportDir: manager.appSupportDir)))
        manager.register(TubeWallPlugin())
        manager.register(webChannels)
        manager.discoverExternalPlugins()
        webChannels.catalogStore.reservedPluginIDs = WebChannelCatalogStore.defaultReservedPluginIDs
            .union(manager.registeredManifests.map(\.id))
        webChannels.reloadChannels()
        return (manager, webChannels)
    }

    private static func makeBootstrapPluginManager() -> PluginManager {
        makeBootstrapHost().0
    }

    private static func makeChannelRecord(_ ch: DiscoveredWebChannel, store: WebChannelCatalogStore) -> ChannelSummaryRecord {
        ChannelSummaryRecord(
            id: ch.id,
            name: ch.name,
            version: ch.version,
            homeURL: ch.descriptor.homeURL,
            category: ch.descriptor.resolvedCategory.rawValue,
            enabled: store.isChannelEnabled(ch.id),
            pinned: store.isChannelPinned(ch.id),
            builtIn: ch.isBuiltIn,
            legacyFallback: ch.isLegacyPluginsFallback,
            removable: store.isRemovableChannel(ch.id)
        )
    }

    private static func handleSubcommandIfRequested(args: [String], wantsJSON: Bool) -> Int32? {
        guard let first = args.first else { return nil }
        let positional = args.dropFirst().filter { $0 != "--json" }
        let sub = positional.first ?? "list"

        if first == "plugin" {
            let (manager, webChannels) = makeBootstrapHost()
            switch sub {
            case "list":
                return emitPluginList(manager: manager, wantsJSON: wantsJSON)
            case "enable", "disable":
                let enable = (sub == "enable")
                guard positional.count >= 2 else {
                    fputs("ERROR: scena plugin \(sub) requires <id>\n", stderr)
                    return 2
                }
                let id = positional[positional.index(after: positional.startIndex)]
                if manager.plugin(id: id) != nil {
                    manager.setPluginEnabled(id, enabled: enable)
                    if enable && !manager.isEnabled(id) {
                        let reason = manager.pluginErrors[id] ?? "Failed to enable plugin '\(id)'."
                        fputs("ERROR: \(reason)\n", stderr)
                        return 1
                    }
                    if wantsJSON {
                        printJSON(ChannelToggleReport(id: id, enabled: enable))
                    } else {
                        print("\(enable ? "Enabled" : "Disabled") plugin \(id)")
                    }
                    return 0
                }
                if webChannels.catalogStore.channel(id: id) != nil {
                    if !wantsJSON {
                        fputs("NOTE: 'scena plugin \(sub) \(id)' is deprecated; use 'scena channel \(sub) \(id)'.\n", stderr)
                    }
                    return setChannelEnabledCLI(id: id, enabled: enable, webChannels: webChannels, wantsJSON: wantsJSON)
                }
                fputs("ERROR: Unknown plugin or channel '\(id)'.\n", stderr)
                return 1
            default:
                fputs("ERROR: Usage: scena plugin [list|enable <id>|disable <id>] [--json]\n", stderr)
                return 2
            }
        }

        if first == "channel" {
            let (_, webChannels) = makeBootstrapHost()
            let store = webChannels.catalogStore
            switch sub {
            case "list":
                let records = store.orderedChannels.map { makeChannelRecord($0, store: store) }
                if wantsJSON {
                    printJSON(records)
                } else {
                    for r in records {
                        let state = r.enabled ? "enabled" : "disabled"
                        let pin = r.pinned ? " [pinned]" : ""
                        let origin = r.builtIn ? "built-in" : (r.legacyFallback ? "legacy-plugins" : "channels")
                        print("[\(state)]\(pin) \(r.id) v\(r.version) (\(origin), \(r.category)) — \(r.name) [\(r.homeURL)]")
                    }
                }
                return 0
            case "enable", "disable":
                let enable = (sub == "enable")
                guard positional.count >= 2 else {
                    fputs("ERROR: scena channel \(sub) requires <id>\n", stderr)
                    return 2
                }
                let id = positional[positional.index(after: positional.startIndex)]
                return setChannelEnabledCLI(id: id, enabled: enable, webChannels: webChannels, wantsJSON: wantsJSON)
            case "import":
                guard positional.count >= 2 else {
                    fputs("ERROR: scena channel import requires <path>\n", stderr)
                    return 2
                }
                let path = positional[positional.index(after: positional.startIndex)]
                do {
                    let ch = try store.importChannel(from: URL(fileURLWithPath: path))
                    if wantsJSON {
                        printJSON(makeChannelRecord(ch, store: store))
                    } else {
                        print("Imported \(ch.name) (\(ch.id))")
                    }
                    return 0
                } catch {
                    fputs("ERROR: \(error.localizedDescription)\n", stderr)
                    return 1
                }
            case "remove":
                guard positional.count >= 2 else {
                    fputs("ERROR: scena channel remove requires <id>\n", stderr)
                    return 2
                }
                let id = positional[positional.index(after: positional.startIndex)]
                do {
                    try webChannels.removeChannel(id: id)
                    if wantsJSON {
                        printJSON(RemovedPluginReport(id: id, removed: true))
                    } else {
                        print("Removed \(id)")
                    }
                    return 0
                } catch {
                    fputs("ERROR: \(error.localizedDescription)\n", stderr)
                    return 1
                }
            default:
                fputs("ERROR: Usage: scena channel [list|enable <id>|disable <id>|import <path>|remove <id>] [--json]\n", stderr)
                return 2
            }
        }

        return nil
    }

    private static func emitPluginList(manager: PluginManager, wantsJSON: Bool) -> Int32 {
        let records = manager.pluginSummaryRecords()
        if wantsJSON {
            printJSON(records)
        } else {
            for r in records {
                let state = r.enabled ? "enabled" : "disabled"
                let caps = r.capabilities.map(\.rawValue).joined(separator: ",")
                print("[\(state)] \(r.id) v\(r.version) (\(r.kind.rawValue)) caps=[\(caps)] — \(r.name)")
                if let err = r.error {
                    print("  error: \(err)")
                }
            }
        }
        return 0
    }

    private static func setChannelEnabledCLI(
        id: String,
        enabled: Bool,
        webChannels: WebChannelsPlugin,
        wantsJSON: Bool
    ) -> Int32 {
        guard let ch = webChannels.catalogStore.channel(id: id) else {
            fputs("ERROR: Channel '\(id)' not found.\n", stderr)
            return 1
        }
        do {
            try webChannels.setChannelEnabledThrowing(ch.id, enabled: enabled)
        } catch {
            fputs("ERROR: \(error.localizedDescription)\n", stderr)
            return 1
        }
        if wantsJSON {
            printJSON(ChannelToggleReport(id: ch.id, enabled: enabled))
        } else {
            print("\(enabled ? "Enabled" : "Disabled") channel \(ch.id)")
        }
        return 0
    }

    private static func currentArch() -> String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    private static func printJSON<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(value), let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    }

    private static func printHelp() {
        print("""
        \(ScenaVersion.display)
        Usage: scena [options] [file-or-folder-or-url]

        Options:
          --version                 Print version and exit
          --help                    Print this help text and exit
          --plugins [--json]        List discovered capability plugins and state
          plugin [list|enable|disable] [--json]
                                    Manage capability plugins (forwards channel IDs to 'channel')
          channel [list|enable|disable|import|remove] [--json]
                                    Manage built-in and user web channels
          --add-channel <name> <https-url> [--icon <symbol>] [--hosts <csv>] [--auth-hosts <csv>] [--history <csv>] [--json]
                                    Add and enable an external web channel
          --import-plugin <path> [--json]
                                    Import an external plugin folder or plugin.json (redirects web channels to Channels/)
          --remove-plugin <id> [--json]
                                    Remove an external plugin or user web channel safely
          --doctor [--json]         Print playback backend & plugin diagnostics
          diagnostics export [--out <path>] [--json]
                                    Export redacted diagnostics bundle with companion tool health
          --library-scan <dir> [--json]
                                    Scan media filenames, .nfo metadata, and sidecars headlessly
          --ratings <title> [--year <y>] [--type movie|tv] [--imdb-id <tt...>] [--json]
                                    Resolve IMDb + Douban ratings and validated browser search links
          --refresh-imdb-ratings [--force] [--json]
                                    Download/refresh the local IMDb ratings SQLite index
          --audio-devices [--json]  List available CoreAudio output devices
          --icon-presence-check     Validate rolling Dock & tray icon assets [--json]
          --dump-icon-frames <dir>  Export rendered Dock squircle, tray, and sheet PNGs
          --resources-dir <dir>     Override bundle Resources directory for icon checks
          --add-folder <dir>        Add a folder source to LibraryPlugin on launch
          --open-library            Start in the Library view
          --recently-watched        Start in the unified Recently Watched view
          --add-hidden-folder <dir> Hide a folder from Recently Watched and purge its entries
          --open-url-sheet          Open the Open URL sheet on launch
          --show-inspector          Open the right-side Inspector on launch
          --inspector-tab <id>      Select inspector tab ("tracks", plugin ID, or pane title)
          --open-settings <tab>     Open Settings ("general", "playback", "channels", "plugins", "videowall", or plugin tab)
          --settings-tab <tab>      Alias for --open-settings (order-independent)
          --appearance <mode>       Override appearance (dark, system, light)
          --language <code|system>  Override interface language (system, en, zh-Hans)
          --tubewall                Open directly into the TubeWall stage
          --tubewall-layout <mode>  Set TubeWall layout (grid, stageRail, dualHero, spotlight)
          --tubewall-director <m>   Set Director mode (off, smartHeat, randomCruise)
          --tubewall-source <src>   Set TubeWall source (library, favorites, bestMoments)
          --netflix                 Open directly into the Netflix streaming channel
          --primevideo              Open directly into the Prime Video streaming channel
          --primevideo-region <id>  Select Prime Video region preset (global, us, jp, uk, de)
          --channel <id-or-name>    Open directly into an enabled streaming web channel plugin
          --disable-plugin <id>     Disable a plugin live on launch
          --enable-plugin <id>      Enable a plugin live on launch
          --podcasts                Open directly into the Podcasts stage
          --podcasts-list [--json]  List subscribed podcasts and counts
          --subscribe-podcast <url> Subscribe to an HTTPS RSS podcast feed [--json]
          --import-opml <path>      Import OPML 2.0 podcast subscriptions [--json]
          --podcast-fixture <path>  Load local RSS fixture file for offline preview/testing
          --open-tray-popover       Open TrayPopoverView preview window on launch
        """)
    }
}

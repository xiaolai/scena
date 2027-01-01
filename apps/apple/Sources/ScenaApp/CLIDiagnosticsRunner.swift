import Foundation
import os
import RatingsCore
import ScenaDesignSystem
import ScenaEngine
import ScenaPluginSDK

public let scenaAppLogger = Logger(subsystem: "com.scenaplayer.app", category: "app")

public struct CompanionToolStatus: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let available: Bool
    public let version: String?
    public let detail: String?

    public init(id: String, available: Bool, version: String? = nil, detail: String? = nil) {
        self.id = id
        self.available = available
        self.version = version
        self.detail = detail
    }
}

public struct DiagnosticsBundle: Codable, Sendable {
    public let generatedAtISO: String
    public let app: String
    public let version: String
    public let build: String
    public let architecture: String
    public let macOSVersion: String
    public let coreABI: UInt32
    public let coreAvailable: Bool
    public let coreLibraryPath: String?
    public let supportDirectory: String
    public let pluginsDirectory: String
    public let registeredPlugins: Int
    public let enabledPlugins: Int
    public let pluginErrors: [String: String]
    public let companionTools: [CompanionToolStatus]
    public let logSubsystem: String
}

public enum CompanionToolsHealth {
    public static func probeAll(supportDirectory: URL) -> [CompanionToolStatus] {
        let fm = FileManager.default
        let mpv = LibMPVLoader.probe()
        let ffmpegPath = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first(where: { fm.isExecutableFile(atPath: $0) })
        let ytdlpPath = ["/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp"].first(where: { fm.isExecutableFile(atPath: $0) })
        let imdbPath = supportDirectory
            .appendingPathComponent("ratings", isDirectory: true)
            .appendingPathComponent(IMDbRatingsDatabase.fileName)
            .path
        let imdbFallbackPath = supportDirectory
            .appendingPathComponent(IMDbRatingsDatabase.fileName)
            .path
        let imdbPresent = fm.fileExists(atPath: imdbPath) || fm.fileExists(atPath: imdbFallbackPath)

        return [
            CompanionToolStatus(
                id: "libmpv",
                available: mpv.available,
                version: mpv.clientAPIVersion,
                detail: mpv.loadedPath.map(redactPath) ?? redactPath(mpv.reason)
            ),
            CompanionToolStatus(
                id: "ffmpeg",
                available: ffmpegPath != nil,
                version: nil,
                detail: ffmpegPath.map(redactPath)
            ),
            CompanionToolStatus(
                id: "yt-dlp",
                available: ytdlpPath != nil,
                version: nil,
                detail: ytdlpPath.map(redactPath)
            ),
            CompanionToolStatus(
                id: "imdb",
                available: imdbPresent,
                version: nil,
                detail: imdbPresent ? IMDbRatingsDatabase.fileName : nil
            )
        ]
    }

    public static func redactPath(_ raw: String) -> String {
        let home = NSHomeDirectory()
        var out = raw
        if !home.isEmpty {
            out = out.replacingOccurrences(of: home, with: "~")
        }
        // Scrub potential user home prefixes even when running under alternate home env.
        if let regex = try? NSRegularExpression(pattern: #"/Users/[^/\s"'():;]+"#) {
            out = regex.stringByReplacingMatches(
                in: out,
                range: NSRange(out.startIndex..., in: out),
                withTemplate: "~"
            )
        }
        return out
    }
}

@MainActor
public enum CLIDiagnosticsRunner {
    public static func handleIfRequested(
        args: [String],
        wantsJSON: Bool,
        makeManager: () -> PluginManager,
        architecture: String
    ) -> Int32? {
        guard args.first == "diagnostics" else { return nil }
        let rest = Array(args.dropFirst())
        guard rest.first == "export" else {
            fputs("ERROR: Usage: scena diagnostics export [--out <path>] [--json]\n", stderr)
            return 2
        }

        var outputPath: String?
        var idx = 1
        while idx < rest.count {
            if rest[idx] == "--out" {
                guard idx + 1 < rest.count, !rest[idx + 1].hasPrefix("--") else {
                    fputs("ERROR: --out requires a file path\n", stderr)
                    return 2
                }
                outputPath = rest[idx + 1]
                idx += 2
            } else {
                idx += 1
            }
        }

        let manager = makeManager()
        let bundle = buildBundle(manager: manager, architecture: architecture)
        scenaAppLogger.info("Exporting redacted diagnostics bundle (coreAvailable=\(bundle.coreAvailable), tools=\(bundle.companionTools.count))")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(bundle),
              let jsonText = String(data: data, encoding: .utf8) else {
            fputs("ERROR: Failed to encode diagnostics bundle.\n", stderr)
            return 1
        }

        if let outputPath {
            let outURL = URL(fileURLWithPath: outputPath)
            do {
                try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: outURL, options: .atomic)
                if wantsJSON {
                    struct ExportResult: Codable {
                        let exported: Bool
                        let path: String
                        let byteCount: Int
                    }
                    if let resData = try? encoder.encode(ExportResult(exported: true, path: outURL.path, byteCount: data.count)),
                       let resText = String(data: resData, encoding: .utf8) {
                        print(resText)
                    }
                } else {
                    print("Exported diagnostics bundle to \(outURL.path) (\(data.count) bytes)")
                }
                return 0
            } catch {
                scenaAppLogger.error("Failed to write diagnostics bundle: \(error.localizedDescription, privacy: .public)")
                fputs("ERROR: \(error.localizedDescription)\n", stderr)
                return 1
            }
        }

        print(jsonText)
        return 0
    }

    public static func buildBundle(manager: PluginManager, architecture: String) -> DiagnosticsBundle {
        let records = manager.pluginSummaryRecords()
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let osText = "\(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"
        let coreBridge = ScenaCoreBridge.shared
        let redactedErrors = Dictionary(uniqueKeysWithValues: manager.pluginErrors.map {
            ($0.key, CompanionToolsHealth.redactPath($0.value))
        })
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        return DiagnosticsBundle(
            generatedAtISO: formatter.string(from: Date()),
            app: "scena",
            version: ScenaVersion.number,
            build: ScenaVersion.build,
            architecture: architecture,
            macOSVersion: osText,
            coreABI: ScenaCoreBridge.expectedAbiVersion,
            coreAvailable: coreBridge != nil,
            coreLibraryPath: coreBridge.map { CompanionToolsHealth.redactPath($0.libraryPath) },
            supportDirectory: CompanionToolsHealth.redactPath(manager.appSupportDir.path),
            pluginsDirectory: CompanionToolsHealth.redactPath(manager.pluginsDir.path),
            registeredPlugins: records.count,
            enabledPlugins: records.filter(\.enabled).count,
            pluginErrors: redactedErrors,
            companionTools: CompanionToolsHealth.probeAll(supportDirectory: manager.appSupportDir),
            logSubsystem: "com.scenaplayer.app"
        )
    }
}

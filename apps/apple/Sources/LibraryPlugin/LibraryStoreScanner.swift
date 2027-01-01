import AVFoundation
import AppKit
import Darwin
import Foundation
import ImageIO
import os
import RatingsCore
import ScenaEngine

extension LibraryStore {
    struct DurationCacheKey: Hashable, Sendable, Codable {
        let path: String
        let fileSize: Int64
        let modifiedAt: Date
    }

    private struct DurationCacheEntry: Codable, Sendable {
        let key: DurationCacheKey
        let duration: Double
    }

    private struct DurationCacheState: Sendable {
        var fileURL: URL?
        var entries: [DurationCacheKey: Double] = [:]
        var loaded: Bool = false
    }

    struct ScannedFileCandidate: Sendable {
        let url: URL
        let folderURL: URL
        let ext: String
        let fileSize: Int64
        let modifiedAt: Date
    }

    nonisolated private static let durationCache = OSAllocatedUnfairLock<DurationCacheState>(initialState: DurationCacheState())
    nonisolated private static let maxDurationCacheEntries = 1024
    nonisolated public static let durationCacheFileName = "library-duration-cache.json"

    nonisolated public static func configureDurationCache(supportDirectory: URL) {
        let targetURL = supportDirectory.appendingPathComponent(durationCacheFileName)
        let shouldLoad = durationCache.withLock { state -> Bool in
            if state.fileURL == targetURL && state.loaded {
                return false
            }
            state.fileURL = targetURL
            state.loaded = true
            return true
        }
        guard shouldLoad else { return }
        guard let data = try? Data(contentsOf: targetURL),
              let decoded = try? JSONDecoder().decode([DurationCacheEntry].self, from: data) else {
            return
        }
        durationCache.withLock { state in
            guard state.fileURL == targetURL else { return }
            state.entries.removeAll(keepingCapacity: true)
            for entry in decoded.prefix(maxDurationCacheEntries) where entry.duration.isFinite && entry.duration >= 0 {
                state.entries[entry.key] = entry.duration
            }
        }
    }

    nonisolated static func cachedDuration(for key: DurationCacheKey) -> Double? {
        durationCache.withLock { $0.entries[key] }
    }

    nonisolated public static func persistDurationCache() {
        let snapshot: (url: URL, entries: [DurationCacheEntry])? = durationCache.withLock { state in
            guard let url = state.fileURL else { return nil }
            let rows = state.entries.map { DurationCacheEntry(key: $0.key, duration: $0.value) }
            return (url, rows)
        }
        guard let snapshot,
              let data = try? JSONEncoder().encode(snapshot.entries) else {
            return
        }
        try? FileManager.default.createDirectory(at: snapshot.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: snapshot.url, options: .atomic)
    }

    public static func estimatedImageByteCost(_ image: NSImage) -> Int {
        if let rep = image.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return rep.pixelsWide * rep.pixelsHigh * 4
        }
        return max(1, Int(image.size.width * image.size.height * 4))
    }

    /// Phase 1: enumerate candidate file URLs and skipped unsupported video counts via Rust core `library.scan_folder`.
    nonisolated static func enumerateMediaCandidatesWithUnsupported(
        in folders: [URL]
    ) -> (candidates: [ScannedFileCandidate], unsupportedByFolder: [String: Int]) {
        var found: [ScannedFileCandidate] = []
        var unsupportedByFolder: [String: Int] = [:]
        let bridge = try? ScenaCoreBridge.requireShared()

        for folder in folders {
            let originalRoot = folder.standardizedFileURL
            let realRootStr: String = {
                if let cPtr = realpath(originalRoot.path, nil) {
                    defer { free(cPtr) }
                    return String(cString: cPtr)
                }
                return originalRoot.resolvingSymlinksInPath().standardizedFileURL.path
            }()
            guard let bridge,
                  let res = try? bridge.dispatch(
                    op: "library.scan_folder",
                    payload: [
                        "folderPath": originalRoot.path,
                        "hiddenFolders": [],
                        "maxDepth": 16
                    ]
                  ),
                  let rawItems = res["items"] as? [[String: Any]] else {
                continue
            }
            let reportedRoot = (res["folderPath"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? realRootStr
            let rootPrefix = reportedRoot.hasSuffix("/") ? reportedRoot : reportedRoot + "/"
            if let unsupported = (res["unsupportedVideoCount"] as? NSNumber)?.intValue, unsupported > 0 {
                unsupportedByFolder[originalRoot.path, default: 0] += unsupported
            }
            for row in rawItems {
                guard let path = row["path"] as? String else { continue }
                let resolvedPath: String = {
                    if let cPtr = realpath(path, nil) {
                        defer { free(cPtr) }
                        return String(cString: cPtr)
                    }
                    return path
                }()
                guard resolvedPath.hasPrefix(rootPrefix) else { continue }
                let ext = ((row["extension"] as? String) ?? URL(fileURLWithPath: resolvedPath).pathExtension).lowercased()
                guard supportedExtensions.contains(ext) else { continue }
                let relative = String(resolvedPath.dropFirst(rootPrefix.count))
                let dirParts = relative.split(separator: "/").dropLast().map(String.init)
                // Skip package bundle contents (e.g. .app).
                var cursor = URL(fileURLWithPath: reportedRoot, isDirectory: true)
                var insidePackage = false
                for part in dirParts {
                    cursor.appendPathComponent(part, isDirectory: true)
                    if (try? cursor.resourceValues(forKeys: [.isPackageKey]).isPackage) == true {
                        insidePackage = true
                        break
                    }
                }
                if insidePackage { continue }
                let fileURL = originalRoot.appendingPathComponent(relative).standardizedFileURL
                let sizeBytes = (row["sizeBytes"] as? NSNumber)?.int64Value ?? 0
                let modifiedEpoch = (row["modifiedEpoch"] as? NSNumber)?.doubleValue ?? 0
                found.append(
                    ScannedFileCandidate(
                        url: fileURL,
                        folderURL: originalRoot,
                        ext: ext,
                        fileSize: sizeBytes,
                        modifiedAt: modifiedEpoch > 0 ? Date(timeIntervalSince1970: modifiedEpoch) : .distantPast
                    )
                )
            }
        }
        return (found, unsupportedByFolder)
    }

    nonisolated static func enumerateMediaCandidates(in folders: [URL]) -> [ScannedFileCandidate] {
        enumerateMediaCandidatesWithUnsupported(in: folders).candidates
    }

    /// Phase 2: hydrate metadata ONLY for non-hidden candidates.
    nonisolated static func hydrateCandidates(
        _ candidates: [ScannedFileCandidate],
        positions: [String: Double],
        durations: [String: Double]
    ) async -> [LibraryVideoItem] {
        var found: [LibraryVideoItem] = []
        found.reserveCapacity(candidates.count)
        var didUpdateDurationCache = false

        for candidate in candidates {
            if Task.isCancelled {
                if didUpdateDurationCache { persistDurationCache() }
                return found
            }
            let path = candidate.url.path
            let cacheKey = DurationCacheKey(
                path: path,
                fileSize: candidate.fileSize,
                modifiedAt: candidate.modifiedAt
            )
            var duration = durations[path] ?? 0
            if duration <= 0 {
                if let cached = durationCache.withLock({ $0.entries[cacheKey] }) {
                    duration = cached
                } else {
                    let asset = ScenaAVAssetFactory.makeAsset(url: candidate.url)
                    if let d = try? await asset.load(.duration), d.seconds.isFinite {
                        let resolved = max(0, d.seconds)
                        duration = resolved
                        durationCache.withLock { state in
                            if state.entries.count >= maxDurationCacheEntries {
                                state.entries.removeAll(keepingCapacity: true)
                            }
                            state.entries[cacheKey] = resolved
                        }
                        didUpdateDurationCache = true
                    }
                }
            }

            let parsed = MediaFilenameParser.parse(fileURL: candidate.url)
            let kind = mediaKind(forExtension: candidate.ext)
            let nfoLookup = NFOMetadataParser.lookupNFO(
                for: candidate.url,
                kind: parsed.kind,
                libraryRoot: candidate.folderURL
            )
            let artwork = SidecarArtworkResolver.resolve(
                for: candidate.url,
                libraryRoot: candidate.folderURL,
                isEpisode: parsed.kind == .episode
            )
            let embedded = await EmbeddedMetadataReader.read(from: candidate.url)

            let mergedNFO = mergeNFO(item: nfoLookup.item, show: nfoLookup.show, kind: parsed.kind)
            let ratings = extractRatings(from: mergedNFO)
            let effectiveSeason = parsed.kind == .episode ? (nfoLookup.item?.season ?? parsed.season ?? 1) : nil
            let effectiveEpisode = parsed.kind == .episode ? (nfoLookup.item?.episode ?? parsed.episode) : nil
            let rawStem = candidate.url.deletingPathExtension().lastPathComponent
            let showTitle = parsed.kind == .episode ? (nfoLookup.show?.title ?? parsed.title) : nil
            let resolvedYear = mergedNFO?.year ?? embedded.year ?? parsed.year
            let displayTitle: String
            if parsed.kind == .episode {
                displayTitle = nfoLookup.item?.title ?? parsed.episodeTitle ?? embedded.title ?? parsed.title
            } else {
                displayTitle = mergedNFO?.title ?? embedded.title ?? parsed.title
            }
            let showKey = showTitle.map {
                MediaIdentityNormalizer.normalizedKey(kind: "tv", title: $0, year: nfoLookup.show?.year ?? parsed.year)
            }

            found.append(
                LibraryVideoItem(
                    id: path,
                    url: candidate.url,
                    title: rawStem,
                    fileExtension: candidate.ext.uppercased(),
                    folderURL: candidate.folderURL,
                    duration: duration,
                    lastPosition: positions[path] ?? 0,
                    fileSizeBytes: candidate.fileSize,
                    modifiedAt: candidate.modifiedAt,
                    mediaKind: kind,
                    parsedKind: parsed.kind,
                    displayTitle: displayTitle,
                    originalTitle: mergedNFO?.originalTitle,
                    showTitle: showTitle,
                    showKey: showKey,
                    year: resolvedYear,
                    season: effectiveSeason,
                    episode: effectiveEpisode,
                    episodeEnd: parsed.episodeEnd,
                    episodeTitle: parsed.episodeTitle ?? (parsed.kind == .episode ? nfoLookup.item?.title : nil),
                    overview: mergedNFO?.plot ?? embedded.description,
                    genres: mergedNFO?.genres ?? [],
                    cast: mergedNFO?.cast ?? [],
                    sourceTags: parsed.sourceTags,
                    imdbID: mergedNFO?.imdbID,
                    tmdbID: mergedNFO?.tmdbID,
                    doubanID: mergedNFO?.doubanID,
                    ratings: ratings,
                    posterURL: artwork.posterURL,
                    backdropURL: artwork.backdropURL,
                    runtimeMinutes: mergedNFO?.runtimeMinutes,
                    artist: embedded.artist,
                    album: embedded.album
                )
            )
        }
        if didUpdateDurationCache {
            persistDurationCache()
        }
        return found.sorted { $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending }
    }

    nonisolated static func scanFolders(
        folders: [URL],
        positions: [String: Double],
        durations: [String: Double]
    ) async -> [LibraryVideoItem] {
        let candidates = enumerateMediaCandidates(in: folders)
        return await hydrateCandidates(candidates, positions: positions, durations: durations)
    }

    /// Headless CLI scan running filename parsing, hardened `.nfo` lookup, and symlink-safe sidecars
    /// without mutating saved library folders or reading host settings.
    nonisolated public static func scanCLI(directory: URL) -> [LibraryCLIScanEntry] {
        let root = directory.standardizedFileURL
        let candidates = enumerateMediaCandidates(in: [root])
            .sorted { $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending }

        return candidates.map { candidate in
            let parsed = MediaFilenameParser.parse(fileURL: candidate.url)
            let nfoLookup = NFOMetadataParser.lookupNFO(
                for: candidate.url,
                kind: parsed.kind,
                libraryRoot: root
            )
            let artwork = SidecarArtworkResolver.resolve(
                for: candidate.url,
                libraryRoot: root,
                isEpisode: parsed.kind == .episode
            )
            let merged = mergeNFO(item: nfoLookup.item, show: nfoLookup.show, kind: parsed.kind)
            let showTitle = parsed.kind == .episode ? (nfoLookup.show?.title ?? parsed.title) : nil
            let title: String
            if parsed.kind == .episode {
                title = nfoLookup.item?.title ?? parsed.episodeTitle ?? parsed.title
            } else {
                title = merged?.title ?? parsed.title
            }
            return LibraryCLIScanEntry(
                path: candidate.url.path,
                fileName: candidate.url.lastPathComponent,
                kind: parsed.kind,
                title: title,
                originalTitle: merged?.originalTitle,
                showTitle: showTitle,
                year: merged?.year ?? parsed.year,
                season: parsed.kind == .episode ? (nfoLookup.item?.season ?? parsed.season ?? 1) : nil,
                episode: parsed.kind == .episode ? (nfoLookup.item?.episode ?? parsed.episode) : nil,
                episodeEnd: parsed.episodeEnd,
                episodeTitle: parsed.episodeTitle ?? (parsed.kind == .episode ? nfoLookup.item?.title : nil),
                sourceTags: parsed.sourceTags,
                imdbID: merged?.imdbID,
                tmdbID: merged?.tmdbID,
                doubanID: merged?.doubanID,
                ratings: extractRatings(from: merged),
                genres: merged?.genres ?? [],
                castCount: merged?.cast.count ?? 0,
                posterPath: artwork.posterURL?.path,
                backdropPath: artwork.backdropURL?.path,
                hasNFO: nfoLookup.item != nil || nfoLookup.show != nil
            )
        }
    }

    nonisolated private static func mergeNFO(
        item: NFOMetadata?,
        show: NFOMetadata?,
        kind: MediaItemKind
    ) -> NFOMetadata? {
        guard kind == .episode else { return item }
        if let item, let show { return item.mergingShowDefaults(from: show) }
        return item ?? show
    }

    nonisolated private static func extractRatings(from nfo: NFOMetadata?) -> [LibraryRatingBadge] {
        guard let nfo else { return [] }
        var result: [LibraryRatingBadge] = nfo.ratings.map {
            LibraryRatingBadge(source: $0.source, value: $0.value, votes: $0.votes)
        }
        if result.isEmpty, let legacy = nfo.legacyRating, (0...10).contains(legacy) {
            result.append(LibraryRatingBadge(source: "nfo", value: legacy))
        }
        return result
    }

    nonisolated static func generateThumbnail(
        url: URL,
        seconds: Double,
        mediaKind: LibraryMediaKind = .video
    ) async -> NSImage? {
        let asset = ScenaAVAssetFactory.makeAsset(url: url)
        if mediaKind == .audio {
            return await extractEmbeddedArtwork(from: asset, maxPixelSize: ArtworkRole.poster.maxPixelSize)
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: ArtworkRole.frame.maxPixelSize, height: 270)
        let cmTime = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        final class GeneratorBox: @unchecked Sendable {
            let generator: AVAssetImageGenerator
            init(_ generator: AVAssetImageGenerator) { self.generator = generator }
        }
        let box = GeneratorBox(generator)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                box.generator.generateCGImageAsynchronously(for: cmTime) { cgImage, _, _ in
                    if let cgImage {
                        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                        continuation.resume(returning: image)
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
        } onCancel: {
            box.generator.cancelAllCGImageGeneration()
        }
    }

    nonisolated static func extractEmbeddedArtwork(from asset: AVAsset, maxPixelSize: Int = 480) async -> NSImage? {
        if let common = try? await asset.load(.commonMetadata) {
            let items = AVMetadataItem.metadataItems(from: common, filteredByIdentifier: .commonIdentifierArtwork)
            for item in items {
                if let raw = try? await item.load(.dataValue),
                   let image = decodeArtworkImage(from: raw, maxPixelSize: maxPixelSize) {
                    return image
                }
            }
        }
        if let formats = try? await asset.load(.availableMetadataFormats) {
            for format in formats {
                guard let items = try? await asset.loadMetadata(for: format) else { continue }
                let artItems = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork)
                for item in artItems {
                    if let raw = try? await item.load(.dataValue),
                       let image = decodeArtworkImage(from: raw, maxPixelSize: maxPixelSize) {
                        return image
                    }
                }
            }
        }
        return nil
    }

    nonisolated static func decodeArtworkImage(from data: Data, maxPixelSize: Int = 480) -> NSImage? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize),
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}

import AppKit
import Darwin
import Foundation
import Observation
import TubeWallCore
import ScenaDesignSystem
import ScenaPluginSDK

extension WallStageController {
    private func applyFolderScanReport(_ report: WallFolderScanReport, for standardized: URL) {
        let folderName = standardized.lastPathComponent.isEmpty ? standardized.path : standardized.lastPathComponent
        let visiblePlayable = report.playableURLs.filter { context?.isPathHidden($0.path) != true }
        let truncatedSuffix = report.truncated ? ScenaLocalized.wallFolderScanLimitSuffix : ""

        if visiblePlayable.isEmpty {
            // Do not pollute manualFolderURLs with empty, hidden, or unsupported-only folders.
            if !report.playableURLs.isEmpty {
                showStatus(ScenaLocalized.wallFolderHidden(folderName))
            } else if report.skippedVideoCount > 0 {
                showStatus(ScenaLocalized.wallFolderNoPlayableSkipped(report.skippedVideoCount, name: folderName, suffix: truncatedSuffix))
            } else {
                showStatus(ScenaLocalized.wallFolderNoPlayable(folderName, suffix: truncatedSuffix))
            }
            return
        }

        if !manualFolderURLs.contains(standardized) {
            manualFolderURLs.append(standardized)
        }
        sourceMode = .libraryFolders
        activeFilter = .all
        currentPage = 0
        persistSettings()
        refreshSourcesInBackground()

        if visiblePlayable.count == 1 {
            showStatus(ScenaLocalized.wallFolderLoadedOne(folderName, suffix: truncatedSuffix))
        } else {
            showStatus(ScenaLocalized.wallFolderLoadedMany(visiblePlayable.count, name: folderName, suffix: truncatedSuffix))
        }
    }

    public func addManualFolderAsync(_ url: URL) async {
        let standardized = url.standardizedFileURL
        let folderName = standardized.lastPathComponent.isEmpty ? standardized.path : standardized.lastPathComponent
        if context?.isPathHidden(standardized.path) == true {
            showStatus(ScenaLocalized.wallFolderHidden(folderName))
            return
        }
        let report = await Task.detached(priority: .utility) {
            Self.scanFolderReport(standardized)
        }.value
        applyFolderScanReport(report, for: standardized)
    }

    public func addManualFolder(_ url: URL) {
        let standardized = url.standardizedFileURL
        let folderName = standardized.lastPathComponent.isEmpty ? standardized.path : standardized.lastPathComponent
        if context?.isPathHidden(standardized.path) == true {
            showStatus(ScenaLocalized.wallFolderHidden(folderName))
            return
        }
        let report = Self.scanFolderReport(standardized)
        let visiblePlayable = report.playableURLs.filter { context?.isPathHidden($0.path) != true }
        let truncatedSuffix = report.truncated ? ScenaLocalized.wallFolderScanLimitSuffix : ""
        if visiblePlayable.isEmpty {
            if !report.playableURLs.isEmpty {
                showStatus(ScenaLocalized.wallFolderHidden(folderName))
            } else if report.skippedVideoCount > 0 {
                showStatus(ScenaLocalized.wallFolderNoPlayableSkipped(report.skippedVideoCount, name: folderName, suffix: truncatedSuffix))
            } else {
                showStatus(ScenaLocalized.wallFolderNoPlayable(folderName, suffix: truncatedSuffix))
            }
            return
        }
        if !manualFolderURLs.contains(standardized) {
            manualFolderURLs.append(standardized)
        }
        sourceMode = .libraryFolders
        activeFilter = .all
        currentPage = 0
        persistSettings()
        refreshSources()
        if visiblePlayable.count == 1 {
            showStatus(ScenaLocalized.wallFolderLoadedOne(folderName, suffix: truncatedSuffix))
        } else {
            showStatus(ScenaLocalized.wallFolderLoadedMany(visiblePlayable.count, name: folderName, suffix: truncatedSuffix))
        }
    }

    func activateStreamItem(_ item: StreamTileItem, status: String) {
        streamItems.removeAll { $0.id == item.id }
        streamItems.insert(item, at: 0)
        activeFilter = .all
        currentPage = 0
        sourceMode = .streamURL
        streamURLDraft = ""
        streamErrorMessage = nil
        isStreamSheetPresented = false
        applyStreamSources()
        promoteHero(id: item.id, isManual: true)
        showStatus(status)
    }

    public func submitStreamURL(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = ExternalStdioPlugin.validatedHTTPURL(trimmed) else {
            streamErrorMessage = ScenaLocalized.wallInvalidStreamURL
            return
        }
        streamResolveTask?.cancel()
        streamErrorMessage = nil
        isResolvingStream = true

        let isDirectMedia = Self.directStreamExtensions.contains(url.pathExtension.lowercased())
        streamResolveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isResolvingStream = false
                self.streamResolveTask = nil
            }
            do {
                if let resolved = try await self.context?.resolveURL(url, maxHeight: 1080) {
                    guard !Task.isCancelled else { return }
                    let item = StreamTileItem(
                        id: resolved.streamURL,
                        streamURL: resolved.streamURL,
                        title: resolved.title ?? url.host ?? "Stream",
                        duration: resolved.duration ?? 0,
                        httpHeaders: resolved.httpHeaders,
                        overlay: resolved.overlay
                    )
                    self.activateStreamItem(item, status: "Stream added to wall")
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                if !isDirectMedia {
                    self.streamErrorMessage = error.localizedDescription
                    return
                }
            }

            guard !Task.isCancelled else { return }
            let direct = StreamTileItem(
                id: url.absoluteString,
                streamURL: url.absoluteString,
                title: url.lastPathComponent.isEmpty ? (url.host ?? "Stream") : url.lastPathComponent,
                duration: 0,
                httpHeaders: nil,
                overlay: nil
            )
            self.activateStreamItem(direct, status: "Direct stream added to wall")
        }
    }


    public func refreshSourcesInBackground() {
        pruneHiddenTilesImmediately()
        refreshTask?.cancel()
        refreshGeneration += 1
        let generation = refreshGeneration
        let capturedFavoritesRevision = favoritesRevision
        let currentSourceMode = sourceMode
        let metadataFileURL = favoritesStore.metadataFileURL
        let favoritesDirURL = favoritesStore.favoritesDirectory
        let libraryItemsSnapshot = context?.libraryItems() ?? []
        let libraryFoldersSnapshot = context?.libraryFolders() ?? []
        let manualFoldersSnapshot = manualFolderURLs
        let activeFilterSnapshot = activeFilter
        let pageSnapshot = currentPage

        refreshTask = Task { @MainActor [weak self] in
            let prepared = await withCheckedContinuation { continuation in
                Self.subprocessQueue.async {
                    let snapshot = FavoritesStore.loadReloadSnapshot(metadataFileURL: metadataFileURL)
                    if currentSourceMode == .streamURL {
                        continuation.resume(returning: (snapshot, [URL](), [String: SidecarMetadata]()))
                        return
                    }
                    let favoriteURLsSnapshot = Self.scanFavoriteVideoURLsOffMain(in: favoritesDirURL)
                    var recordSnapshotBuilder: [String: FavoriteRecord] = [:]
                    for rec in snapshot.allRecords {
                        if let sourcePath = rec.sourcePath, recordSnapshotBuilder[sourcePath] == nil {
                            recordSnapshotBuilder[sourcePath] = rec
                        }
                        if let clonedFilename = rec.clonedFilename, recordSnapshotBuilder[clonedFilename] == nil {
                            recordSnapshotBuilder[clonedFilename] = rec
                        }
                    }
                    var seen = Set<String>()
                    var candidates: [URL] = []
                    func appendUnique(_ url: URL) {
                        let std = url.standardizedFileURL
                        if seen.insert(std.path).inserted {
                            candidates.append(std)
                        }
                    }
                    switch currentSourceMode {
                    case .favorites:
                        for url in favoriteURLsSnapshot { appendUnique(url) }
                    case .bestMoments:
                        for url in favoriteURLsSnapshot { appendUnique(url) }
                        for url in libraryItemsSnapshot {
                            let rec = recordSnapshotBuilder[url.standardizedFileURL.path] ?? recordSnapshotBuilder[url.lastPathComponent]
                            if rec?.isSuperFavorite == true || !(rec?.bookmarks.isEmpty ?? true) {
                                appendUnique(url)
                            }
                        }
                        for folder in manualFoldersSnapshot {
                            for url in Self.scanFolderOffMain(folder) {
                                let rec = recordSnapshotBuilder[url.standardizedFileURL.path] ?? recordSnapshotBuilder[url.lastPathComponent]
                                if rec?.isSuperFavorite == true || !(rec?.bookmarks.isEmpty ?? true) {
                                    appendUnique(url)
                                }
                            }
                        }
                    case .libraryFolders:
                        for url in libraryItemsSnapshot { appendUnique(url) }
                        for folder in libraryFoldersSnapshot {
                            for url in Self.scanFolderOffMain(folder) { appendUnique(url) }
                        }
                        for folder in manualFoldersSnapshot {
                            for url in Self.scanFolderOffMain(folder) { appendUnique(url) }
                        }
                        if candidates.isEmpty {
                            for url in favoriteURLsSnapshot { appendUnique(url) }
                        }
                    case .streamURL:
                        break
                    }
                    let metadataByPath = Dictionary(
                        uniqueKeysWithValues: candidates.map { ($0.path, Self.cachedSidecarMetadata(for: $0)) }
                    )
                    continuation.resume(returning: (snapshot, candidates, metadataByPath))
                }
            }
            guard let self, !Task.isCancelled, self.refreshGeneration == generation else { return }
            if self.favoritesRevision == capturedFavoritesRevision {
                self.favoritesStore.applyReloadSnapshot(prepared.0)
            }
            if currentSourceMode == .streamURL {
                self.applyStreamSources(cancelPendingRefresh: false)
                return
            }
            let filteredCandidates = prepared.1.filter { self.context?.isPathHidden($0.path) != true }
            let annotated = filteredCandidates.map { url -> SidecarAnnotatedVideo in
                let meta = prepared.2[url.path] ?? .empty
                let rec = self.favoritesStore.record(for: url)
                return SidecarAnnotatedVideo(url: url, duration: meta.duration ?? 0, metadata: meta, record: rec)
            }
            self.applyAnnotatedSources(annotated, activeFilter: activeFilterSnapshot, page: pageSnapshot)
        }
    }

    public func refreshSources() {
        refreshSourcesInBackground()
    }

    func pruneHiddenTilesImmediately() {
        guard let context else { return }
        let hiddenIDs = Set(
            tilesByID.compactMap { id, tile -> String? in
                let path = tile.url.standardizedFileURL.path
                return (context.isPathHidden(path) || context.isPathHidden(id)) ? id : nil
            }
        )
        guard !hiddenIDs.isEmpty else { return }
        for id in hiddenIDs {
            tilesByID.removeValue(forKey: id)?.teardown()
            inspectedIDs.remove(id)
        }
        visibleTiles.removeAll { hiddenIDs.contains($0.id) }
        if let hero = heroTileID, hiddenIDs.contains(hero) {
            heroTileID = visibleTiles.first?.id
        }
        allCandidateCount = max(0, allCandidateCount - hiddenIDs.count)
        syncHeroAndAudio()
        syncPlayingTileState()
    }

    private func applyStreamSources(cancelPendingRefresh: Bool = true) {
        if cancelPendingRefresh {
            refreshTask?.cancel()
            refreshTask = nil
            refreshGeneration += 1
            pendingFocusHeroURL = nil
        }
        allCandidateCount = streamItems.count
        let paged = WallGeometry.paginate(streamItems, page: currentPage)
        let pageItems = paged.items
        if currentPage != paged.page { currentPage = paged.page }
        let activeIDs = Set(pageItems.map(\.id))
        pruneTiles(keeping: activeIDs)
        var built = pageItems.map { item in
            if let existing = tilesByID[item.id] {
                existing.setStageActive(isStageActive)
                return existing
            }
            let tile = WallTileController(
                id: item.id,
                url: URL(string: item.streamURL) ?? URL(fileURLWithPath: item.streamURL),
                displayTitle: item.title,
                httpHeaders: item.httpHeaders
            )
            tile.setStageActive(isStageActive)
            tile.overlayInit(item.overlay)
            tile.onPlaybackStateChanged = { [weak self] in
                self?.syncPlayingTileState()
            }
            tilesByID[item.id] = tile
            if isStageActive { tile.start() }
            return tile
        }
        if !shuffledOrderIDs.isEmpty {
            let order = Dictionary(uniqueKeysWithValues: shuffledOrderIDs.enumerated().map { ($1, $0) })
            built.sort { (order[$0.id] ?? Int.max) < (order[$1.id] ?? Int.max) }
        }
        visibleTiles = built
        syncHeroAndAudio()
        syncPlayingTileState()
    }

    nonisolated static func scanFavoriteVideoURLsOffMain(in favoritesDir: URL) -> [URL] {
        let fm = FileManager.default
        let exts = Self.supportedExtensions
        guard let urls = try? fm.contentsOfDirectory(
            at: favoritesDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls
            .filter { exts.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private func applyAnnotatedSources(_ annotated: [SidecarAnnotatedVideo], activeFilter: FavoriteFilterChip, page: Int) {
        availableFilterChips = FavoritesStore.availableFilterChips(for: annotated)
        let filtered = FavoritesStore.filterItems(annotated, by: activeFilter)
        allCandidateCount = filtered.count

        var effectivePage = page
        if let focusURL = pendingFocusHeroURL,
           let focusIdx = filtered.firstIndex(where: { $0.url.standardizedFileURL == focusURL.standardizedFileURL }) {
            effectivePage = focusIdx / WallGeometry.defaultMaxTilesPerPage
            if currentPage != effectivePage {
                currentPage = effectivePage
            }
        }
        let paged = WallGeometry.paginate(filtered, page: effectivePage)
        if currentPage != paged.page { currentPage = paged.page }
        let pageItems = paged.items
        let activeIDs = Set(pageItems.map { $0.url.standardizedFileURL.path })
        pruneTiles(keeping: activeIDs)

        var built = pageItems.map { entry in
            let key = entry.url.standardizedFileURL.path
            if let existing = tilesByID[key] {
                existing.metadata = entry.metadata
                existing.setStageActive(isStageActive)
                if isStageActive && !existing.isPlaying {
                    existing.start()
                }
                return existing
            }
            let tile = WallTileController(
                id: key,
                url: entry.url,
                metadata: entry.metadata
            )
            tile.setStageActive(isStageActive)
            tile.onPlaybackStateChanged = { [weak self] in
                self?.syncPlayingTileState()
            }
            tilesByID[key] = tile
            if isStageActive {
                tile.start()
            }
            inspectTileIfNeeded(tile)
            return tile
        }
        if !shuffledOrderIDs.isEmpty {
            let order = Dictionary(uniqueKeysWithValues: shuffledOrderIDs.enumerated().map { ($1, $0) })
            built.sort { (order[$0.id] ?? Int.max) < (order[$1.id] ?? Int.max) }
        }
        visibleTiles = built
        if let focusURL = pendingFocusHeroURL {
            pendingFocusHeroURL = nil
            let key = focusURL.standardizedFileURL.path
            if visibleTiles.contains(where: { $0.id == key }) {
                promoteHero(id: key, isManual: true)
            }
        }
        syncHeroAndAudio()
        syncPlayingTileState()
    }

    nonisolated private static func cachedSidecarMetadata(for videoURL: URL) -> SidecarMetadata {
        guard let sidecar = FavoritesStore.siblingInfoJSONURL(for: videoURL),
              let values = try? sidecar.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize else {
            return .empty
        }
        let key = SidecarCacheKey(path: sidecar.path, size: Int64(size), modifiedAt: values.contentModificationDate)
        sidecarCacheLock.lock()
        if let hit = sidecarCache[key] {
            if let idx = sidecarCacheOrder.firstIndex(of: key) {
                sidecarCacheOrder.remove(at: idx)
            }
            sidecarCacheOrder.append(key)
            sidecarCacheLock.unlock()
            return hit
        }
        sidecarCacheLock.unlock()
        let parsed = FavoritesStore.readSidecarMetadata(for: videoURL)
        sidecarCacheLock.lock()
        if let idx = sidecarCacheOrder.firstIndex(of: key) {
            sidecarCacheOrder.remove(at: idx)
        }
        sidecarCache[key] = parsed
        sidecarCacheOrder.append(key)
        while sidecarCacheOrder.count > maxSidecarCacheEntries {
            let evicted = sidecarCacheOrder.removeFirst()
            sidecarCache.removeValue(forKey: evicted)
        }
        sidecarCacheLock.unlock()
        return parsed
    }

    nonisolated public static func scanFolderReport(
        _ folder: URL,
        maxDepth: Int = WallStageController.maxScanDepth,
        maxEntries: Int = WallStageController.maxScanEntries,
        hiddenFolders: [String] = []
    ) -> WallFolderScanReport {
        let originalRoot = folder.standardizedFileURL
        let realRootStr: String = {
            if let cPtr = realpath(originalRoot.path, nil) {
                defer { free(cPtr) }
                return String(cString: cPtr)
            }
            return originalRoot.resolvingSymlinksInPath().standardizedFileURL.path
        }()
        let rootPrefix = realRootStr.hasSuffix("/") ? realRootStr : realRootStr + "/"
        let allExtensions = Array(supportedExtensions.union(unsupportedVideoExtensions)).sorted()
        // Query one level deeper so we can detect maxDepth truncation accurately.
        let scanned = WallFolderScanner.scanFolder(
            folderPath: originalRoot.path,
            hiddenFolders: hiddenFolders,
            extensions: allExtensions,
            maxDepth: maxDepth + 1
        )
        var playable: [URL] = []
        var skippedVideoCount = 0
        var inspectedCount = 0
        var truncated = false
        for file in scanned {
            let resolvedPath: String = {
                if let cPtr = realpath(file.path, nil) {
                    defer { free(cPtr) }
                    return String(cString: cPtr)
                }
                return file.path
            }()
            // Reject symlinks that resolve outside the owning folder root.
            guard resolvedPath.hasPrefix(rootPrefix) else { continue }
            let relative = String(resolvedPath.dropFirst(rootPrefix.count))
            let relativeParts = relative.split(separator: "/").map(String.init)
            let dirParts = relativeParts.dropLast()
            // Skip files nested inside macOS package bundles (e.g. .app).
            var cursor = URL(fileURLWithPath: realRootStr, isDirectory: true)
            var insidePackage = false
            for part in dirParts {
                cursor.appendPathComponent(part, isDirectory: true)
                if (try? cursor.resourceValues(forKeys: [.isPackageKey]).isPackage) == true {
                    insidePackage = true
                    break
                }
            }
            if insidePackage { continue }
            if dirParts.count > maxDepth {
                truncated = true
                continue
            }
            if inspectedCount >= maxEntries {
                truncated = true
                break
            }
            inspectedCount += 1
            let fileURL = originalRoot.appendingPathComponent(relative).standardizedFileURL
            let ext = file.ext.lowercased()
            if supportedExtensions.contains(ext) {
                playable.append(fileURL)
            } else if unsupportedVideoExtensions.contains(ext) {
                skippedVideoCount += 1
            }
        }
        playable.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return WallFolderScanReport(
            playableURLs: playable,
            skippedVideoCount: skippedVideoCount,
            truncated: truncated
        )
    }

    nonisolated private static func scanFolderOffMain(_ folder: URL) -> [URL] {
        scanFolderReport(folder).playableURLs
    }

    public func currentFrameRects(canvasSize: CGSize) -> [String: WallTileFrame] {
        let frames = WallGeometry.computeFrames(
            count: visibleTiles.count,
            style: layoutStyle,
            canvasWidth: Double(canvasSize.width),
            canvasHeight: Double(canvasSize.height),
            heroIndex: visibleTiles.firstIndex(where: { $0.id == heroTileID }) ?? 0,
            fixedGrid: fixedGridSize,
            gutter: Double(ScenaTokens.Space.wallGutter),
            tileRadius: Double(ScenaTokens.Radius.wallTile),
            heroRadius: Double(ScenaTokens.Radius.wallHero),
            heroWidthRatio: ScenaTokens.Wall.heroWidthRatio
        )
        var map: [String: WallTileFrame] = [:]
        for frame in frames where frame.index < visibleTiles.count {
            map[visibleTiles[frame.index].id] = frame
        }
        return map
    }

    public static func formatClock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }

    private func inspectTileIfNeeded(_ tile: WallTileController) {
        guard !inspectedIDs.contains(tile.id) else { return }
        inspectedIDs.insert(tile.id)
        let url = tile.url
        let duration = tile.duration
        Task { @MainActor [weak self, weak tile] in
            guard let self, let tile else { return }
            if let result = await self.context?.inspectMedia(url: url, duration: duration),
               let overlay = result.overlay {
                tile.activityOverlay = overlay
            }
        }
    }

    private func pruneTiles(keeping activeIDs: Set<String>) {
        let stale = tilesByID.keys.filter { !activeIDs.contains($0) }
        for id in stale {
            tilesByID[id]?.teardown()
            tilesByID.removeValue(forKey: id)
        }
        syncPlayingTileState()
    }

    func teardownAllTiles() {
        for tile in tilesByID.values {
            tile.teardown()
        }
        tilesByID.removeAll()
        visibleTiles.removeAll()
        heroTileID = nil
        anticipation = nil
        syncPlayingTileState()
    }

    func syncPlayingTileState() {
        let count = isStageActive ? tilesByID.values.reduce(0) { $0 + ($1.isPlaying ? 1 : 0) } : 0
        if playingTileCount != count {
            playingTileCount = count
        }
        let anyPlaying = count > 0
        let wasPlaying = isAnyTilePlaying
        if isAnyTilePlaying != anyPlaying {
            isAnyTilePlaying = anyPlaying
            if !wasPlaying && anyPlaying {
                onAnyTileStartedPlaying?()
            }
        }
    }

    func syncHeroAndAudio() {
        if let current = heroTileID, visibleTiles.contains(where: { $0.id == current }) {
            applyAudioFocus(to: current)
            syncDualHeroWindow()
            return
        }
        heroTileID = visibleTiles.first?.id
        if let heroTileID {
            scheduler.noteHeroChanged(heroTileID, now: stageClock)
        }
        applyAudioFocus(to: heroTileID)
        syncDualHeroWindow()
    }

    func applyAudioFocus(to activeHeroID: String?) {
        for tile in visibleTiles {
            let isHero = (tile.id == activeHeroID)
            tile.setIsHero(isHero)
            tile.transitionVolume(
                to: isHero ? 1.0 : 0.0,
                muted: globalMuted || !isHero,
                crossfadeEnabled: audioCrossfadeEnabled
            )
        }
    }

    func syncDualHeroWindow() {
        if isStageActive && layoutStyle == .dualHero {
            let heroPlayer = visibleTiles.first(where: { $0.id == heroTileID })?.player
            dualHeroWindow.present(player: heroPlayer)
        } else {
            dualHeroWindow.close()
        }
    }

    func buildCandidates() -> [DirectorCandidate] {
        visibleTiles.map { tile in
            let rec = favoritesStore.record(for: tile.url)
            let taste = feedsDoc.boostSimilarToFavorites
                ? tasteProfileStore.scoreCandidate(tags: tile.metadata.tags, channel: tile.metadata.uploader)
                : 0
            return DirectorCandidate(
                id: tile.id,
                duration: max(tile.duration, tile.metadata.duration ?? 0),
                curve: tile.activitySample(),
                bookmarkTimes: rec?.bookmarks.map(\.time) ?? [],
                tasteScore: taste
            )
        }
    }

    func currentPlaybackTimes() -> [String: Double] {
        var times: [String: Double] = [:]
        for tile in visibleTiles {
            times[tile.id] = tile.latestPlaybackTime()
        }
        return times
    }

    func startDirectorLoop() {
        guard directorTask == nil else { return }
        directorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.isStageActive else { return }
                self.stageClock += 1
                self.tickDirector()
            }
        }
    }

    func stopStageLoop() {
        directorTask?.cancel()
        directorTask = nil
    }

    private func tickDirector() {
        syncSchedulerConfig()
        let decision = scheduler.advance(
            now: stageClock,
            candidates: buildCandidates(),
            currentHeroID: heroTileID,
            playbackTimes: currentPlaybackTimes(),
            currentStyle: layoutStyle
        )
        applyDirectorDecision(decision)
        if let heroID = heroTileID,
           let hero = tilesByID[heroID],
           watchTracker.tick(
               heroID: heroID,
               isStageActive: isStageActive,
               isHeroPlaying: hero.isPlaying,
               deltaSeconds: 1.0
           ) {
            onRecordHeroWatch?(hero.url, hero.displayTitle, hero.latestPlaybackTime(), hero.duration)
        } else if heroTileID == nil {
            watchTracker.setHero(nil)
        }
    }

    func applyDirectorDecision(_ decision: DirectorDecision) {
        isManualOverridePaused = decision.isPausedByManualOverride
        anticipation = decision.anticipation

        for (tileID, targetTime) in decision.preCueTargets {
            if let tile = tilesByID[tileID] {
                tile.seek(to: targetTime, tolerant: true)
            }
        }

        if let nextHero = decision.promotedHeroID {
            heroTileID = nextHero
            watchTracker.setHero(nextHero)
            applyAudioFocus(to: nextHero)
            syncDualHeroWindow()
        }

        if let suggestedStyle = decision.suggestedStyle, suggestedStyle != layoutStyle {
            layoutStyle = suggestedStyle
            syncDualHeroWindow()
        }
    }

    func syncSchedulerConfig() {
        scheduler.config = DirectorConfig(
            mode: directorMode,
            minHoldSec: minHoldSec,
            maxHoldSec: maxHoldSec,
            cooldownSec: cooldownSec,
            randomIntervalSec: randomIntervalSec,
            preCueEnabled: preCueEnabled,
            anticipationWindowSec: ScenaTokens.Motion.wallAnticipationSeconds,
            styleDriftEnabled: styleDriftEnabled
        )
    }

    func scheduleUndoToastExpiry() {
        toastTask?.cancel()
        let lifetime = ScenaTokens.Motion.wallUndoToastSeconds
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(lifetime))
            guard !Task.isCancelled else { return }
            self?.undoRecord = nil
        }
    }

    func showStatus(_ message: String) {
        statusMessage = message
        context?.setStatusMessage(message)
        statusTask?.cancel()
        statusTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            if self?.statusMessage == message {
                self?.statusMessage = nil
            }
        }
    }

    static func isExplicitFavoritesDirOverride(
        savedPath: String,
        savedExplicitFlag: Bool?,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let trimmed = savedPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if let savedExplicitFlag {
            return savedExplicitFlag
        }
        let expanded = URL(
            fileURLWithPath: (trimmed as NSString).expandingTildeInPath,
            isDirectory: true
        ).standardizedFileURL
        let legacyDefault = FavoritesStore.legacyRootDirectory(homeDirectory: homeDirectory)
            .appendingPathComponent("Favorites", isDirectory: true)
            .standardizedFileURL
        let preferredDefault = FavoritesStore.preferredDefaultRootDirectory(homeDirectory: homeDirectory)
            .appendingPathComponent("Favorites", isDirectory: true)
            .standardizedFileURL
        return expanded != legacyDefault && expanded != preferredDefault
    }

    func loadSettings() {
        guard let saved = settingsStore?.load(TubeWallPersistedSettings.self) else { return }
        layoutStyle = saved.layoutStyle
        directorMode = saved.directorMode
        sourceMode = saved.sourceMode
        minHoldSec = saved.minHoldSec
        maxHoldSec = saved.maxHoldSec
        cooldownSec = saved.cooldownSec
        preCueEnabled = saved.preCueEnabled
        audioCrossfadeEnabled = saved.audioCrossfadeEnabled
        styleDriftEnabled = saved.styleDriftEnabled
        randomIntervalSec = saved.randomIntervalSec
        if !hasInjectedFavoritesRoot {
            let trimmedSavedFav = saved.favoritesDirPath.trimmingCharacters(in: .whitespacesAndNewlines)
            let isExplicit = Self.isExplicitFavoritesDirOverride(
                savedPath: trimmedSavedFav,
                savedExplicitFlag: saved.hasExplicitFavoritesDirOverride,
                homeDirectory: defaultHomeDirectory
            )
            hasExplicitFavoritesDirOverride = isExplicit
            let resolvedURL: URL
            if isExplicit, !trimmedSavedFav.isEmpty {
                let expanded = (trimmedSavedFav as NSString).expandingTildeInPath
                resolvedURL = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
            } else {
                let resolvedRoot = FavoritesStore.resolveDefaultRootDirectory(homeDirectory: defaultHomeDirectory)
                resolvedURL = resolvedRoot.appendingPathComponent("Favorites", isDirectory: true).standardizedFileURL
            }
            if resolvedURL != favoritesStore.favoritesDirectory {
                let rootURL = resolvedURL.lastPathComponent == "Favorites"
                    ? resolvedURL.deletingLastPathComponent()
                    : resolvedURL
                favoritesStore = FavoritesStore(rootDirectory: rootURL, favoritesDirectory: resolvedURL)
            }
        }
        favoritesDirPath = favoritesStore.favoritesDirectory.path
        manualFolderURLs = saved.manualFolderPaths
            .map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        globalMuted = saved.globalMuted
        knownCollections = saved.knownCollections
        isControlsPinned = saved.isControlsPinned ?? false
    }

    func persistSettings() {
        let payload = TubeWallPersistedSettings(
            layoutStyle: layoutStyle,
            directorMode: directorMode,
            sourceMode: sourceMode,
            minHoldSec: minHoldSec,
            maxHoldSec: maxHoldSec,
            cooldownSec: cooldownSec,
            preCueEnabled: preCueEnabled,
            audioCrossfadeEnabled: audioCrossfadeEnabled,
            styleDriftEnabled: styleDriftEnabled,
            randomIntervalSec: randomIntervalSec,
            favoritesDirPath: favoritesDirPath,
            hasExplicitFavoritesDirOverride: hasExplicitFavoritesDirOverride,
            manualFolderPaths: manualFolderURLs.map(\.path),
            globalMuted: globalMuted,
            knownCollections: knownCollections,
            isControlsPinned: isControlsPinned
        )
        try? settingsStore?.save(payload)
    }
}

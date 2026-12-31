import AppKit
import Darwin
import Foundation
import Observation
import TubeWallCore
import ScenaDesignSystem
import ScenaPluginSDK

extension WallStageController {
    public func promoteHero(id: String, isManual: Bool) {
        guard visibleTiles.contains(where: { $0.id == id }) else { return }
        heroTileID = id
        if isManual {
            scheduler.noteManualInteraction(now: stageClock)
            isManualOverridePaused = true
            anticipation = nil
        }
        scheduler.noteHeroChanged(id, now: stageClock)
        watchTracker.setHero(id)
        applyAudioFocus(to: id)
        syncDualHeroWindow()
    }

    public func toggleHeroPlayPause() {
        guard let hero = visibleTiles.first(where: { $0.id == heroTileID }) else { return }
        hero.togglePlayPause()
    }

    public func triggerNextCut() {
        let decision = scheduler.forceNextCut(
            now: stageClock,
            candidates: buildCandidates(),
            currentHeroID: heroTileID,
            playbackTimes: currentPlaybackTimes(),
            currentStyle: layoutStyle
        )
        applyDirectorDecision(decision)
    }

    public func seekHeroToFirstPeak() {
        guard let tile = visibleTiles.first(where: { $0.id == heroTileID }) ?? visibleTiles.first else {
            showStatus("No active tile to seek")
            return
        }
        guard let target = Self.heatmapPeakTimes(for: tile).first else {
            showStatus("No heatmap peaks loaded for current tile")
            return
        }
        tile.seek(to: target)
        showStatus("\(ScenaLocalized.wallStartFirstPeak) · \(Self.formatTimestamp(target))")
    }

    public func seekHeroToRandomHeatPoint() {
        guard let tile = visibleTiles.first(where: { $0.id == heroTileID }) ?? visibleTiles.first else {
            showStatus("No active tile to seek")
            return
        }
        let peaks = Self.heatmapPeakTimes(for: tile)
        guard !peaks.isEmpty else {
            showStatus("No heatmap peaks loaded for current tile")
            return
        }
        let currentTime = tile.latestPlaybackTime()
        let candidates = peaks.count > 1 ? peaks.filter { abs($0 - currentTime) >= 2.0 } : peaks
        let pool = candidates.isEmpty ? peaks : candidates
        guard let target = pool.randomElement() else { return }
        tile.seek(to: target)
        showStatus("\(ScenaLocalized.wallRandomHeatPoint) · \(Self.formatTimestamp(target))")
    }

    static func heatmapPeakTimes(for tile: WallTileController) -> [Double] {
        let duration = tile.duration
        var peaks = tile.peakTimes().filter { $0.isFinite && $0 >= 0 && (duration <= 0 || $0 <= duration) }
        if peaks.isEmpty, let sample = tile.activitySample(), duration > 0, sample.points.count >= 2 {
            let denom = Double(sample.points.count - 1)
            if sample.points.count >= 3 {
                for idx in 1..<(sample.points.count - 1) {
                    let prev = sample.points[idx - 1]
                    let val = sample.points[idx]
                    let next = sample.points[idx + 1]
                    if val >= prev && val >= next && val >= 0.70 {
                        peaks.append((Double(idx) / denom) * duration)
                    }
                }
            }
            if peaks.isEmpty,
               let maxIdx = sample.points.indices.max(by: { sample.points[$0] < sample.points[$1] }),
               sample.points[maxIdx] > 0 {
                peaks.append((Double(maxIdx) / denom) * duration)
            }
        }
        return peaks.sorted()
    }

    private static func formatTimestamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }

    public func isFavorite(_ tile: WallTileController) -> Bool {
        _ = favoritesRevision
        return favoritesStore.isFavorite(url: tile.url)
    }

    public func favoriteRecord(for tile: WallTileController) -> FavoriteRecord? {
        _ = favoritesRevision
        return favoritesStore.record(for: tile.url)
    }

    public func toggleFavorite(tile: WallTileController) {
        do {
            if favoritesStore.isFavorite(url: tile.url) {
                try favoritesStore.removeFavorite(url: tile.url, removeClonedFile: false)
                showStatus("Removed from Favorites")
            } else if tile.url.isFileURL {
                try favoritesStore.addFavorite(videoURL: tile.url)
                tasteProfileStore.recordFavorite(tags: tile.metadata.tags, channel: tile.metadata.uploader)
                showStatus("Saved to Favorites (APFS Clone)")
            } else {
                showStatus("Stream URLs cannot be cloned offline yet")
            }
            favoritesRevision += 1
        } catch {
            showStatus("Favorite failed: \(error.localizedDescription)")
        }
    }

    public func toggleSuperFavorite(tile: WallTileController) {
        do {
            if !favoritesStore.isFavorite(url: tile.url) && tile.url.isFileURL {
                try favoritesStore.addFavorite(videoURL: tile.url, superFavorite: true)
                tasteProfileStore.recordFavorite(tags: tile.metadata.tags, channel: tile.metadata.uploader)
            } else {
                try favoritesStore.toggleSuperFavorite(url: tile.url)
            }
            favoritesRevision += 1
            showStatus("Updated Super Favorite")
        } catch {
            showStatus("Update failed: \(error.localizedDescription)")
        }
    }

    public func toggleCollection(tile: WallTileController, name: String) {
        do {
            if !favoritesStore.isFavorite(url: tile.url) && tile.url.isFileURL {
                try favoritesStore.addFavorite(videoURL: tile.url, collection: name)
            } else if let rec = favoritesStore.record(for: tile.url), rec.collections.contains(name) {
                try favoritesStore.removeFromCollection(url: tile.url, collection: name)
            } else {
                try favoritesStore.addToCollection(url: tile.url, collection: name)
            }
            if !knownCollections.contains(name) {
                knownCollections.append(name)
                persistSettings()
            }
            favoritesRevision += 1
            showStatus("Updated collection: \(name)")
        } catch {
            showStatus("Collection failed: \(error.localizedDescription)")
        }
    }

    public func bookmarkCurrentMoment(tile: WallTileController) {
        let seconds = max(0, tile.latestPlaybackTime())
        let label = Self.formatClock(seconds)
        do {
            try favoritesStore.addBookmark(url: tile.url, time: seconds, label: label)
            tasteProfileStore.recordBookmark(tags: tile.metadata.tags, channel: tile.metadata.uploader)
            favoritesRevision += 1
            showStatus("Bookmarked moment at \(label)")
        } catch {
            showStatus("Bookmark failed: \(error.localizedDescription)")
        }
    }

    public func trimHighlightClip(tile: WallTileController) {
        guard tile.url.isFileURL else {
            showStatus("Trim requires a local file")
            return
        }
        guard let ffmpegPath = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first(where: {
            FileManager.default.isExecutableFile(atPath: $0)
        }) else {
            showStatus("ffmpeg not found in /opt/homebrew/bin/ffmpeg or /usr/local/bin/ffmpeg")
            return
        }
        let halfWindow = Double(max(15, feedsDoc.trimWindowSeconds))
        let currentTime = tile.latestPlaybackTime()
        let anchor = tile.peakTimes().min(by: { abs($0 - currentTime) < abs($1 - currentTime) }) ?? currentTime
        let startSec = max(0, anchor - halfWindow)
        let clipDuration = halfWindow * 2
        let favDir = favoritesStore.favoritesDirectory
        let stem = tile.url.deletingPathExtension().lastPathComponent
        let ext = tile.url.pathExtension.isEmpty ? "mp4" : tile.url.pathExtension
        let baseName = "\(stem)-clip-\(Int(startSec))s"
        let inputPath = tile.url.path

        showStatus("Trimming highlight clip…")
        Task { @MainActor [weak self] in
            let result = await withCheckedContinuation { continuation in
                Self.subprocessQueue.async {
                    do {
                        try FileManager.default.createDirectory(at: favDir, withIntermediateDirectories: true)
                        let outURL = Self.uniqueOutputURL(directory: favDir, baseName: baseName, ext: ext)
                        let procResult = Self.runBoundedSubprocess(
                            executableURL: URL(fileURLWithPath: ffmpegPath),
                            arguments: [
                                "-n",
                                "-ss", String(format: "%.2f", startSec),
                                "-i", inputPath,
                                "-t", String(format: "%.2f", clipDuration),
                                "-c", "copy",
                                outURL.path
                            ],
                            timeout: 120
                        )
                        let stderrTail = String(data: procResult.stderr, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .split(whereSeparator: \.isNewline)
                            .last
                            .map(String.init) ?? ""
                        continuation.resume(returning: Result<(URL, Int32, Bool, String), Error>.success((outURL, procResult.exitCode, procResult.timedOut, stderrTail)))
                    } catch {
                        continuation.resume(returning: Result<(URL, Int32, Bool, String), Error>.failure(error))
                    }
                }
            }
            guard let self else { return }
            switch result {
            case .success(let (outURL, exitCode, timedOut, stderrTail)):
                if timedOut {
                    self.showStatus("Trim timed out")
                } else if exitCode == 0 {
                    self.favoritesRevision += 1
                    self.refreshSourcesInBackground()
                    self.showStatus("Saved highlight clip: \(outURL.lastPathComponent)")
                } else {
                    let detail = stderrTail.isEmpty ? "" : ": \(stderrTail)"
                    self.showStatus("Trim failed (ffmpeg exit \(exitCode))\(detail)")
                }
            case .failure(let error):
                self.showStatus("Trim failed: \(error.localizedDescription)")
            }
        }
    }

    public func moveTileToTrash(tile: WallTileController) {
        guard tile.url.isFileURL else {
            streamItems.removeAll { $0.id == tile.id }
            refreshSources()
            return
        }
        do {
            let record = try favoritesStore.moveToTrash(videoURL: tile.url)
            tasteProfileStore.recordTrash(tags: tile.metadata.tags, channel: tile.metadata.uploader)
            undoRecord = record
            favoritesRevision += 1
            refreshSources()
            scheduleUndoToastExpiry()
        } catch {
            showStatus("Move to Trash failed: \(error.localizedDescription)")
        }
    }

    public func undoLastTrash() {
        guard let record = undoRecord else { return }
        toastTask?.cancel()
        toastTask = nil
        do {
            try favoritesStore.restoreFromTrash(record)
            undoRecord = nil
            favoritesRevision += 1
            refreshSources()
            showStatus("Restored \(record.originalURL.lastPathComponent)")
        } catch {
            showStatus("Undo failed: \(error.localizedDescription)")
        }
    }

    public func dismissUndoToast() {
        toastTask?.cancel()
        toastTask = nil
        undoRecord = nil
    }

}

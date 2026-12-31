import Foundation
import LibraryPlugin
import Observation
import os
import Testing
import TubeWallCore
@testable import TubeWallPlugin
import ScenaDesignSystem
import ScenaPluginSDK

@Suite("TubeWallCore & TubeWallPlugin Tests")
struct TubeWallTests {
    @Test("WallGeometry computes Grid, Stage+Rail (74/26), Dual Hero, Spotlight, and pagination")
    func wallGeometryLayouts() {
        // 1. Grid 4 tiles on 16:9 canvas -> 2x2
        let grid = WallGeometry.computeFrames(
            count: 4,
            style: .grid,
            canvasWidth: 1280,
            canvasHeight: 720,
            heroIndex: 2,
            gutter: 10,
            tileRadius: 12
        )
        #expect(grid.count == 4)
        #expect(grid[2].isHero)
        #expect(grid[0].isHero == false)
        #expect(abs(grid[0].rect.width - 625) < 0.01)
        #expect(abs(grid[0].rect.height - 345) < 0.01)

        // 2. Fixed 3x3 & pagination cap at 16
        let fixedDims = WallGeometry.gridDimensions(count: 5, canvasWidth: 1200, canvasHeight: 800, fixedGrid: 3)
        #expect(fixedDims.columns == 3)
        #expect(fixedDims.rows == 3)
        #expect(WallGeometry.pageRange(totalCount: 25, page: 0) == 0..<16)
        #expect(WallGeometry.pageRange(totalCount: 25, page: 1) == 16..<25)
        #expect(WallGeometry.totalPages(totalCount: 25) == 2)

        // 3. Stage + Rail (~74% hero left, ~26% rail right)
        let stage = WallGeometry.computeFrames(
            count: 4,
            style: .stageRail,
            canvasWidth: 1030,
            canvasHeight: 620,
            heroIndex: 1,
            gutter: 10,
            tileRadius: 12,
            heroRadius: 14,
            heroWidthRatio: 0.74
        )
        #expect(stage.count == 4)
        #expect(stage[1].isHero)
        #expect(abs(stage[1].rect.width - 740) < 0.01)
        #expect(abs(stage[1].rect.height - 600) < 0.01)
        #expect(stage[1].cornerRadius == 14)
        #expect(abs(stage[0].rect.width - 260) < 0.01)
        #expect(stage[0].rect.x > stage[1].rect.x + stage[1].rect.width)

        // 4. Dual Hero returns Grid for Wall display + 100% Hero display helper
        let dual = WallGeometry.computeFrames(count: 4, style: .dualHero, canvasWidth: 1280, canvasHeight: 720, heroIndex: 0)
        #expect(dual == WallGeometry.computeFrames(count: 4, style: .grid, canvasWidth: 1280, canvasHeight: 720, heroIndex: 0))
        let heroDisplay = WallGeometry.heroDisplayFrame(canvasWidth: 1920, canvasHeight: 1080)
        #expect(heroDisplay.rect == WallRect(x: 0, y: 0, width: 1920, height: 1080))
        #expect(heroDisplay.isHero)
        #expect(heroDisplay.cornerRadius == 0)

        // 5. Spotlight fills 100% for Hero
        let spotlight = WallGeometry.computeFrames(count: 3, style: .spotlight, canvasWidth: 1000, canvasHeight: 600, heroIndex: 2)
        #expect(spotlight[2].isHero)
        #expect(spotlight[2].zIndex > spotlight[0].zIndex)
        #expect(spotlight[2].rect.width == 1000)
        #expect(spotlight[2].cornerRadius == 0)

        // 6. CLI parser helpers
        #expect(WallLayoutStyle.parse("stageRail") == .stageRail)
        #expect(WallLayoutStyle.parse("dual-hero") == .dualHero)
        #expect(DirectorMode.parse("smartHeat") == .smartHeat)
        #expect(DirectorMode.parse("randomCruise") == .randomCruise)
    }

    @Test("DirectorScheduler handles Smart Heat hold, lookahead, anticipation, cooldown, pre-cue, and manual pause")
    func directorSchedulerBehavior() {
        let config = DirectorConfig(
            mode: .smartHeat,
            minHoldSec: 12,
            maxHoldSec: 35,
            cooldownSec: 35,
            lookaheadMinSec: 3,
            lookaheadMaxSec: 5,
            intensityHoldThreshold: 0.70,
            randomIntervalSec: 15,
            manualPauseSec: 20,
            preCueEnabled: true,
            preCueLeadSec: 5,
            anticipationWindowSec: 4,
            styleDriftEnabled: false
        )
        let scheduler = DirectorScheduler(config: config, rng: { 0.1 })

        let quietCurve = ActivityCurveSample(points: [0.2, 0.2, 0.2, 0.2, 0.2])
        let hotCurve = ActivityCurveSample(points: [0.1, 0.2, 0.95, 0.95, 0.2], peakTimes: [50])
        let intenseHoldCurve = ActivityCurveSample(points: [0.9, 0.9, 0.9, 0.9, 0.9])

        let c1 = DirectorCandidate(id: "t1", duration: 100, curve: intenseHoldCurve)
        let c2 = DirectorCandidate(id: "t2", duration: 100, curve: hotCurve)
        let c3 = DirectorCandidate(id: "t3", duration: 100, curve: quietCurve)

        // At t=0: initializes hero t1 and pre-cues background peak tile t2 to max(0, 50 - 5) = 45
        let d0 = scheduler.advance(
            now: 0,
            candidates: [c1, c2, c3],
            currentHeroID: "t1",
            playbackTimes: ["t1": 10, "t2": 0, "t3": 0],
            currentStyle: .stageRail
        )
        #expect(d0.promotedHeroID == nil)
        #expect(d0.preCueTargets["t2"] == 45)

        // At t=15 (> minHoldSec 12, but t1 intensity 0.9 > 0.70): smart hold keeps t1 on stage!
        let dHold = scheduler.advance(
            now: 15,
            candidates: [c1, c2, c3],
            currentHeroID: "t1",
            playbackTimes: ["t1": 25, "t2": 46, "t3": 15],
            currentStyle: .stageRail
        )
        #expect(dHold.promotedHeroID == nil)
        #expect(dHold.anticipation == nil)

        // At t=36 (> maxHoldSec 35): queues t2 (highest lookahead heat at t=46+3..5) with 4s anticipation cue!
        let dQueue = scheduler.advance(
            now: 36,
            candidates: [c1, c2, c3],
            currentHeroID: "t1",
            playbackTimes: ["t1": 46, "t2": 46, "t3": 15],
            currentStyle: .stageRail
        )
        #expect(dQueue.anticipation?.upcomingHeroID == "t2")
        #expect(dQueue.anticipation?.displaySeconds == 4)

        // At t=38: anticipation counts down to 2s
        let dCount = scheduler.advance(
            now: 38,
            candidates: [c1, c2, c3],
            currentHeroID: "t1",
            playbackTimes: ["t1": 48, "t2": 48, "t3": 17],
            currentStyle: .stageRail
        )
        #expect(dCount.anticipation?.upcomingHeroID == "t2")
        #expect(dCount.anticipation?.displaySeconds == 2)

        // At t=40: promotes t2 and puts t1 on cooldown until 75
        let dPromote = scheduler.advance(
            now: 40,
            candidates: [c1, c2, c3],
            currentHeroID: "t1",
            playbackTimes: ["t1": 50, "t2": 50, "t3": 19],
            currentStyle: .stageRail
        )
        #expect(dPromote.promotedHeroID == "t2")
        #expect(dPromote.anticipation == nil)

        // Manual interaction pauses auto-director for 20s
        scheduler.noteManualInteraction(now: 45)
        let dPaused = scheduler.advance(
            now: 60,
            candidates: [c1, c2, c3],
            currentHeroID: "t2",
            playbackTimes: ["t1": 50, "t2": 60, "t3": 20],
            currentStyle: .stageRail
        )
        #expect(dPaused.isPausedByManualOverride)
        #expect(dPaused.promotedHeroID == nil)

        // Random Cruise fallback with styleDrift enabled
        let randomScheduler = DirectorScheduler(
            config: DirectorConfig(mode: .randomCruise, randomIntervalSec: 15, anticipationWindowSec: 0, styleDriftEnabled: true),
            rng: { 0.0 }
        )
        let p1 = randomScheduler.forceNextCut(now: 0, candidates: [c1, c2], currentHeroID: "t1", playbackTimes: [:], currentStyle: .stageRail)
        let p2 = randomScheduler.forceNextCut(now: 1, candidates: [c1, c2], currentHeroID: "t2", playbackTimes: [:], currentStyle: .stageRail)
        let p3 = randomScheduler.forceNextCut(now: 2, candidates: [c1, c2], currentHeroID: "t1", playbackTimes: [:], currentStyle: .stageRail)
        #expect(p1.promotedHeroID == "t2")
        #expect(p2.promotedHeroID == "t1")
        #expect(p3.suggestedStyle == .grid)
    }

    @Test("FavoritesStore, TasteProfileStore, FeedConfigStore, and LaunchdPlistGenerator round-trip cleanly")
    func storesAndPersistence() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tw-stores-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let srcDir = tmp.appendingPathComponent("Source", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)

        let videoURL = srcDir.appendingPathComponent("synth_one.mp4")
        let sidecarURL = srcDir.appendingPathComponent("synth_one.info.json")
        try Data("video-bytes".utf8).write(to: videoURL)
        try Data("""
        {"title":"Synth One","uploader":"Studio Alpha","tags":["nature","4k"],"categories":["Demo"],"duration":420}
        """.utf8).write(to: sidecarURL)

        let favRoot = tmp.appendingPathComponent("WallTube", isDirectory: true)
        let favStore = FavoritesStore(rootDirectory: favRoot)

        // Clone favorite + sidecar + collection + super-favorite + bookmark
        let rec = try favStore.addFavorite(videoURL: videoURL, collection: "Highlights", superFavorite: true)
        #expect(rec.isSuperFavorite)
        #expect(rec.collections == ["Highlights"])
        #expect(FileManager.default.fileExists(atPath: favStore.favoritesDirectory.appendingPathComponent("synth_one.mp4").path))
        #expect(FileManager.default.fileExists(atPath: favStore.favoritesDirectory.appendingPathComponent("synth_one.info.json").path))

        let bm = try favStore.addBookmark(filename: "synth_one.mp4", time: 92.5, label: "1:32")
        #expect(bm.label == "1:32")

        // Reload verifies atomic JSON persistence
        let reloaded = FavoritesStore(rootDirectory: favRoot)
        let reloadedRec = try #require(reloaded.record(for: "synth_one.mp4"))
        #expect(reloadedRec.isSuperFavorite)
        #expect(reloadedRec.bookmarks.count == 1)
        #expect(reloadedRec.collections == ["Highlights"])

        // Metadata & auto-filter chips
        let meta = FavoritesStore.readSidecarMetadata(for: videoURL)
        #expect(meta.uploader == "Studio Alpha")
        #expect(meta.tags == ["nature", "4k"])
        let annotated = [SidecarAnnotatedVideo(url: videoURL, duration: 420, metadata: meta, record: reloadedRec)]
        #expect(FavoritesStore.filterItems(annotated, by: .hasBookmarks).count == 1)
        #expect(FavoritesStore.filterItems(annotated, by: .superFavorites).count == 1)
        #expect(FavoritesStore.filterItems(annotated, by: .shortUnder10m).count == 1)
        #expect(FavoritesStore.filterItems(annotated, by: .long10mPlus).isEmpty)
        #expect(FavoritesStore.filterItems(annotated, by: .channel("Studio Alpha")).count == 1)
        #expect(FavoritesStore.filterItems(annotated, by: .tag("nature")).count == 1)
        let chips = FavoritesStore.availableFilterChips(for: annotated)
        #expect(chips.contains(.channel("Studio Alpha")))
        #expect(chips.contains(.tag("4k")))

        // Trash + undo restore (on cloned copy so test stays clean)
        let trashTarget = favStore.favoritesDirectory.appendingPathComponent("synth_one.mp4")
        let undo = try favStore.moveToTrash(videoURL: trashTarget)
        #expect(!FileManager.default.fileExists(atPath: trashTarget.path))
        try favStore.restoreFromTrash(undo)
        #expect(FileManager.default.fileExists(atPath: trashTarget.path))
        #expect(favStore.record(for: "synth_one.mp4")?.bookmarks.count == 1)

        // Taste profile scoring: +2 favorite, +1 bookmark, -1 trash
        let taste = TasteProfileStore(fileURL: tmp.appendingPathComponent("taste-profile.json"))
        taste.recordFavorite(tags: ["nature", "4k"], channel: "Studio Alpha")
        taste.recordBookmark(tags: ["nature"], channel: "Studio Alpha")
        taste.recordTrash(tags: ["4k"], channel: nil)
        #expect(taste.scoreCandidate(tags: ["nature", "4k"], channel: "Studio Alpha") == 7.0) // (2+1) + (2-1) + (2+1) = 7

        // FeedConfigStore + external provider discovery + launchd plist
        let support = tmp.appendingPathComponent("Support", isDirectory: true)
        let providersDir = support.appendingPathComponent("FeedProviders", isDirectory: true)
        try FileManager.default.createDirectory(at: providersDir, withIntermediateDirectories: true)
        try Data("""
        {"id":"example-feed","name":"Example Feed","summary":"Generic provider","queryTemplate":"ytsearch9:{query}","defaultCount":9,"defaultMaxHeight":1080}
        """.utf8).write(to: providersDir.appendingPathComponent("example.json"))

        let feedStore = FeedConfigStore(supportDirectory: support)
        let doc = TubeWallFeedsDocument(
            feeds: [FeedItemConfig(name: "Docs & Talks", queryOrURL: "ytsearch9:swift&macos", tags: ["dev"], dailyCount: 16, maxHeight: 720, deliveryMode: .offlineNightly, keepDays: 14)],
            scheduleHour: 3,
            scheduleMinute: 15,
            scheduleEnabled: true,
            boostSimilarToFavorites: true,
            trimWindowSeconds: 60
        )
        try feedStore.save(doc)
        let loadedDoc = feedStore.load()
        #expect(loadedDoc == doc)
        #expect(feedStore.discoverExternalProviders().first?.id == "example-feed")

        let plist = LaunchdPlistGenerator.generatePlistXML(
            document: loadedDoc,
            feedsConfigPath: feedStore.fileURL.path,
            outputDirectoryPath: tmp.appendingPathComponent("Feeds").path
        )
        #expect(plist.contains("com.scenaplayer.tubewall.feeds"))
        #expect(plist.contains("<integer>3</integer>"))
        #expect(plist.contains("<integer>15</integer>"))
        #expect(plist.contains("swift&amp;macos"))
    }

    @Test("TubeWallPlugin registers .workspaceStage & .settingsPane, queries host helpers, and toggles live")
    @MainActor
    func tubeWallPluginLifecycleAndHostHelpers() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tw-plugin-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mediaDir = tmp.appendingPathComponent("Media", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        let videoURL = mediaDir.appendingPathComponent("sample.mp4")
        try Data("fake".utf8).write(to: videoURL)

        let pluginDir = tmp.appendingPathComponent("Plugins/mock-overlay", isDirectory: true)
        try FileManager.default.createDirectory(at: pluginDir.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try Data("""
        {
          "id": "com.example.plugin.overlay",
          "name": "Mock Overlay",
          "version": "1.0.0",
          "summary": "Returns curve for inspectMedia",
          "capabilities": ["playerOverlay"],
          "executablePath": "bin/mock-overlay"
        }
        """.utf8).write(to: pluginDir.appendingPathComponent("plugin.json"))
        let scriptURL = pluginDir.appendingPathComponent("bin/mock-overlay")
        try Data("""
        #!/usr/bin/env python3
        import json, sys
        req = json.loads(sys.stdin.read())
        print(json.dumps({
          "jsonrpc": "2.0",
          "id": req["id"],
          "result": {
            "overlay": {
              "kind": "timelineCurve",
              "points": [0.1, 0.9, 0.2],
              "markers": [{"time": 15.0, "normalizedX": 0.5, "intensity": 0.9, "label": "0:15"}]
            }
          }
        }))
        """.utf8).write(to: scriptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let manager = PluginManager(appSupportDir: tmp)
        let lib = LibraryPlugin()
        let wall = TubeWallPlugin(
            favoritesRootDirectory: tmp.appendingPathComponent("WallTube"),
            tasteProfileURL: tmp.appendingPathComponent("taste-profile.json"),
            feedSupportDirectory: tmp
        )
        manager.register(lib)
        manager.register(wall)
        manager.discoverExternalPlugins()

        lib.store.addFolder(mediaDir)
        for _ in 0..<20 where lib.store.items.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(manager.isEnabled(TubeWallPlugin.pluginID))
        #expect(manager.workspaceStagePlugins.count == 1)
        #expect(manager.settingsTabs.count == 1)
        #expect(manager.settingsTabs.first?.title == "Video Wall")
        #expect(manager.sidebarItem(id: TubeWallPlugin.stageSidebarID) != nil)
        #expect(manager.workspaceStagePlugin(forSidebarItemID: TubeWallPlugin.stageSidebarID)?.manifest.id == TubeWallPlugin.pluginID)
        #expect(wall.makeWorkspaceStageView() != nil)

        // Verify PluginHostContext stays alive for TubeWall and populates visibleTiles from LibraryPlugin!
        wall.controller.refreshSources()
        for _ in 0..<40 where wall.controller.visibleTiles.isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(wall.controller.visibleTiles.count == 1)
        #expect(manager.libraryFolders().contains(mediaDir.standardizedFileURL))
        #expect(manager.libraryItems().contains(videoURL.standardizedFileURL))
        let inspected = await manager.inspectMedia(url: videoURL, duration: 30)
        #expect(inspected?.overlay?.points == [0.1, 0.9, 0.2])
        #expect(inspected?.overlay?.markers?.first?.time == 15.0)
        // Confirm side-effect-free query did NOT mutate main Cinema player's overlay state.
        let ext = try #require(manager.plugin(id: "com.example.plugin.overlay") as? ExternalStdioPlugin)
        #expect(ext.state.overlay == nil)

        // Live toggle OFF removes TubeWall from sidebar, workspaceStagePlugins, and settingsTabs.
        manager.setPluginEnabled(TubeWallPlugin.pluginID, enabled: false)
        #expect(!manager.isEnabled(TubeWallPlugin.pluginID))
        #expect(manager.workspaceStagePlugins.isEmpty)
        #expect(manager.settingsTabs.isEmpty)
        #expect(manager.sidebarItem(id: TubeWallPlugin.stageSidebarID) == nil)
    }

    @Test("TubeWallPlugin exposes observable isAnyTilePlaying across start, pause, stage toggle, and detach")
    @MainActor
    func isAnyTilePlayingTransitions() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("up2-wall-play-\(UUID().uuidString)", isDirectory: true)
        let mediaDir = tmp.appendingPathComponent("Videos", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let v1 = mediaDir.appendingPathComponent("one.mp4")
        let v2 = mediaDir.appendingPathComponent("two.mp4")
        try Data("fake".utf8).write(to: v1)
        try Data("fake".utf8).write(to: v2)

        let wall = TubeWallPlugin(
            favoritesRootDirectory: tmp.appendingPathComponent("WallTube"),
            tasteProfileURL: tmp.appendingPathComponent("taste-profile.json"),
            feedSupportDirectory: tmp
        )
        let controller = wall.controller
        #expect(!wall.isAnyTilePlaying)
        #expect(controller.playingTileCount == 0)

        let observedChange = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = wall.isAnyTilePlaying
        } onChange: {
            observedChange.withLock { $0 = true }
        }

        // Inactive stage with tiles does not report playing.
        controller.addManualFolder(mediaDir)
        for _ in 0..<40 where controller.visibleTiles.count < 2 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(controller.visibleTiles.count == 2)
        #expect(controller.visibleTiles.allSatisfy { !$0.isPlaying })
        #expect(!wall.isAnyTilePlaying)
        #expect(!observedChange.withLock { $0 })

        // Activating stage starts tiles and flips isAnyTilePlaying -> true.
        controller.setStageActive(true)
        #expect(wall.isAnyTilePlaying)
        #expect(controller.playingTileCount == 2)
        #expect(observedChange.withLock { $0 })

        // Pausing one of two tiles stays true with count == 1.
        controller.visibleTiles[0].togglePlayPause()
        #expect(wall.isAnyTilePlaying)
        #expect(controller.playingTileCount == 1)

        // Pausing last tile flips false with count == 0.
        let observedStop = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = controller.isAnyTilePlaying
        } onChange: {
            observedStop.withLock { $0 = true }
        }
        controller.visibleTiles[1].togglePlayPause()
        #expect(!wall.isAnyTilePlaying)
        #expect(controller.playingTileCount == 0)
        #expect(observedStop.withLock { $0 })

        // Resuming one tile flips true again.
        controller.visibleTiles[0].togglePlayPause()
        #expect(wall.isAnyTilePlaying)
        #expect(controller.playingTileCount == 1)

        // Leaving stage clears isAnyTilePlaying immediately.
        controller.setStageActive(false)
        #expect(!wall.isAnyTilePlaying)
        #expect(controller.playingTileCount == 0)

        // Re-entering stage restores playing state for active tile(s).
        controller.setStageActive(true)
        #expect(wall.isAnyTilePlaying)

        // Detaching tears down all tiles and leaves isAnyTilePlaying false.
        controller.detach()
        #expect(!wall.isAnyTilePlaying)
        #expect(controller.playingTileCount == 0)
        #expect(!controller.isStageActive)
    }

    @Test("Track B audit: TubeWall favorites scan matches supported MP4/MOV/M4V extensions")
    func favoritesScanMatchesSupportedExtensions() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("scena-wall-fav-exts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        for name in ["a.mp4", "b.mov", "c.m4v", "d.mkv", "e.webm", "f.avi", "g.ts"] {
            try Data("x".utf8).write(to: dir.appendingPathComponent(name))
        }
        let scanned = WallStageController.scanFavoriteVideoURLsOffMain(in: dir).map(\.lastPathComponent)
        #expect(scanned == ["a.mp4", "b.mov", "c.m4v"])
    }

    @Test("X-12: Favorites path defaults to ~/Movies/Scena/Favorites with populated legacy fallback and override precedence")
    @MainActor
    func favoritesPathMigrationAndFallback() throws {
        let fm = FileManager.default
        let fakeHome = fm.temporaryDirectory
            .appendingPathComponent("scena-x12-home-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: fakeHome) }
        try fm.createDirectory(at: fakeHome, withIntermediateDirectories: true)

        let preferredRoot = fakeHome.appendingPathComponent("Movies/Scena", isDirectory: true).standardizedFileURL
        let preferredFavs = preferredRoot.appendingPathComponent("Favorites", isDirectory: true).standardizedFileURL
        let legacyRoot = fakeHome.appendingPathComponent("Movies/WallTube", isDirectory: true).standardizedFileURL
        let legacyFavs = legacyRoot.appendingPathComponent("Favorites", isDirectory: true).standardizedFileURL
        let customFavs = fakeHome.appendingPathComponent("CustomFavs", isDirectory: true).standardizedFileURL

        // 1. Fresh install -> ~/Movies/Scena/Favorites
        #expect(FavoritesStore.resolveDefaultRootDirectory(homeDirectory: fakeHome).standardizedFileURL == preferredRoot)

        // 2. Legacy folder exists with only hidden file -> still ~/Movies/Scena/Favorites
        try fm.createDirectory(at: legacyFavs, withIntermediateDirectories: true)
        try Data("hidden".utf8).write(to: legacyFavs.appendingPathComponent(".DS_Store"))
        #expect(FavoritesStore.resolveDefaultRootDirectory(homeDirectory: fakeHome).standardizedFileURL == preferredRoot)

        // 3. Legacy folder populated while Scena/Favorites missing -> falls back to ~/Movies/WallTube/Favorites
        try Data("video".utf8).write(to: legacyFavs.appendingPathComponent("legacy.mp4"))
        #expect(FavoritesStore.resolveDefaultRootDirectory(homeDirectory: fakeHome).standardizedFileURL == legacyRoot)

        // 4. Empty Scena/Favorites directory still falls back to populated legacy folder.
        try fm.createDirectory(at: preferredFavs, withIntermediateDirectories: true)
        #expect(FavoritesStore.resolveDefaultRootDirectory(homeDirectory: fakeHome).standardizedFileURL == legacyRoot)

        // 5. Explicit override always wins even when legacy folder is populated.
        #expect(
            FavoritesStore.resolveDefaultRootDirectory(
                homeDirectory: fakeHome,
                explicitFavoritesDirOverride: customFavs.path
            ).standardizedFileURL == customFavs
        )

        // 6. Both populated -> prefers ~/Movies/Scena/Favorites.
        try Data("video".utf8).write(to: preferredFavs.appendingPathComponent("new.mp4"))
        #expect(FavoritesStore.resolveDefaultRootDirectory(homeDirectory: fakeHome).standardizedFileURL == preferredRoot)

        // 7. WallStageController loadSettings respects unflagged legacy default vs explicit override.
        try fm.removeItem(at: preferredFavs.appendingPathComponent("new.mp4"))
        let supportDir = fakeHome.appendingPathComponent("Support", isDirectory: true)
        try fm.createDirectory(at: supportDir, withIntermediateDirectories: true)
        let settingsDir = supportDir.appendingPathComponent("plugin-settings", isDirectory: true)
        let context = PluginHostContext(
            pluginID: TubeWallPlugin.pluginID,
            settingsDirectoryURL: settingsDir,
            snapshotProvider: { PlaybackSnapshot() },
            actions: PluginHostActions()
        )
        let settingsStore = context.settingsStore

        // Persist an old unflagged legacy default path: with populated legacy folder, it resolves to legacy.
        let legacyJSON = """
        {
          "layoutStyle": "stageRail",
          "directorMode": "smartHeat",
          "sourceMode": "libraryFolders",
          "minHoldSec": 12,
          "maxHoldSec": 35,
          "cooldownSec": 35,
          "preCueEnabled": true,
          "audioCrossfadeEnabled": false,
          "styleDriftEnabled": false,
          "randomIntervalSec": 18,
          "favoritesDirPath": "\(legacyFavs.path)",
          "manualFolderPaths": [],
          "globalMuted": true,
          "knownCollections": ["Highlights"]
        }
        """
        try fm.createDirectory(at: settingsStore.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(legacyJSON.utf8).write(to: settingsStore.fileURL)

        let controllerLegacy = WallStageController(
            favoritesRootDirectory: preferredRoot,
            tasteProfileURL: supportDir.appendingPathComponent("taste.json"),
            feedSupportDirectory: supportDir,
            hasInjectedFavoritesRoot: false,
            launchdPlistURL: supportDir.appendingPathComponent("test.plist"),
            allowLaunchctl: false
        )
        defer { controllerLegacy.detach() }
        controllerLegacy.defaultHomeDirectory = fakeHome
        controllerLegacy.attach(context: context)
        #expect(controllerLegacy.favoritesStore.favoritesDirectory.standardizedFileURL == legacyFavs)
        #expect(controllerLegacy.favoritesDirPath == legacyFavs.path)

        // Removing the legacy video migrates unflagged legacy default forward to ~/Movies/Scena/Favorites.
        try fm.removeItem(at: legacyFavs.appendingPathComponent("legacy.mp4"))
        let controllerMigrated = WallStageController(
            favoritesRootDirectory: legacyRoot,
            tasteProfileURL: supportDir.appendingPathComponent("taste.json"),
            feedSupportDirectory: supportDir,
            hasInjectedFavoritesRoot: false,
            launchdPlistURL: supportDir.appendingPathComponent("test.plist"),
            allowLaunchctl: false
        )
        defer { controllerMigrated.detach() }
        controllerMigrated.defaultHomeDirectory = fakeHome
        controllerMigrated.attach(context: context)
        #expect(controllerMigrated.favoritesStore.favoritesDirectory.standardizedFileURL == preferredFavs)
        #expect(controllerMigrated.favoritesDirPath == preferredFavs.path)

        // Explicit override (even back to an empty WallTube/Favorites) is persisted and honored.
        controllerMigrated.updateFavoritesDirectory(legacyFavs)
        let controllerOverride = WallStageController(
            favoritesRootDirectory: preferredRoot,
            tasteProfileURL: supportDir.appendingPathComponent("taste.json"),
            feedSupportDirectory: supportDir,
            hasInjectedFavoritesRoot: false,
            launchdPlistURL: supportDir.appendingPathComponent("test.plist"),
            allowLaunchctl: false
        )
        defer { controllerOverride.detach() }
        controllerOverride.defaultHomeDirectory = fakeHome
        controllerOverride.attach(context: context)
        #expect(controllerOverride.favoritesStore.favoritesDirectory.standardizedFileURL == legacyFavs)
        #expect(controllerOverride.favoritesDirPath == legacyFavs.path)
    }
}

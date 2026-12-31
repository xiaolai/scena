import Foundation
import RatingsCore

/// Pure cross-platform rectangle value type (zero UI framework imports).
public struct WallRect: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var midX: Double { x + width * 0.5 }
    public var midY: Double { y + height * 0.5 }
    public var isEmpty: Bool { width <= 0 || height <= 0 }
}

/// Supported TubeWall multi-stream layout styles.
public enum WallLayoutStyle: String, CaseIterable, Codable, Sendable, Identifiable {
    case grid
    case stageRail
    case dualHero
    case spotlight

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .grid: return "Grid"
        case .stageRail: return "Stage + Rail"
        case .dualHero: return "Dual Hero"
        case .spotlight: return "Spotlight"
        }
    }

    public var systemImage: String {
        switch self {
        case .grid: return "square.grid.2x2"
        case .stageRail: return "rectangle.split.2x1"
        case .dualHero: return "display.2"
        case .spotlight: return "rectangle.fill"
        }
    }

    public static func parse(_ raw: String) -> WallLayoutStyle? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "grid": return .grid
        case "stagerail", "stage-rail", "stage_rail", "stage": return .stageRail
        case "dualhero", "dual-hero", "dual_hero", "dual": return .dualHero
        case "spotlight", "solo": return .spotlight
        default: return nil
        }
    }
}

/// Deterministic layout output for one tile inside a wall canvas.
public struct WallTileFrame: Codable, Sendable, Equatable {
    public let index: Int
    public let rect: WallRect
    public let zIndex: Double
    public let cornerRadius: Double
    public let isHero: Bool

    public init(index: Int, rect: WallRect, zIndex: Double, cornerRadius: Double, isHero: Bool) {
        self.index = index
        self.rect = rect
        self.zIndex = zIndex
        self.cornerRadius = cornerRadius
        self.isHero = isHero
    }
}

/// Deterministic, pure-Foundation multi-stream layout solver ready for cross-platform ports.
public enum WallGeometry {
    public static let defaultMaxTilesPerPage = 16
    public static let defaultHeroWidthRatio = 0.74
    public static let targetTileAspect = 16.0 / 9.0

    /// Returns the tile index range for a paginated grid (max 4x4 = 16 tiles per page).
    public static func pageRange(
        totalCount: Int,
        page: Int,
        maxPerPage: Int = defaultMaxTilesPerPage
    ) -> Range<Int> {
        guard totalCount > 0, maxPerPage > 0 else { return 0..<0 }
        let pageCount = max(1, (totalCount + maxPerPage - 1) / maxPerPage)
        let clampedPage = max(0, min(pageCount - 1, page))
        let start = clampedPage * maxPerPage
        let end = min(totalCount, start + maxPerPage)
        return start..<end
    }

    public static func totalPages(totalCount: Int, maxPerPage: Int = defaultMaxTilesPerPage) -> Int {
        guard totalCount > 0, maxPerPage > 0 else { return 1 }
        return max(1, (totalCount + maxPerPage - 1) / maxPerPage)
    }

    /// Computes optimal `(columns, rows)` for an aspect-aware grid capped at `4x4`.
    public static func gridDimensions(
        count: Int,
        canvasWidth: Double,
        canvasHeight: Double,
        fixedGrid: Int? = nil
    ) -> (columns: Int, rows: Int) {
        let clampedCount = max(1, min(defaultMaxTilesPerPage, count))
        if let fixedGrid {
            let side = max(1, min(4, fixedGrid))
            return (side, side)
        }
        if clampedCount == 1 { return (1, 1) }
        if clampedCount == 2 && canvasWidth >= canvasHeight {
            return (2, 1)
        }

        let safeW = max(1, canvasWidth)
        let safeH = max(1, canvasHeight)
        var bestCols = 1
        var bestRows = clampedCount
        var bestScore = -Double.infinity

        for cols in 1...4 {
            let rows = Int(ceil(Double(clampedCount) / Double(cols)))
            guard rows <= 4 else { continue }
            let cellW = safeW / Double(cols)
            let cellH = safeH / Double(rows)
            let cellAspect = cellW / max(1, cellH)
            let aspectRatio = max(cellAspect / targetTileAspect, targetTileAspect / cellAspect)
            let fillArea = min(cellW, cellH * targetTileAspect) * min(cellH, cellW / targetTileAspect)
            let wastedCells = Double(cols * rows - clampedCount)
            let score = fillArea / (aspectRatio * (1.0 + wastedCells * 0.08))
            if score > bestScore {
                bestScore = score
                bestCols = cols
                bestRows = rows
            }
        }
        return (bestCols, bestRows)
    }

    /// Computes tile frames for the primary window canvas.
    ///
    /// - Note: For `.dualHero`, this returns the full **Grid** layout for the Wall display, while
    ///   `heroDisplayFrame(canvasWidth:canvasHeight:)` computes the 100% Hero output for the other display.
    public static func computeFrames(
        count: Int,
        style: WallLayoutStyle,
        canvasWidth: Double,
        canvasHeight: Double,
        heroIndex: Int = 0,
        fixedGrid: Int? = nil,
        gutter: Double = 10.0,
        tileRadius: Double = 12.0,
        heroRadius: Double = 14.0,
        heroWidthRatio: Double = defaultHeroWidthRatio
    ) -> [WallTileFrame] {
        guard count > 0, canvasWidth > 0, canvasHeight > 0 else { return [] }
        let bridge = try! ScenaCoreBridge.requireShared()
        var payload: [String: Any] = [
            "count": count,
            "style": style.rawValue,
            "canvasWidth": canvasWidth,
            "canvasHeight": canvasHeight,
            "heroIndex": heroIndex,
            "gutter": gutter,
            "tileRadius": tileRadius,
            "heroRadius": heroRadius,
            "heroWidthRatio": heroWidthRatio,
            "fullBleedSpotlight": true
        ]
        if let fixedGrid { payload["fixedGrid"] = fixedGrid }
        if let res = try? bridge.dispatch(op: "wall.compute_frames", payload: payload),
           let rawFrames = res["frames"] as? [[String: Any]] {
            return rawFrames.compactMap { item in
                guard let idx = (item["index"] as? NSNumber)?.intValue,
                      let rect = item["rect"] as? [String: Any],
                      let x = (rect["x"] as? NSNumber)?.doubleValue,
                      let y = (rect["y"] as? NSNumber)?.doubleValue,
                      let w = (rect["width"] as? NSNumber)?.doubleValue,
                      let h = (rect["height"] as? NSNumber)?.doubleValue,
                      let z = (item["zIndex"] as? NSNumber)?.doubleValue,
                      let r = (item["cornerRadius"] as? NSNumber)?.doubleValue,
                      let isHero = item["isHero"] as? Bool else { return nil }
                return WallTileFrame(
                    index: idx,
                    rect: WallRect(x: x, y: y, width: w, height: h),
                    zIndex: z,
                    cornerRadius: r,
                    isHero: isHero
                )
            }
        }
        fatalError("wall.compute_frames failed in Rust core")
    }

    public static func computeCrossfade(t: Double, targetVolumePercent: Double = 100.0) -> (fadeOut: Double, fadeIn: Double) {
        let bridge = try! ScenaCoreBridge.requireShared()
        guard let res = try? bridge.dispatch(
            op: "wall.compute_crossfade",
            payload: ["t": t, "targetVolumePercent": targetVolumePercent]
        ),
        let fadeOut = (res["fadeOutVolume"] as? NSNumber)?.doubleValue,
        let fadeIn = (res["fadeInVolume"] as? NSNumber)?.doubleValue else {
            fatalError("wall.compute_crossfade failed in Rust core")
        }
        return (fadeOut, fadeIn)
    }

    public static func computeTrimWindow(
        currentSeconds: Double,
        totalDurationSeconds: Double,
        halfWindowSeconds: Double = 30.0
    ) -> (startSeconds: Double, durationSeconds: Double) {
        let bridge = try! ScenaCoreBridge.requireShared()
        guard let res = try? bridge.dispatch(
            op: "wall.compute_trim_window",
            payload: [
                "currentSeconds": currentSeconds,
                "totalDurationSeconds": totalDurationSeconds,
                "halfWindowSeconds": halfWindowSeconds
            ]
        ),
        let start = (res["startSeconds"] as? NSNumber)?.doubleValue,
        let duration = (res["durationSeconds"] as? NSNumber)?.doubleValue else {
            fatalError("wall.compute_trim_window failed in Rust core")
        }
        return (start, duration)
    }

    /// Full-bleed 100% Hero frame used by Display 2 in Dual-Display Hero mode.
    public static func heroDisplayFrame(canvasWidth: Double, canvasHeight: Double) -> WallTileFrame {
        WallTileFrame(
            index: 0,
            rect: WallRect(x: 0, y: 0, width: max(0, canvasWidth), height: max(0, canvasHeight)),
            zIndex: 10,
            cornerRadius: 0,
            isHero: true
        )
    }
}

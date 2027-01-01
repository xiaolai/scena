import Foundation

/// Active video picture rectangle detected by `libmpv` `cropdetect` in decoded pixel coordinates.
public struct VideoCropRect: Codable, Equatable, Sendable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// Formats as libmpv `video-crop` syntax (`WxH+X+Y`).
    public var mpvCropString: String {
        "\(width)x\(height)+\(x)+\(y)"
    }

    /// Formats as FFmpeg `lavfi` crop filter spec (`lavfi=[crop=W:H:X:Y]`).
    public var lavfiCropFilterSpec: String {
        "lavfi=[crop=\(width):\(height):\(x):\(y)]"
    }

    public func isApproximatelyEqual(to other: VideoCropRect, tolerance: Int) -> Bool {
        abs(x - other.x) <= tolerance
            && abs(y - other.y) <= tolerance
            && abs(width - other.width) <= tolerance
            && abs(height - other.height) <= tolerance
    }

    public func isFullFrame(frameWidth: Int, frameHeight: Int, tolerance: Int = CropDetectStabilityFilter.tolerancePx) -> Bool {
        abs(x) <= tolerance
            && abs(y) <= tolerance
            && abs(width - frameWidth) <= tolerance
            && abs(height - frameHeight) <= tolerance
    }
}

/// Requires consecutive matching frames within pixel tolerance and minimum active area
/// before committing a `cropdetect` rectangle to `video-crop`.
public struct CropDetectStabilityFilter: Sendable, Equatable {
    public static let filterLabel = "scena_crop"
    public static let filterSpec = "lavfi=[cropdetect=limit=24:round=2:reset=0]"
    public static let labeledFilterSpec = "@\(filterLabel):\(filterSpec)"
    public static let requiredConsecutiveFrames = 5
    public static let tolerancePx = 2
    public static let minAreaFraction = 0.40

    public private(set) var candidateRect: VideoCropRect?
    public private(set) var consecutiveMatchCount: Int = 0
    public private(set) var activeCropRect: VideoCropRect?

    public init() {}

    public mutating func reset() {
        candidateRect = nil
        consecutiveMatchCount = 0
        activeCropRect = nil
    }

    /// Parses FFmpeg/mpv `vf-metadata/scena_crop` JSON object into a `VideoCropRect`.
    public static func parseMetadataJSON(_ json: String) -> VideoCropRect? {
        guard let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            return nil
        }
        func intValue(_ key: String) -> Int? {
            if let num = dict[key] as? NSNumber {
                return num.intValue
            }
            if let str = dict[key] as? String, let parsed = Int(str.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return parsed
            }
            return nil
        }
        if let x = intValue("lavfi.cropdetect.x"),
           let y = intValue("lavfi.cropdetect.y"),
           let w = intValue("lavfi.cropdetect.w"),
           let h = intValue("lavfi.cropdetect.h"),
           w > 0, h > 0, x >= 0, y >= 0 {
            return VideoCropRect(x: x, y: y, width: w, height: h)
        }
        if let cropRaw = dict["lavfi.cropdetect.crop"] as? String {
            return parseCropString(cropRaw)
        }
        return nil
    }

    /// Parses `"w:h:x:y"` cropdetect format.
    public static func parseCropString(_ raw: String) -> VideoCropRect? {
        let parts = raw.split(separator: ":").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard parts.count == 4,
              let w = Int(parts[0]),
              let h = Int(parts[1]),
              let x = Int(parts[2]),
              let y = Int(parts[3]),
              w > 0, h > 0, x >= 0, y >= 0 else {
            return nil
        }
        return VideoCropRect(x: x, y: y, width: w, height: h)
    }

    /// Ingests one detected rectangle. Returns a newly stabilized crop rect when ready to apply,
    /// or `nil` while waiting for agreement, already applied, or rejected by bounds/area guards.
    public mutating func ingest(rect: VideoCropRect, frameWidth: Int, frameHeight: Int) -> VideoCropRect? {
        guard frameWidth > 0,
              frameHeight > 0,
              rect.width > 0,
              rect.height > 0,
              rect.x >= 0,
              rect.y >= 0,
              rect.x + rect.width <= frameWidth + 1,
              rect.y + rect.height <= frameHeight + 1 else {
            candidateRect = nil
            consecutiveMatchCount = 0
            return nil
        }

        let activeArea = Double(rect.width) * Double(rect.height)
        let frameArea = Double(frameWidth) * Double(frameHeight)
        guard activeArea >= Self.minAreaFraction * frameArea else {
            candidateRect = nil
            consecutiveMatchCount = 0
            return nil
        }

        if let candidate = candidateRect,
           rect.isApproximatelyEqual(to: candidate, tolerance: Self.tolerancePx) {
            consecutiveMatchCount += 1
        } else {
            candidateRect = rect
            consecutiveMatchCount = 1
        }

        guard consecutiveMatchCount >= Self.requiredConsecutiveFrames else {
            return nil
        }

        if let current = activeCropRect,
           rect.isApproximatelyEqual(to: current, tolerance: Self.tolerancePx) {
            return nil
        }

        activeCropRect = rect
        return rect
    }
}

import Foundation

public struct ScenaWindowRect: Codable, Sendable, Equatable {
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
}

public struct ScenaWindowSize: Codable, Sendable, Equatable {
    public let width: Double
    public let height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }
}

public struct ScenaWindowInsets: Codable, Sendable, Equatable {
    public let left: Double
    public let right: Double
    public let top: Double
    public let bottom: Double

    public init(left: Double = 0, right: Double = 0, top: Double = 0, bottom: Double = 0) {
        self.left = left
        self.right = right
        self.top = top
        self.bottom = bottom
    }

    public static let zero = ScenaWindowInsets()
}

public enum ScenaSizingPolicy: String, Codable, Sendable, Equatable {
    case preserveArea = "preserve_area"
    case scale1x = "scale_1x"
    case scale2x = "scale_2x"
    case maxFit = "max_fit"
}

public enum ScenaDraggedEdge: String, Codable, Sendable, Equatable {
    case left
    case right
    case top
    case bottom
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight
    case auto
}

public struct ScenaFitVideoAspectRequest: Codable, Sendable, Equatable {
    public let videoDw: Double
    public let videoDh: Double
    public let rotationDeg: Int
    public let aspectOverride: String?
    public let cropRect: ScenaWindowRect?
    public let currentWindowRect: ScenaWindowRect
    public let chromeInsets: ScenaWindowInsets
    public let osBorderInsets: ScenaWindowSize
    public let workAreaRect: ScenaWindowRect
    public let minStageSize: ScenaWindowSize
    public let maxStageSize: ScenaWindowSize?
    public let maxFillFraction: Double
    public let sizingPolicy: ScenaSizingPolicy
    public let preferredStageArea: Double?
    public let lastFittedRatio: Double?
    public let epsilon: Double
    public let force: Bool

    public init(
        videoDw: Double,
        videoDh: Double,
        rotationDeg: Int = 0,
        aspectOverride: String? = nil,
        cropRect: ScenaWindowRect? = nil,
        currentWindowRect: ScenaWindowRect,
        chromeInsets: ScenaWindowInsets = .zero,
        osBorderInsets: ScenaWindowSize = ScenaWindowSize(width: 0, height: 0),
        workAreaRect: ScenaWindowRect,
        minStageSize: ScenaWindowSize,
        maxStageSize: ScenaWindowSize? = nil,
        maxFillFraction: Double = 0.88,
        sizingPolicy: ScenaSizingPolicy = .preserveArea,
        preferredStageArea: Double? = nil,
        lastFittedRatio: Double? = nil,
        epsilon: Double = 0.01,
        force: Bool = false
    ) {
        self.videoDw = videoDw
        self.videoDh = videoDh
        self.rotationDeg = rotationDeg
        self.aspectOverride = aspectOverride
        self.cropRect = cropRect
        self.currentWindowRect = currentWindowRect
        self.chromeInsets = chromeInsets
        self.osBorderInsets = osBorderInsets
        self.workAreaRect = workAreaRect
        self.minStageSize = minStageSize
        self.maxStageSize = maxStageSize
        self.maxFillFraction = maxFillFraction
        self.sizingPolicy = sizingPolicy
        self.preferredStageArea = preferredStageArea
        self.lastFittedRatio = lastFittedRatio
        self.epsilon = epsilon
        self.force = force
    }
}

public struct ScenaFitVideoAspectResponse: Codable, Sendable, Equatable {
    public let shouldResize: Bool
    public let reason: String
    public let effectiveRatio: Double
    public let targetStageSize: ScenaWindowSize
    public let targetWindowRect: ScenaWindowRect
    public let clampedByMinBounds: Bool
    public let clampedByScreen: Bool

    public init(
        shouldResize: Bool,
        reason: String,
        effectiveRatio: Double,
        targetStageSize: ScenaWindowSize,
        targetWindowRect: ScenaWindowRect,
        clampedByMinBounds: Bool,
        clampedByScreen: Bool
    ) {
        self.shouldResize = shouldResize
        self.reason = reason
        self.effectiveRatio = effectiveRatio
        self.targetStageSize = targetStageSize
        self.targetWindowRect = targetWindowRect
        self.clampedByMinBounds = clampedByMinBounds
        self.clampedByScreen = clampedByScreen
    }
}

public struct ScenaConstrainResizeRequest: Codable, Sendable, Equatable {
    public let proposedWindowRect: ScenaWindowRect
    public let draggedEdge: ScenaDraggedEdge
    public let effectiveRatio: Double
    public let chromeInsets: ScenaWindowInsets
    public let osBorderInsets: ScenaWindowSize
    public let workAreaRect: ScenaWindowRect
    public let minStageSize: ScenaWindowSize
    public let maxStageSize: ScenaWindowSize?
    public let anchorWindowRect: ScenaWindowRect?

    public init(
        proposedWindowRect: ScenaWindowRect,
        draggedEdge: ScenaDraggedEdge = .auto,
        effectiveRatio: Double,
        chromeInsets: ScenaWindowInsets = .zero,
        osBorderInsets: ScenaWindowSize = ScenaWindowSize(width: 0, height: 0),
        workAreaRect: ScenaWindowRect,
        minStageSize: ScenaWindowSize,
        maxStageSize: ScenaWindowSize? = nil,
        anchorWindowRect: ScenaWindowRect? = nil
    ) {
        self.proposedWindowRect = proposedWindowRect
        self.draggedEdge = draggedEdge
        self.effectiveRatio = effectiveRatio
        self.chromeInsets = chromeInsets
        self.osBorderInsets = osBorderInsets
        self.workAreaRect = workAreaRect
        self.minStageSize = minStageSize
        self.maxStageSize = maxStageSize
        self.anchorWindowRect = anchorWindowRect
    }
}

public struct ScenaConstrainResizeResponse: Codable, Sendable, Equatable {
    public let constrainedWindowRect: ScenaWindowRect
    public let stageSize: ScenaWindowSize
    public let clampedByMinBounds: Bool
    public let clampedByScreen: Bool

    public init(
        constrainedWindowRect: ScenaWindowRect,
        stageSize: ScenaWindowSize,
        clampedByMinBounds: Bool,
        clampedByScreen: Bool
    ) {
        self.constrainedWindowRect = constrainedWindowRect
        self.stageSize = stageSize
        self.clampedByMinBounds = clampedByMinBounds
        self.clampedByScreen = clampedByScreen
    }
}

extension ScenaCoreBridge {
    /// Computes the exact target window rect and inner video stage size via Rust core `window.fit_video_aspect`.
    public func fitVideoAspect(_ request: ScenaFitVideoAspectRequest) throws -> ScenaFitVideoAspectResponse {
        let payload = try Self.encodeWindowFitPayload(request, op: "window.fit_video_aspect")
        let response = try dispatch(op: "window.fit_video_aspect", payload: payload)
        return try Self.decodeWindowFitResponse(response, as: ScenaFitVideoAspectResponse.self, op: "window.fit_video_aspect")
    }

    /// Constrains an interactive window drag rect to the active video ratio via Rust core `window.constrain_resize`.
    public func constrainWindowResize(_ request: ScenaConstrainResizeRequest) throws -> ScenaConstrainResizeResponse {
        let payload = try Self.encodeWindowFitPayload(request, op: "window.constrain_resize")
        let response = try dispatch(op: "window.constrain_resize", payload: payload)
        return try Self.decodeWindowFitResponse(response, as: ScenaConstrainResizeResponse.self, op: "window.constrain_resize")
    }

    private static func encodeWindowFitPayload<T: Encodable>(_ value: T, op: String) throws -> [String: Any] {
        let data = try JSONEncoder().encode(value)
        guard let dict = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            throw ScenaCoreError(code: "invalidPayload", message: "\(op): encoded payload was not a JSON object")
        }
        return dict
    }

    private static func decodeWindowFitResponse<T: Decodable>(
        _ raw: [String: Any],
        as type: T.Type,
        op: String
    ) throws -> T {
        guard JSONSerialization.isValidJSONObject(raw) else {
            throw ScenaCoreError(code: "invalidResponse", message: "\(op): response was not valid JSON")
        }
        let data = try JSONSerialization.data(withJSONObject: raw, options: [])
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw ScenaCoreError(code: "invalidResponse", message: "\(op): \(error.localizedDescription)")
        }
    }
}

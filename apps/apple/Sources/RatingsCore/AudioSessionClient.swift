import Foundation

// MARK: - 3.1 audio_session.classify_channel

public enum ScenaAudioChannelKind: String, Codable, Sendable, Equatable {
    case audio
    case video
}

public struct ScenaClassifyChannelRequest: Codable, Sendable, Equatable {
    public let channelId: String?
    public let slug: String?
    public let title: String?
    public let mediaKind: String?
    public let category: String?
    public let isAudioOnly: Bool?

    public init(
        channelId: String? = nil,
        slug: String? = nil,
        title: String? = nil,
        mediaKind: String? = nil,
        category: String? = nil,
        isAudioOnly: Bool? = nil
    ) {
        self.channelId = channelId
        self.slug = slug
        self.title = title
        self.mediaKind = mediaKind
        self.category = category
        self.isAudioOnly = isAudioOnly
    }
}

public struct ScenaClassifyChannelResponse: Codable, Sendable, Equatable {
    public let kind: ScenaAudioChannelKind
    public let isAudioChannel: Bool
    public let allowsBackgroundPlayback: Bool
    public let reason: String

    public init(
        kind: ScenaAudioChannelKind,
        isAudioChannel: Bool,
        allowsBackgroundPlayback: Bool,
        reason: String
    ) {
        self.kind = kind
        self.isAudioChannel = isAudioChannel
        self.allowsBackgroundPlayback = allowsBackgroundPlayback
        self.reason = reason
    }
}

// MARK: - 3.2 audio_session.transition

public struct ScenaAudioSessionState: Codable, Sendable, Equatable {
    public var activeSource: String?
    public var playingSources: [String]
    public var mutedChannelIds: [String]
    public var pipOrExternalChannelIds: [String]
    public var audioChannelIds: [String]
    public var allowBackgroundVideoAudio: Bool
    public var autoPauseAudioFocus: Bool

    public init(
        activeSource: String? = nil,
        playingSources: [String] = [],
        mutedChannelIds: [String] = [],
        pipOrExternalChannelIds: [String] = [],
        audioChannelIds: [String] = [],
        allowBackgroundVideoAudio: Bool = false,
        autoPauseAudioFocus: Bool = true
    ) {
        self.activeSource = activeSource
        self.playingSources = playingSources
        self.mutedChannelIds = mutedChannelIds
        self.pipOrExternalChannelIds = pipOrExternalChannelIds
        self.audioChannelIds = audioChannelIds
        self.allowBackgroundVideoAudio = allowBackgroundVideoAudio
        self.autoPauseAudioFocus = autoPauseAudioFocus
    }
}

public enum ScenaAudioSessionEvent: Codable, Sendable, Equatable {
    case channelActivated(channelId: String, isAudioChannel: Bool? = nil)
    case channelDeactivated(channelId: String, isAudioChannel: Bool? = nil)
    case sourceStartedPlaying(source: String, isAudioChannel: Bool? = nil, isAudible: Bool? = nil)
    case sourceStopped(source: String)
    case userMuteToggled(channelId: String, muted: Bool)
    case pageVolumeEvent(channelId: String, muted: Bool, volume: Double)

    private enum CodingKeys: String, CodingKey {
        case type
        case channelId
        case isAudioChannel
        case source
        case isAudible
        case muted
        case volume
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "channelActivated":
            self = .channelActivated(
                channelId: try c.decode(String.self, forKey: .channelId),
                isAudioChannel: try c.decodeIfPresent(Bool.self, forKey: .isAudioChannel)
            )
        case "channelDeactivated":
            self = .channelDeactivated(
                channelId: try c.decode(String.self, forKey: .channelId),
                isAudioChannel: try c.decodeIfPresent(Bool.self, forKey: .isAudioChannel)
            )
        case "sourceStartedPlaying":
            self = .sourceStartedPlaying(
                source: try c.decode(String.self, forKey: .source),
                isAudioChannel: try c.decodeIfPresent(Bool.self, forKey: .isAudioChannel),
                isAudible: try c.decodeIfPresent(Bool.self, forKey: .isAudible)
            )
        case "sourceStopped":
            self = .sourceStopped(source: try c.decode(String.self, forKey: .source))
        case "userMuteToggled":
            self = .userMuteToggled(
                channelId: try c.decode(String.self, forKey: .channelId),
                muted: try c.decode(Bool.self, forKey: .muted)
            )
        case "pageVolumeEvent":
            self = .pageVolumeEvent(
                channelId: try c.decode(String.self, forKey: .channelId),
                muted: try c.decode(Bool.self, forKey: .muted),
                volume: try c.decode(Double.self, forKey: .volume)
            )
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: c,
                debugDescription: "Unknown audio session event type: \(type)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .channelActivated(channelId, isAudioChannel):
            try c.encode("channelActivated", forKey: .type)
            try c.encode(channelId, forKey: .channelId)
            try c.encodeIfPresent(isAudioChannel, forKey: .isAudioChannel)
        case let .channelDeactivated(channelId, isAudioChannel):
            try c.encode("channelDeactivated", forKey: .type)
            try c.encode(channelId, forKey: .channelId)
            try c.encodeIfPresent(isAudioChannel, forKey: .isAudioChannel)
        case let .sourceStartedPlaying(source, isAudioChannel, isAudible):
            try c.encode("sourceStartedPlaying", forKey: .type)
            try c.encode(source, forKey: .source)
            try c.encodeIfPresent(isAudioChannel, forKey: .isAudioChannel)
            try c.encodeIfPresent(isAudible, forKey: .isAudible)
        case let .sourceStopped(source):
            try c.encode("sourceStopped", forKey: .type)
            try c.encode(source, forKey: .source)
        case let .userMuteToggled(channelId, muted):
            try c.encode("userMuteToggled", forKey: .type)
            try c.encode(channelId, forKey: .channelId)
            try c.encode(muted, forKey: .muted)
        case let .pageVolumeEvent(channelId, muted, volume):
            try c.encode("pageVolumeEvent", forKey: .type)
            try c.encode(channelId, forKey: .channelId)
            try c.encode(muted, forKey: .muted)
            try c.encode(volume, forKey: .volume)
        }
    }
}

public enum ScenaAudioSessionCommand: Codable, Sendable, Equatable {
    case pauseSource(source: String)
    case suspendWebMedia(channelId: String, suspended: Bool)
    case enforceMute(channelId: String, muted: Bool)
    case ensureNonZeroVolume(channelId: String, fallbackVolume: Double)
    case resyncVolume(channelId: String)
    case resumeAudioContext(channelId: String)
    case setAudioTrackEnabled(source: String, enabled: Bool)

    private enum CodingKeys: String, CodingKey {
        case type
        case source
        case channelId
        case suspended
        case muted
        case fallbackVolume
        case enabled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "pauseSource":
            self = .pauseSource(source: try c.decode(String.self, forKey: .source))
        case "suspendWebMedia":
            self = .suspendWebMedia(
                channelId: try c.decode(String.self, forKey: .channelId),
                suspended: try c.decode(Bool.self, forKey: .suspended)
            )
        case "enforceMute":
            self = .enforceMute(
                channelId: try c.decode(String.self, forKey: .channelId),
                muted: try c.decode(Bool.self, forKey: .muted)
            )
        case "ensureNonZeroVolume":
            self = .ensureNonZeroVolume(
                channelId: try c.decode(String.self, forKey: .channelId),
                fallbackVolume: try c.decode(Double.self, forKey: .fallbackVolume)
            )
        case "resyncVolume":
            self = .resyncVolume(channelId: try c.decode(String.self, forKey: .channelId))
        case "resumeAudioContext":
            self = .resumeAudioContext(channelId: try c.decode(String.self, forKey: .channelId))
        case "setAudioTrackEnabled":
            self = .setAudioTrackEnabled(
                source: try c.decode(String.self, forKey: .source),
                enabled: try c.decode(Bool.self, forKey: .enabled)
            )
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: c,
                debugDescription: "Unknown audio session command type: \(type)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .pauseSource(source):
            try c.encode("pauseSource", forKey: .type)
            try c.encode(source, forKey: .source)
        case let .suspendWebMedia(channelId, suspended):
            try c.encode("suspendWebMedia", forKey: .type)
            try c.encode(channelId, forKey: .channelId)
            try c.encode(suspended, forKey: .suspended)
        case let .enforceMute(channelId, muted):
            try c.encode("enforceMute", forKey: .type)
            try c.encode(channelId, forKey: .channelId)
            try c.encode(muted, forKey: .muted)
        case let .ensureNonZeroVolume(channelId, fallbackVolume):
            try c.encode("ensureNonZeroVolume", forKey: .type)
            try c.encode(channelId, forKey: .channelId)
            try c.encode(fallbackVolume, forKey: .fallbackVolume)
        case let .resyncVolume(channelId):
            try c.encode("resyncVolume", forKey: .type)
            try c.encode(channelId, forKey: .channelId)
        case let .resumeAudioContext(channelId):
            try c.encode("resumeAudioContext", forKey: .type)
            try c.encode(channelId, forKey: .channelId)
        case let .setAudioTrackEnabled(source, enabled):
            try c.encode("setAudioTrackEnabled", forKey: .type)
            try c.encode(source, forKey: .source)
            try c.encode(enabled, forKey: .enabled)
        }
    }
}

public struct ScenaAudioSessionTransitionRequest: Codable, Sendable, Equatable {
    public let state: ScenaAudioSessionState
    public let event: ScenaAudioSessionEvent

    public init(state: ScenaAudioSessionState, event: ScenaAudioSessionEvent) {
        self.state = state
        self.event = event
    }
}

public struct ScenaAudioSessionTransitionResponse: Codable, Sendable, Equatable {
    public let state: ScenaAudioSessionState
    public let commands: [ScenaAudioSessionCommand]

    public init(state: ScenaAudioSessionState, commands: [ScenaAudioSessionCommand]) {
        self.state = state
        self.commands = commands
    }
}

// MARK: - 3.3 audio_session.evaluate_route_change

public enum ScenaAudioTransport: String, Codable, Sendable, Equatable {
    case bluetooth
    case usb
    case display
    case airPlay
    case builtIn
    case virtual
    case unknown
}

public enum ScenaAudioRouteEventKind: String, Codable, Sendable, Equatable {
    case defaultChanged
    case deviceRemoved
    case serviceRestarted
}

public enum ScenaAudioRouteChangeCommand: Codable, Sendable, Equatable {
    case autoPauseAll
    case reloadMpvAo
    case resyncWebAudio
    case clearStaleDeviceOverride
    case reregisterListeners
    case noop

    private enum CodingKeys: String, CodingKey {
        case type
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "autoPauseAll": self = .autoPauseAll
        case "reloadMpvAo": self = .reloadMpvAo
        case "resyncWebAudio": self = .resyncWebAudio
        case "clearStaleDeviceOverride": self = .clearStaleDeviceOverride
        case "reregisterListeners": self = .reregisterListeners
        case "noop": self = .noop
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: c,
                debugDescription: "Unknown route change command type: \(type)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .autoPauseAll: try c.encode("autoPauseAll", forKey: .type)
        case .reloadMpvAo: try c.encode("reloadMpvAo", forKey: .type)
        case .resyncWebAudio: try c.encode("resyncWebAudio", forKey: .type)
        case .clearStaleDeviceOverride: try c.encode("clearStaleDeviceOverride", forKey: .type)
        case .reregisterListeners: try c.encode("reregisterListeners", forKey: .type)
        case .noop: try c.encode("noop", forKey: .type)
        }
    }
}

public struct ScenaEvaluateRouteChangeRequest: Codable, Sendable, Equatable {
    public let prevDeviceUid: String?
    public let prevTransport: ScenaAudioTransport
    public let newDeviceUid: String?
    public let newTransport: ScenaAudioTransport
    public let selectedDeviceUid: String?
    public let selectedDeviceStillPresent: Bool?
    public let affectedDeviceUid: String?
    public let eventKind: ScenaAudioRouteEventKind
    public let isAnyMediaPlaying: Bool
    public let activeWebChannelPlaying: Bool
    public let usingLibmpv: Bool

    public init(
        prevDeviceUid: String? = nil,
        prevTransport: ScenaAudioTransport = .unknown,
        newDeviceUid: String? = nil,
        newTransport: ScenaAudioTransport = .unknown,
        selectedDeviceUid: String? = nil,
        selectedDeviceStillPresent: Bool? = nil,
        affectedDeviceUid: String? = nil,
        eventKind: ScenaAudioRouteEventKind,
        isAnyMediaPlaying: Bool = false,
        activeWebChannelPlaying: Bool = false,
        usingLibmpv: Bool = false
    ) {
        self.prevDeviceUid = prevDeviceUid
        self.prevTransport = prevTransport
        self.newDeviceUid = newDeviceUid
        self.newTransport = newTransport
        self.selectedDeviceUid = selectedDeviceUid
        self.selectedDeviceStillPresent = selectedDeviceStillPresent
        self.affectedDeviceUid = affectedDeviceUid
        self.eventKind = eventKind
        self.isAnyMediaPlaying = isAnyMediaPlaying
        self.activeWebChannelPlaying = activeWebChannelPlaying
        self.usingLibmpv = usingLibmpv
    }
}

public struct ScenaEvaluateRouteChangeResponse: Codable, Sendable, Equatable {
    public let shouldAutoPause: Bool
    public let reason: String
    public let commands: [ScenaAudioRouteChangeCommand]

    public init(
        shouldAutoPause: Bool,
        reason: String,
        commands: [ScenaAudioRouteChangeCommand]
    ) {
        self.shouldAutoPause = shouldAutoPause
        self.reason = reason
        self.commands = commands
    }
}

// MARK: - 3.4 audio_session.arbitrate_now_playing

public enum ScenaNowPlayingOwner: String, Codable, Sendable, Equatable {
    case cinema
    case webChannel
    case wall
    case none
}

public enum ScenaNowPlayingPlaybackState: String, Codable, Sendable, Equatable {
    case playing
    case paused
    case stopped
}

public struct ScenaArbitrateNowPlayingRequest: Codable, Sendable, Equatable {
    public let workspaceMode: String
    public let cinemaHasItem: Bool
    public let cinemaIsPlaying: Bool
    public let webChannelAudiblePlaying: Bool
    public let activeWebChannelId: String?
    public let wallAudiblePlaying: Bool

    public init(
        workspaceMode: String,
        cinemaHasItem: Bool = false,
        cinemaIsPlaying: Bool = false,
        webChannelAudiblePlaying: Bool = false,
        activeWebChannelId: String? = nil,
        wallAudiblePlaying: Bool = false
    ) {
        self.workspaceMode = workspaceMode
        self.cinemaHasItem = cinemaHasItem
        self.cinemaIsPlaying = cinemaIsPlaying
        self.webChannelAudiblePlaying = webChannelAudiblePlaying
        self.activeWebChannelId = activeWebChannelId
        self.wallAudiblePlaying = wallAudiblePlaying
    }
}

public struct ScenaArbitrateNowPlayingResponse: Codable, Sendable, Equatable {
    public let owner: ScenaNowPlayingOwner
    public let ownerChannelId: String?
    public let playbackState: ScenaNowPlayingPlaybackState
    public let shouldClearNativeCenter: Bool

    public init(
        owner: ScenaNowPlayingOwner,
        ownerChannelId: String?,
        playbackState: ScenaNowPlayingPlaybackState,
        shouldClearNativeCenter: Bool
    ) {
        self.owner = owner
        self.ownerChannelId = ownerChannelId
        self.playbackState = playbackState
        self.shouldClearNativeCenter = shouldClearNativeCenter
    }
}

// MARK: - ScenaCoreBridge Extension

extension ScenaCoreBridge {
    /// Classifies a WebChannel as audio-only or video via Rust core `audio_session.classify_channel`.
    public func classifyAudioChannel(_ request: ScenaClassifyChannelRequest) throws -> ScenaClassifyChannelResponse {
        let payload = try Self.encodeAudioSessionPayload(request, op: "audio_session.classify_channel")
        let raw = try dispatch(op: "audio_session.classify_channel", payload: payload)
        return try Self.decodeAudioSessionResponse(raw, as: ScenaClassifyChannelResponse.self, op: "audio_session.classify_channel")
    }

    /// Evaluates a deterministic audio session transition via Rust core `audio_session.transition`.
    public func transitionAudioSession(_ request: ScenaAudioSessionTransitionRequest) throws -> ScenaAudioSessionTransitionResponse {
        let payload = try Self.encodeAudioSessionPayload(request, op: "audio_session.transition")
        let raw = try dispatch(op: "audio_session.transition", payload: payload)
        return try Self.decodeAudioSessionResponse(raw, as: ScenaAudioSessionTransitionResponse.self, op: "audio_session.transition")
    }

    /// Evaluates hardware route changes, removals, and audio daemon restarts via Rust core `audio_session.evaluate_route_change`.
    public func evaluateAudioRouteChange(_ request: ScenaEvaluateRouteChangeRequest) throws -> ScenaEvaluateRouteChangeResponse {
        let payload = try Self.encodeAudioSessionPayload(request, op: "audio_session.evaluate_route_change")
        let raw = try dispatch(op: "audio_session.evaluate_route_change", payload: payload)
        return try Self.decodeAudioSessionResponse(raw, as: ScenaEvaluateRouteChangeResponse.self, op: "audio_session.evaluate_route_change")
    }

    /// Arbitrates OS Now Playing ownership across Cinema, WebChannel, and Wall via Rust core `audio_session.arbitrate_now_playing`.
    public func arbitrateNowPlaying(_ request: ScenaArbitrateNowPlayingRequest) throws -> ScenaArbitrateNowPlayingResponse {
        let payload = try Self.encodeAudioSessionPayload(request, op: "audio_session.arbitrate_now_playing")
        let raw = try dispatch(op: "audio_session.arbitrate_now_playing", payload: payload)
        return try Self.decodeAudioSessionResponse(raw, as: ScenaArbitrateNowPlayingResponse.self, op: "audio_session.arbitrate_now_playing")
    }

    private static func encodeAudioSessionPayload<Req: Encodable>(_ request: Req, op: String) throws -> [String: Any] {
        let data = try JSONEncoder().encode(request)
        guard let payload = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            throw ScenaCoreError(code: "invalidPayload", message: "\(op): encoded payload was not a JSON object")
        }
        return payload
    }

    private static func decodeAudioSessionResponse<Resp: Decodable>(_ raw: [String: Any], as type: Resp.Type, op: String) throws -> Resp {
        guard JSONSerialization.isValidJSONObject(raw) else {
            throw ScenaCoreError(code: "invalidResponse", message: "\(op): response was not valid JSON")
        }
        let responseData = try JSONSerialization.data(withJSONObject: raw, options: [])
        do {
            return try JSONDecoder().decode(Resp.self, from: responseData)
        } catch {
            throw ScenaCoreError(code: "invalidResponse", message: "\(op): \(error.localizedDescription)")
        }
    }
}

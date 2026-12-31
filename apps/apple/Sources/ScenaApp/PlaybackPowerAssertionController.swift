import Foundation

public enum PlaybackPowerAssertionLevel: Equatable, Sendable {
    case none
    case audioOnly
    case video

    public var activityOptions: ProcessInfo.ActivityOptions? {
        switch self {
        case .none:
            return nil
        case .audioOnly:
            return [.idleSystemSleepDisabled]
        case .video:
            return [.idleDisplaySleepDisabled, .idleSystemSleepDisabled]
        }
    }

    public var reason: String {
        switch self {
        case .none: return ""
        case .audioOnly: return "Scena audio playback"
        case .video: return "Scena video playback"
        }
    }
}

public protocol PowerAssertionBackend: AnyObject {
    func beginActivity(options: ProcessInfo.ActivityOptions, reason: String) -> AnyObject
    func endActivity(_ token: AnyObject)
}

public final class ProcessInfoPowerAssertionBackend: PowerAssertionBackend {
    public init() {}

    public func beginActivity(options: ProcessInfo.ActivityOptions, reason: String) -> AnyObject {
        ProcessInfo.processInfo.beginActivity(options: options, reason: reason)
    }

    public func endActivity(_ token: AnyObject) {
        guard let activity = token as? NSObjectProtocol else { return }
        ProcessInfo.processInfo.endActivity(activity)
    }
}

/// Pure-state power assertion controller preventing display/system sleep during video playback
/// and system-only sleep during audio-only playback (zero polling timers).
@MainActor
public final class PlaybackPowerAssertionController {
    private let backend: any PowerAssertionBackend
    private var activeToken: AnyObject?
    public private(set) var currentLevel: PlaybackPowerAssertionLevel = .none

    public init(backend: any PowerAssertionBackend = ProcessInfoPowerAssertionBackend()) {
        self.backend = backend
    }

    public static func resolveLevel(
        cinemaPlaying: Bool,
        cinemaAudioOnly: Bool,
        tubeWallPlaying: Bool,
        playingWebChannelIsAudioOnly: Bool?
    ) -> PlaybackPowerAssertionLevel {
        if tubeWallPlaying || (cinemaPlaying && !cinemaAudioOnly) || playingWebChannelIsAudioOnly == false {
            return .video
        }
        return cinemaPlaying || playingWebChannelIsAudioOnly == true ? .audioOnly : .none
    }

    public func update(level: PlaybackPowerAssertionLevel) {
        guard level != currentLevel else { return }
        release()
        currentLevel = level
        if let options = level.activityOptions {
            activeToken = backend.beginActivity(options: options, reason: level.reason)
        }
    }

    public func release() {
        if let token = activeToken {
            activeToken = nil
            backend.endActivity(token)
        }
        currentLevel = .none
    }

    isolated deinit {
        if let token = activeToken {
            activeToken = nil
            backend.endActivity(token)
        }
    }
}

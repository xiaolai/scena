import AVFoundation
import AppKit
import Foundation
import MediaPlayer
import os
import RatingsCore
import ScenaEngine

public struct NowPlayingMetadata: Equatable, Sendable {
    public let title: String
    public let artist: String?
    public let album: String?
    public let artworkData: Data?
    public let duration: Double
    public let elapsedTime: Double
    public let playbackRate: Double
    public let isPlaying: Bool
    public let isAudioOnly: Bool
    public let hasNext: Bool
    public let hasPrevious: Bool

    public init(
        title: String,
        artist: String? = nil,
        album: String? = nil,
        artworkData: Data? = nil,
        duration: Double,
        elapsedTime: Double,
        playbackRate: Double,
        isPlaying: Bool,
        isAudioOnly: Bool,
        hasNext: Bool,
        hasPrevious: Bool
    ) {
        self.title = title
        self.artist = artist
        self.album = album
        self.artworkData = artworkData
        self.duration = duration
        self.elapsedTime = elapsedTime
        self.playbackRate = playbackRate
        self.isPlaying = isPlaying
        self.isAudioOnly = isAudioOnly
        self.hasNext = hasNext
        self.hasPrevious = hasPrevious
    }
}

@MainActor
public protocol NowPlayingSink: AnyObject {
    func publish(
        info: [String: Any]?,
        playbackState: MPNowPlayingPlaybackState,
        commandsEnabled: Bool,
        hasNext: Bool,
        hasPrevious: Bool
    )
}

@MainActor
public final class SystemNowPlayingSink: NowPlayingSink {
    private let infoCenter: MPNowPlayingInfoCenter
    private let commandCenter: MPRemoteCommandCenter

    public init(
        infoCenter: MPNowPlayingInfoCenter = .default(),
        commandCenter: MPRemoteCommandCenter = .shared()
    ) {
        self.infoCenter = infoCenter
        self.commandCenter = commandCenter
    }

    public func publish(
        info: [String: Any]?,
        playbackState: MPNowPlayingPlaybackState,
        commandsEnabled: Bool,
        hasNext: Bool,
        hasPrevious: Bool
    ) {
        infoCenter.nowPlayingInfo = info
        infoCenter.playbackState = playbackState
        commandCenter.playCommand.isEnabled = commandsEnabled
        commandCenter.pauseCommand.isEnabled = commandsEnabled
        commandCenter.togglePlayPauseCommand.isEnabled = commandsEnabled
        commandCenter.changePlaybackPositionCommand.isEnabled = commandsEnabled
        commandCenter.skipForwardCommand.isEnabled = commandsEnabled
        commandCenter.skipBackwardCommand.isEnabled = commandsEnabled
        commandCenter.changePlaybackRateCommand.isEnabled = commandsEnabled
        commandCenter.nextTrackCommand.isEnabled = commandsEnabled && hasNext
        commandCenter.previousTrackCommand.isEnabled = commandsEnabled && hasPrevious
    }
}

public struct NowPlayingHandlers {
    public var onPlay: @MainActor () -> Void = {}
    public var onPause: @MainActor () -> Void = {}
    public var onTogglePlayPause: @MainActor () -> Void = {}
    public var onSeek: @MainActor (Double) -> Void = { _ in }
    public var onSkip: @MainActor (Double) -> Void = { _ in }
    public var onNextTrack: @MainActor () -> Void = {}
    public var onPreviousTrack: @MainActor () -> Void = {}
    public var onChangeRate: @MainActor (Double) -> Void = { _ in }

    public init() {}
}

/// Event-driven `MPNowPlayingInfoCenter` + `MPRemoteCommandCenter` controller.
/// Strictly zero polling timers. Immediately clears `nowPlayingInfo = nil` and disables commands
/// when stopped, closed, or when a Web Channel (`WKWebView`) is foregrounded so AirPods routing never conflicts.
@MainActor
public final class NowPlayingController {
    public static let supportedRates: [NSNumber] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0, 4.0]
    public static let skipIntervalSeconds: Double = 10

    private let sink: any NowPlayingSink
    private let registerSystemCommands: Bool
    private var commandTokens: [(MPRemoteCommand, Any)] = []
    private var handlers = NowPlayingHandlers()
    private var artworkTask: Task<Void, Never>?
    private var cachedArtworkURL: URL?
    private var cachedArtwork: MPMediaItemArtwork?
    private var lastMetadata: NowPlayingMetadata?
    private var lastIsPrivateSession = false
    private var lastArbitration = ScenaArbitrateNowPlayingResponse(
        owner: .none,
        ownerChannelId: nil,
        playbackState: .stopped,
        shouldClearNativeCenter: true
    )
    private let activeFlag = OSAllocatedUnfairLock<Bool>(initialState: false)

    public private(set) var lastPlaybackState: MPNowPlayingPlaybackState = .stopped
    public private(set) var isActive: Bool = false {
        didSet {
            let active = isActive
            activeFlag.withLock { $0 = active }
        }
    }

    public init(sink: (any NowPlayingSink)? = nil, registerSystemCommands: Bool? = nil) {
        if let sink {
            self.sink = sink
            self.registerSystemCommands = registerSystemCommands ?? false
        } else {
            self.sink = SystemNowPlayingSink()
            self.registerSystemCommands = registerSystemCommands ?? true
        }
    }

    public func install(handlers: NowPlayingHandlers) {
        self.handlers = handlers
        guard registerSystemCommands, commandTokens.isEmpty else { return }
        let cc = MPRemoteCommandCenter.shared()

        cc.skipForwardCommand.preferredIntervals = [NSNumber(value: Self.skipIntervalSeconds)]
        cc.skipBackwardCommand.preferredIntervals = [NSNumber(value: Self.skipIntervalSeconds)]
        cc.changePlaybackRateCommand.supportedPlaybackRates = Self.supportedRates

        let flag = activeFlag
        commandTokens.append((cc.playCommand, cc.playCommand.addTarget { [weak self] _ in
            guard flag.withLock({ $0 }) else { return .noActionableNowPlayingItem }
            Task { @MainActor [weak self] in self?.handlers.onPlay() }
            return .success
        }))
        commandTokens.append((cc.pauseCommand, cc.pauseCommand.addTarget { [weak self] _ in
            guard flag.withLock({ $0 }) else { return .noActionableNowPlayingItem }
            Task { @MainActor [weak self] in self?.handlers.onPause() }
            return .success
        }))
        commandTokens.append((cc.togglePlayPauseCommand, cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard flag.withLock({ $0 }) else { return .noActionableNowPlayingItem }
            Task { @MainActor [weak self] in self?.handlers.onTogglePlayPause() }
            return .success
        }))
        commandTokens.append((cc.changePlaybackPositionCommand, cc.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard flag.withLock({ $0 }),
                  let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let pos = posEvent.positionTime
            Task { @MainActor [weak self] in self?.handlers.onSeek(pos) }
            return .success
        }))
        commandTokens.append((cc.skipForwardCommand, cc.skipForwardCommand.addTarget { [weak self] _ in
            guard flag.withLock({ $0 }) else { return .noActionableNowPlayingItem }
            Task { @MainActor [weak self] in self?.handlers.onSkip(Self.skipIntervalSeconds) }
            return .success
        }))
        commandTokens.append((cc.skipBackwardCommand, cc.skipBackwardCommand.addTarget { [weak self] _ in
            guard flag.withLock({ $0 }) else { return .noActionableNowPlayingItem }
            Task { @MainActor [weak self] in self?.handlers.onSkip(-Self.skipIntervalSeconds) }
            return .success
        }))
        commandTokens.append((cc.nextTrackCommand, cc.nextTrackCommand.addTarget { [weak self] _ in
            guard flag.withLock({ $0 }) else { return .noActionableNowPlayingItem }
            Task { @MainActor [weak self] in self?.handlers.onNextTrack() }
            return .success
        }))
        commandTokens.append((cc.previousTrackCommand, cc.previousTrackCommand.addTarget { [weak self] _ in
            guard flag.withLock({ $0 }) else { return .noActionableNowPlayingItem }
            Task { @MainActor [weak self] in self?.handlers.onPreviousTrack() }
            return .success
        }))
        commandTokens.append((cc.changePlaybackRateCommand, cc.changePlaybackRateCommand.addTarget { [weak self] event in
            guard flag.withLock({ $0 }),
                  let rateEvent = event as? MPChangePlaybackRateCommandEvent else {
                return .commandFailed
            }
            let rate = Double(rateEvent.playbackRate)
            Task { @MainActor [weak self] in self?.handlers.onChangeRate(rate) }
            return .success
        }))
    }

    public static func mapPlaybackState(_ state: ScenaNowPlayingPlaybackState) -> MPNowPlayingPlaybackState {
        switch state {
        case .playing: return .playing
        case .paused: return .paused
        case .stopped: return .stopped
        }
    }

    public func sync(
        mediaURL: URL?,
        metadata: NowPlayingMetadata?,
        arbitration: ScenaArbitrateNowPlayingResponse,
        isPrivateSession: Bool
    ) {
        self.lastArbitration = arbitration
        self.lastMetadata = metadata
        self.lastIsPrivateSession = isPrivateSession

        if arbitration.shouldClearNativeCenter || arbitration.owner != .cinema {
            clear(cancelArtwork: mediaURL == nil)
            return
        }

        guard let mediaURL, let metadata else {
            clear(cancelArtwork: mediaURL == nil)
            return
        }

        let mpState = Self.mapPlaybackState(arbitration.playbackState)
        isActive = true
        lastPlaybackState = mpState
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: metadata.title,
            MPMediaItemPropertyPlaybackDuration: max(0, metadata.duration),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, metadata.elapsedTime),
            MPNowPlayingInfoPropertyPlaybackRate: arbitration.playbackState == .playing ? metadata.playbackRate : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: metadata.playbackRate,
            MPNowPlayingInfoPropertyMediaType: metadata.isAudioOnly
                ? MPNowPlayingInfoMediaType.audio.rawValue
                : MPNowPlayingInfoMediaType.video.rawValue
        ]
        if let artist = metadata.artist, !artist.isEmpty {
            info[MPMediaItemPropertyArtist] = artist
        }
        if let album = metadata.album, !album.isEmpty {
            info[MPMediaItemPropertyAlbumTitle] = album
        }

        if !isPrivateSession {
            if cachedArtworkURL == mediaURL, let cachedArtwork {
                info[MPMediaItemPropertyArtwork] = cachedArtwork
            } else if metadata.isAudioOnly, let data = metadata.artworkData,
                      let image = NSImage(data: data),
                      let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                let artwork = Self.makeArtwork(from: cg)
                cachedArtworkURL = mediaURL
                cachedArtwork = artwork
                info[MPMediaItemPropertyArtwork] = artwork
            } else if mediaURL.isFileURL && !metadata.isAudioOnly {
                scheduleArtwork(for: mediaURL)
            }
        }

        sink.publish(
            info: info,
            playbackState: mpState,
            commandsEnabled: true,
            hasNext: metadata.hasNext,
            hasPrevious: metadata.hasPrevious
        )
    }

    public func clear(cancelArtwork: Bool = true) {
        if cancelArtwork {
            artworkTask?.cancel()
            artworkTask = nil
            cachedArtworkURL = nil
            cachedArtwork = nil
        }
        isActive = false
        lastPlaybackState = .stopped
        sink.publish(
            info: nil,
            playbackState: .stopped,
            commandsEnabled: false,
            hasNext: false,
            hasPrevious: false
        )
    }

    public func teardown() {
        clear(cancelArtwork: true)
        for (cmd, token) in commandTokens {
            cmd.removeTarget(token)
        }
        commandTokens.removeAll()
    }

    /// Nonisolated builder so `MPNowPlayingInfoCenter`'s background queue never trips `@MainActor` isolation checks.
    nonisolated private static func makeArtwork(from cgImage: CGImage) -> MPMediaItemArtwork {
        let size = NSSize(width: cgImage.width, height: cgImage.height)
        return MPMediaItemArtwork(boundsSize: size) { _ in
            NSImage(cgImage: cgImage, size: size)
        }
    }

    private func scheduleArtwork(for url: URL) {
        guard cachedArtworkURL != url else { return }
        artworkTask?.cancel()
        cachedArtworkURL = url
        cachedArtwork = nil
        artworkTask = Task { @MainActor [weak self] in
            let cgImage = await Task.detached(priority: .utility) { () -> CGImage? in
                let asset = ScenaAVAssetFactory.makeAsset(url: url)
                let gen = AVAssetImageGenerator(asset: asset)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 320, height: 180)
                let tol = CMTime(seconds: 1.0, preferredTimescale: 600)
                gen.requestedTimeToleranceBefore = tol
                gen.requestedTimeToleranceAfter = tol
                let target = CMTime(seconds: 2.0, preferredTimescale: 600)
                return try? await gen.image(at: target).image
            }.value
            guard let self, !Task.isCancelled,
                  self.cachedArtworkURL == url,
                  !self.lastIsPrivateSession,
                  let cgImage else {
                return
            }
            let artwork = Self.makeArtwork(from: cgImage)
            self.cachedArtwork = artwork
            guard !self.lastArbitration.shouldClearNativeCenter,
                  self.lastArbitration.owner == .cinema,
                  let metadata = self.lastMetadata else { return }
            self.sync(
                mediaURL: url,
                metadata: metadata,
                arbitration: self.lastArbitration,
                isPrivateSession: self.lastIsPrivateSession
            )
        }
    }
}

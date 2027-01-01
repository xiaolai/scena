import Foundation

@MainActor
public protocol MediaEngineDelegate: AnyObject {
    func engineDidUpdateTime(_ time: Double)
    func engineDidUpdateDuration(_ duration: Double)
    func engineDidUpdatePlaying(_ isPlaying: Bool)
    func engineDidUpdateMetadata(info: MediaInfo, tracks: [MediaTrack])
    func engineDidUpdateTrackOptions(
        audio: [AudioTrackOption],
        embeddedSubtitles: [EmbeddedSubtitleOption],
        activeEmbeddedSubtitleID: String?
    )
    func engineDidUpdateChapters(_ chapters: [MediaChapter])
    func engineDidUpdateAudioDSPAvailability(available: Bool, reason: String?)
    func engineDidUpdateExternalPlayback(_ isActive: Bool)
    func engineDidUpdateVideoDisplayDimensions(width: Int, height: Int)
    func engineDidUpdateBuffering(isBuffering: Bool, progress: Double?)
    func engineDidRenderFirstFrame()
    func engineDidObserveThroughput(bitsPerSecond: Double, host: String?)
    func engineDidReachEnd()
    func engineDidDetectUndecodableVideo(codec: String)
    func engineDidEncounterError(_ message: String)
}

public extension MediaEngineDelegate {
    func engineDidUpdateTrackOptions(
        audio: [AudioTrackOption],
        embeddedSubtitles: [EmbeddedSubtitleOption],
        activeEmbeddedSubtitleID: String?
    ) {}
    func engineDidUpdateChapters(_ chapters: [MediaChapter]) {}
    func engineDidUpdateAudioDSPAvailability(available: Bool, reason: String?) {}
    func engineDidUpdateExternalPlayback(_ isActive: Bool) {}
    func engineDidUpdateVideoDisplayDimensions(width: Int, height: Int) {}
    func engineDidUpdateBuffering(isBuffering: Bool, progress: Double?) {}
    func engineDidRenderFirstFrame() {}
    func engineDidObserveThroughput(bitsPerSecond: Double, host: String?) {}
    func engineDidDetectUndecodableVideo(codec: String) {}
}

@MainActor
public protocol MediaEngine: AnyObject {
    var backendKind: BackendKind { get }
    var delegate: MediaEngineDelegate? { get set }

    func load(url: URL, autoPlay: Bool, rate: Double, volume: Double, isMuted: Bool, httpHeaders: [String: String]?, startAt: Double?)
    func play(rate: Double)
    func pause()
    func seek(to seconds: Double)
    func setRate(_ rate: Double)
    func setVolume(_ volume: Double)
    func setMuted(_ isMuted: Bool)
    func stop()
}

public extension MediaEngine {
    func load(url: URL, autoPlay: Bool, rate: Double, volume: Double, isMuted: Bool) {
        load(url: url, autoPlay: autoPlay, rate: rate, volume: volume, isMuted: isMuted, httpHeaders: nil, startAt: nil)
    }

    func load(url: URL, autoPlay: Bool, rate: Double, volume: Double, isMuted: Bool, httpHeaders: [String: String]?) {
        load(url: url, autoPlay: autoPlay, rate: rate, volume: volume, isMuted: isMuted, httpHeaders: httpHeaders, startAt: nil)
    }
}

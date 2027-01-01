import AVFoundation
import CoreGraphics
import Foundation

private final class SafeImageGeneratorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var generator: AVAssetImageGenerator?

    func configure(for url: URL, maxSize: CGSize, toleranceSeconds: Double) {
        let asset = ScenaAVAssetFactory.makeAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = maxSize
        let tol = CMTime(seconds: toleranceSeconds, preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = tol
        gen.requestedTimeToleranceAfter = tol
        lock.lock()
        let previous = generator
        generator = gen
        lock.unlock()
        previous?.cancelAllCGImageGeneration()
    }

    func reset() {
        lock.lock()
        let previous = generator
        generator = nil
        lock.unlock()
        previous?.cancelAllCGImageGeneration()
    }

    private func currentGenerator() -> AVAssetImageGenerator? {
        lock.withLock { generator }
    }

    func image(at seconds: Double) async -> CGImage? {
        guard let gen = currentGenerator() else { return nil }
        let target = CMTime(seconds: seconds, preferredTimescale: 600)
        return await withCheckedContinuation { continuation in
            gen.generateCGImageAsynchronously(for: target) { image, _, _ in
                continuation.resume(returning: image)
            }
        }
    }
}

/// Dedicated actor wrapping `AVAssetImageGenerator` for fast keyframe hover-scrub previews.
/// Bounded to 120 images / 24 MB and completely purged on `reset()` / media swap.
public actor ScrubThumbnailProvider {
    public static let maxCacheCount = 120
    public static let maxCacheBytes = 24 * 1024 * 1024
    public static let maxPixelSize = CGSize(width: 320, height: 180)
    public static let toleranceSeconds: Double = 0.5

    public typealias CustomGenerator = @Sendable (Double) async -> CGImage?

    private let cache = NSCache<NSNumber, CGImage>()
    private var cachedKeys: [Int] = []
    private var cachedBytes: Int = 0
    private let generatorBox = SafeImageGeneratorBox()
    private var customGenerator: CustomGenerator?
    private var currentURL: URL?
    private var currentDuration: Double = 0
    private var generation: Int = 0

    public init(customGenerator: CustomGenerator? = nil) {
        self.customGenerator = customGenerator
        cache.countLimit = Self.maxCacheCount
        cache.totalCostLimit = Self.maxCacheBytes
    }

    public static func bucketDuration(for totalDuration: Double) -> Double {
        guard totalDuration.isFinite, totalDuration > 0 else { return 0.5 }
        return max(0.5, totalDuration / 200.0)
    }

    public static func bucketIndex(for time: Double, duration: Double) -> Int {
        guard time.isFinite, time >= 0 else { return 0 }
        let bucket = bucketDuration(for: duration)
        return max(0, Int((time / bucket).rounded(.down)))
    }

    public static func representativeTime(for bucket: Int, duration: Double) -> Double {
        let size = bucketDuration(for: duration)
        let candidate = Double(max(0, bucket)) * size
        if duration.isFinite, duration > 0 {
            return min(duration, candidate)
        }
        return candidate
    }

    public var trackedEntryCount: Int { cachedKeys.count }
    public var trackedByteCount: Int { cachedBytes }

    public func prepare(url: URL, duration: Double = 0) {
        let std = url.standardizedFileURL
        if currentURL == std {
            if duration.isFinite, duration > 0 {
                currentDuration = duration
            }
            return
        }
        reset()
        currentURL = std
        currentDuration = duration.isFinite && duration > 0 ? duration : 0
        if customGenerator == nil && std.isFileURL {
            generatorBox.configure(
                for: std,
                maxSize: Self.maxPixelSize,
                toleranceSeconds: Self.toleranceSeconds
            )
        }
    }

    public func updateDuration(_ duration: Double) {
        if duration.isFinite, duration > 0 {
            currentDuration = duration
        }
    }

    public func reset() {
        generation += 1
        generatorBox.reset()
        currentURL = nil
        currentDuration = 0
        cache.removeAllObjects()
        cachedKeys.removeAll()
        cachedBytes = 0
    }

    public func cachedThumbnail(for time: Double, duration: Double? = nil) -> CGImage? {
        let effectiveDuration = duration ?? currentDuration
        let bucket = Self.bucketIndex(for: time, duration: effectiveDuration)
        return cache.object(forKey: NSNumber(value: bucket))
    }

    public func thumbnail(for time: Double, duration: Double? = nil) async -> CGImage? {
        let effectiveDuration = duration ?? currentDuration
        let bucket = Self.bucketIndex(for: time, duration: effectiveDuration)
        let key = NSNumber(value: bucket)
        if let hit = cache.object(forKey: key) {
            return hit
        }
        guard !Task.isCancelled else { return nil }
        let activeGen = generation
        let targetSeconds = Self.representativeTime(for: bucket, duration: effectiveDuration)

        let produced: CGImage?
        if let customGenerator {
            produced = await customGenerator(targetSeconds)
        } else if let avImage = await generatorBox.image(at: targetSeconds) {
            produced = avImage
        } else if let url = currentURL, url.isFileURL {
            // Fall back to bounded local-file-only ffmpeg (-protocol_whitelist file) for MKV/WebM.
            produced = await FFmpegFrameExtractor.extractCGImage(
                fileURL: url,
                atSeconds: targetSeconds,
                maxWidth: Int(Self.maxPixelSize.width)
            )
        } else {
            produced = nil
        }

        guard let image = produced, !Task.isCancelled, generation == activeGen else {
            return nil
        }
        store(image, forBucket: bucket)
        return image
    }

    private func store(_ image: CGImage, forBucket bucket: Int) {
        let cost = max(1, image.bytesPerRow * image.height)
        guard cost <= Self.maxCacheBytes else { return }

        if let existing = cache.object(forKey: NSNumber(value: bucket)) {
            let oldCost = max(1, existing.bytesPerRow * existing.height)
            cachedBytes = max(0, cachedBytes - oldCost)
            cachedKeys.removeAll { $0 == bucket }
        }

        while cachedKeys.count >= Self.maxCacheCount || (cachedBytes + cost) > Self.maxCacheBytes {
            guard let oldest = cachedKeys.first else { break }
            cachedKeys.removeFirst()
            if let old = cache.object(forKey: NSNumber(value: oldest)) {
                cachedBytes = max(0, cachedBytes - max(1, old.bytesPerRow * old.height))
            }
            cache.removeObject(forKey: NSNumber(value: oldest))
        }

        cache.setObject(image, forKey: NSNumber(value: bucket), cost: cost)
        cachedKeys.append(bucket)
        cachedBytes += cost
    }
}

import CoreGraphics
import Darwin
import Foundation
import ImageIO

/// Bounded local-file-only `ffmpeg` thumbnail extractor used when `AVAssetImageGenerator`
/// cannot decode containers like MKV or WebM.
public enum FFmpegFrameExtractor {
    private static let candidatePaths = [
        "/opt/homebrew/bin/ffmpeg",
        "/usr/local/bin/ffmpeg"
    ]
    private static let maxOutputBytes = 4 * 1024 * 1024
    public static let defaultTimeoutSeconds: TimeInterval = 5.0
    private static let queue = DispatchQueue(
        label: "com.scenaplayer.engine.ffmpeg-thumb",
        qos: .utility,
        attributes: .concurrent
    )

    public static func locateExecutable() -> URL? {
        let fm = FileManager.default
        return candidatePaths.first(where: { fm.isExecutableFile(atPath: $0) }).map { URL(fileURLWithPath: $0) }
    }

    public static func extractPNGData(
        fileURL: URL,
        atSeconds seconds: Double,
        maxWidth: Int = 320,
        timeout: TimeInterval = defaultTimeoutSeconds
    ) async -> Data? {
        guard fileURL.isFileURL,
              let ffmpegURL = locateExecutable() else {
            return nil
        }
        let path = fileURL.path
        let clampedSec = seconds.isFinite && seconds >= 0 ? seconds : 0
        let width = max(64, min(640, maxWidth))
        return await withCheckedContinuation { continuation in
            queue.async {
                let data = runExtraction(
                    ffmpegURL: ffmpegURL,
                    inputPath: path,
                    seconds: clampedSec,
                    maxWidth: width,
                    timeout: timeout
                )
                continuation.resume(returning: data)
            }
        }
    }

    public static func extractCGImage(
        fileURL: URL,
        atSeconds seconds: Double,
        maxWidth: Int = 320,
        timeout: TimeInterval = defaultTimeoutSeconds
    ) async -> CGImage? {
        guard let data = await extractPNGData(
            fileURL: fileURL,
            atSeconds: seconds,
            maxWidth: maxWidth,
            timeout: timeout
        ),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static func runExtraction(
        ffmpegURL: URL,
        inputPath: String,
        seconds: Double,
        maxWidth: Int,
        timeout: TimeInterval
    ) -> Data? {
        let process = Process()
        process.executableURL = ffmpegURL
        // Enforce -protocol_whitelist file so playlist/redirect tricks cannot open network URLs.
        process.arguments = [
            "-nostdin",
            "-loglevel", "error",
            "-protocol_whitelist", "file",
            "-ss", String(format: "%.2f", seconds),
            "-i", inputPath,
            "-frames:v", "1",
            "-vf", "scale=\(maxWidth):-2",
            "-f", "image2pipe",
            "-vcodec", "png",
            "pipe:1"
        ]
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }

        let readHandle = outPipe.fileHandleForReading
        do {
            try process.run()
        } catch {
            try? readHandle.close()
            return nil
        }

        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var data = Data()
            var overflowed = false
        }
        let box = Box()
        let ioDone = DispatchGroup()
        ioDone.enter()
        queue.async {
            defer {
                try? readHandle.close()
                ioDone.leave()
            }
            while true {
                do {
                    guard let chunk = try readHandle.read(upToCount: 65536), !chunk.isEmpty else { break }
                    box.lock.lock()
                    if box.data.count + chunk.count > maxOutputBytes {
                        box.overflowed = true
                        box.lock.unlock()
                        break
                    }
                    box.data.append(chunk)
                    box.lock.unlock()
                } catch {
                    break
                }
            }
        }

        let timedOut = done.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            process.terminate()
            if done.wait(timeout: .now() + 0.5) == .timedOut {
                _ = kill(process.processIdentifier, SIGKILL)
                _ = done.wait(timeout: .now() + 0.5)
            }
        }
        _ = ioDone.wait(timeout: .now() + 1.0)
        guard !timedOut, process.terminationStatus == 0 else { return nil }
        box.lock.lock()
        defer { box.lock.unlock() }
        guard !box.overflowed, !box.data.isEmpty else { return nil }
        return box.data
    }
}

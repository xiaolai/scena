import Foundation
import RatingsCore

public enum SubtitleParserError: Error, LocalizedError, Equatable, Sendable {
    case unreadableFile
    case fileTooLarge(Int64, Int)
    case binaryOrCorruptData
    case unsupportedFormat(String)
    case unsupportedEncoding
    case noCuesFound

    public var errorDescription: String? {
        switch self {
        case .unreadableFile:
            return "Could not read subtitle file."
        case .fileTooLarge(let actualBytes, let maxBytes):
            let actualMB = Double(actualBytes) / (1024 * 1024)
            let maxMB = maxBytes / (1024 * 1024)
            return String(format: "Subtitle file is too large (%.1f MB; maximum %d MB).", actualMB, maxMB)
        case .binaryOrCorruptData:
            return "Subtitle file appears corrupt or binary."
        case .unsupportedFormat(let ext):
            return "Unsupported subtitle format: .\(ext)"
        case .unsupportedEncoding:
            return "Could not decode subtitle text encoding."
        case .noCuesFound:
            return "No playable subtitle cues found in file."
        }
    }
}

public enum SubtitleParser {
    public static let maxSubtitleBytes: Int = 16 * 1024 * 1024
    private static let lookbackWindow = 16

    public static func loadFile(at url: URL) throws -> ExternalSubtitleTrack {
        guard let format = SubtitleFormat.from(url: url) else {
            throw SubtitleParserError.unsupportedFormat(url.pathExtension.lowercased())
        }
        if let sizeValues = try? url.resourceValues(forKeys: [.fileSizeKey]),
           let fileSize = sizeValues.fileSize,
           fileSize > maxSubtitleBytes {
            throw SubtitleParserError.fileTooLarge(Int64(fileSize), maxSubtitleBytes)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw SubtitleParserError.unreadableFile
        }
        guard data.count <= maxSubtitleBytes else {
            throw SubtitleParserError.fileTooLarge(Int64(data.count), maxSubtitleBytes)
        }
        let cues = try parse(data: data, format: format)
        guard !cues.isEmpty else {
            throw SubtitleParserError.noCuesFound
        }
        let meta = SubtitleDiscovery.inferDisplayMetadata(for: url)
        return ExternalSubtitleTrack(
            url: url,
            displayName: meta.displayName,
            languageCode: meta.languageCode,
            format: format,
            cues: cues
        )
    }

    public static func parse(data: Data, format: SubtitleFormat) throws -> [SubtitleCue] {
        guard !data.isEmpty else {
            throw SubtitleParserError.noCuesFound
        }
        guard data.count <= maxSubtitleBytes else {
            throw SubtitleParserError.fileTooLarge(Int64(data.count), maxSubtitleBytes)
        }
        let bridge = try ScenaCoreBridge.requireShared()
        return try parseViaCore(
            bridge: bridge,
            payload: ["dataBase64": data.base64EncodedString(), "format": format.rawValue],
            format: format,
            byteCount: data.count
        )
    }

    public static func parse(text rawText: String, format: SubtitleFormat) throws -> [SubtitleCue] {
        guard !rawText.isEmpty else {
            return []
        }
        guard rawText.utf8.count <= maxSubtitleBytes else {
            throw SubtitleParserError.fileTooLarge(Int64(rawText.utf8.count), maxSubtitleBytes)
        }
        let bridge = try ScenaCoreBridge.requireShared()
        return try parseViaCore(
            bridge: bridge,
            payload: ["text": rawText, "format": format.rawValue],
            format: format,
            byteCount: rawText.utf8.count
        )
    }

    private static func parseViaCore(
        bridge: ScenaCoreBridge,
        payload: [String: Any],
        format: SubtitleFormat,
        byteCount: Int
    ) throws -> [SubtitleCue] {
        let res: [String: Any]
        do {
            res = try bridge.dispatch(op: "subtitle.parse", payload: payload)
        } catch let err as ScenaCoreError {
            switch err.code {
            case "noCuesFound":
                throw SubtitleParserError.noCuesFound
            case "fileTooLarge", "payloadTooLarge":
                throw SubtitleParserError.fileTooLarge(Int64(byteCount), maxSubtitleBytes)
            case "unsupportedFormat":
                throw SubtitleParserError.unsupportedFormat(format.rawValue)
            case "unsupportedEncoding":
                throw SubtitleParserError.unsupportedEncoding
            default:
                throw SubtitleParserError.binaryOrCorruptData
            }
        }
        guard let rawCues = res["cues"] as? [[String: Any]] else {
            throw SubtitleParserError.binaryOrCorruptData
        }
        return rawCues.enumerated().compactMap { fallbackID, entry in
            guard let start = (entry["startTime"] as? NSNumber)?.doubleValue,
                  let end = (entry["endTime"] as? NSNumber)?.doubleValue,
                  let text = entry["text"] as? String else {
                return nil
            }
            let id = (entry["id"] as? NSNumber)?.intValue ?? fallbackID
            return SubtitleCue(id: id, startTime: start, endTime: end, text: text)
        }
    }

    // MARK: - Lookup

    /// O(log n) binary-search lookup with bounded lookback for overlapping cues.
    public static func cueText(in cues: [SubtitleCue], at time: Double) -> String? {
        guard time.isFinite, time >= 0, !cues.isEmpty else { return nil }
        var low = 0
        var high = cues.count - 1
        var candidate = -1

        while low <= high {
            let mid = low + (high - low) / 2
            if cues[mid].startTime <= time {
                candidate = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }

        guard candidate >= 0 else { return nil }

        var active: [String] = []
        let floorIndex = max(0, candidate - lookbackWindow)
        for idx in floorIndex...candidate {
            let cue = cues[idx]
            if cue.startTime <= time && time < cue.endTime {
                if !active.contains(cue.text) {
                    active.append(cue.text)
                }
            }
        }
        return active.isEmpty ? nil : active.joined(separator: "\n")
    }
}

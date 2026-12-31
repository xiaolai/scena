import CoreFoundation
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

    // MARK: - Encoding Detection

    /// Encoding chain: BOM -> strict UTF-8 -> UTF-16 (LE/BE + NUL pattern) -> GB18030 -> Big5 -> ISO-8859-1.
    /// Rejects binary/corrupt files cleanly. Inspects raw bytes in place without duplicating `[UInt8](data)`.
    public static func decodeText(from data: Data) throws -> String {
        guard !data.isEmpty else {
            throw SubtitleParserError.noCuesFound
        }
        guard data.count <= maxSubtitleBytes else {
            throw SubtitleParserError.fileTooLarge(Int64(data.count), maxSubtitleBytes)
        }

        enum PrefixDecision {
            case utf32LE
            case utf32BE
            case utf8BOM
            case utf16LE
            case utf16BE
            case bomLessUTF16(String.Encoding)
            case binary
            case continueDecoding
        }

        let decision: PrefixDecision = data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let count = bytes.count
            if count >= 4 {
                if bytes[0] == 0xFF, bytes[1] == 0xFE, bytes[2] == 0x00, bytes[3] == 0x00 {
                    return .utf32LE
                }
                if bytes[0] == 0x00, bytes[1] == 0x00, bytes[2] == 0xFE, bytes[3] == 0xFF {
                    return .utf32BE
                }
            }
            if count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
                return .utf8BOM
            }
            if count >= 2 {
                if bytes[0] == 0xFF, bytes[1] == 0xFE {
                    return .utf16LE
                }
                if bytes[0] == 0xFE, bytes[1] == 0xFF {
                    return .utf16BE
                }
            }
            if let utf16Encoding = detectBOMLessUTF16(bytes: bytes) {
                return .bomLessUTF16(utf16Encoding)
            }
            if containsBinaryBytes(bytes) {
                return .binary
            }
            return .continueDecoding
        }

        switch decision {
        case .utf32LE:
            let payload = data.dropFirst(4)
            guard let s = String(data: payload, encoding: .utf32LittleEndian) else {
                throw SubtitleParserError.binaryOrCorruptData
            }
            return try validateDecodedText(s)
        case .utf32BE:
            let payload = data.dropFirst(4)
            guard let s = String(data: payload, encoding: .utf32BigEndian) else {
                throw SubtitleParserError.binaryOrCorruptData
            }
            return try validateDecodedText(s)
        case .utf8BOM:
            let payload = data.dropFirst(3)
            guard let s = String(data: payload, encoding: .utf8) else {
                throw SubtitleParserError.binaryOrCorruptData
            }
            return try validateDecodedText(s)
        case .utf16LE:
            let payload = data.dropFirst(2)
            guard let s = String(data: payload, encoding: .utf16LittleEndian) else {
                throw SubtitleParserError.binaryOrCorruptData
            }
            return try validateDecodedText(s)
        case .utf16BE:
            let payload = data.dropFirst(2)
            guard let s = String(data: payload, encoding: .utf16BigEndian) else {
                throw SubtitleParserError.binaryOrCorruptData
            }
            return try validateDecodedText(s)
        case .bomLessUTF16(let utf16Encoding):
            guard data.count % 2 == 0, let s = String(data: data, encoding: utf16Encoding) else {
                throw SubtitleParserError.binaryOrCorruptData
            }
            return try validateDecodedText(s)
        case .binary:
            throw SubtitleParserError.binaryOrCorruptData
        case .continueDecoding:
            break
        }

        // 3. Strict UTF-8
        if let utf8 = String(data: data, encoding: .utf8) {
            return try validateDecodedText(utf8)
        }

        // 4. GB18030 vs Big5 (strict CoreFoundation decoding + CJK integrity tie-breaker)
        let gbEncoding = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        let big5Encoding = CFStringEncoding(CFStringEncodings.big5.rawValue)
        let mbcsResult: (gb: String?, b5: String?, isLikelyBinaryLatin1: Bool) = data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let gbString = decodeStrictCFString(bytes: bytes, encoding: gbEncoding)
            let big5String = decodeStrictCFString(bytes: bytes, encoding: big5Encoding)
            var highCount = 0
            var c1Count = 0
            if gbString == nil && big5String == nil {
                for b in bytes where b >= 0x80 {
                    highCount += 1
                    if b <= 0x9F { c1Count += 1 }
                }
            }
            let binaryLatin1 = highCount > 0 && Double(c1Count) / Double(highCount) > 0.10
            return (gbString, big5String, binaryLatin1)
        }

        switch (mbcsResult.gb, mbcsResult.b5) {
        case (let gb?, let b5?):
            let (gbScore, b5Score) = data.withUnsafeBytes { raw -> (Int, Int) in
                let bytes = raw.bindMemory(to: UInt8.self)
                return (
                    scoreCJKCandidate(gb, rawBytes: bytes, isGB18030: true),
                    scoreCJKCandidate(b5, rawBytes: bytes, isGB18030: false)
                )
            }
            let chosen = gbScore >= b5Score ? gb : b5
            return try validateDecodedText(chosen)
        case (let gb?, nil):
            return try validateDecodedText(gb)
        case (nil, let b5?):
            return try validateDecodedText(b5)
        case (nil, nil):
            break
        }

        // 5. ISO-8859-1 fallback (reject if high-byte C1 control ratio looks binary)
        if mbcsResult.isLikelyBinaryLatin1 {
            throw SubtitleParserError.binaryOrCorruptData
        }
        guard let latin1 = String(data: data, encoding: .isoLatin1) else {
            throw SubtitleParserError.unsupportedEncoding
        }
        return try validateDecodedText(latin1)
    }

    private static func detectBOMLessUTF16(bytes: UnsafeBufferPointer<UInt8>) -> String.Encoding? {
        guard bytes.count >= 4, bytes.count % 2 == 0 else { return nil }
        let sampleLen = min(bytes.count, 4096)
        var evenZeros = 0
        var oddZeros = 0
        let pairs = sampleLen / 2
        for i in 0..<pairs {
            if bytes[i * 2] == 0x00 { evenZeros += 1 }
            if bytes[i * 2 + 1] == 0x00 { oddZeros += 1 }
        }
        let evenRatio = Double(evenZeros) / Double(pairs)
        let oddRatio = Double(oddZeros) / Double(pairs)
        if oddRatio >= 0.25 && evenRatio < 0.05 {
            return .utf16LittleEndian
        }
        if evenRatio >= 0.25 && oddRatio < 0.05 {
            return .utf16BigEndian
        }
        return nil
    }

    private static func containsBinaryBytes(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        for b in bytes {
            if b == 0x00 { return true }
            if b < 0x20 && b != 0x09 && b != 0x0A && b != 0x0D {
                return true
            }
        }
        return false
    }

    private static func validateDecodedText(_ text: String) throws -> String {
        var controlCount = 0
        var total = 0
        for scalar in text.unicodeScalars {
            total += 1
            let v = scalar.value
            if v == 0x00 || (v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D) {
                controlCount += 1
            }
        }
        if total == 0 {
            throw SubtitleParserError.noCuesFound
        }
        if controlCount > 0 {
            throw SubtitleParserError.binaryOrCorruptData
        }
        return text
    }

    private static func decodeStrictCFString(bytes: UnsafeBufferPointer<UInt8>, encoding: CFStringEncoding) -> String? {
        guard let base = bytes.baseAddress, !bytes.isEmpty else { return nil }
        guard let cfStr = CFStringCreateWithBytes(
            kCFAllocatorDefault,
            base,
            bytes.count,
            encoding,
            false
        ) else {
            return nil
        }
        return cfStr as String
    }

    private static func scoreCJKCandidate(_ text: String, rawBytes: UnsafeBufferPointer<UInt8>, isGB18030: Bool) -> Int {
        var score = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0xE000...0xF8FF).contains(v) || (0xFFF0...0xFFFF).contains(v) {
                score -= 200
            } else if (0x4E00...0x9FFF).contains(v) {
                score += 2
            } else if [0x3001, 0x3002, 0xFF0C, 0xFF01, 0xFF1F, 0xFF1A, 0xFF1B, 0x201C, 0x201D, 0x2018, 0x2019, 0xFF08, 0xFF09, 0x300A, 0x300B].contains(v) {
                score += 4
            } else if (0x3100...0x312F).contains(v) || (0x3040...0x30FF).contains(v) {
                // Unexpected Bopomofo or Kana in pure Chinese text often indicates wrong MBCS table
                score -= 5
            } else if (0xFE50...0xFE6F).contains(v) {
                score -= 6
            }
        }

        // Byte-pair statistical tie-breaker between GB2312 Level-1 and Big5 Level-1/punctuation
        var i = 0
        var gbPairs = 0
        var big5AsciiTrailPairs = 0
        var big5CommonPairs = 0
        while i < rawBytes.count {
            let b0 = rawBytes[i]
            if b0 >= 0x81 && i + 1 < rawBytes.count {
                let b1 = rawBytes[i + 1]
                if (0xB0...0xD7).contains(b0) && (0xA1...0xFE).contains(b1) {
                    gbPairs += 1
                }
                if (0xA1...0xF9).contains(b0) && (0x40...0x7E).contains(b1) {
                    big5AsciiTrailPairs += 1
                }
                if (0xA4...0xC6).contains(b0) && ((0x40...0x7E).contains(b1) || (0xA1...0xFE).contains(b1)) {
                    big5CommonPairs += 1
                }
                i += 2
            } else {
                i += 1
            }
        }

        if isGB18030 {
            score += gbPairs * 2 - big5AsciiTrailPairs * 2
        } else {
            score += big5CommonPairs + big5AsciiTrailPairs * 3 - gbPairs
        }
        return score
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

    // MARK: - Timestamp Helper

    public static func parseTimestamp(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.split(separator: ":")
        guard parts.count == 2 || parts.count == 3 else { return nil }

        let hours: Double
        let minutesPart: Substring
        let secondsPart: Substring
        if parts.count == 3 {
            guard isASCIIDigits(parts[0]), let h = Double(parts[0]), h.isFinite, h >= 0 else { return nil }
            hours = h
            minutesPart = parts[1]
            secondsPart = parts[2]
        } else {
            hours = 0
            minutesPart = parts[0]
            secondsPart = parts[1]
        }

        guard isASCIIDigits(minutesPart), let minutes = Double(minutesPart), minutes.isFinite, minutes >= 0, minutes < 60 else { return nil }

        let normalizedSeconds = secondsPart.replacingOccurrences(of: ",", with: ".")
        let secComponents = normalizedSeconds.split(separator: ".", omittingEmptySubsequences: false)
        guard secComponents.count == 1 || secComponents.count == 2,
              isASCIIDigits(secComponents[0]),
              let wholeSeconds = Double(secComponents[0]),
              wholeSeconds.isFinite, wholeSeconds >= 0, wholeSeconds < 60 else {
            return nil
        }

        var fraction = 0.0
        if secComponents.count == 2 {
            let fracStr = secComponents[1]
            guard isASCIIDigits(fracStr),
                  let fracVal = Double("0.\(fracStr)"),
                  fracVal.isFinite, fracVal >= 0 else {
                return nil
            }
            fraction = fracVal
        }
        let total = hours * 3600 + minutes * 60 + wholeSeconds + fraction
        return total.isFinite && total >= 0 ? total : nil
    }

    private static func isASCIIDigits(_ value: Substring) -> Bool {
        !value.isEmpty && value.allSatisfy { $0.isASCII && $0.isNumber }
    }
}

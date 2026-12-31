import Foundation

/// Shared CJK-safe title/year normalization and media identifier validation utilities.
public enum MediaIdentityNormalizer {
    private static let latinLeadingArticles = ["the ", "a ", "an "]

    /// Normalizes a media title for grouping and matching.
    /// Applies NFKC, lowercasing, diacritic folding for Latin text, punctuation stripping,
    /// and leading Latin article removal while leaving CJK ideographs intact.
    public static func normalize(_ title: String) -> String {
        let nfkc = title.precomposedStringWithCompatibilityMapping
        var buffer = String()
        buffer.reserveCapacity(nfkc.count)

        for scalar in nfkc.unicodeScalars {
            if isCJK(scalar) {
                buffer.unicodeScalars.append(scalar)
            } else if CharacterSet.alphanumerics.contains(scalar) {
                let folded = String(scalar)
                    .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                buffer.append(folded.lowercased())
            } else {
                buffer.append(" ")
            }
        }

        var collapsed = buffer
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")

        if !containsCJK(collapsed) {
            for article in latinLeadingArticles where collapsed.hasPrefix(article) {
                let stripped = String(collapsed.dropFirst(article.count))
                if !stripped.isEmpty {
                    collapsed = stripped
                    break
                }
            }
        }
        return collapsed
    }

    /// Canonical grouping/cache key: `<kind>|<normalizedTitle>|<yearOr0>`.
    public static func normalizedKey(kind: String, title: String, year: Int?) -> String {
        if let bridge = ScenaCoreBridge.shared {
            var payload: [String: Any] = ["kind": kind, "title": title]
            if let year { payload["year"] = year }
            if let res = try? bridge.dispatch(op: "ratings_match.normalize_identity", payload: payload),
               let key = res["normalizedKey"] as? String {
                return key
            }
        }
        let safeKind = kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let safeYear = year.flatMap { (1888...2200).contains($0) ? $0 : 0 } ?? 0
        return "\(safeKind)|\(normalize(title))|\(safeYear)"
    }

    /// Returns true if the text contains CJK Unified Ideographs or CJK compatibility ideographs.
    public static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isCJK)
    }

    public static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF,  // CJK Extension A
             0x4E00...0x9FFF,  // CJK Unified Ideographs
             0xF900...0xFAFF,  // CJK Compatibility Ideographs
             0x20000...0x2A6DF: // CJK Extension B
            return true
        default:
            return false
        }
    }

    /// Validates an IMDb title ID (`tt` followed by 5 to 12 ASCII digits).
    public static func isValidIMDbID(_ raw: String) -> Bool {
        extractExactIMDbID(raw.trimmingCharacters(in: .whitespacesAndNewlines)) != nil
    }

    /// Extracts an IMDb ID (`tt\d{5,12}`) from a raw ID or IMDb title URL.
    public static func extractIMDbID(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = extractExactIMDbID(trimmed) {
            return exact
        }
        guard let url = URL(string: trimmed),
              let host = url.host?.lowercased(),
              host == "imdb.com" || host == "www.imdb.com" || host == "m.imdb.com" else {
            return nil
        }
        for component in url.pathComponents {
            if let id = extractExactIMDbID(component) {
                return id
            }
        }
        return nil
    }

    private static func extractExactIMDbID(_ token: String) -> String? {
        let lower = token.lowercased()
        guard lower.hasPrefix("tt") else { return nil }
        let digits = lower.dropFirst(2)
        guard (5...12).contains(digits.count), digits.allSatisfy({ $0 >= "0" && $0 <= "9" }) else {
            return nil
        }
        return lower
    }

    /// Extracts a Douban subject ID (digits) from a raw ID or Douban movie URL.
    public static func extractDoubanID(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if isDoubanDigits(trimmed) {
            return trimmed
        }
        guard let url = URL(string: trimmed),
              let host = url.host?.lowercased(),
              host == "movie.douban.com" else {
            return nil
        }
        let comps = url.pathComponents
        if let idx = comps.firstIndex(of: "subject"), idx + 1 < comps.count, isDoubanDigits(comps[idx + 1]) {
            return comps[idx + 1]
        }
        return nil
    }

    private static func isDoubanDigits(_ token: String) -> Bool {
        (5...12).contains(token.count) && token.allSatisfy({ $0 >= "0" && $0 <= "9" })
    }

    /// Validates an outbound HTTPS URL with a non-empty host.
    public static func validatedHTTPSURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https",
              let host = components.host,
              !host.isEmpty,
              let url = components.url else {
            return nil
        }
        return url
    }
}

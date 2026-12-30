import Foundation

/// Netflix IDs and translated labels point to Scena's native title cache.
/// Only explicit user corrections store IMDb IDs here.
struct NetflixPosterStore {
    struct Entry: Codable {
        let mapKey: String
        let title: String
        let year: Int?
        let type: String
        let displayYear: Int?
        let labels: [String]
        let verified: Bool
        let canonicalID: String?
        let expires: Date

        func accepts(_ query: NetflixPosterQuery) -> Bool {
            guard query.type == nil || type == query.type,
                  query.year == nil || query.year == (displayYear ?? year) else { return false }
            if labels.contains(MediaIdentityNormalizer.normalize(query.title)) { return true }
            // A corroborated public Netflix identity survives localizations and
            // episode label changes. Never reuse it for a title-only billboard.
            guard verified, !query.id.isEmpty, let canonicalID else { return false }
            return query.id == canonicalID || (query.episode && type == "tv")
        }
    }

    private static let maxEntries = 512
    private let identitiesURL: URL
    private let correctionsURL: URL
    private var identities: [String: Entry]
    private(set) var corrections: [String: String]

    init(directory: URL) {
        // Version 1 could contain identities picked by title and cast heuristics.
        // Rebuild those automatically without changing saved user corrections.
        identitiesURL = directory.appendingPathComponent("netflix-poster-aliases-v2.json")
        correctionsURL = directory.appendingPathComponent("netflix-poster-corrections-v1.json")
        identities = [:]
        if let data = try? Data(contentsOf: identitiesURL, options: .mappedIfSafe), data.count <= 8_000_000,
           let saved = try? JSONDecoder().decode([String: Entry].self, from: data),
           saved.count <= Self.maxEntries {
            identities = saved.filter { id, entry in
                NetflixPosterQuery.validID(id) && !entry.mapKey.isEmpty && entry.mapKey.utf8.count <= 2048
                    && (entry.type == "movie" || entry.type == "tv")
                    && (1...256).contains(entry.title.count) && entry.labels.count <= 4
            }
        }
        corrections = (try? Self.readCorrections(correctionsURL)) ?? [:]
    }

    private static func readCorrections(_ file: URL) throws -> [String: String] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        let saved = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file))
        guard saved.allSatisfy({ NetflixPosterQuery.validID($0.key) && MediaIdentityNormalizer.isValidIMDbID($0.value) })
        else { throw RatingsError.corruptData("Invalid Netflix rating correction.") }
        return saved
    }

    mutating func setCorrection(_ imdbID: String?, for id: String) throws {
        // Re-read before writing. A damaged file or an unreadable directory must
        // never be silently replaced with only the latest correction.
        let files = FileManager.default
        try files.createDirectory(at: correctionsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if files.fileExists(atPath: correctionsURL.path), !files.isWritableFile(atPath: correctionsURL.path) {
            throw CocoaError(.fileWriteNoPermission)
        }
        var updated = try Self.readCorrections(correctionsURL)
        updated[id] = imdbID
        try JSONEncoder().encode(updated).write(to: correctionsURL, options: .atomic)
        corrections = updated
    }

    func identity(for query: NetflixPosterQuery) -> Entry? {
        if !query.id.isEmpty {
            guard let hit = identities[query.id], hit.accepts(query) else { return nil }
            return hit
        }
        // A billboard may have no link. Reuse only a unique, verified title
        // with corroborating release year, kind and title.
        guard query.type != nil, query.year != nil else { return nil }
        let hits = identities.filter {
            corrections[$0.key] == nil && $0.value.verified && $0.value.accepts(query)
        }.values
        guard Set(hits.map(\.mapKey)).count == 1 else { return nil }
        return hits.max { $0.expires < $1.expires }
    }

    mutating func record(_ entry: Entry, for id: String) {
        guard NetflixPosterQuery.validID(id) else { return }
        identities[id] = entry
        if let canonicalID = entry.canonicalID, canonicalID != id, NetflixPosterQuery.validID(canonicalID), entry.type == "tv",
           identities[canonicalID]?.verified != true {
            identities[canonicalID] = entry
        }
        while identities.count > Self.maxEntries,
              let oldest = identities.min(by: { $0.value.expires < $1.value.expires }) {
            identities.removeValue(forKey: oldest.key)
        }
        // A read-only cache directory must not prevent displaying a valid local score.
        try? JSONEncoder().encode(identities).write(to: identitiesURL, options: .atomic)
    }
}

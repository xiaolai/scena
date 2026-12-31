using System.Text.Json.Serialization;

namespace Scena.Windows.Models;

public sealed class WatchHistoryEntry
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("sourcePluginID")]
    public string SourcePluginID { get; set; } = string.Empty;

    [JsonPropertyName("sourceKind")]
    public string SourceKind { get; set; } = "webChannel";

    [JsonPropertyName("title")]
    public string Title { get; set; } = string.Empty;

    [JsonPropertyName("subtitle")]
    public string? Subtitle { get; set; }

    [JsonPropertyName("resumeTarget")]
    public string ResumeTarget { get; set; } = string.Empty;

    [JsonPropertyName("artworkPathOrURL")]
    public string? ArtworkPathOrURL { get; set; }

    [JsonPropertyName("coverAspect")]
    public string? CoverAspect { get; set; }

    [JsonPropertyName("coverProvenance")]
    public string? CoverProvenance { get; set; }

    [JsonPropertyName("positionSeconds")]
    public double? PositionSeconds { get; set; }

    [JsonPropertyName("durationSeconds")]
    public double? DurationSeconds { get; set; }

    [JsonPropertyName("lastWatchedAt")]
    public string LastWatchedAt { get; set; } = DateTimeOffset.UtcNow.ToString("O");

    [JsonPropertyName("playCount")]
    public long PlayCount { get; set; } = 1;

    [JsonPropertyName("isCompleted")]
    public bool IsCompleted { get; set; }
}

public sealed class WatchHistoryDocument
{
    [JsonPropertyName("schemaVersion")]
    public int SchemaVersion { get; set; } = 1;

    [JsonPropertyName("isHistoryPaused")]
    public bool IsHistoryPaused { get; set; }

    [JsonPropertyName("hiddenFolderPaths")]
    public List<string> HiddenFolderPaths { get; set; } = [];

    [JsonPropertyName("entries")]
    public List<WatchHistoryEntry> Entries { get; set; } = [];
}

public sealed class WatchHistoryLoadResult
{
    [JsonPropertyName("exists")]
    public bool Exists { get; set; }

    [JsonPropertyName("corrupt")]
    public bool Corrupt { get; set; }

    [JsonPropertyName("didMutate")]
    public bool DidMutate { get; set; }

    [JsonPropertyName("backupSucceeded")]
    public bool? BackupSucceeded { get; set; }

    [JsonPropertyName("backupPath")]
    public string? BackupPath { get; set; }

    [JsonPropertyName("error")]
    public string? Error { get; set; }

    [JsonPropertyName("purgedArtwork")]
    public List<string> PurgedArtwork { get; set; } = [];

    [JsonPropertyName("document")]
    public WatchHistoryDocument Document { get; set; } = new();
}

public sealed class CanonicalEntryIdResult
{
    [JsonPropertyName("entryId")]
    public string EntryId { get; set; } = string.Empty;

    [JsonPropertyName("canonicalPath")]
    public string? CanonicalPath { get; set; }
}

public sealed class HiddenPathResult
{
    [JsonPropertyName("hidden")]
    public bool Hidden { get; set; }

    [JsonPropertyName("matchedFolder")]
    public string? MatchedFolder { get; set; }
}

public sealed class CoverMergeResult
{
    [JsonPropertyName("accepted")]
    public bool Accepted { get; set; }

    [JsonPropertyName("artworkPathOrUrl")]
    public string? ArtworkPathOrUrl { get; set; }

    [JsonPropertyName("coverProvenance")]
    public string? CoverProvenance { get; set; }

    [JsonPropertyName("coverAspect")]
    public string? CoverAspect { get; set; }

    [JsonPropertyName("existingRank")]
    public int ExistingRank { get; set; }

    [JsonPropertyName("incomingRank")]
    public int IncomingRank { get; set; }
}

public sealed class ParsedMediaFilename
{
    [JsonPropertyName("kind")]
    public string Kind { get; set; } = "unknown";

    [JsonPropertyName("title")]
    public string Title { get; set; } = string.Empty;

    [JsonPropertyName("year")]
    public int? Year { get; set; }

    [JsonPropertyName("season")]
    public int? Season { get; set; }

    [JsonPropertyName("episode")]
    public int? Episode { get; set; }

    [JsonPropertyName("episodeEnd")]
    public int? EpisodeEnd { get; set; }

    [JsonPropertyName("episodeTitle")]
    public string? EpisodeTitle { get; set; }

    [JsonPropertyName("sourceTags")]
    public List<string> SourceTags { get; set; } = [];
}

public sealed class NFORatingEntry
{
    [JsonPropertyName("source")]
    public string Source { get; set; } = string.Empty;

    [JsonPropertyName("value")]
    public double Value { get; set; }

    [JsonPropertyName("votes")]
    public long? Votes { get; set; }

    [JsonPropertyName("isDefault")]
    public bool IsDefault { get; set; }
}

public sealed class NFOCastMember
{
    [JsonPropertyName("name")]
    public string Name { get; set; } = string.Empty;

    [JsonPropertyName("role")]
    public string? Role { get; set; }
}

public sealed class NFOMetadata
{
    [JsonPropertyName("rootKind")]
    public string RootKind { get; set; } = string.Empty;

    [JsonPropertyName("title")]
    public string? Title { get; set; }

    [JsonPropertyName("originalTitle")]
    public string? OriginalTitle { get; set; }

    [JsonPropertyName("year")]
    public int? Year { get; set; }

    [JsonPropertyName("plot")]
    public string? Plot { get; set; }

    [JsonPropertyName("legacyRating")]
    public double? LegacyRating { get; set; }

    [JsonPropertyName("ratings")]
    public List<NFORatingEntry> Ratings { get; set; } = [];

    [JsonPropertyName("imdbID")]
    public string? ImdbID { get; set; }

    [JsonPropertyName("tmdbID")]
    public long? TmdbID { get; set; }

    [JsonPropertyName("doubanID")]
    public string? DoubanID { get; set; }

    [JsonPropertyName("genres")]
    public List<string> Genres { get; set; } = [];

    [JsonPropertyName("cast")]
    public List<NFOCastMember> Cast { get; set; } = [];

    [JsonPropertyName("season")]
    public int? Season { get; set; }

    [JsonPropertyName("episode")]
    public int? Episode { get; set; }

    [JsonPropertyName("runtimeMinutes")]
    public int? RuntimeMinutes { get; set; }

    [JsonPropertyName("thumbURLs")]
    public List<string> ThumbURLs { get; set; } = [];

    [JsonPropertyName("fanartURLs")]
    public List<string> FanartURLs { get; set; } = [];
}

public sealed class IMDbRatingRecord
{
    [JsonPropertyName("tconst")]
    public string Tconst { get; set; } = string.Empty;

    [JsonPropertyName("rating")]
    public double Rating { get; set; }

    [JsonPropertyName("votes")]
    public long Votes { get; set; }
}

public sealed class IMDbLookupResult
{
    [JsonPropertyName("found")]
    public bool Found { get; set; }

    [JsonPropertyName("record")]
    public IMDbRatingRecord? Record { get; set; }
}

public sealed class IMDbStatusResult
{
    [JsonPropertyName("exists")]
    public bool Exists { get; set; }

    [JsonPropertyName("dbPath")]
    public string DbPath { get; set; } = string.Empty;

    [JsonPropertyName("rowCount")]
    public long RowCount { get; set; }

    [JsonPropertyName("runDate")]
    public string? RunDate { get; set; }

    [JsonPropertyName("etag")]
    public string? Etag { get; set; }

    [JsonPropertyName("lastModified")]
    public string? LastModified { get; set; }

    [JsonPropertyName("importedAt")]
    public string? ImportedAt { get; set; }

    [JsonPropertyName("lastCheckedAt")]
    public string? LastCheckedAt { get; set; }

    [JsonPropertyName("fileSizeBytes")]
    public long FileSizeBytes { get; set; }
}

public sealed class RatingsCacheOpenResult
{
    [JsonPropertyName("handleId")]
    public string? HandleId { get; set; }

    [JsonPropertyName("readOnlyNewerSchema")]
    public bool ReadOnlyNewerSchema { get; set; }

    [JsonPropertyName("userVersion")]
    public int UserVersion { get; set; }

    [JsonPropertyName("lastError")]
    public string? LastError { get; set; }
}

public sealed class UserPinRecord
{
    [JsonPropertyName("subjectKey")]
    public string SubjectKey { get; set; } = string.Empty;

    [JsonPropertyName("imdbId")]
    public string? ImdbId { get; set; }

    [JsonPropertyName("tmdbId")]
    public long? TmdbId { get; set; }

    [JsonPropertyName("tmdbType")]
    public string? TmdbType { get; set; }

    [JsonPropertyName("doubanId")]
    public string? DoubanId { get; set; }

    [JsonPropertyName("doubanScore")]
    public double? DoubanScore { get; set; }

    [JsonPropertyName("doubanVotes")]
    public long? DoubanVotes { get; set; }

    [JsonPropertyName("lockedAtEpoch")]
    public long LockedAtEpoch { get; set; }
}

public sealed class LocalMediaItem
{
    public string FilePath { get; init; } = string.Empty;
    public string FileName { get; init; } = string.Empty;
    public string DisplayTitle { get; init; } = string.Empty;
    public string? ShowTitle { get; init; }
    public string? ShowDirectory { get; init; }
    public string Kind { get; init; } = "unknown";
    public int? Year { get; init; }
    public int? Season { get; init; }
    public int? Episode { get; init; }
    public string? EpisodeTitle { get; init; }
    public string? Plot { get; init; }
    public string? ImdbId { get; init; }
    public long? TmdbId { get; init; }
    public double? ImdbRating { get; init; }
    public long? ImdbVotes { get; init; }
    public string? PosterPath { get; init; }
    public string? NfoPath { get; init; }
    public double? DurationSeconds { get; set; }
    public uint? VideoWidth { get; set; }
    public uint? VideoHeight { get; set; }
    public string? EmbeddedArtist { get; set; }
    public string? EmbeddedAlbum { get; set; }
    public string? ThumbnailCachePath { get; set; }
    public string? EffectiveArtworkPath => !string.IsNullOrWhiteSpace(PosterPath) ? PosterPath : ThumbnailCachePath;
    public List<string> Genres { get; init; } = [];
    public List<string> SourceTags { get; init; } = [];
    public List<NFOCastMember> Cast { get; init; } = [];
    public long FileSizeBytes { get; init; }
    public DateTimeOffset ModifiedAt { get; init; }

    public string BadgeText => Kind switch
    {
        "episode" when Season is > 0 && Episode is > 0 => $"S{Season:00}E{Episode:00}",
        "movie" when Year is > 0 => Year.Value.ToString(),
        "audio" => Services.LocalizedStrings.Get("inspector_audioTrack", "Audio"),
        "movie" => Services.LocalizedStrings.Get("library_winScenamodelsMovie", "MOVIE"),
        "episode" => Services.LocalizedStrings.Get("library_winScenamodelsEpisode", "EPISODE"),
        _ => Kind.ToUpperInvariant(),
    };

    public string FormattedImdbBadge => ImdbRating is > 0 ? $"IMDb {ImdbRating.Value:0.0}" : string.Empty;
}

public sealed class RatingsCacheIdMapRecord
{
    [JsonPropertyName("normKey")]
    public string NormKey { get; set; } = string.Empty;

    [JsonPropertyName("imdbId")]
    public string? ImdbId { get; set; }

    [JsonPropertyName("tmdbId")]
    public long? TmdbId { get; set; }

    [JsonPropertyName("source")]
    public string Source { get; set; } = string.Empty;

    [JsonPropertyName("confidence")]
    public double Confidence { get; set; }

    [JsonPropertyName("fetchedAtEpoch")]
    public long FetchedAtEpoch { get; set; }

    [JsonPropertyName("expiresAtEpoch")]
    public long ExpiresAtEpoch { get; set; }

    [JsonPropertyName("posterUrl")]
    public string? PosterUrl { get; set; }
}

public sealed class RatingsCacheDoubanRecord
{
    [JsonPropertyName("normKey")]
    public string NormKey { get; set; } = string.Empty;

    [JsonPropertyName("doubanId")]
    public string? DoubanId { get; set; }

    [JsonPropertyName("title")]
    public string? Title { get; set; }

    [JsonPropertyName("rating")]
    public double? Rating { get; set; }

    [JsonPropertyName("votes")]
    public long? Votes { get; set; }

    [JsonPropertyName("source")]
    public string Source { get; set; } = string.Empty;

    [JsonPropertyName("status")]
    public string Status { get; set; } = string.Empty;

    [JsonPropertyName("fetchedAtEpoch")]
    public long FetchedAtEpoch { get; set; }

    [JsonPropertyName("expiresAtEpoch")]
    public long ExpiresAtEpoch { get; set; }
}

public sealed class RatingsCacheClearExpiredCounts
{
    [JsonPropertyName("idMap")]
    public int IdMap { get; set; }

    [JsonPropertyName("doubanCache")]
    public int DoubanCache { get; set; }

    [JsonPropertyName("tmdbCache")]
    public int TmdbCache { get; set; }
}

public sealed class RatingsCacheClearExpiredResult
{
    [JsonPropertyName("deleted")]
    public RatingsCacheClearExpiredCounts Deleted { get; set; } = new();
}

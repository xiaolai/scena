using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Text.Json.Serialization;

namespace Scena.Windows.Models;

public sealed class AppPreferences
{
    public string Theme { get; set; } = Spina.Generated.SpinaDefaults.AppearanceMode;
    public string UiLanguage { get; set; } = "system";

    public static string NormalizeUiLanguage(string? value)
    {
        string norm = (value ?? string.Empty).Trim().Replace('_', '-').ToLowerInvariant();
        if (norm == "en" || norm.StartsWith("en-", StringComparison.Ordinal))
        {
            return "en";
        }
        if (norm is "zh" or "zh-hans" or "zh-cn"
            || norm.StartsWith("zh-hans-", StringComparison.Ordinal)
            || norm.StartsWith("zh-cn-", StringComparison.Ordinal))
        {
            return "zh-Hans";
        }
        return "system";
    }
    public double Volume { get; set; } = Spina.Generated.SpinaDefaults.Volume;
    public double PlaybackSpeed { get; set; } = Spina.Generated.SpinaDefaults.PlaybackSpeed;
    public bool AutoNextEpisode { get; set; } = Spina.Generated.SpinaDefaults.AutoNextEpisode;
    public bool LoopEnabled { get; set; } = Spina.Generated.SpinaDefaults.LoopEnabled;
    public bool DoubanEnabled { get; set; } = false;
    public bool ShowDoubanInToolbar { get; set; } = false;
    public bool DoubanLookupEnabled { get; set; } = false;
    public string DoubanCustomEndpoint { get; set; } = string.Empty;
    public string TmdbLanguage { get; set; } = "auto";
    public bool ImdbAutoRefreshWeekly { get; set; } = true;
    public string ImdbLastAutoRefreshCheckIso { get; set; } = string.Empty;
    public bool AutoCheckUpdates { get; set; } = true;
    public bool CloseToTray { get; set; } = true;
    public bool ShowTrayIcon { get; set; } = Spina.Generated.SpinaDefaults.ShowMenuBarIcon;
    public bool AutoPauseAudioFocus { get; set; } = Spina.Generated.SpinaDefaults.AutoPauseAudioFocus;
    public bool SingleClickPause { get; set; } = Spina.Generated.SpinaDefaults.SingleClickPause;
    public bool DockAnimationEnabled { get; set; } = Spina.Generated.SpinaDefaults.DockAnimationEnabled;
    public string? TrayAnimationStyle { get; set; }

    public string ResolveTrayAnimationStyle() => TrayAnimationStyle switch
    {
        "build_echo" => "build_echo",
        "depth_shimmer" => "depth_shimmer",
        "off" => "off",
        _ => DockAnimationEnabled ? "build_echo" : "off",
    };
    public bool MiniPlayerAlwaysOnTop { get; set; } = Spina.Generated.SpinaDefaults.MiniPlayerAlwaysOnTop;
    public bool LegacyProfileNoticeDismissed { get; set; } = false;
    public bool AudioEQEnabled { get; set; } = Spina.Generated.SpinaDefaults.AudioEQEnabled;
    public string AudioEQPreset { get; set; } = Spina.Generated.SpinaDefaults.AudioEQPreset;
    public double[] AudioEQCustomBands { get; set; } = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
    public long AudioDelayMs { get; set; } = Spina.Generated.SpinaDefaults.AudioDelayMs;
    public bool CinemaInspectorVisible { get; set; } = Spina.Generated.SpinaDefaults.InspectorVisible;
    public bool WebChannelLightsDown { get; set; } = true;
    public bool WebChannelBackgroundAudio { get; set; } = false;
    public string SubtitleFontFamily { get; set; } = Spina.Generated.SpinaDefaults.SubtitleFontFamily;
    public double SubtitleFontSize { get; set; } = Spina.Generated.SpinaDefaults.SubtitleFontSize;
    public string SubtitleFontWeight { get; set; } = Spina.Generated.SpinaDefaults.SubtitleFontWeight;
    public string SubtitleTextColor { get; set; } = Spina.Generated.SpinaDefaults.SubtitleTextColor;
    public string SubtitleVerticalPosition { get; set; } = Spina.Generated.SpinaDefaults.SubtitleVerticalPosition;
    public double SubtitleVerticalMarginPercent { get; set; } = Spina.Generated.SpinaDefaults.SubtitleVerticalMarginPercent;
    public string SubtitleBackdropStyle { get; set; } = Spina.Generated.SpinaDefaults.SubtitleBackdropStyle;
    public bool SecondarySubtitleTopAnchored { get; set; } = Spina.Generated.SpinaDefaults.SecondarySubtitleTopAnchored;
    public bool ScreenshotIncludeSubtitles { get; set; } = Spina.Generated.SpinaDefaults.ScreenshotIncludeSubtitles;
    public string WindowAspectFitMode { get; set; } = Spina.Generated.SpinaDefaults.WindowAspectFitMode;
    public bool RestoreWindowOnLeaveVideo { get; set; } = Spina.Generated.SpinaDefaults.RestoreWindowOnLeaveVideo;
    public bool AutoCropBlackBars { get; set; } = Spina.Generated.SpinaDefaults.AutoCropBlackBars;
    public string TubeWallLayoutStyle { get; set; } = Spina.Generated.SpinaDefaults.TubeWallLayoutStyle;
    public string TubeWallDirectorMode { get; set; } = Spina.Generated.SpinaDefaults.TubeWallDirectorMode;
    public double TubeWallMinHoldSec { get; set; } = Spina.Generated.SpinaDefaults.TubeWallMinHoldSec;
    public double TubeWallMaxHoldSec { get; set; } = Spina.Generated.SpinaDefaults.TubeWallMaxHoldSec;
    public double TubeWallCooldownSec { get; set; } = Spina.Generated.SpinaDefaults.TubeWallCooldownSec;
    public bool TubeWallPreCueEnabled { get; set; } = Spina.Generated.SpinaDefaults.TubeWallPreCueEnabled;
    public bool TubeWallAudioCrossfade { get; set; } = Spina.Generated.SpinaDefaults.TubeWallAudioCrossfade;
    public string TubeWallFavoritesDir { get; set; } = Spina.Generated.SpinaDefaults.TubeWallFavoritesDir;
    public bool PodcastVoiceClarityEnabled { get; set; } = false;
    public int? WindowWidth { get; set; }
    public int? WindowHeight { get; set; }
    public int? WindowX { get; set; }
    public int? WindowY { get; set; }
    public List<string> DisabledBuiltInPlugins { get; set; } = [];
    public List<string> LibraryFolders { get; set; } = [];
    public List<string> HiddenFolders { get; set; } = [];
    public List<string> DisabledPluginIds { get; set; } = [];
    public List<string> IsolatedProfilePluginIds { get; set; } = [];
    public List<string> SecretPluginIds { get; set; } = [];
    public Dictionary<string, string> SelectedChannelRegions { get; set; } = [];
    public Dictionary<string, List<string>> ExtraAllowedHosts { get; set; } = [];
}

public sealed class SubtitleCue
{
    [JsonPropertyName("id")]
    public int Id { get; set; }

    [JsonPropertyName("startTime")]
    public double StartTime { get; set; }

    [JsonPropertyName("endTime")]
    public double EndTime { get; set; }

    [JsonPropertyName("text")]
    public string Text { get; set; } = string.Empty;
}

public sealed class MediaTrackInfo
{
    [JsonPropertyName("id")]
    public int Id { get; set; }

    [JsonPropertyName("type")]
    public string Type { get; set; } = string.Empty;

    [JsonPropertyName("title")]
    public string? Title { get; set; }

    [JsonPropertyName("lang")]
    public string? Language { get; set; }

    [JsonPropertyName("selected")]
    public bool IsSelected { get; set; }

    [JsonPropertyName("external")]
    public bool IsExternal { get; set; }

    [JsonPropertyName("codec")]
    public string? Codec { get; set; }

    [JsonIgnore]
    public string DisplayLabel
    {
        get
        {
            var parts = new List<string>();
            if (!string.IsNullOrWhiteSpace(Title))
            {
                parts.Add(Title!);
            }
            if (!string.IsNullOrWhiteSpace(Language))
            {
                parts.Add(Language!.ToUpperInvariant());
            }
            if (!string.IsNullOrWhiteSpace(Codec))
            {
                parts.Add(Codec!.ToUpperInvariant());
            }
            return parts.Count > 0 ? $"#{Id} · {string.Join(" · ", parts)}" : $"Track #{Id}";
        }
    }
}

public sealed class PodcastEpisode
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("showID")]
    public string ShowId { get; set; } = string.Empty;

    [JsonPropertyName("guid")]
    public string Guid { get; set; } = string.Empty;

    [JsonPropertyName("title")]
    public string Title { get; set; } = string.Empty;

    [JsonPropertyName("summary")]
    public string Summary { get; set; } = string.Empty;

    [JsonPropertyName("pubDateISO")]
    public string? PubDateIso { get; set; }

    [JsonPropertyName("pubDateEpoch")]
    public long? PubDateEpoch { get; set; }

    [JsonPropertyName("duration")]
    public double? Duration { get; set; }

    [JsonPropertyName("audioURL")]
    public string AudioUrl { get; set; } = string.Empty;

    [JsonPropertyName("artworkURL")]
    public string? ArtworkUrl { get; set; }

    [JsonPropertyName("showNotes")]
    public string? ShowNotes { get; set; }

    [JsonPropertyName("linkURL")]
    public string? LinkUrl { get; set; }

    [JsonIgnore]
    public string DurationLabel
    {
        get
        {
            if (Duration is not > 0 || !double.IsFinite(Duration.Value))
            {
                return string.Empty;
            }
            var ts = TimeSpan.FromSeconds(Duration.Value);
            return ts.TotalHours >= 1
                ? $"{(int)ts.TotalHours}:{ts.Minutes:00}:{ts.Seconds:00}"
                : $"{ts.Minutes}:{ts.Seconds:00}";
        }
    }
}

public sealed class PodcastShow
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("feedURL")]
    public string FeedUrl { get; set; } = string.Empty;

    [JsonPropertyName("title")]
    public string Title { get; set; } = string.Empty;

    [JsonPropertyName("author")]
    public string Author { get; set; } = string.Empty;

    [JsonPropertyName("summary")]
    public string Summary { get; set; } = string.Empty;

    [JsonPropertyName("artworkURL")]
    public string? ArtworkUrl { get; set; }

    [JsonPropertyName("websiteURL")]
    public string? WebsiteUrl { get; set; }

    public double? PlaybackSpeedOverride { get; set; }

    [JsonPropertyName("episodes")]
    public List<PodcastEpisode> Episodes { get; set; } = [];
}

public sealed class OpmlSubscription
{
    [JsonPropertyName("title")]
    public string Title { get; set; } = string.Empty;

    [JsonPropertyName("feedURL")]
    public string FeedUrl { get; set; } = string.Empty;

    [JsonPropertyName("websiteURL")]
    public string? WebsiteUrl { get; set; }
}

public sealed class PodcastSubscriptionDocument
{
    public int SchemaVersion { get; set; } = 1;
    public List<PodcastShow> Shows { get; set; } = [];
}

public sealed class XiaoyuzhouEpisodeMeta
{
    [JsonPropertyName("audioUrl")]
    public string AudioUrl { get; set; } = string.Empty;

    [JsonPropertyName("title")]
    public string? Title { get; set; }

    [JsonPropertyName("imageUrl")]
    public string? ImageUrl { get; set; }
}

public sealed class VideoWallTileEntry
{
    public string Id { get; set; } = Guid.NewGuid().ToString("N")[..12];
    public string Title { get; set; } = "Untitled Tile";
    public string SourceUri { get; set; } = string.Empty;
    public string Kind { get; set; } = "local"; // local | stream | web
    public int FavoriteLevel { get; set; } = 0; // 0 = none | 1 = favorite | 2 = superFavorite
}

public sealed class VideoWallBookmarkEntry
{
    public string Id { get; set; } = Guid.NewGuid().ToString("N")[..12];
    public string Title { get; set; } = string.Empty;
    public string SourceUri { get; set; } = string.Empty;
    public double PositionSeconds { get; set; }
    public string? CollectionName { get; set; }
    public string CreatedAtIso { get; set; } = DateTimeOffset.UtcNow.ToString("O");

    [JsonIgnore]
    public string PositionLabel => Services.SubtitleOverlayHelper.FormatTimestamp(PositionSeconds);
}

public sealed class VideoWallCollectionEntry
{
    public string Id { get; set; } = Guid.NewGuid().ToString("N")[..12];
    public string Name { get; set; } = string.Empty;
    public List<string> TileIds { get; set; } = [];
}

public sealed class VideoWallFeedEntry : INotifyPropertyChanged
{
    private string _id = Guid.NewGuid().ToString("N")[..12];
    private string _name = string.Empty;
    private string _queryOrUrl = string.Empty;
    private List<string> _tags = [];
    private int _dailyCount = 9;
    private int _maxHeight = 1080;
    private string _deliveryMode = "offlineNightly"; // offlineNightly | streamLive
    private int _keepDays = 7;
    private bool _enabled = true;
    private string? _lastFetchedAt;

    public event PropertyChangedEventHandler? PropertyChanged;

    private bool SetField<T>(ref T field, T value, [CallerMemberName] string? propertyName = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value)) return false;
        field = value;
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
        return true;
    }

    public string Id { get => _id; set => SetField(ref _id, value); }
    public string Name { get => _name; set => SetField(ref _name, value); }
    public string QueryOrUrl { get => _queryOrUrl; set => SetField(ref _queryOrUrl, value); }
    public List<string> Tags { get => _tags; set => SetField(ref _tags, value); }
    public int DailyCount { get => _dailyCount; set => SetField(ref _dailyCount, value); }
    public int MaxHeight { get => _maxHeight; set => SetField(ref _maxHeight, value); }
    public string DeliveryMode { get => _deliveryMode; set => SetField(ref _deliveryMode, value); }
    public int KeepDays { get => _keepDays; set => SetField(ref _keepDays, value); }
    public bool Enabled { get => _enabled; set => SetField(ref _enabled, value); }
    public string? LastFetchedAt { get => _lastFetchedAt; set => SetField(ref _lastFetchedAt, value); }
}

public sealed class VideoWallDocument
{
    public int SchemaVersion { get; set; } = 1;
    public string Layout { get; set; } = "2x2"; // stageRail | spotlight | 1x2 | 2x2 | 2x3
    public string? ActiveAudioTileId { get; set; }
    public List<VideoWallTileEntry> Tiles { get; set; } = [];
    public List<VideoWallBookmarkEntry> Bookmarks { get; set; } = [];
    public List<VideoWallCollectionEntry> Collections { get; set; } = [];
    public List<VideoWallFeedEntry> Feeds { get; set; } = [];
}

public enum PlaybackSourceKind
{
    None = 0,
    Cinema = 1,
    Podcast = 2,
    WebChannel = 3,
    VideoWall = 4,
}

public sealed record PlaybackSnapshot(
    PlaybackSourceKind SourceKind,
    string Title,
    string Subtitle,
    string? ArtworkUri,
    bool IsPlaying,
    double PositionSeconds,
    double DurationSeconds,
    double VolumePercent,
    double Speed);

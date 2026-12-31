using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.ComponentModel;
using Scena.Windows.Models;
using Scena.Windows.Services;

namespace Scena.Windows.ViewModels;

public sealed partial class SettingsViewModel
{
    public bool HasWallFeeds => WallFeeds.Count > 0;

    public bool DoubanEnabled
    {
        get => _doubanEnabled;
        set
        {
            if (_doubanEnabled == value)
            {
                return;
            }
            if (!_services.Preferences.Update(p =>
                {
                    p.ShowDoubanInToolbar = value;
                    p.DoubanEnabled = value;
                }))
            {
                ReportError("Failed to save Douban preference.");
                OnPropertyChanged();
                return;
            }
            _doubanEnabled = value;
            OnPropertyChanged();
            _onRatingsChanged();
        }
    }

    public string DoubanCustomEndpoint
    {
        get => _doubanCustomEndpoint;
        set
        {
            string cleaned = (value ?? string.Empty).Trim();
            if (string.Equals(_doubanCustomEndpoint, cleaned, StringComparison.Ordinal)) return;
            if (!string.IsNullOrEmpty(cleaned) && RatingsUrlHelper.ValidateHttpsUrl(cleaned) is null)
            {
                ReportError(LocalizedStrings.Get("settings_winSettingsviewmodelCustomDoubanEndpointMust", "Custom Douban endpoint must use https://."));
                return;
            }
            if (!_services.Preferences.Update(p => p.DoubanCustomEndpoint = cleaned)) return;
            _doubanCustomEndpoint = cleaned;
            OnPropertyChanged();
        }
    }

    public string TmdbLanguage
    {
        get => _tmdbLanguage;
        set
        {
            string cleaned = string.IsNullOrWhiteSpace(value) ? "auto" : value.Trim();
            if (string.Equals(_tmdbLanguage, cleaned, StringComparison.OrdinalIgnoreCase)) return;
            if (!_services.Preferences.Update(p => p.TmdbLanguage = cleaned)) return;
            _tmdbLanguage = cleaned;
            OnPropertyChanged();
        }
    }

    public bool ImdbAutoRefreshWeekly
    {
        get => _imdbAutoRefreshWeekly;
        set
        {
            if (_imdbAutoRefreshWeekly == value) return;
            if (!_services.Preferences.Update(p => p.ImdbAutoRefreshWeekly = value)) return;
            _imdbAutoRefreshWeekly = value;
            OnPropertyChanged();
        }
    }

    public double ImdbDownloadProgress
    {
        get => _imdbDownloadProgress;
        private set => SetProperty(ref _imdbDownloadProgress, value);
    }

    public string TmdbStatusSummary
    {
        get => _tmdbStatusSummary;
        private set => SetProperty(ref _tmdbStatusSummary, value);
    }

    public string DoubanBreakerSummary
    {
        get => _doubanBreakerSummary;
        private set => SetProperty(ref _doubanBreakerSummary, value);
    }

    public bool IsDoubanBreakerTripped
    {
        get => _isDoubanBreakerTripped;
        private set => SetProperty(ref _isDoubanBreakerTripped, value);
    }

    public bool HasTmdbKey => _services.Ratings.HasTmdbKey;
    public bool HasDoubanToken => _services.Ratings.HasDoubanToken;

    public void SaveTmdbKey(string key)
    {
        if (string.IsNullOrWhiteSpace(key)) return;
        if (_services.Ratings.SaveTmdbKey(key))
        {
            OnPropertyChanged(nameof(HasTmdbKey));
            RefreshStatus();
            ReportSuccess(LocalizedStrings.Get("settings_winSettingsviewmodelTmdbKeySavedSecurely", "TMDb key saved securely with Windows DPAPI."));
        }
        else
        {
            ReportError(LocalizedStrings.Get("settings_winSettingsviewmodelFailedToSaveTmdb", "Failed to save TMDb key."));
        }
    }

    public void ClearTmdbKey()
    {
        _services.Ratings.ClearTmdbKey();
        OnPropertyChanged(nameof(HasTmdbKey));
        RefreshStatus();
        ReportSuccess(LocalizedStrings.Get("settings_winSettingsviewmodelTmdbKeyRemoved", "TMDb key removed."));
    }

    public void SaveDoubanToken(string token)
    {
        if (string.IsNullOrWhiteSpace(token)) return;
        if (_services.Ratings.SaveDoubanToken(token))
        {
            OnPropertyChanged(nameof(HasDoubanToken));
            ReportSuccess(LocalizedStrings.Get("settings_winSettingsviewmodelDoubanTokenSavedSecurely", "Douban token saved securely."));
        }
        else
        {
            ReportError(LocalizedStrings.Get("settings_winSettingsviewmodelFailedToSaveDouban", "Failed to save Douban token."));
        }
    }

    public void ClearDoubanToken()
    {
        _services.Ratings.ClearDoubanToken();
        OnPropertyChanged(nameof(HasDoubanToken));
        ReportSuccess(LocalizedStrings.Get("settings_winSettingsviewmodelDoubanTokenRemoved", "Douban token removed."));
    }

    public void ResetDoubanBreaker()
    {
        _services.Ratings.ResetDoubanBreaker();
        RefreshStatus();
        ReportSuccess(LocalizedStrings.Get("settings_winSettingsviewmodelDouban6HourCircuit", "Douban 6-hour circuit breaker reset."));
    }

    public async Task DownloadIMDbDatasetAsync()
    {
        if (IsImportingImdb) return;
        IsImportingImdb = true;
        ImdbDownloadProgress = 0;
        try
        {
            var progress = new Progress<double>(p => ImdbDownloadProgress = p * 100.0);
            var (ok, rows, error) = await _services.Ratings.DownloadIMDbDatasetAsync(progress);
            if (ok)
            {
                RefreshStatus();
                _onRatingsChanged();
                ReportSuccess(LocalizedStrings.Format("settings_ratingsImdbUpdatedFormat", "Updated {0} titles from IMDb.", rows.ToString("N0")));
            }
            else
            {
                ReportError(error ?? "Failed to download IMDb ratings dataset.");
            }
        }
        finally
        {
            IsImportingImdb = false;
        }
    }

    public bool DoubanLookupEnabled
    {
        get => _doubanLookupEnabled;
        set
        {
            if (_doubanLookupEnabled == value) return;
            if (!_services.Preferences.Update(p => p.DoubanLookupEnabled = value))
            {
                ReportError("Failed to save Douban lookup preference.");
                OnPropertyChanged();
                return;
            }
            _doubanLookupEnabled = value;
            OnPropertyChanged();
        }
    }

    public string WallLayoutStyle
    {
        get => _wallLayoutStyle;
        set
        {
            if (_wallLayoutStyle == value) return;
            if (!_services.Preferences.Update(p => p.TubeWallLayoutStyle = value)) return;
            _wallLayoutStyle = value;
            OnPropertyChanged();
        }
    }

    public string WallDirectorMode
    {
        get => _wallDirectorMode;
        set
        {
            if (_wallDirectorMode == value) return;
            if (!_services.Preferences.Update(p => p.TubeWallDirectorMode = value)) return;
            _wallDirectorMode = value;
            OnPropertyChanged();
        }
    }

    public double WallMinHoldSec
    {
        get => _wallMinHoldSec;
        set
        {
            double clamped = double.IsFinite(value) ? Math.Clamp(value, 4, 120) : Spina.Generated.SpinaDefaults.TubeWallMinHoldSec;
            if (Math.Abs(_wallMinHoldSec - clamped) < 0.5) return;
            if (!_services.Preferences.Update(p => p.TubeWallMinHoldSec = clamped)) return;
            _wallMinHoldSec = clamped;
            OnPropertyChanged();
            OnPropertyChanged(nameof(WallPacingPreset));
        }
    }

    public double WallMaxHoldSec
    {
        get => _wallMaxHoldSec;
        set
        {
            double clamped = double.IsFinite(value) ? Math.Clamp(value, 5, 300) : Spina.Generated.SpinaDefaults.TubeWallMaxHoldSec;
            if (Math.Abs(_wallMaxHoldSec - clamped) < 0.5) return;
            if (!_services.Preferences.Update(p => p.TubeWallMaxHoldSec = clamped)) return;
            _wallMaxHoldSec = clamped;
            OnPropertyChanged();
            OnPropertyChanged(nameof(WallPacingPreset));
        }
    }

    public double WallCooldownSec
    {
        get => _wallCooldownSec;
        set
        {
            double clamped = double.IsFinite(value) ? Math.Clamp(value, 0, 300) : Spina.Generated.SpinaDefaults.TubeWallCooldownSec;
            if (Math.Abs(_wallCooldownSec - clamped) < 0.5) return;
            if (!_services.Preferences.Update(p => p.TubeWallCooldownSec = clamped)) return;
            _wallCooldownSec = clamped;
            OnPropertyChanged();
            OnPropertyChanged(nameof(WallPacingPreset));
        }
    }

    public string WallPacingPreset =>
        WallDirectorPacing.InferPreset(_wallMinHoldSec, _wallMaxHoldSec, _wallCooldownSec) ?? "balanced";

    public void ApplyWallPacingPreset(string preset)
    {
        var (minHold, maxHold, cooldown) = WallDirectorPacing.GetTimings(preset);
        if (!_services.Preferences.Update(p =>
            {
                p.TubeWallMinHoldSec = minHold;
                p.TubeWallMaxHoldSec = maxHold;
                p.TubeWallCooldownSec = cooldown;
            }))
        {
            ReportError("Failed to save Director pacing preset.");
            return;
        }
        _wallMinHoldSec = minHold;
        _wallMaxHoldSec = maxHold;
        _wallCooldownSec = cooldown;
        OnPropertyChanged(nameof(WallMinHoldSec));
        OnPropertyChanged(nameof(WallMaxHoldSec));
        OnPropertyChanged(nameof(WallCooldownSec));
        OnPropertyChanged(nameof(WallPacingPreset));
    }

    public bool WallPreCueEnabled
    {
        get => _wallPreCueEnabled;
        set
        {
            if (_wallPreCueEnabled == value) return;
            if (!_services.Preferences.Update(p => p.TubeWallPreCueEnabled = value)) return;
            _wallPreCueEnabled = value;
            OnPropertyChanged();
        }
    }

    public bool WallAudioCrossfade
    {
        get => _wallAudioCrossfade;
        set
        {
            if (_wallAudioCrossfade == value) return;
            if (!_services.Preferences.Update(p => p.TubeWallAudioCrossfade = value)) return;
            _wallAudioCrossfade = value;
            OnPropertyChanged();
        }
    }

    public static string ResolveDisplayFavoritesDir(string? raw) =>
        FavoritesStore.ResolveConfiguredDirectory(raw);

    public string WallFavoritesDir
    {
        get => ResolveDisplayFavoritesDir(_wallFavoritesDir);
        set
        {
            string resolved = FavoritesStore.ResolveConfiguredDirectory(value);
            if (string.Equals(_wallFavoritesDir, resolved, StringComparison.Ordinal)) return;
            if (!_services.Preferences.Update(p => p.TubeWallFavoritesDir = resolved)) return;
            _wallFavoritesDir = resolved;
            _services.RebuildFavoritesStore();
            OnPropertyChanged();
            OnPropertyChanged(nameof(WallStoresSummary));
        }
    }

    public void ReloadWallFeeds()
    {
        WallFeeds.Clear();
        foreach (var f in _services.VideoWallFeeds.Feeds)
        {
            WallFeeds.Add(f);
        }
        OnPropertyChanged(nameof(HasWallFeeds));
        OnPropertyChanged(nameof(WallStoresSummary));
    }

    public bool AddWallFeed(string name, string queryOrUrl, int dailyCount = 9, int maxHeight = 1080)
    {
        var added = _services.VideoWallFeeds.AddOrUpdateFeed(name, queryOrUrl, dailyCount: dailyCount, maxHeight: maxHeight);
        if (added is null)
        {
            ReportError("Enter both a feed name and a valid query or URL.");
            return false;
        }
        ReloadWallFeeds();
        ReportSuccess(LocalizedStrings.Get("common_saved", "Saved"));
        return true;
    }

    public void RemoveWallFeed(string id)
    {
        if (_services.VideoWallFeeds.RemoveFeed(id))
        {
            ReloadWallFeeds();
        }
    }

    public void SetWallFeedEnabled(string id, bool enabled)
    {
        if (_services.VideoWallFeeds.SetFeedEnabled(id, enabled))
        {
            ReloadWallFeeds();
        }
    }

    public async Task FetchWallFeedsNowAsync(CancellationToken ct = default)
    {
        var enabled = _services.VideoWallFeeds.Feeds.Where(f => f.Enabled).ToList();
        if (enabled.Count == 0)
        {
            ReportError("No enabled Wall feeds configured.");
            return;
        }
        var probe = await ExternalStdioPluginService.ProbeYtDlpAsync(ct);
        if (!probe.Available)
        {
            ReportError("yt-dlp is not installed on PATH. Install yt-dlp to fetch Wall feeds.");
            return;
        }
        int fetched = 0;
        int totalItems = 0;
        string? lastFetchedAt = null;
        var errors = new List<string>();
        foreach (var feed in enabled)
        {
            if (ct.IsCancellationRequested) break;
            if (!Uri.TryCreate(feed.QueryOrUrl.Trim(), UriKind.Absolute, out var uri)
                || !string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
            {
                errors.Add($"{feed.Name}: requires https:// URL");
                continue;
            }
            var (ok, doc, err) = await ExternalStdioPluginService.FetchMetadataJsonAsync(uri.AbsoluteUri, TimeSpan.FromSeconds(25), ct);
            if (ok && doc is not null)
            {
                using (doc)
                {
                    int itemCount = FeedConfigStore.CountMetadataItems(doc);
                    string fetchedAt = DateTimeOffset.UtcNow.ToString("O");
                    if (!_services.VideoWallFeeds.MarkFeedFetched(feed.Id, fetchedAt))
                    {
                        errors.Add($"{feed.Name}: failed to persist LastFetchedAt");
                        continue;
                    }
                    totalItems += itemCount;
                    lastFetchedAt = fetchedAt;
                    fetched++;
                }
            }
            else
            {
                errors.Add($"{feed.Name}: {err ?? "fetch failed"}");
            }
        }
        if (fetched > 0)
        {
            ReloadWallFeeds();
        }
        string stampSuffix = lastFetchedAt is not null ? $" at {lastFetchedAt}" : string.Empty;
        if (errors.Count > 0)
        {
            ReportError($"Fetched {fetched}/{enabled.Count} feed(s) ({totalItems} item(s)){stampSuffix}. Issues: {string.Join("; ", errors)}");
        }
        else
        {
            ReportSuccess($"Fetched {fetched} feed(s) ({totalItems} item(s)) via yt-dlp{stampSuffix}.");
        }
    }

    public string WallStoresSummary
    {
        get
        {
            int feeds = _services.VideoWallFeeds.Feeds.Count;
            int signals = _services.TasteProfile.SignalCount;
            int favs = _services.Favorites.ScanFavorites().Count;
            return LocalizedStrings.Format(
                "wall_storesSummaryFormat",
                "{0} feeds · {1} taste signals · {2} favorites",
                feeds,
                signals,
                favs);
        }
    }

    public void ResetTasteProfile()
    {
        if (_services.TasteProfile.Reset())
        {
            OnPropertyChanged(nameof(WallStoresSummary));
            ReportSuccess(LocalizedStrings.Get("wall_tasteProfileReset", "Taste profile reset."));
        }
        else
        {
            ReportError(LocalizedStrings.Get("wall_tasteProfileResetFailed", "Failed to reset taste profile."));
        }
    }

    public string YtDlpStatusSummary
    {
        get => _ytDlpStatusSummary;
        private set => SetProperty(ref _ytDlpStatusSummary, value);
    }

    public bool IsImportingImdb
    {
        get => _isImportingImdb;
        private set => SetProperty(ref _isImportingImdb, value);
    }

    public string ImdbStatusSummary
    {
        get => _imdbStatusSummary;
        private set => SetProperty(ref _imdbStatusSummary, value);
    }

    public string ImdbPathText
    {
        get => _imdbPathText;
        private set => SetProperty(ref _imdbPathText, value);
    }

    private static string? FindYtDlpOnPath()
    {
        string pathEnv = Environment.GetEnvironmentVariable("PATH") ?? string.Empty;
        string[] names = OperatingSystem.IsWindows() ? ["yt-dlp.exe", "yt-dlp.cmd"] : ["yt-dlp"];
        foreach (string dir in pathEnv.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
        {
            foreach (string name in names)
            {
                try
                {
                    string candidate = Path.Combine(dir.Trim(), name);
                    if (File.Exists(candidate))
                    {
                        return candidate;
                    }
                }
                catch { }
            }
        }
        return null;
    }

    public async Task ImportIMDbGzipAsync(string gzPath)
    {
        if (string.IsNullOrWhiteSpace(gzPath) || IsImportingImdb)
        {
            return;
        }
        IsImportingImdb = true;
        try
        {
            var (ok, rows, error) = await Task.Run(() => _services.Ratings.ImportIMDbGzip(gzPath));
            if (ok)
            {
                RefreshStatus();
                _onRatingsChanged();
                ReportSuccess(LocalizedStrings.Format("settings_ratingsImdbUpdatedFormat", "Updated {0} titles.", rows.ToString("N0")));
            }
            else
            {
                ReportError(error ?? "Failed to import IMDb ratings gzip.");
            }
        }
        finally
        {
            IsImportingImdb = false;
        }
    }

    public void ClearExpiredRatingsCache()
    {
        var (ok, deleted, err) = _services.Ratings.ClearExpiredCache();
        if (ok) ReportSuccess($"Cleared {deleted} expired ratings cache row(s).");
        else ReportError(err ?? "Failed to clear expired cache.");
    }

    public void ClearRatingsCachesPreservingPins()
    {
        var (ok, err) = _services.Ratings.ClearCachesPreservingPins();
        if (ok) ReportSuccess("Cleared ratings cache while preserving user pins.");
        else ReportError(err ?? "Failed to clear ratings cache.");
    }
}

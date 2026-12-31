using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.ComponentModel;
using Scena.Windows.Models;
using Scena.Windows.Services;

namespace Scena.Windows.ViewModels;

public sealed class ChannelExtraHostItem
{
    public string PluginId { get; init; } = string.Empty;
    public string Host { get; init; } = string.Empty;
    public string RemoveA11yName => LocalizedStrings.Format("settings_removeAllowedHostA11y", "Remove allowed host {0}", Host);
}

public sealed class BuiltInPluginRow : ObservableObject
{
    private readonly AppServices _services;
    private readonly Action _onChanged;
    private readonly Action<string> _onError;
    private bool _isEnabled;

    public string PluginId { get; }
    public string Name { get; }
    public string Description { get; }
    public string EnableA11yName => LocalizedStrings.Format("settings_enableChannelA11y", "Enable {0}", Name);

    public bool IsEnabled
    {
        get => _isEnabled;
        set
        {
            if (_isEnabled == value) return;
            if (!_services.Preferences.Update(p =>
                {
                    p.DisabledBuiltInPlugins.RemoveAll(id => string.Equals(id, PluginId, StringComparison.OrdinalIgnoreCase));
                    if (!value) p.DisabledBuiltInPlugins.Add(PluginId);
                }))
            {
                _onError($"Failed to save plugin state for '{Name}'.");
                OnPropertyChanged();
                return;
            }
            _isEnabled = value;
            OnPropertyChanged();
            _onChanged();
        }
    }

    public BuiltInPluginRow(string pluginId, string name, string description, AppServices services, Action onChanged, Action<string> onError)
    {
        PluginId = pluginId;
        Name = name;
        Description = description;
        _services = services;
        _onChanged = onChanged;
        _onError = onError;
        _isEnabled = !services.Preferences.Current.DisabledBuiltInPlugins.Contains(pluginId, StringComparer.OrdinalIgnoreCase);
    }
}

public sealed class HiddenFolderRow
{
    public string Path { get; init; } = string.Empty;
    public string RemoveA11yName => LocalizedStrings.Format("settings_removeHiddenFolderA11y", "Remove hidden folder {0}", Path);
}

public sealed class ChannelToggleRow : ObservableObject
{
    private readonly AppServices _services;
    private readonly Action _onChanged;
    private readonly Action<string> _onError;
    private readonly Action<ChannelToggleRow, int> _onMove;
    private readonly Action<ChannelToggleRow> _onRemoveCustom;
    private readonly Action<string>? _onSessionInvalidated;
    private bool _isEnabled;
    private bool _useIsolatedProfile;
    private bool _isSecret;
    private bool _isPinned;

    public ObservableCollection<ChannelExtraHostItem> ExtraHosts { get; } = [];

    public ChannelInfo Info { get; }
    public string Slug => Info.Slug;
    public string FallbackGlyph => Info.Glyph;
    public string Name => Info.Name;
    public string CategoryLabel => Info.Section switch
    {
        ChannelSection.Listening => LocalizedStrings.Get("nav_sectionAudio", "Listening"),
        ChannelSection.Reading => LocalizedStrings.Get("nav_sectionReading", "Reading"),
        _ => LocalizedStrings.Get("nav_sectionVideo", "Watching"),
    };
    public string StoreUuidShort => Info.DataStoreUuid.Length >= 8 ? Info.DataStoreUuid[..8] : Info.DataStoreUuid;
    public string DrmLabel => Info.DrmProtected
        ? "PlayReady / Widevine DRM"
        : (LocalizedStrings.Get("settings_standardWeb", "Standard Web"));
    public string OriginLabel => Info.IsCustom
        ? (LocalizedStrings.Get("channels_categoryCustom", "Custom"))
        : (Info.IsBuiltIn
            ? (LocalizedStrings.Get("plugins_badgeBuiltIn", "Built-in"))
            : (LocalizedStrings.Get("settings_winSettingsviewmodelPlugin", "Plugin")));
    public string ToggleOnLabel => LocalizedStrings.Get("a11y_on", "On");
    public string ToggleOffLabel => LocalizedStrings.Get("a11y_off", "Off");
    public string ToggleIsoLabel => LocalizedStrings.Get("settings_winSettingsviewmodelIso", "Iso");
    public string ToggleSsoLabel => LocalizedStrings.Get("settings_winSettingsviewmodelSso", "SSO");
    public bool IsCustom => Info.IsCustom;
    public bool HasExtraHosts => ExtraHosts.Count > 0;
    public string IsolateAutomationName => LocalizedStrings.Format("settings_isolateChannelA11y", "Isolate profile for {0}", Name);
    public string EnableAutomationName => LocalizedStrings.Format("settings_enableChannelA11y", "Enable {0}", Name);
    public string SecretAutomationName => LocalizedStrings.Format("settings_secretChannelA11y", "Mark {0} as secret", Name);
    public string PinAutomationName => LocalizedStrings.Format("settings_pinChannelA11y", "Pin {0} to sidebar", Name);
    public string MoveUpAutomationName => LocalizedStrings.Format("settings_moveChannelUpA11y", "Move {0} up", Name);
    public string MoveDownAutomationName => LocalizedStrings.Format("settings_moveChannelDownA11y", "Move {0} down", Name);
    public string RemoveCustomAutomationName => LocalizedStrings.Format("settings_removeCustomChannelA11y", "Remove custom channel {0}", Name);
    public string ProfileBadgeLabel => WebChannelPolicyService.FormatProfileBadge(
        Info,
        _isSecret,
        _useIsolatedProfile);

    public bool IsEnabled
    {
        get => _isEnabled;
        set
        {
            if (_isEnabled == value) return;
            if (!_services.ChannelsState.SetChannelEnabled(Info.PluginId, value))
            {
                _onError(_services.ChannelsState.StatusMessage ?? $"Failed to save enabled state for '{Info.Name}'.");
                OnPropertyChanged();
                return;
            }
            _isEnabled = value;
            OnPropertyChanged();
            _onChanged();
        }
    }

    public bool UseIsolatedProfile
    {
        get => _useIsolatedProfile;
        set
        {
            if (_useIsolatedProfile == value) return;
            if (!_services.Preferences.SetChannelIsolated(Info.PluginId, value))
            {
                _onError($"Failed to save profile isolation preference for '{Info.Name}'.");
                OnPropertyChanged();
                return;
            }
            _useIsolatedProfile = value;
            _onSessionInvalidated?.Invoke(Info.PluginId);
            OnPropertyChanged();
            OnPropertyChanged(nameof(ProfileBadgeLabel));
        }
    }

    public bool IsSecret
    {
        get => _isSecret;
        set
        {
            if (_isSecret == value) return;
            if (!_services.ChannelsState.SetChannelSecret(Info.PluginId, value))
            {
                _onError(_services.ChannelsState.StatusMessage ?? LocalizedStrings.Format("settings_secretSaveFailedFormat", "Could not save secret setting for {0}.", Info.Name));
                OnPropertyChanged();
                return;
            }
            _isSecret = value;
            _onSessionInvalidated?.Invoke(Info.PluginId);
            OnPropertyChanged();
            OnPropertyChanged(nameof(ProfileBadgeLabel));
            _onChanged();
        }
    }

    public bool IsPinned
    {
        get => _isPinned;
        set
        {
            if (_isPinned == value) return;
            if (!_services.ChannelsState.SetChannelPinned(Info.PluginId, value))
            {
                _onError(_services.ChannelsState.StatusMessage ?? $"Could not update pin state for '{Info.Name}'.");
                OnPropertyChanged();
                return;
            }
            _isPinned = value;
            OnPropertyChanged();
            _onChanged();
        }
    }

    public void MoveUp() => _onMove(this, -1);
    public void MoveDown() => _onMove(this, 1);
    public void RequestRemoveCustom() => _onRemoveCustom(this);

    public void RemoveExtraHost(string host)
    {
        if (!_services.ChannelsState.RemoveExtraAllowedHost(Info.PluginId, host))
        {
            _onError(_services.ChannelsState.StatusMessage ?? $"Could not remove allowed host '{host}'.");
            return;
        }
        ReloadExtraHosts();
    }

    public void ReloadExtraHosts()
    {
        ExtraHosts.Clear();
        foreach (string h in _services.ChannelsState.GetExtraAllowedHosts(Info.PluginId))
        {
            ExtraHosts.Add(new ChannelExtraHostItem { PluginId = Info.PluginId, Host = h });
        }
        OnPropertyChanged(nameof(HasExtraHosts));
    }

    public ChannelToggleRow(
        ChannelInfo info,
        AppServices services,
        Action onChanged,
        Action<string> onError,
        Action<ChannelToggleRow, int> onMove,
        Action<ChannelToggleRow> onRemoveCustom,
        Action<string>? onSessionInvalidated = null)
    {
        Info = info;
        _services = services;
        _onChanged = onChanged;
        _onError = onError;
        _onMove = onMove;
        _onRemoveCustom = onRemoveCustom;
        _onSessionInvalidated = onSessionInvalidated;
        _isEnabled = services.ChannelsState.IsChannelEnabled(info.PluginId);
        _useIsolatedProfile = services.Preferences.IsChannelIsolated(info.PluginId);
        _isSecret = services.ChannelsState.IsChannelSecret(info.PluginId);
        _isPinned = services.ChannelsState.IsChannelPinned(info.PluginId);
        ReloadExtraHosts();
    }
}

public sealed class SettingsViewModel : ObservableObject
{
    private readonly AppServices _services;
    private readonly Action<string> _onThemeChanged;
    private readonly Action _onCatalogChanged;
    private readonly Action _onRatingsChanged;
    private readonly Action<bool>? _onDockAnimationChanged;
    private readonly Action<string>? _onTrayAnimationStyleChanged;
    private readonly Action<string>? _onLanguageChanged;
    private readonly Action<string>? _onChannelSessionInvalidated;

    private int _selectedTabIndex;
    private string _uiLanguage = "system";
    private double _volumePercent;
    private double _playbackSpeed;
    private bool _autoNextEpisode;
    private bool _loopEnabled;
    private bool _doubanEnabled;
    private bool _doubanLookupEnabled;
    private string _doubanCustomEndpoint = string.Empty;
    private string _tmdbLanguage = "auto";
    private bool _imdbAutoRefreshWeekly = true;
    private bool _autoCheckUpdates = true;
    private double _imdbDownloadProgress;
    private string _tmdbStatusSummary = string.Empty;
    private string _doubanBreakerSummary = string.Empty;
    private bool _isDoubanBreakerTripped;
    private bool _closeToTray;
    private bool _dockAnimationEnabled = Spina.Generated.SpinaDefaults.DockAnimationEnabled;
    private string _trayAnimationStyle = Spina.Generated.SpinaDefaults.DockAnimationEnabled ? "build_echo" : "off";
    private bool _masterChannelsEnabled;
    private bool _audioEQEnabled;
    private string _audioEQPreset = Spina.Generated.SpinaDefaults.AudioEQPreset;
    private double _audioDelayMs;
    private double _subtitleFontSize = Spina.Generated.SpinaDefaults.SubtitleFontSize;
    private string _subtitleFontFamily = Spina.Generated.SpinaDefaults.SubtitleFontFamily;
    private string _subtitleFontWeight = Spina.Generated.SpinaDefaults.SubtitleFontWeight;
    private string _subtitleTextColor = Spina.Generated.SpinaDefaults.SubtitleTextColor;
    private string _subtitleBackdropStyle = Spina.Generated.SpinaDefaults.SubtitleBackdropStyle;
    private string _subtitleVerticalPosition = Spina.Generated.SpinaDefaults.SubtitleVerticalPosition;
    private double _subtitleVerticalMarginPercent = Spina.Generated.SpinaDefaults.SubtitleVerticalMarginPercent;
    private bool _secondarySubtitleTopAnchored = Spina.Generated.SpinaDefaults.SecondarySubtitleTopAnchored;
    private bool _screenshotIncludeSubtitles = Spina.Generated.SpinaDefaults.ScreenshotIncludeSubtitles;
    private string _wallLayoutStyle = Spina.Generated.SpinaDefaults.TubeWallLayoutStyle;
    private string _wallDirectorMode = Spina.Generated.SpinaDefaults.TubeWallDirectorMode;
    private double _wallMinHoldSec = Spina.Generated.SpinaDefaults.TubeWallMinHoldSec;
    private double _wallMaxHoldSec = Spina.Generated.SpinaDefaults.TubeWallMaxHoldSec;
    private double _wallCooldownSec = Spina.Generated.SpinaDefaults.TubeWallCooldownSec;
    private bool _wallPreCueEnabled = Spina.Generated.SpinaDefaults.TubeWallPreCueEnabled;
    private bool _wallAudioCrossfade = Spina.Generated.SpinaDefaults.TubeWallAudioCrossfade;
    private string _wallFavoritesDir = Spina.Generated.SpinaDefaults.TubeWallFavoritesDir;
    private string _ytDlpStatusSummary = string.Empty;
    private bool _isHistoryPaused;
    private bool _isImportingImdb;
    private bool _showLegacyProfileNotice;
    private string _imdbStatusSummary = string.Empty;
    private string _imdbPathText = string.Empty;
    private string _kernelStatusSummary = string.Empty;
    private string _supportDirText = string.Empty;
    private string _statusMessage = string.Empty;
    private bool _isStatusOpen;
    private string _statusSeverity = "Informational";

    public ObservableCollection<ChannelToggleRow> ChannelRows { get; } = [];
    public ObservableCollection<BuiltInPluginRow> BuiltInPluginRows { get; } = [];
    public ObservableCollection<HiddenFolderRow> HiddenFolders { get; } = [];
    public ObservableCollection<VideoWallFeedEntry> WallFeeds { get; } = [];
    public bool HasWallFeeds => WallFeeds.Count > 0;

    public int SelectedTabIndex
    {
        get => _selectedTabIndex;
        set => SetProperty(ref _selectedTabIndex, value);
    }

    public string StatusMessage
    {
        get => _statusMessage;
        private set => SetProperty(ref _statusMessage, value);
    }

    public bool IsStatusOpen
    {
        get => _isStatusOpen;
        set => SetProperty(ref _isStatusOpen, value);
    }

    public string StatusSeverity
    {
        get => _statusSeverity;
        private set => SetProperty(ref _statusSeverity, value);
    }

    public bool ShowLegacyProfileNotice
    {
        get => _showLegacyProfileNotice;
        private set => SetProperty(ref _showLegacyProfileNotice, value);
    }

    public string LegacyProfileNoticeText => LocalizedStrings.Get(
        "settings_legacyProfilesNotice",
        "Legacy per-channel profiles were detected. Default channels now share one SSO profile, so a one-time sign-in may be needed.");

    public string CurrentTheme => _services.Preferences.Current.Theme?.Trim().ToLowerInvariant() switch
    {
        "light" => "light",
        "system" => "system",
        _ => "dark",
    };

    public bool IsDarkTheme
    {
        get => CurrentTheme == "dark";
        set
        {
            if (value)
            {
                ApplyThemePreference("dark");
            }
        }
    }

    public bool IsLightTheme
    {
        get => CurrentTheme == "light";
        set
        {
            if (value)
            {
                ApplyThemePreference("light");
            }
        }
    }

    public bool IsSystemTheme
    {
        get => CurrentTheme == "system";
        set
        {
            if (value)
            {
                ApplyThemePreference("system");
            }
        }
    }

    private void ApplyThemePreference(string next)
    {
        if (string.Equals(CurrentTheme, next, StringComparison.OrdinalIgnoreCase))
        {
            return;
        }
        if (!_services.Preferences.Update(p => p.Theme = next))
        {
            ReportError("Failed to save theme preference. Preferences file may be locked or corrupt.");
            NotifyThemeChanged();
            return;
        }
        NotifyThemeChanged();
        _onThemeChanged(next);
    }

    private void NotifyThemeChanged()
    {
        OnPropertyChanged(nameof(CurrentTheme));
        OnPropertyChanged(nameof(IsDarkTheme));
        OnPropertyChanged(nameof(IsLightTheme));
        OnPropertyChanged(nameof(IsSystemTheme));
    }

    public string UiLanguage
    {
        get => _uiLanguage;
        set
        {
            string normalized = AppPreferences.NormalizeUiLanguage(value);
            if (string.Equals(_uiLanguage, normalized, StringComparison.OrdinalIgnoreCase))
            {
                return;
            }
            if (!_services.Preferences.Update(p => p.UiLanguage = normalized))
            {
                ReportError(LocalizedStrings.Get("settings_saveLanguageFailedPrefix", "Failed to save language: ") + "Preferences file may be locked or corrupt.");
                OnPropertyChanged();
                return;
            }
            _uiLanguage = normalized;
            LocalizedStrings.SetLanguageOverride(normalized);
            OnPropertyChanged();
            _onLanguageChanged?.Invoke(normalized);
        }
    }

    public double VolumePercent
    {
        get => _volumePercent;
        set
        {
            double normalized = double.IsFinite(value)
                ? Math.Clamp(value, 0.0, 200.0)
                : Math.Round(Spina.Generated.SpinaDefaults.Volume * 100.0);
            if (Math.Abs(_volumePercent - normalized) < 0.001)
            {
                if (!double.IsFinite(value))
                {
                    OnPropertyChanged();
                }
                return;
            }
            double normalizedVolume = Math.Clamp(normalized / 100.0, 0.0, 2.0);
            if (!_services.Preferences.Update(p => p.Volume = normalizedVolume))
            {
                ReportError("Failed to save default volume preference.");
                OnPropertyChanged();
                return;
            }
            _volumePercent = normalized;
            OnPropertyChanged();
            _services.CinemaPlayer.SetVolume(normalized);
            _services.PodcastPlayer.SetVolume(normalized);
        }
    }

    public double PlaybackSpeed
    {
        get => _playbackSpeed;
        set
        {
            double normalized = MpvPlayerService.ClampSpeed(value);
            if (Math.Abs(_playbackSpeed - normalized) < 0.001)
            {
                if (!double.IsFinite(value))
                {
                    OnPropertyChanged();
                }
                return;
            }
            if (!_services.Preferences.Update(p => p.PlaybackSpeed = normalized))
            {
                ReportError("Failed to save default playback speed preference.");
                OnPropertyChanged();
                return;
            }
            _playbackSpeed = normalized;
            OnPropertyChanged();
            _services.CinemaPlayer.SetSpeed(normalized);
            _services.PodcastPlayer.SetSpeed(normalized);
        }
    }

    public bool AutoNextEpisode
    {
        get => _autoNextEpisode;
        set
        {
            if (_autoNextEpisode == value)
            {
                return;
            }
            if (!_services.Preferences.Update(p => p.AutoNextEpisode = value))
            {
                ReportError("Failed to save auto-next preference.");
                OnPropertyChanged();
                return;
            }
            _autoNextEpisode = value;
            OnPropertyChanged();
        }
    }

    public bool LoopEnabled
    {
        get => _loopEnabled;
        set
        {
            if (_loopEnabled == value)
            {
                return;
            }
            if (!_services.Preferences.Update(p => p.LoopEnabled = value))
            {
                ReportError("Failed to save loop preference.");
                OnPropertyChanged();
                return;
            }
            _loopEnabled = value;
            OnPropertyChanged();
            _services.CinemaPlayer.SetLoop(value);
        }
    }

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

    public bool AutoCheckUpdates
    {
        get => _autoCheckUpdates;
        set
        {
            if (_autoCheckUpdates == value) return;
            if (!_services.Preferences.Update(p => p.AutoCheckUpdates = value))
            {
                ReportError("Failed to save automatic update check preference.");
                OnPropertyChanged();
                return;
            }
            _autoCheckUpdates = value;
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

    public bool CloseToTray
    {
        get => _closeToTray;
        set
        {
            if (_closeToTray == value) return;
            if (!_services.Preferences.Update(p => p.CloseToTray = value))
            {
                ReportError("Failed to save close-to-tray preference.");
                OnPropertyChanged();
                return;
            }
            _closeToTray = value;
            OnPropertyChanged();
        }
    }

    public bool DockAnimationEnabled
    {
        get => _dockAnimationEnabled;
        set
        {
            if (_dockAnimationEnabled == value) return;
            string nextStyle = value
                ? (_trayAnimationStyle == "off" ? "build_echo" : _trayAnimationStyle)
                : "off";
            TrayAnimationStyle = nextStyle;
        }
    }

    public string TrayAnimationStyle
    {
        get => _trayAnimationStyle;
        set
        {
            string normalized = value switch
            {
                "build_echo" => "build_echo",
                "depth_shimmer" => "depth_shimmer",
                "off" => "off",
                _ => "build_echo",
            };
            bool enabled = normalized != "off";
            if (_trayAnimationStyle == normalized && _dockAnimationEnabled == enabled) return;
            if (!_services.Preferences.Update(p =>
                {
                    p.TrayAnimationStyle = normalized;
                    p.DockAnimationEnabled = enabled;
                }))
            {
                ReportError("Failed to save tray icon animation preference.");
                OnPropertyChanged();
                OnPropertyChanged(nameof(DockAnimationEnabled));
                return;
            }
            _trayAnimationStyle = normalized;
            _dockAnimationEnabled = enabled;
            _onTrayAnimationStyleChanged?.Invoke(normalized);
            _onDockAnimationChanged?.Invoke(enabled);
            OnPropertyChanged();
            OnPropertyChanged(nameof(DockAnimationEnabled));
        }
    }

    public bool MasterChannelsEnabled
    {
        get => _masterChannelsEnabled;
        set
        {
            if (_masterChannelsEnabled == value) return;
            if (!_services.ChannelsState.SetMasterEnabled(value))
            {
                ReportError(_services.ChannelsState.StatusMessage ?? "Failed to update master Web Channels toggle.");
                OnPropertyChanged();
                return;
            }
            _masterChannelsEnabled = value;
            OnPropertyChanged();
            _onCatalogChanged();
        }
    }

    public bool AudioEQEnabled
    {
        get => _audioEQEnabled;
        set
        {
            if (_audioEQEnabled == value) return;
            if (!_services.Preferences.Update(p => p.AudioEQEnabled = value))
            {
                ReportError("Failed to save EQ preference.");
                OnPropertyChanged();
                return;
            }
            _audioEQEnabled = value;
            ApplyLiveAudioEq();
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public string AudioEQPreset
    {
        get => _audioEQPreset;
        set
        {
            if (_audioEQPreset == value) return;
            if (!_services.Preferences.Update(p => p.AudioEQPreset = value)) return;
            _audioEQPreset = value;
            ApplyLiveAudioEq();
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    private void ApplyLiveAudioEq()
    {
        double[] bands = string.Equals(_audioEQPreset, "custom", StringComparison.OrdinalIgnoreCase)
            ? _services.Preferences.Current.AudioEQCustomBands
            : AudioDspPresets.GetBandsForPreset(_audioEQPreset);
        _services.CinemaPlayer.SetAudioFilterChain(AudioDspPresets.BuildCustomBandsFilterString(bands, _audioEQEnabled));
    }

    public double AudioDelayMs
    {
        get => _audioDelayMs;
        set
        {
            double clamped = MpvPlayerService.ClampAudioDelayMs(value);
            if (Math.Abs(_audioDelayMs - clamped) < 0.5) return;
            if (!_services.Preferences.Update(p => p.AudioDelayMs = (long)Math.Round(clamped))) return;
            _audioDelayMs = clamped;
            _services.CinemaPlayer.SetAudioDelay(clamped / 1000.0);
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public double SubtitleFontSize
    {
        get => _subtitleFontSize;
        set
        {
            double clamped = double.IsFinite(value) ? Math.Clamp(value, 14, 72) : Spina.Generated.SpinaDefaults.SubtitleFontSize;
            if (Math.Abs(_subtitleFontSize - clamped) < 0.5) return;
            if (!_services.Preferences.Update(p => p.SubtitleFontSize = clamped)) return;
            _subtitleFontSize = clamped;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public string SubtitleFontFamily
    {
        get => _subtitleFontFamily;
        set
        {
            string normalized = string.IsNullOrWhiteSpace(value) ? "system" : value.Trim();
            if (string.Equals(_subtitleFontFamily, normalized, StringComparison.Ordinal)) return;
            if (!_services.Preferences.Update(p => p.SubtitleFontFamily = normalized)) return;
            _subtitleFontFamily = normalized;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public string SubtitleFontWeight
    {
        get => _subtitleFontWeight;
        set
        {
            string normalized = string.IsNullOrWhiteSpace(value) ? "semibold" : value.Trim().ToLowerInvariant();
            if (string.Equals(_subtitleFontWeight, normalized, StringComparison.OrdinalIgnoreCase)) return;
            if (!_services.Preferences.Update(p => p.SubtitleFontWeight = normalized)) return;
            _subtitleFontWeight = normalized;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public string SubtitleTextColor
    {
        get => _subtitleTextColor;
        set
        {
            string normalized = string.IsNullOrWhiteSpace(value) ? "white" : value.Trim().ToLowerInvariant();
            if (string.Equals(_subtitleTextColor, normalized, StringComparison.OrdinalIgnoreCase)) return;
            if (!_services.Preferences.Update(p => p.SubtitleTextColor = normalized)) return;
            _subtitleTextColor = normalized;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public string SubtitleBackdropStyle
    {
        get => _subtitleBackdropStyle;
        set
        {
            if (_subtitleBackdropStyle == value) return;
            if (!_services.Preferences.Update(p => p.SubtitleBackdropStyle = value)) return;
            _subtitleBackdropStyle = value;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public string SubtitleVerticalPosition
    {
        get => _subtitleVerticalPosition;
        set
        {
            if (_subtitleVerticalPosition == value) return;
            if (!_services.Preferences.Update(p => p.SubtitleVerticalPosition = value)) return;
            _subtitleVerticalPosition = value;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public double SubtitleVerticalMarginPercent
    {
        get => _subtitleVerticalMarginPercent;
        set
        {
            double clamped = double.IsFinite(value) ? Math.Clamp(value, 0, 30) : Spina.Generated.SpinaDefaults.SubtitleVerticalMarginPercent;
            if (Math.Abs(_subtitleVerticalMarginPercent - clamped) < 0.25) return;
            if (!_services.Preferences.Update(p => p.SubtitleVerticalMarginPercent = clamped)) return;
            _subtitleVerticalMarginPercent = clamped;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public bool SecondarySubtitleTopAnchored
    {
        get => _secondarySubtitleTopAnchored;
        set
        {
            if (_secondarySubtitleTopAnchored == value) return;
            if (!_services.Preferences.Update(p => p.SecondarySubtitleTopAnchored = value)) return;
            _secondarySubtitleTopAnchored = value;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public bool ScreenshotIncludeSubtitles
    {
        get => _screenshotIncludeSubtitles;
        set
        {
            if (_screenshotIncludeSubtitles == value) return;
            if (!_services.Preferences.Update(p => p.ScreenshotIncludeSubtitles = value)) return;
            _screenshotIncludeSubtitles = value;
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

    public bool IsHistoryPaused
    {
        get => _isHistoryPaused;
        set
        {
            if (_isHistoryPaused == value)
            {
                return;
            }
            if (!_services.WatchHistory.SetPaused(value))
            {
                ReportError(_services.WatchHistory.StatusMessage ?? "Failed to update Watch History pause state.");
                OnPropertyChanged();
                return;
            }
            _isHistoryPaused = value;
            OnPropertyChanged();
        }
    }

    public bool HasHiddenFolders => HiddenFolders.Count > 0;
    public bool HasNoHiddenFolders => HiddenFolders.Count == 0;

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

    public string KernelStatusSummary
    {
        get => _kernelStatusSummary;
        private set => SetProperty(ref _kernelStatusSummary, value);
    }

    public string SupportDirText
    {
        get => _supportDirText;
        private set => SetProperty(ref _supportDirText, value);
    }

    public SettingsViewModel(
        AppServices services,
        Action<string> onThemeChanged,
        Action onCatalogChanged,
        Action onRatingsChanged,
        Action<bool>? onDockAnimationChanged = null,
        Action<string>? onChannelSessionInvalidated = null,
        Action<string>? onTrayAnimationStyleChanged = null,
        Action<string>? onLanguageChanged = null)
    {
        _services = services;
        _onThemeChanged = onThemeChanged;
        _onCatalogChanged = onCatalogChanged;
        _onRatingsChanged = onRatingsChanged;
        _onDockAnimationChanged = onDockAnimationChanged;
        _onTrayAnimationStyleChanged = onTrayAnimationStyleChanged;
        _onLanguageChanged = onLanguageChanged;
        _onChannelSessionInvalidated = onChannelSessionInvalidated;

        _uiLanguage = AppPreferences.NormalizeUiLanguage(services.Preferences.Current.UiLanguage);

        _volumePercent = Math.Round(services.Preferences.Current.Volume * 100.0);
        _playbackSpeed = services.Preferences.Current.PlaybackSpeed;
        _autoNextEpisode = services.Preferences.Current.AutoNextEpisode;
        _loopEnabled = services.Preferences.Current.LoopEnabled;
        _doubanEnabled = services.Preferences.Current.ShowDoubanInToolbar;
        _doubanLookupEnabled = services.Preferences.Current.DoubanLookupEnabled;
        _doubanCustomEndpoint = services.Preferences.Current.DoubanCustomEndpoint;
        _tmdbLanguage = services.Preferences.Current.TmdbLanguage;
        _imdbAutoRefreshWeekly = services.Preferences.Current.ImdbAutoRefreshWeekly;
        _autoCheckUpdates = services.Preferences.Current.AutoCheckUpdates;
        _closeToTray = services.Preferences.Current.CloseToTray;
        _trayAnimationStyle = services.Preferences.Current.ResolveTrayAnimationStyle();
        _dockAnimationEnabled = _trayAnimationStyle != "off";
        _masterChannelsEnabled = services.ChannelsState.MasterEnabled;
        _audioEQEnabled = services.Preferences.Current.AudioEQEnabled;
        _audioEQPreset = services.Preferences.Current.AudioEQPreset;
        _audioDelayMs = services.Preferences.Current.AudioDelayMs;
        _subtitleFontSize = services.Preferences.Current.SubtitleFontSize;
        _subtitleFontFamily = services.Preferences.Current.SubtitleFontFamily;
        _subtitleFontWeight = services.Preferences.Current.SubtitleFontWeight;
        _subtitleTextColor = services.Preferences.Current.SubtitleTextColor;
        _subtitleBackdropStyle = services.Preferences.Current.SubtitleBackdropStyle;
        _subtitleVerticalPosition = services.Preferences.Current.SubtitleVerticalPosition;
        _subtitleVerticalMarginPercent = services.Preferences.Current.SubtitleVerticalMarginPercent;
        _secondarySubtitleTopAnchored = services.Preferences.Current.SecondarySubtitleTopAnchored;
        _screenshotIncludeSubtitles = services.Preferences.Current.ScreenshotIncludeSubtitles;
        _wallLayoutStyle = services.Preferences.Current.TubeWallLayoutStyle;
        _wallDirectorMode = services.Preferences.Current.TubeWallDirectorMode;
        _wallMinHoldSec = services.Preferences.Current.TubeWallMinHoldSec;
        _wallMaxHoldSec = services.Preferences.Current.TubeWallMaxHoldSec;
        _wallCooldownSec = services.Preferences.Current.TubeWallCooldownSec;
        _wallPreCueEnabled = services.Preferences.Current.TubeWallPreCueEnabled;
        _wallAudioCrossfade = services.Preferences.Current.TubeWallAudioCrossfade;
        _wallFavoritesDir = ResolveDisplayFavoritesDir(services.Preferences.Current.TubeWallFavoritesDir);
        _isHistoryPaused = services.WatchHistory.Document.IsHistoryPaused;
        _supportDirText = services.Preferences.SupportDirectory;
        _imdbPathText = services.Preferences.ImdbDatabasePath;

        RefreshStatus();
        PopulateBuiltInPlugins();
        PopulateChannels();
        ReloadHiddenFolders();
        ReloadWallFeeds();
    }

    public void RefreshStatus()
    {
        string kernelPart = _services.Kernel.IsAvailable
            ? $"Rust ABI v{_services.Kernel.AbiVersion} ({Path.GetFileName(_services.Kernel.ResolvedLibraryPath ?? "spina_kernel.dll")})"
            : $"Rust unavailable · {_services.Kernel.UnavailableReason}";
        string mpvPart = _services.CinemaPlayer.IsAvailable
            ? $"libmpv ready [{_services.CinemaPlayer.ActiveRenderBackend}]"
            : "libmpv missing";
        KernelStatusSummary = $"{kernelPart} · {mpvPart}";

        string? ytdlp = FindYtDlpOnPath();
        YtDlpStatusSummary = ytdlp is not null
            ? (LocalizedStrings.Format("settings_winSettingsviewmodelDetected0", "Detected: {0}", ytdlp))
            : (LocalizedStrings.Get("settings_winSettingsviewmodelNotInstalledOptionalExternal", "Not installed · Optional external stdio JSON-RPC tool (install yt-dlp to enable)."));

        var imdb = _services.Ratings.GetIMDbStatus();
        ImdbStatusSummary = imdb.Exists && imdb.RowCount > 0
            ? LocalizedStrings.Format("settings_ratingsImdbStatusReadyFormat", "{0} titles ready", imdb.RowCount.ToString("N0"))
                + (string.IsNullOrWhiteSpace(imdb.RunDate) ? string.Empty : $" · {imdb.RunDate}")
            : LocalizedStrings.Get("settings_ratingsImdbStatusMissing", "Not Downloaded (offline)");

        TmdbStatusSummary = _services.Ratings.HasTmdbKey
            ? (LocalizedStrings.Get("settings_winSettingsviewmodelConfiguredDpapiProtectedPost", "Configured (DPAPI-protected; posters & Available On enabled)"))
            : (LocalizedStrings.Get("settings_winSettingsviewmodelNotConfiguredOptionalV3", "Not configured · Optional v3 API key or v4 Bearer token"));

        var breaker = _services.Ratings.GetDoubanBreakerUntil();
        IsDoubanBreakerTripped = breaker is not null;
        DoubanBreakerSummary = breaker is not null
            ? (LocalizedStrings.Format("settings_winSettingsviewmodel6hCircuitBreakerActive", "6h circuit breaker active until {0:HH:mm}", breaker.Value.LocalDateTime))
            : (LocalizedStrings.Get("settings_winSettingsviewmodelCircuitBreakerReadyPolite", "Circuit breaker ready (polite lookup, zero retries)"));
        OnPropertyChanged(nameof(HasTmdbKey));
        OnPropertyChanged(nameof(HasDoubanToken));

        _masterChannelsEnabled = _services.ChannelsState.MasterEnabled;
        OnPropertyChanged(nameof(MasterChannelsEnabled));

        _isHistoryPaused = _services.WatchHistory.Document.IsHistoryPaused;
        OnPropertyChanged(nameof(IsHistoryPaused));
        OnPropertyChanged(nameof(WallStoresSummary));

        var isolatedSet = new HashSet<string>(_services.Preferences.Current.IsolatedProfilePluginIds, StringComparer.OrdinalIgnoreCase);
        ShowLegacyProfileNotice = !_services.Preferences.Current.LegacyProfileNoticeDismissed
            && WebChannelPolicyService.DetectLegacyPerChannelProfiles(
                _services.Preferences.WebChannelsRootPath,
                _services.Channels.Channels,
                isolatedSet);

        ReloadHiddenFolders();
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

    public bool ImportCustomChannelJson(string manifestJson)
    {
        var existingIds = _services.Channels.Channels.Select(c => c.PluginId).ToList();
        var existingStores = _services.Channels.Channels.Select(c => c.DataStoreUuid).ToList();
        var desc = _services.ChannelsState.ImportCustomChannelJson(manifestJson, existingIds, existingStores, out string? err);
        if (desc is null)
        {
            ReportError(err ?? "Failed to validate custom channel manifest.");
            return false;
        }
        _services.Channels.LoadCatalog(customChannels: _services.ChannelsState.State.CustomChannels);
        PopulateChannels();
        _onCatalogChanged();
        ReportSuccess(LocalizedStrings.Format("settings_addedChannelFormat", "Added channel '{0}'.", desc.Name));
        return true;
    }

    private void MoveChannelRow(ChannelToggleRow row, int direction)
    {
        var ids = ChannelRows.Select(r => r.Info.PluginId).ToList();
        if (!_services.ChannelsState.MoveChannel(row.Info.PluginId, direction, ids))
        {
            ReportError(_services.ChannelsState.StatusMessage ?? "Failed to reorder channel.");
            return;
        }
        PopulateChannels();
        _onCatalogChanged();
    }

    private void RemoveCustomChannelRow(ChannelToggleRow row)
    {
        if (!row.Info.IsCustom)
        {
            return;
        }
        if (!_services.ChannelsState.RemoveCustomChannel(row.Info.PluginId))
        {
            ReportError(_services.ChannelsState.StatusMessage ?? $"Failed to remove custom channel '{row.Name}'.");
            return;
        }
        _services.Channels.LoadCatalog(customChannels: _services.ChannelsState.State.CustomChannels);
        PopulateChannels();
        _onCatalogChanged();
        ReportSuccess(LocalizedStrings.Format("settings_removedItemFormat", "Removed \"{0}\".", row.Name));
    }

    public void DismissLegacyProfileNotice()
    {
        if (!_services.Preferences.Update(p => p.LegacyProfileNoticeDismissed = true))
        {
            ReportError("Failed to save notice dismissal.");
            return;
        }
        ShowLegacyProfileNotice = false;
    }

    public void ClearWatchHistory()
    {
        if (_services.WatchHistory.ClearHistory())
        {
            ReportSuccess("Recently Watched history cleared. Hidden folders were kept.");
        }
        else
        {
            ReportError(_services.WatchHistory.StatusMessage ?? "Failed to clear watch history.");
        }
    }

    public void AddHiddenFolder(string folderPath)
    {
        if (_services.WatchHistory.AddHiddenFolder(folderPath))
        {
            ReloadHiddenFolders();
            ReportSuccess($"Hidden folder added: {folderPath}");
        }
        else
        {
            ReportError(_services.WatchHistory.StatusMessage ?? "Failed to add hidden folder.");
        }
    }

    public void RemoveHiddenFolder(string folderPath)
    {
        if (_services.WatchHistory.RemoveHiddenFolder(folderPath))
        {
            ReloadHiddenFolders();
        }
        else
        {
            ReportError(_services.WatchHistory.StatusMessage ?? "Failed to remove hidden folder.");
        }
    }

    public void ReportError(string message)
    {
        StatusMessage = message;
        StatusSeverity = "Error";
        IsStatusOpen = true;
    }

    public void ReportSuccess(string message)
    {
        StatusMessage = message;
        StatusSeverity = "Success";
        IsStatusOpen = true;
    }

    private void ReloadHiddenFolders()
    {
        HiddenFolders.Clear();
        var merged = _services.Preferences.Current.HiddenFolders
            .Concat(_services.WatchHistory.Document.HiddenFolderPaths)
            .Where(f => !string.IsNullOrWhiteSpace(f))
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .OrderBy(f => f, StringComparer.OrdinalIgnoreCase);
        foreach (string folder in merged)
        {
            HiddenFolders.Add(new HiddenFolderRow { Path = folder });
        }
        OnPropertyChanged(nameof(HasHiddenFolders));
        OnPropertyChanged(nameof(HasNoHiddenFolders));
    }

    private void PopulateBuiltInPlugins()
    {
        BuiltInPluginRows.Clear();
        BuiltInPluginRows.Add(new BuiltInPluginRow(
            "com.scenaplayer.plugin.library",
            LocalizedStrings.Get("nav_localMedia", "Local Media"),
            LocalizedStrings.Get("settings_winSettingsviewmodelLocalFoldersNfoMetadata", "Local folders, NFO metadata, posters, and offline IMDb lookup."),
            _services, _onCatalogChanged, ReportError));
        BuiltInPluginRows.Add(new BuiltInPluginRow(
            "com.scenaplayer.plugin.podcasts",
            LocalizedStrings.Get("nav_podcasts", "Podcasts"),
            LocalizedStrings.Get("settings_winSettingsviewmodelRssAtomFeedsOpml", "RSS/Atom feeds, OPML sync, offline downloads, and Voice Clarity EQ."),
            _services, _onCatalogChanged, ReportError));
        BuiltInPluginRows.Add(new BuiltInPluginRow(
            "com.scenaplayer.plugin.tubewall",
            LocalizedStrings.Get("nav_tubeWall", "Wall"),
            LocalizedStrings.Get("settings_winSettingsviewmodelMultiTileWallWith", "Multi-tile wall with Stage+Rail, Heat Director, bookmarks, and Hero window."),
            _services, _onCatalogChanged, ReportError));
    }

    public void PopulateChannels()
    {
        ChannelRows.Clear();
        foreach (var ch in _services.ChannelsState.OrderChannels(_services.Channels.Channels))
        {
            ChannelRows.Add(new ChannelToggleRow(ch, _services, _onCatalogChanged, ReportError, MoveChannelRow, RemoveCustomChannelRow, _onChannelSessionInvalidated));
        }
    }
}

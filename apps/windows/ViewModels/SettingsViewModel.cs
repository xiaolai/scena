using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.ComponentModel;
using Scena.Windows.Models;
using Scena.Windows.Services;

namespace Scena.Windows.ViewModels;

public sealed partial class SettingsViewModel : ObservableObject
{
    private readonly AppServices _services;
    private readonly Action<string> _onThemeChanged;
    private readonly Action _onCatalogChanged;
    private readonly Action _onRatingsChanged;
    private readonly Action<bool>? _onDockAnimationChanged;
    private readonly Action<bool>? _onShowTrayIconChanged;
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
    private bool _showTrayIcon = Spina.Generated.SpinaDefaults.ShowMenuBarIcon;
    private bool _keepMiniOnTop = Spina.Generated.SpinaDefaults.MiniPlayerAlwaysOnTop;
    private bool _autoPauseAudioFocus = Spina.Generated.SpinaDefaults.AutoPauseAudioFocus;
    private bool _singleClickPause = Spina.Generated.SpinaDefaults.SingleClickPause;
    private string _windowAspectFitMode = Spina.Generated.SpinaDefaults.WindowAspectFitMode;
    private bool _restoreWindowOnLeaveVideo = Spina.Generated.SpinaDefaults.RestoreWindowOnLeaveVideo;
    private bool _autoCropBlackBars = Spina.Generated.SpinaDefaults.AutoCropBlackBars;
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

    public string ToggleOnLabel => LocalizedStrings.Get("a11y_on", "On");
    public string ToggleOffLabel => LocalizedStrings.Get("a11y_off", "Off");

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
            OnPropertyChanged(nameof(ToggleOnLabel));
            OnPropertyChanged(nameof(ToggleOffLabel));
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

    public bool ShowTrayIcon
    {
        get => _showTrayIcon;
        set
        {
            if (_showTrayIcon == value) return;
            if (!_services.Preferences.Update(p => p.ShowTrayIcon = value))
            {
                ReportError("Failed to save system tray icon visibility preference.");
                OnPropertyChanged();
                return;
            }
            _showTrayIcon = value;
            _onShowTrayIconChanged?.Invoke(value);
            OnPropertyChanged();
        }
    }

    public bool KeepMiniOnTop
    {
        get => _keepMiniOnTop;
        set
        {
            if (_keepMiniOnTop == value) return;
            if (!_services.Preferences.Update(p => p.MiniPlayerAlwaysOnTop = value))
            {
                ReportError("Failed to save mini-player always-on-top preference.");
                OnPropertyChanged();
                return;
            }
            _keepMiniOnTop = value;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public bool AutoPauseAudioFocus
    {
        get => _autoPauseAudioFocus;
        set
        {
            if (_autoPauseAudioFocus == value) return;
            if (!_services.Preferences.Update(p => p.AutoPauseAudioFocus = value))
            {
                ReportError("Failed to save audio focus preference.");
                OnPropertyChanged();
                return;
            }
            _autoPauseAudioFocus = value;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public bool SingleClickPause
    {
        get => _singleClickPause;
        set
        {
            if (_singleClickPause == value) return;
            if (!_services.Preferences.Update(p => p.SingleClickPause = value))
            {
                ReportError("Failed to save single-click pause preference.");
                OnPropertyChanged();
                return;
            }
            _singleClickPause = value;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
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
        Action<string>? onLanguageChanged = null,
        Action<bool>? onShowTrayIconChanged = null)
    {
        _services = services;
        _onThemeChanged = onThemeChanged;
        _onCatalogChanged = onCatalogChanged;
        _onRatingsChanged = onRatingsChanged;
        _onDockAnimationChanged = onDockAnimationChanged;
        _onShowTrayIconChanged = onShowTrayIconChanged;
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
        _showTrayIcon = services.Preferences.Current.ShowTrayIcon;
        _keepMiniOnTop = services.Preferences.Current.MiniPlayerAlwaysOnTop;
        _autoPauseAudioFocus = services.Preferences.Current.AutoPauseAudioFocus;
        _singleClickPause = services.Preferences.Current.SingleClickPause;
        _windowAspectFitMode = WindowAspectFitModes.Normalize(services.Preferences.Current.WindowAspectFitMode);
        _restoreWindowOnLeaveVideo = services.Preferences.Current.RestoreWindowOnLeaveVideo;
        _autoCropBlackBars = services.Preferences.Current.AutoCropBlackBars;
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
        RefreshExternalPlugins();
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
        RefreshExternalPlugins();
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
}

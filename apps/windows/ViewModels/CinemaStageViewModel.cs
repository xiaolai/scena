using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.ComponentModel;
using Scena.Windows.Models;
using Scena.Windows.Services;

namespace Scena.Windows.ViewModels;

public sealed record SubtitleTrackOption(
    string Id,
    string Label,
    IReadOnlyList<SubtitleCue> Cues,
    int? EmbeddedTrackId = null);
public sealed record CinemaChapterItem(string Title, double TimeSeconds);
public sealed record CinemaQueueItem(int Index, string Path, string Title, bool IsCurrent);

public sealed partial class CinemaStageViewModel : ObservableObject
{
    private readonly AppServices _services;
    private readonly List<string> _playlist = [];
    private int _playlistIndex = -1;

    private string _title = LocalizedStrings.Get("cinema_title", "Cinema Stage");
    private string _mediaBadge = LocalizedStrings.Get("status_ready", "Ready");
    private string _statusMessage = string.Empty;
    private bool _isStatusOpen;
    private string _statusSeverity = "Informational";
    private bool _isPlaying;
    private bool _isMuted;
    private bool _isFullscreen;
    private bool _autoNext;
    private bool _loopEnabled;
    private double _positionSeconds;
    private double _durationSeconds;
    private double _volumePercent;
    private double _playbackSpeed;
    private double _primarySubOffsetSeconds;
    private double _secondarySubOffsetSeconds;
    private double? _abLoopA;
    private double? _abLoopB;
    private bool _isMiniPlayer;
    private string _sleepTimerLabel = LocalizedStrings.Get("sleepTimer_off", "Off");
    private bool _sleepAtEndOfItem;
    private string _primarySubtitleText = string.Empty;
    private string _secondarySubtitleText = string.Empty;
    private IReadOnlyList<SubtitleCue> _primaryCues = [];
    private IReadOnlyList<SubtitleCue> _secondaryCues = [];
    private int? _primaryEmbeddedTrackId;
    private int? _secondaryEmbeddedTrackId;
    private string _currentMediaPath = string.Empty;
    private string _currentNavKey = string.Empty;
    private bool _visitRecorded;
    private double _lastRecordedPosition = -1;
    private double _lastKnownDuration;
    private double? _pendingResumePositionSeconds;
    private bool _hasMediaLoaded;
    private bool _isScrubbing;
    private bool _isInspectorVisible;
    private long _audioDelayMs;
    private string _videoAspect = "auto";
    private double _videoZoom;
    private int _videoRotateDeg;
    private bool _videoFlipH;
    private bool _videoFlipV;
    private bool _isBuffering;
    private int _bufferPercent;
    private bool _showBufferingIndicator;
    private bool _hasRenderedFirstFrame;
    private string? _startupPosterUri;
    private string? _lastPreconnectedKey;
    private static readonly HttpClient s_preconnectClient = new() { Timeout = TimeSpan.FromSeconds(5) };
    private static readonly object s_preconnectLock = new();
    private static readonly Dictionary<string, DateTimeOffset> s_preconnectCooldowns = new(StringComparer.OrdinalIgnoreCase);
    public Action<string>? PreconnectHandler { get; set; }

    public ObservableCollection<MediaTrackInfo> AudioTracks { get; } = [];
    public ObservableCollection<SubtitleTrackOption> SubtitleOptions { get; } = [];
    public ObservableCollection<CinemaChapterItem> Chapters { get; } = [];
    public ObservableCollection<CinemaQueueItem> QueueItems { get; } = [];
    public Action<ContextualRatingState?>? ContextualRatingsChanged { get; set; }
    public double? AbLoopA => _abLoopA;
    public double? AbLoopB => _abLoopB;
    public long AudioDelayMs => _audioDelayMs;
    public string VideoAspect => _videoAspect;
    public double VideoZoom => _videoZoom;
    public int VideoRotateDeg => _videoRotateDeg;
    public bool VideoFlipH => _videoFlipH;
    public bool VideoFlipV => _videoFlipV;

    public bool IsBuffering
    {
        get => _isBuffering;
        private set
        {
            if (SetProperty(ref _isBuffering, value) && !value)
            {
                SetShowBufferingIndicator(false);
            }
        }
    }

    public int BufferPercent
    {
        get => _bufferPercent;
        private set
        {
            if (SetProperty(ref _bufferPercent, value))
            {
                OnPropertyChanged(nameof(BufferingLabel));
            }
        }
    }

    public bool ShowBufferingIndicator
    {
        get => _showBufferingIndicator;
        private set => SetProperty(ref _showBufferingIndicator, value);
    }

    public string BufferingLabel
    {
        get
        {
            string baseLabel = LocalizedStrings.Get("inspector_channelLoading", "Loading…");
            return _bufferPercent is > 0 and < 100
                ? $"{baseLabel} {_bufferPercent}%"
                : baseLabel;
        }
    }

    public void SetShowBufferingIndicator(bool show)
    {
        ShowBufferingIndicator = show && _isBuffering;
    }

    public bool HasRenderedFirstFrame
    {
        get => _hasRenderedFirstFrame;
        private set
        {
            if (SetProperty(ref _hasRenderedFirstFrame, value))
            {
                OnPropertyChanged(nameof(ShowStartupPoster));
            }
        }
    }

    public string? StartupPosterUri
    {
        get => _startupPosterUri;
        private set
        {
            if (SetProperty(ref _startupPosterUri, value))
            {
                OnPropertyChanged(nameof(ShowStartupPoster));
            }
        }
    }

    public bool ShowStartupPoster => HasMediaLoaded && !HasRenderedFirstFrame && !string.IsNullOrWhiteSpace(StartupPosterUri);

    public void MarkFirstVideoFrameRendered()
    {
        HasRenderedFirstFrame = true;
    }

    private static void DefaultPreconnectRemoteUrl(string rawUrl)
    {
        if (!StreamStartupPolicy.IsRemoteHttpUri(rawUrl))
        {
            return;
        }
        string? host = StreamStartupPolicy.ExtractHost(rawUrl);
        if (string.IsNullOrWhiteSpace(host))
        {
            return;
        }
        var now = DateTimeOffset.UtcNow;
        lock (s_preconnectLock)
        {
            if (s_preconnectCooldowns.TryGetValue(host, out var last)
                && (now - last).TotalSeconds < 60.0)
            {
                return;
            }
            s_preconnectCooldowns[host] = now;
        }
        _ = Task.Run(async () =>
        {
            try
            {
                using var req = new HttpRequestMessage(HttpMethod.Head, rawUrl.Trim());
                using var resp = await s_preconnectClient.SendAsync(req, HttpCompletionOption.ResponseHeadersRead).ConfigureAwait(false);
            }
            catch
            {
                // Ignore preconnect failures cleanly.
            }
        });
    }

    public bool IsInspectorVisible
    {
        get => _isInspectorVisible;
        set
        {
            if (SetProperty(ref _isInspectorVisible, value))
            {
                _services.Preferences.Update(p => p.CinemaInspectorVisible = value);
            }
        }
    }
    public string Title
    {
        get => _title;
        set => SetProperty(ref _title, value);
    }

    public string MediaBadge
    {
        get => _mediaBadge;
        set => SetProperty(ref _mediaBadge, value);
    }

    public string StatusMessage
    {
        get => _statusMessage;
        set => SetProperty(ref _statusMessage, value);
    }

    public bool IsStatusOpen
    {
        get => _isStatusOpen;
        set => SetProperty(ref _isStatusOpen, value);
    }

    public string StatusSeverity
    {
        get => _statusSeverity;
        set => SetProperty(ref _statusSeverity, value);
    }

    public bool IsPlaying
    {
        get => _isPlaying;
        set
        {
            if (SetProperty(ref _isPlaying, value))
            {
                OnPropertyChanged(nameof(PlayPauseGlyph));
                OnPropertyChanged(nameof(PlayPauseLabel));
            }
        }
    }

    public string PlayPauseGlyph => IsPlaying ? "\uE769" : "\uE768";
    public string PlayPauseLabel => IsPlaying
        ? (LocalizedStrings.Get("action_pause", "Pause"))
        : (LocalizedStrings.Get("library_play", "Play"));

    public bool IsMuted
    {
        get => _isMuted;
        set
        {
            if (SetProperty(ref _isMuted, value))
            {
                OnPropertyChanged(nameof(MuteGlyph));
            }
        }
    }

    public string MuteGlyph => IsMuted ? "\uE74F" : "\uE767";

    public bool IsFullscreen
    {
        get => _isFullscreen;
        set
        {
            if (SetProperty(ref _isFullscreen, value))
            {
                OnPropertyChanged(nameof(FullscreenGlyph));
            }
        }
    }

    public string FullscreenGlyph => IsFullscreen ? "\uE73F" : "\uE740";

    public bool AutoNext
    {
        get => _autoNext;
        set
        {
            if (_autoNext == value)
            {
                return;
            }
            if (!_services.Preferences.Update(p => p.AutoNextEpisode = value))
            {
                ShowStatus("Failed to save auto-next preference.", "Warning");
                OnPropertyChanged();
                return;
            }
            _autoNext = value;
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
                ShowStatus("Failed to save loop preference.", "Warning");
                OnPropertyChanged();
                return;
            }
            _loopEnabled = value;
            OnPropertyChanged();
            _services.CinemaPlayer.SetLoop(value);
        }
    }

    public double PositionSeconds
    {
        get => _positionSeconds;
        set
        {
            if (SetProperty(ref _positionSeconds, value))
            {
                OnPropertyChanged(nameof(PositionLabel));
                UpdateActiveSubtitles(value);
            }
        }
    }

    public double DurationSeconds
    {
        get => _durationSeconds;
        set
        {
            double safe = Math.Max(0, double.IsFinite(value) ? value : 0);
            if (SetProperty(ref _durationSeconds, safe))
            {
                OnPropertyChanged(nameof(DurationLabel));
                OnPropertyChanged(nameof(SeekMaximum));
            }
        }
    }

    public double SeekMaximum => DurationSeconds > 0 ? DurationSeconds : 1.0;
    public string PositionLabel => SubtitleOverlayHelper.FormatTimestamp(PositionSeconds);
    public string DurationLabel => SubtitleOverlayHelper.FormatTimestamp(DurationSeconds);

    public double VolumePercent
    {
        get => _volumePercent;
        set
        {
            double clamped = double.IsFinite(value) ? Math.Clamp(value, 0, 200) : 100;
            if (SetProperty(ref _volumePercent, clamped))
            {
                OnPropertyChanged(nameof(VolumeLabel));
                _services.CinemaPlayer.SetVolume(clamped);
                if (!_services.Preferences.Update(p => p.Volume = clamped / 100.0))
                {
                    ShowStatus("Failed to persist volume preference.", "Warning");
                }
                _services.Playback.UpdateState(PlaybackSourceKind.Cinema, volumePercent: clamped);
            }
        }
    }

    public string VolumeLabel => $"{Math.Round(VolumePercent)}%";

    public double PlaybackSpeed
    {
        get => _playbackSpeed;
        set
        {
            double clamped = MpvPlayerService.ClampSpeed(value);
            if (SetProperty(ref _playbackSpeed, clamped))
            {
                _services.CinemaPlayer.SetSpeed(clamped);
                if (!_services.Preferences.Update(p => p.PlaybackSpeed = clamped))
                {
                    ShowStatus("Failed to persist playback speed preference.", "Warning");
                }
                _services.Playback.UpdateState(PlaybackSourceKind.Cinema, speed: clamped);
            }
        }
    }

    public string PrimarySubtitleText
    {
        get => _primarySubtitleText;
        private set
        {
            if (SetProperty(ref _primarySubtitleText, value))
            {
                OnPropertyChanged(nameof(HasPrimarySubtitle));
                OnPropertyChanged(nameof(HasAnySubtitle));
                OnPropertyChanged(nameof(HasTopPrimarySubtitle));
                OnPropertyChanged(nameof(HasBottomPrimarySubtitle));
                OnPropertyChanged(nameof(HasTopSubtitleHost));
                OnPropertyChanged(nameof(HasBottomSubtitleBlock));
            }
        }
    }

    public string SecondarySubtitleText
    {
        get => _secondarySubtitleText;
        private set
        {
            if (SetProperty(ref _secondarySubtitleText, value))
            {
                OnPropertyChanged(nameof(HasSecondarySubtitle));
                OnPropertyChanged(nameof(HasAnySubtitle));
                OnPropertyChanged(nameof(HasTopAnchoredSecondarySubtitle));
                OnPropertyChanged(nameof(HasTopStackedSecondaryBelowPrimary));
                OnPropertyChanged(nameof(HasBottomStackedSecondarySubtitle));
                OnPropertyChanged(nameof(HasTopSubtitleHost));
                OnPropertyChanged(nameof(HasBottomSubtitleBlock));
            }
        }
    }

    public double PrimarySubOffsetSeconds
    {
        get => _primarySubOffsetSeconds;
        set
        {
            double clamped = Math.Clamp(value, -30.0, 30.0);
            if (SetProperty(ref _primarySubOffsetSeconds, clamped))
            {
                OnPropertyChanged(nameof(PrimarySubOffsetLabel));
                if (_primaryEmbeddedTrackId is > 0)
                {
                    _services.CinemaPlayer.SetSubtitleDelay(clamped);
                }
                UpdateActiveSubtitles(PositionSeconds);
            }
        }
    }

    public string PrimarySubOffsetLabel => $"{PrimarySubOffsetSeconds:+0.0;-0.0;0.0}s";

    public double SecondarySubOffsetSeconds
    {
        get => _secondarySubOffsetSeconds;
        set
        {
            double clamped = Math.Clamp(value, -30.0, 30.0);
            if (SetProperty(ref _secondarySubOffsetSeconds, clamped))
            {
                OnPropertyChanged(nameof(SecondarySubOffsetLabel));
                if (_secondaryEmbeddedTrackId is > 0)
                {
                    _services.CinemaPlayer.SetSecondarySubtitleDelay(clamped);
                }
                UpdateActiveSubtitles(PositionSeconds);
            }
        }
    }

    public string SecondarySubOffsetLabel => $"{SecondarySubOffsetSeconds:+0.0;-0.0;0.0}s";

    public bool IsMiniPlayer
    {
        get => _isMiniPlayer;
        set => SetProperty(ref _isMiniPlayer, value);
    }

    public string SleepTimerLabel
    {
        get => _sleepTimerLabel;
        set
        {
            if (SetProperty(ref _sleepTimerLabel, value))
            {
                OnPropertyChanged(nameof(HasSleepTimer));
            }
        }
    }

    public bool SleepAtEndOfItem
    {
        get => _sleepAtEndOfItem;
        set
        {
            if (SetProperty(ref _sleepAtEndOfItem, value))
            {
                _services.CinemaSleepAtEndOfItem = value;
                OnPropertyChanged(nameof(HasSleepTimer));
            }
        }
    }

    public bool HasSleepTimer => SubtitleOverlayHelper.ComputeHasSleepTimer(SleepAtEndOfItem, SleepTimerLabel);

    public SubtitleStyleSpec SubtitleStyle => SubtitleOverlayHelper.ResolveStyleSpec(_services.Preferences.Current);
    public double SubtitleFontSize => SubtitleStyle.FontSize;
    public double SecondarySubtitleFontSize => SubtitleStyle.SecondaryFontSize;
    public bool HasAbLoop => SubtitleOverlayHelper.ComputeHasAbLoop(_abLoopA, _abLoopB);
    public string AbLoopBadge => SubtitleOverlayHelper.FormatAbLoopBadge(_abLoopA, _abLoopB);

    public void SetAbLoopA()
    {
        _abLoopA = PositionSeconds;
        _services.CinemaPlayer.SetAbLoop(_abLoopA, _abLoopB);
        OnPropertyChanged(nameof(AbLoopBadge));
        OnPropertyChanged(nameof(HasAbLoop));
        ShowStatus(LocalizedStrings.Format("cinema_winCinemastageviewmodelABLoopA", "A–B Loop A set at {0}", SubtitleOverlayHelper.FormatTimestamp(_abLoopA.Value)), "Informational");
    }

    public void SetAbLoopB()
    {
        double candidateB = PositionSeconds;
        double startA = _abLoopA ?? 0;
        if (candidateB <= startA + 0.2)
        {
            ShowStatus(LocalizedStrings.Get("abLoop_tooShort", "B must be >0.2s after A"), "Warning");
            return;
        }
        _abLoopA = startA;
        _abLoopB = candidateB;
        _services.CinemaPlayer.SetAbLoop(_abLoopA, _abLoopB);
        OnPropertyChanged(nameof(AbLoopBadge));
        OnPropertyChanged(nameof(HasAbLoop));
        ShowStatus(LocalizedStrings.Format("cinema_winCinemastageviewmodelABLoopActive", "A–B Loop active: {0}", AbLoopBadge), "Informational");
    }

    public void ClearAbLoop()
    {
        _abLoopA = null;
        _abLoopB = null;
        _services.CinemaPlayer.SetAbLoop(null, null);
        OnPropertyChanged(nameof(AbLoopBadge));
        OnPropertyChanged(nameof(HasAbLoop));
    }

    public bool HasPrimarySubtitle => !string.IsNullOrWhiteSpace(PrimarySubtitleText);
    public bool HasSecondarySubtitle => !string.IsNullOrWhiteSpace(SecondarySubtitleText);
    public bool HasAnySubtitle => HasPrimarySubtitle || HasSecondarySubtitle;
    public bool IsPrimaryAtTop => string.Equals(SubtitleStyle.VerticalPosition, "top", StringComparison.OrdinalIgnoreCase);
    public bool HasTopPrimarySubtitle => HasPrimarySubtitle && IsPrimaryAtTop;
    public bool HasBottomPrimarySubtitle => HasPrimarySubtitle && !IsPrimaryAtTop;
    public bool HasTopAnchoredSecondarySubtitle => HasSecondarySubtitle && SubtitleStyle.SecondaryTopAnchored;
    public bool HasTopStackedSecondaryBelowPrimary => HasSecondarySubtitle && IsPrimaryAtTop && !SubtitleStyle.SecondaryTopAnchored;
    public bool HasBottomStackedSecondarySubtitle => HasSecondarySubtitle && !IsPrimaryAtTop && !SubtitleStyle.SecondaryTopAnchored;
    public bool HasTopSubtitleHost => HasTopPrimarySubtitle || HasTopAnchoredSecondarySubtitle || HasTopStackedSecondaryBelowPrimary;
    public bool HasBottomSubtitleBlock => HasBottomPrimarySubtitle || HasBottomStackedSecondarySubtitle;

    public bool HasMediaLoaded
    {
        get => _hasMediaLoaded;
        private set => SetProperty(ref _hasMediaLoaded, value);
    }

    public bool IsScrubbing
    {
        get => _isScrubbing;
        set => _isScrubbing = value;
    }

    public string CurrentMediaPath => _currentMediaPath;
    public bool CanPlayNext => _playlist.Count > 1 && _playlistIndex >= 0 && _playlistIndex + 1 < _playlist.Count;
    public bool CanPlayPrevious => _playlist.Count > 1 && _playlistIndex > 0;

    public CinemaStageViewModel(AppServices services)
    {
        _services = services;
        _volumePercent = Math.Round(Math.Clamp(services.Preferences.Current.Volume * 100.0, 0, 200));
        _playbackSpeed = MpvPlayerService.ClampSpeed(services.Preferences.Current.PlaybackSpeed);
        _autoNext = services.Preferences.Current.AutoNextEpisode;
        _loopEnabled = services.Preferences.Current.LoopEnabled;
        _audioDelayMs = MpvPlayerService.ClampAudioDelayMs(services.Preferences.Current.AudioDelayMs);
        _isInspectorVisible = services.Preferences.Current.CinemaInspectorVisible;

        SubtitleOptions.Add(new SubtitleTrackOption("off", LocalizedStrings.Get("subtitle_off", "Off"), []));
    }

    public void SyncFromPreferences()
    {
        double vol = Math.Round(Math.Clamp(_services.Preferences.Current.Volume * 100.0, 0, 200));
        double spd = MpvPlayerService.ClampSpeed(_services.Preferences.Current.PlaybackSpeed);
        _volumePercent = vol;
        _playbackSpeed = spd;
        _autoNext = _services.Preferences.Current.AutoNextEpisode;
        _loopEnabled = _services.Preferences.Current.LoopEnabled;
        _audioDelayMs = MpvPlayerService.ClampAudioDelayMs(_services.Preferences.Current.AudioDelayMs);
        OnPropertyChanged(nameof(VolumePercent));
        OnPropertyChanged(nameof(VolumeLabel));
        OnPropertyChanged(nameof(PlaybackSpeed));
        OnPropertyChanged(nameof(AutoNext));
        OnPropertyChanged(nameof(LoopEnabled));
        OnPropertyChanged(nameof(AudioDelayMs));

        _services.CinemaPlayer.SetVolume(vol);
        _services.CinemaPlayer.SetSpeed(spd);
        _services.CinemaPlayer.SetLoop(_loopEnabled);
        _services.CinemaPlayer.SetAudioFilterChain(
            AudioDspPresets.BuildCustomBandsFilterString(GetActiveEqBands(), _services.Preferences.Current.AudioEQEnabled));
        _services.CinemaPlayer.SetAudioDelay(_audioDelayMs / 1000.0);
        _services.CinemaPlayer.ApplyEmbeddedSubtitleStyle(SubtitleStyle);
        NotifySubtitleStyleChanged();
    }

    public void NotifySubtitleStyleChanged()
    {
        _services.CinemaPlayer.ApplyEmbeddedSubtitleStyle(SubtitleStyle);
        OnPropertyChanged(nameof(SubtitleStyle));
        OnPropertyChanged(nameof(SubtitleFontSize));
        OnPropertyChanged(nameof(SecondarySubtitleFontSize));
        OnPropertyChanged(nameof(IsPrimaryAtTop));
        OnPropertyChanged(nameof(HasTopPrimarySubtitle));
        OnPropertyChanged(nameof(HasBottomPrimarySubtitle));
        OnPropertyChanged(nameof(HasTopAnchoredSecondarySubtitle));
        OnPropertyChanged(nameof(HasTopStackedSecondaryBelowPrimary));
        OnPropertyChanged(nameof(HasBottomStackedSecondarySubtitle));
        OnPropertyChanged(nameof(HasTopSubtitleHost));
        OnPropertyChanged(nameof(HasBottomSubtitleBlock));
    }

    public void ShowStatus(string message, string severity)
    {
        StatusMessage = message;
        StatusSeverity = severity;
        IsStatusOpen = true;
    }
}

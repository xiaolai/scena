using System.Globalization;
using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Navigation;
using Scena.Windows.Models;
using Scena.Windows.Services;
using Scena.Windows.ViewModels;
using Windows.Storage.Pickers;
using Windows.System;
using WinRT.Interop;

namespace Scena.Windows.Views;

public sealed record CinemaNavArgs(
    string? MediaPath,
    IReadOnlyList<string>? Playlist = null,
    string? PrimarySubtitlePath = null,
    string? SecondarySubtitlePath = null,
    double? ResumePositionSeconds = null);

public sealed partial class CinemaStagePage : Page, IStagePageActions
{
    private WriteableBitmap? _videoBitmap;
    private byte[] _uiFrameBuffer = [];
    private int _frameDispatchPending;
    private bool _isActive;
    private bool _eventsSubscribed;
    private bool _gpuSurfaceAttached;
    private long _framesAtAttach;
    private string? _boundPosterUri;
    private bool _suppressSeekChange;
    private bool _suppressSpeedChange;
    private DispatcherTimer? _sleepTimer;
    private DispatcherTimer? _hudIdleTimer;
    private DispatcherTimer? _osdTimer;
    private Microsoft.UI.Dispatching.DispatcherQueueTimer? _bufferingDelayTimer;
    private bool _hudVisible = true;
    private bool _pointerOverHud;
    private int _hoveredScrubBucket = -1;
    private readonly Microsoft.UI.Dispatching.DispatcherQueue _dispatcher;

    public CinemaStageViewModel ViewModel { get; }

    public CinemaStagePage()
    {
        _dispatcher = Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread();
        ViewModel = new CinemaStageViewModel(App.Services);
        ViewModel.ContextualRatingsChanged = state =>
            _dispatcher?.TryEnqueue(() =>
                WindowHelper.MainWindow?.SetContextualRatings(state));
        InitializeComponent();
        InspectorView.Bind(ViewModel);
        Unloaded += (_, _) => UnsubscribeAndDetach();
        CinemaInfoBar.Title = LocalizedStrings.Get("cinema_title", "Cinema Player");
        EmptyCinemaTitleText.Text = LocalizedStrings.Get("cinema_stageReady", "Cinema Stage Ready");
        EmptyCinemaSubtitleText.Text = LocalizedStrings.Get("cinema_stageReadyHint", "Open a file or select media from Local Media / Podcasts. Space plays/pauses; double-click toggles fullscreen.");
        EmptyCinemaOpenLabel.Text = LocalizedStrings.Get("cinema_openVideoFile", "Open Video File");
        EmptyCinemaOpenStreamLabel.Text = LocalizedStrings.Get("openURL_streamTitle", "Open Stream URL");
        CinemaOpenLabel.Text = LocalizedStrings.Get("panel_load", "Open");
        ToolTipService.SetToolTip(OpenStreamButton, $"{LocalizedStrings.Get("openURL_streamTitle", "Open Stream URL")} (Ctrl+U)");
        CinemaSub1Label.Text = LocalizedStrings.Get("cinema_subSlot1", "Sub 1");
        CinemaSub2Label.Text = LocalizedStrings.Get("cinema_subSlot2", "Sub 2");
        ToolTipService.SetToolTip(LoadSubPrimaryButton, LocalizedStrings.Get("cinema_loadPrimarySubtitle", "Load Primary Subtitle (.srt, .vtt, .ass, .ssa)"));
        ToolTipService.SetToolTip(LoadSubSecondaryButton, LocalizedStrings.Get("cinema_loadSecondarySubtitle", "Load Secondary Subtitle (.srt, .vtt, .ass, .ssa)"));
        ToolTipService.SetToolTip(ScreenshotButton, LocalizedStrings.Get("cinema_captureScreenshot", "Capture Frame Screenshot"));
        ToolTipService.SetToolTip(BackToLibraryButton, LocalizedStrings.Get("library_backToLocalMedia", "Back to Local Media"));
        ToolTipService.SetToolTip(MiniPlayerButton, $"{LocalizedStrings.Get("nav_miniPlayer", "Mini-Player")} (P)");
        ToolTipService.SetToolTip(SpeedComboBox, LocalizedStrings.Get("settings_playbackSpeed", "Playback Speed"));
        ToolTipService.SetToolTip(AutoNextToggle, LocalizedStrings.Get("settings_autoNextEpisode", "Auto-Next"));
        ToolTipService.SetToolTip(LoopToggle, LocalizedStrings.Get("settings_loopPlayback", "Loop Playback"));
        ToolTipService.SetToolTip(FullscreenButton, LocalizedStrings.Get("cinema_fullscreenHint", "Fullscreen (Double-click video)"));
        ToolTipService.SetToolTip(CompactTracksOverflowButton, LocalizedStrings.Get("subtitle_settingsSection", "Tracks & Subtitles"));
        AudioTrackComboBox.PlaceholderText = LocalizedStrings.Get("audio_menuTitle", "Audio");
        PrimarySubComboBox.PlaceholderText = LocalizedStrings.Get("cinema_subSlot1", "Sub 1");
        SecondarySubComboBox.PlaceholderText = LocalizedStrings.Get("cinema_subSlot2", "Sub 2");

        AudioDeviceSubMenu.Text = LocalizedStrings.Get("audio_outputDevice", "Output Device");
        AudioEqSubMenu.Text = LocalizedStrings.Get("audio_eqTitle", "Audio EQ");
        EqOffMenuItem.Text = LocalizedStrings.Get("audio_eqPreset_offFlat", "Off (Flat)");
        EqDialogueMenuItem.Text = LocalizedStrings.Get("audio_eqPreset_dialogue", "Dialogue / Voice");
        EqBassMenuItem.Text = LocalizedStrings.Get("audio_eqPreset_bassBoost", "Bass Boost");
        EqCinemaMenuItem.Text = LocalizedStrings.Get("audio_eqPreset_cinema", "Cinema");
        EqMusicMenuItem.Text = LocalizedStrings.Get("audio_eqPreset_music", "Music");
        EqLateNightMenuItem.Text = LocalizedStrings.Get("audio_eqPreset_lateNight", "Late Night");
        EqTrebleMenuItem.Text = LocalizedStrings.Get("audio_eqPreset_trebleLift", "Treble Lift");
        Sub1OffsetSubMenu.Text = LocalizedStrings.Get("cinema_winCinemastagepageSub1Offset", "Sub 1 Offset");
        Sub2OffsetSubMenu.Text = LocalizedStrings.Get("cinema_winCinemastagepageSub2Offset", "Sub 2 Offset");
        Sub1ResetItem.Text = LocalizedStrings.Get("cinema_winCinemastagepageReset00s", "Reset (0.0s)");
        Sub2ResetItem.Text = LocalizedStrings.Get("cinema_winCinemastagepageReset00s", "Reset (0.0s)");
        AbLoopSubMenu.Text = LocalizedStrings.Get("abLoop_sectionTitle", "A–B Loop");
        AbSetAItem.Text = LocalizedStrings.Get("abLoop_setA", "Set A");
        AbSetBItem.Text = LocalizedStrings.Get("abLoop_setB", "Set B");
        AbClearItem.Text = LocalizedStrings.Get("abLoop_clear", "Clear Loop");
        SleepTimerSubMenu.Text = LocalizedStrings.Get("sleepTimer_sectionTitle", "Sleep Timer");
        SleepOffItem.Text = LocalizedStrings.Get("sleepTimer_off", "Off");
        Sleep15Item.Text = LocalizedStrings.Get("sleepTimer_15m", "15 Minutes");
        Sleep30Item.Text = LocalizedStrings.Get("sleepTimer_30m", "30 Minutes");
        Sleep60Item.Text = LocalizedStrings.Get("sleepTimer_60m", "60 Minutes");
        SleepEofItem.Text = LocalizedStrings.Get("sleepTimer_endOfItem", "End of Current Item");

        EnsureHudIdleTimer();

        SeekSlider.AddHandler(PointerPressedEvent, new PointerEventHandler(SeekSlider_PointerPressed), handledEventsToo: true);
        SeekSlider.AddHandler(PointerReleasedEvent, new PointerEventHandler(SeekSlider_PointerReleased), handledEventsToo: true);
        SyncSpeedSelector(ViewModel.PlaybackSpeed);
        ApplySubtitleStyle();
        RenderScrubberOverlay();
    }

    private void EnsureHudIdleTimer()
    {
        if (_hudIdleTimer is null)
        {
            _hudIdleTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(3) };
            _hudIdleTimer.Tick += (_, _) =>
            {
                if (ViewModel.IsPlaying && !_pointerOverHud && !ViewModel.IsInspectorVisible && !ViewModel.IsScrubbing)
                {
                    SetHudVisible(false);
                }
            };
        }
        _hudIdleTimer.Start();
    }

    private void SetHudVisible(bool visible)
    {
        _hudVisible = visible;
        double targetOpacity = visible ? 1.0 : 0.0;
        TopFloatingHud.Opacity = targetOpacity;
        TopFloatingHud.IsHitTestVisible = visible;
        BottomFloatingHud.Opacity = targetOpacity;
        BottomFloatingHud.IsHitTestVisible = visible;
        BottomHudScrim.Opacity = targetOpacity;
        ApplySubtitleStyle();
    }

    private void WakeHud()
    {
        if (!_hudVisible) SetHudVisible(true);
        _hudIdleTimer?.Stop();
        _hudIdleTimer?.Start();
    }

    private void ShowOsd(string message)
    {
        OsdPillText.Text = message;
        OsdPill.Opacity = 1.0;
        _osdTimer ??= new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(1000) };
        _osdTimer.Stop();
        _osdTimer.Tick -= OnOsdTimerTick;
        _osdTimer.Tick += OnOsdTimerTick;
        _osdTimer.Start();
    }

    private void OnOsdTimerTick(object? sender, object e)
    {
        _osdTimer?.Stop();
        OsdPill.Opacity = 0.0;
    }

    private void StageRoot_PointerMoved(object sender, PointerRoutedEventArgs e) => WakeHud();
    private void Hud_PointerEntered(object sender, PointerRoutedEventArgs e) { _pointerOverHud = true; WakeHud(); }
    private void Hud_PointerExited(object sender, PointerRoutedEventArgs e) { _pointerOverHud = false; WakeHud(); }

    private void InspectorToggleButton_Click(object sender, RoutedEventArgs e)
    {
        if (ViewModel.IsInspectorVisible) InspectorView.RefreshAll();
        WakeHud();
    }

    private void InspectorView_CloseRequested(object sender, EventArgs e)
    {
        ViewModel.IsInspectorVisible = false;
        WakeHud();
    }

    private async void CinemaShortcutsButton_Click(object sender, RoutedEventArgs e)
    {
        await KeyboardShortcutsDialog.ShowAsync(XamlRoot, "cinema");
    }

    private void ScrubberOverlayCanvas_SizeChanged(object sender, SizeChangedEventArgs e) => RenderScrubberOverlay();

    private void RenderScrubberOverlay()
    {
        double w = ScrubberOverlayCanvas.ActualWidth;
        double h = ScrubberOverlayCanvas.ActualHeight;
        double dur = ViewModel.DurationSeconds;
        ScrubberOverlayCanvas.Children.Clear();
        if (w <= 0 || dur <= 0) return;

        // Translucent A–B loop range bar
        if (ViewModel.AbLoopA is { } a)
        {
            double xA = Math.Clamp((a / dur) * w, 0, w);
            double xB = ViewModel.AbLoopB is { } b ? Math.Clamp((b / dur) * w, xA, w) : xA + 2;
            var range = new Microsoft.UI.Xaml.Shapes.Rectangle
            {
                Width = Math.Max(2, xB - xA),
                Height = 6,
                RadiusX = 3,
                RadiusY = 3,
                Fill = LookupThemeBrush("ScenaBrushAbLoopRange"),
            };
            Canvas.SetLeft(range, xA);
            Canvas.SetTop(range, Math.Max(0, (h - 6) * 0.5));
            ScrubberOverlayCanvas.Children.Add(range);
        }

        // 1pt chapter ticks
        foreach (var ch in ViewModel.Chapters)
        {
            double x = Math.Clamp((ch.TimeSeconds / dur) * w, 0, w - 1);
            var tick = new Microsoft.UI.Xaml.Shapes.Rectangle
            {
                Width = 1,
                Height = 10,
                Fill = LookupThemeBrush("ScenaBrushCinemaText"),
                Opacity = 0.72,
            };
            Canvas.SetLeft(tick, x);
            Canvas.SetTop(tick, Math.Max(0, (h - 10) * 0.5));
            ScrubberOverlayCanvas.Children.Add(tick);
        }
    }

    private void SeekSlider_PointerMoved(object sender, PointerRoutedEventArgs e)
    {
        if (!ViewModel.HasMediaLoaded || SeekSlider.ActualWidth <= 0 || ViewModel.DurationSeconds <= 0)
        {
            HideScrubPreview();
            return;
        }
        double x = Math.Clamp(e.GetCurrentPoint(SeekSlider).Position.X, 0, SeekSlider.ActualWidth);
        double sec = (x / SeekSlider.ActualWidth) * ViewModel.DurationSeconds;
        ScrubPreviewText.Text = SubtitleOverlayHelper.FormatTimestamp(sec);
        bool showingThumb = ScrubPreviewImageFrame.Visibility == Visibility.Visible;
        double bubbleWidth = showingThumb ? 174 : 56;
        Canvas.SetLeft(ScrubPreviewBubble, Math.Clamp(x - (bubbleWidth * 0.5), 0, Math.Max(0, SeekSlider.ActualWidth - bubbleWidth)));
        Canvas.SetTop(ScrubPreviewBubble, showingThumb ? -128 : -36);
        ScrubPreviewBubble.Visibility = Visibility.Visible;

        string? mediaPath = App.Services.ActiveCinemaMediaPath ?? App.Services.CinemaPlayer.State.CurrentSource;
        int bucket = ScrubThumbnailService.ComputeBucketSeconds(sec, ViewModel.DurationSeconds);
        if (bucket == _hoveredScrubBucket || string.IsNullOrWhiteSpace(mediaPath))
        {
            return;
        }
        _hoveredScrubBucket = bucket;
        if (!App.Services.ScrubThumbnails.TryGetCached(mediaPath, bucket, out _))
        {
            ScrubPreviewImageFrame.Visibility = Visibility.Collapsed;
            Canvas.SetTop(ScrubPreviewBubble, -36);
        }
        _ = LoadScrubThumbnailAsync(mediaPath, sec, ViewModel.DurationSeconds, bucket, x);
    }

    private async Task LoadScrubThumbnailAsync(string mediaPath, double seconds, double durationSeconds, int bucket, double pointerX)
    {
        byte[]? jpeg = await App.Services.ScrubThumbnails.RequestThumbnailAsync(mediaPath, seconds, durationSeconds);
        if (!_isActive || bucket != _hoveredScrubBucket || jpeg is not { Length: > 0 })
        {
            return;
        }
        _dispatcher.TryEnqueue(async () =>
        {
            if (!_isActive || bucket != _hoveredScrubBucket) return;
            try
            {
                using var stream = new global::Windows.Storage.Streams.InMemoryRandomAccessStream();
                await stream.WriteAsync(jpeg.AsBuffer());
                stream.Seek(0);
                var bmp = new BitmapImage();
                await bmp.SetSourceAsync(stream);
                if (bucket != _hoveredScrubBucket) return;
                ScrubPreviewImage.Source = bmp;
                ScrubPreviewImageFrame.Visibility = Visibility.Visible;
                double clampedLeft = Math.Clamp(pointerX - 87, 0, Math.Max(0, SeekSlider.ActualWidth - 174));
                Canvas.SetLeft(ScrubPreviewBubble, clampedLeft);
                Canvas.SetTop(ScrubPreviewBubble, -128);
            }
            catch
            {
                ScrubPreviewImageFrame.Visibility = Visibility.Collapsed;
                Canvas.SetTop(ScrubPreviewBubble, -36);
            }
        });
    }

    private void HideScrubPreview()
    {
        _hoveredScrubBucket = -1;
        ScrubPreviewImageFrame.Visibility = Visibility.Collapsed;
        ScrubPreviewBubble.Visibility = Visibility.Collapsed;
    }

    private void SeekSlider_PointerExited(object sender, PointerRoutedEventArgs e) => HideScrubPreview();

    public Visibility BoolToVisibility(bool value) =>
        value ? Visibility.Visible : Visibility.Collapsed;

    public Visibility InvertBoolToVisibility(bool value) =>
        value ? Visibility.Collapsed : Visibility.Visible;

    public InfoBarSeverity ToInfoBarSeverity(string severity) => severity switch
    {
        "Error" => InfoBarSeverity.Error,
        "Warning" => InfoBarSeverity.Warning,
        "Success" => InfoBarSeverity.Success,
        _ => InfoBarSeverity.Informational,
    };

    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        base.OnNavigatedTo(e);
        _isActive = true;
        EnsureHudIdleTimer();

        var player = App.Services.CinemaPlayer;
        if (!_eventsSubscribed)
        {
            player.FrameAvailable += Player_FrameAvailable;
            player.RenderTelemetryChanged += Player_RenderTelemetryChanged;
            player.StateChanged += Player_StateChanged;
            player.TracksChanged += Player_TracksChanged;
            player.FileLoaded += Player_FileLoaded;
            player.EndOfFileReached += Player_EndOfFileReached;
            player.PlaybackError += Player_PlaybackError;
            player.AudioDevicesChanged += Player_AudioDevicesChanged;
            ViewModel.PropertyChanged += ViewModel_PropertyChanged;
            App.Services.PreferencesChanged += OnAppPreferencesChanged;
            _eventsSubscribed = true;
        }

        App.Services.CinemaNextHandler = () => _dispatcher.TryEnqueue(() => ViewModel.PlayNext());
        App.Services.CinemaPreviousHandler = () => _dispatcher.TryEnqueue(() => ViewModel.PlayPrevious());
        App.Services.CinemaCanNext = () => ViewModel.CanPlayNext;
        App.Services.CinemaCanPrevious = () => ViewModel.CanPlayPrevious;

        ViewModel.SyncFromPreferences();
        ApplySubtitleStyle();
        SyncSpeedSelector(ViewModel.PlaybackSpeed);
        SyncVideoSurfaceMode();
        UpdateRenderViewportSize();

        if (!player.IsAvailable)
        {
            ViewModel.ShowStatus(
                player.UnavailableReason
                ?? "libmpv-2.dll is unavailable. Stage libmpv-2.dll next to Scena.Windows.exe, pass -LibmpvDir to build-windows.ps1, or set SCENA_LIBMPV_DLL.",
                "Error");
            return;
        }

        // On Back navigation, reattach to the already-active player session rather than reloading stale NavArgs.
        if (e.NavigationMode == NavigationMode.Back)
        {
            ViewModel.ApplyPlayerState(player.State);
            UpdateBufferingDebounce(player.State.IsBuffering);
            SyncStartupPosterImage();
            ViewModel.RefreshTracks();
            return;
        }

        if (e.Parameter is CinemaNavArgs navArgs && !string.IsNullOrWhiteSpace(navArgs.MediaPath))
        {
            _framesAtAttach = player.RenderedFrameCount;
            ViewModel.LoadMedia(
                navArgs.MediaPath!,
                navArgs.Playlist,
                navArgs.PrimarySubtitlePath,
                navArgs.SecondarySubtitlePath,
                navArgs.ResumePositionSeconds);
            SyncStartupPosterImage();
            SyncSubtitleSelectors();
        }
        else if (e.Parameter is string path && !string.IsNullOrWhiteSpace(path))
        {
            _framesAtAttach = player.RenderedFrameCount;
            ViewModel.LoadMedia(path);
            SyncStartupPosterImage();
            SyncSubtitleSelectors();
        }
        else
        {
            ViewModel.ApplyPlayerState(player.State);
            UpdateBufferingDebounce(player.State.IsBuffering);
            SyncStartupPosterImage();
            ViewModel.RefreshTracks();
        }
    }

    internal void PrepareForWindowClose() => UnsubscribeAndDetach();

    private void UnsubscribeAndDetach()
    {
        _isActive = false;
        _sleepTimer?.Stop();
        _sleepTimer = null;
        _hudIdleTimer?.Stop();
        _hudIdleTimer = null;
        _osdTimer?.Stop();
        _osdTimer = null;
        _bufferingDelayTimer?.Stop();
        _bufferingDelayTimer = null;
        ViewModel.SetShowBufferingIndicator(false);

        if (_eventsSubscribed && App.Services is not null)
        {
            var player = App.Services.CinemaPlayer;
            player.FrameAvailable -= Player_FrameAvailable;
            player.RenderTelemetryChanged -= Player_RenderTelemetryChanged;
            player.StateChanged -= Player_StateChanged;
            player.TracksChanged -= Player_TracksChanged;
            player.FileLoaded -= Player_FileLoaded;
            player.EndOfFileReached -= Player_EndOfFileReached;
            player.PlaybackError -= Player_PlaybackError;
            player.AudioDevicesChanged -= Player_AudioDevicesChanged;
            ViewModel.PropertyChanged -= ViewModel_PropertyChanged;
            App.Services.PreferencesChanged -= OnAppPreferencesChanged;
            _eventsSubscribed = false;
        }

        DetachGpuSurface();
    }

    protected override void OnNavigatedFrom(NavigationEventArgs e)
    {
        base.OnNavigatedFrom(e);
        UnsubscribeAndDetach();

        if (ViewModel.IsFullscreen)
        {
            SetFullscreen(false);
        }
        if (ViewModel.IsMiniPlayer)
        {
            SetMiniPlayer(false);
        }
    }

    private void Player_FrameAvailable(object? sender, EventArgs e)
    {
        if (!_isActive || App.Services.CinemaPlayer.IsGpuRenderActive || Interlocked.Exchange(ref _frameDispatchPending, 1) == 1)
        {
            return;
        }

        _dispatcher.TryEnqueue(() =>
        {
            try
            {
                if (!_isActive)
                {
                    return;
                }
                if (App.Services.CinemaPlayer.TryCopyLatestFrame(ref _uiFrameBuffer, out int w, out int h, out _))
                {
                    if (_videoBitmap is null || _videoBitmap.PixelWidth != w || _videoBitmap.PixelHeight != h)
                    {
                        _videoBitmap = new WriteableBitmap(w, h);
                        VideoImage.Source = _videoBitmap;
                    }
                    using var stream = _videoBitmap.PixelBuffer.AsStream();
                    stream.Seek(0, SeekOrigin.Begin);
                    stream.Write(_uiFrameBuffer, 0, _uiFrameBuffer.Length);
                    _videoBitmap.Invalidate();
                    ViewModel.MarkFirstVideoFrameRendered();
                }
            }
            catch
            {
                // Ignore transient WriteableBitmap resize race.
            }
            finally
            {
                Interlocked.Exchange(ref _frameDispatchPending, 0);
            }
        });
    }

    private void Player_RenderTelemetryChanged(object? sender, EventArgs e)
    {
        if (!_isActive || App.Services.CinemaPlayer.RenderedFrameCount <= _framesAtAttach)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            if (_isActive)
            {
                ViewModel.MarkFirstVideoFrameRendered();
            }
        });
    }

    private void SyncStartupPosterImage()
    {
        string? uri = ViewModel.StartupPosterUri;
        if (string.Equals(_boundPosterUri, uri, StringComparison.Ordinal))
        {
            return;
        }
        _boundPosterUri = uri;
        if (string.IsNullOrWhiteSpace(uri))
        {
            StartupPosterImage.Source = null;
            return;
        }
        try
        {
            StartupPosterImage.Source = new BitmapImage(new Uri(uri, UriKind.RelativeOrAbsolute));
        }
        catch
        {
            StartupPosterImage.Source = null;
        }
    }

    private void Player_StateChanged(object? sender, MpvStateSnapshot snapshot)
    {
        if (!_isActive)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            if (!_isActive)
            {
                return;
            }
            _suppressSeekChange = true;
            ViewModel.ApplyPlayerState(snapshot);
            _suppressSeekChange = false;
            UpdateBufferingDebounce(snapshot.IsBuffering);
        });
    }

    private void UpdateBufferingDebounce(bool isBuffering)
    {
        if (!isBuffering)
        {
            _bufferingDelayTimer?.Stop();
            ViewModel.SetShowBufferingIndicator(false);
            return;
        }
        if (ViewModel.ShowBufferingIndicator || (_bufferingDelayTimer?.IsRunning == true))
        {
            return;
        }
        if (_bufferingDelayTimer is null)
        {
            _bufferingDelayTimer = _dispatcher.CreateTimer();
            _bufferingDelayTimer.Interval = TimeSpan.FromMilliseconds(StreamStartupPolicy.SpinnerDelayMilliseconds);
            _bufferingDelayTimer.IsRepeating = false;
            _bufferingDelayTimer.Tick += (_, _) =>
            {
                if (_isActive && ViewModel.IsBuffering)
                {
                    ViewModel.SetShowBufferingIndicator(true);
                }
            };
        }
        _bufferingDelayTimer.Start();
    }

    private void Player_TracksChanged(object? sender, EventArgs e)
    {
        if (!_isActive)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            if (!_isActive)
            {
                return;
            }
            ViewModel.RefreshTracks();
            var selectedAudio = ViewModel.AudioTracks.FirstOrDefault(t => t.IsSelected);
            if (selectedAudio is not null)
            {
                AudioTrackComboBox.SelectedItem = selectedAudio;
            }
        });
    }

    private void Player_FileLoaded(object? sender, string source)
    {
        if (!_isActive)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            if (_isActive)
            {
                ViewModel.OnFileLoaded(source);
                RenderScrubberOverlay();
                if (ViewModel.IsInspectorVisible) InspectorView.RefreshAll();
            }
        });
    }

    private void ViewModel_PropertyChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (!_isActive)
        {
            return;
        }
        if (e.PropertyName == nameof(CinemaStageViewModel.StartupPosterUri))
        {
            SyncStartupPosterImage();
        }
        else if (e.PropertyName == nameof(CinemaStageViewModel.HasRenderedFirstFrame) && !ViewModel.HasRenderedFirstFrame)
        {
            _framesAtAttach = App.Services.CinemaPlayer.RenderedFrameCount;
            SyncStartupPosterImage();
        }
    }

    private void Player_EndOfFileReached(object? sender, string source)
    {
        if (!_isActive)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            if (_isActive)
            {
                UpdateBufferingDebounce(false);
                ViewModel.OnEndOfFile(source);
            }
        });
    }

    private void Player_PlaybackError(object? sender, string message)
    {
        if (!_isActive)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            UpdateBufferingDebounce(false);
            ViewModel.ShowStatus(message, "Error");
        });
    }

    private void Player_AudioDevicesChanged(object? sender, AudioDeviceChangeEvent ev)
    {
        if (!_isActive)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            if (!_isActive) return;
            if (ViewModel.IsInspectorVisible) InspectorView.RefreshAll();
            ShowOsd(AudioDeviceMonitorService.FormatOsdMessage(ev));
        });
    }

    private async void OpenStreamButton_Click(object sender, RoutedEventArgs e)
    {
        if (XamlRoot is null) return;
        var resolved = await OpenStreamDialog.ShowAsync(XamlRoot);
        if (resolved is { Ok: true, StreamUrl: not null })
        {
            App.Services.ScrubThumbnails.Clear();
            ViewModel.LoadMedia(resolved.StreamUrl);
            SyncSubtitleSelectors();
        }
    }

    private void SyncSpeedSelector(double speed)
    {
        _suppressSpeedChange = true;
        int matchIdx = 2; // 1.0× default
        double bestDelta = double.MaxValue;
        for (int i = 0; i < SpeedComboBox.Items.Count; i++)
        {
            if (SpeedComboBox.Items[i] is ComboBoxItem item
                && double.TryParse(item.Tag as string, NumberStyles.Float, CultureInfo.InvariantCulture, out double val))
            {
                double delta = Math.Abs(val - speed);
                if (delta < bestDelta)
                {
                    bestDelta = delta;
                    matchIdx = i;
                }
            }
        }
        SpeedComboBox.SelectedIndex = matchIdx;
        _suppressSpeedChange = false;
    }

    private void SyncSubtitleSelectors()
    {
        var pri = ViewModel.SubtitleOptions.FirstOrDefault(o => o.Id.StartsWith("pri:", StringComparison.Ordinal));
        var sec = ViewModel.SubtitleOptions.FirstOrDefault(o => o.Id.StartsWith("sec:", StringComparison.Ordinal));
        PrimarySubComboBox.SelectedItem = pri ?? ViewModel.SubtitleOptions.FirstOrDefault();
        SecondarySubComboBox.SelectedItem = sec ?? ViewModel.SubtitleOptions.FirstOrDefault();
    }

    private void SetFullscreen(bool fullscreen)
    {
        if (WindowHelper.MainWindow is { } win)
        {
            win.AppWindow.SetPresenter(fullscreen
                ? AppWindowPresenterKind.FullScreen
                : AppWindowPresenterKind.Overlapped);
            ViewModel.IsFullscreen = fullscreen;
        }
    }

    public bool TryToggleSpacePlayPause()
    {
        if (!ViewModel.HasMediaLoaded)
        {
            return false;
        }
        bool wasPlaying = ViewModel.IsPlaying;
        ViewModel.TogglePlayPause();
        ShowOsd(wasPlaying
            ? LocalizedStrings.Get("osd_pause", "Pause")
            : LocalizedStrings.Get("osd_play", "Play"));
        WakeHud();
        return true;
    }

    private void SetMiniPlayer(bool enabled)
    {
        if (WindowHelper.MainWindow is { } win)
        {
            win.AppWindow.SetPresenter(enabled
                ? AppWindowPresenterKind.CompactOverlay
                : AppWindowPresenterKind.Overlapped);
            ViewModel.IsMiniPlayer = enabled;
            if (enabled) ViewModel.IsFullscreen = false;
        }
    }

    private void MiniPlayerButton_Click(object sender, RoutedEventArgs e) => SetMiniPlayer(!ViewModel.IsMiniPlayer);

    private void OnAppPreferencesChanged(object? sender, EventArgs e)
    {
        if (!_isActive)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            if (!_isActive)
            {
                return;
            }
            ViewModel.NotifySubtitleStyleChanged();
            ApplySubtitleStyle();
        });
    }

    private void ApplySubtitleStyle()
    {
        var spec = ViewModel.SubtitleStyle;
        var family = new Microsoft.UI.Xaml.Media.FontFamily(spec.FontFamily);
        var weight = spec.FontWeight switch
        {
            "regular" => Microsoft.UI.Text.FontWeights.Normal,
            "medium" => Microsoft.UI.Text.FontWeights.Medium,
            "bold" => Microsoft.UI.Text.FontWeights.Bold,
            _ => Microsoft.UI.Text.FontWeights.SemiBold,
        };
        var fgBrush = ParseColorBrush(spec.TextColorHex, "ScenaBrushCinemaText");
        var secBrush = ParseColorBrush(spec.TextColorHex, "ScenaBrushCinemaSubText");

        PrimarySubtitleTextBlock.FontFamily = family;
        PrimarySubtitleShadow.FontFamily = family;
        PrimarySubtitleTextBlock.FontWeight = weight;
        PrimarySubtitleShadow.FontWeight = weight;
        PrimarySubtitleTextBlock.Foreground = fgBrush;

        SecondarySubtitleTextBlock.FontFamily = family;
        SecondarySubtitleShadow.FontFamily = family;
        SecondarySubtitleTextBlock.FontWeight = weight;
        SecondarySubtitleShadow.FontWeight = weight;
        SecondarySubtitleTextBlock.Foreground = secBrush;

        TopSecondarySubtitleText.FontFamily = family;
        TopSecondarySubtitleShadow.FontFamily = family;
        TopSecondarySubtitleText.FontWeight = weight;
        TopSecondarySubtitleShadow.FontWeight = weight;
        TopSecondarySubtitleText.Foreground = secBrush;

        TopPrimarySubtitleText.FontFamily = family;
        TopPrimarySubtitleShadow.FontFamily = family;
        TopPrimarySubtitleText.FontWeight = weight;
        TopPrimarySubtitleShadow.FontWeight = weight;
        TopPrimarySubtitleText.Foreground = fgBrush;

        TopStackedSecondaryText.FontFamily = family;
        TopStackedSecondaryShadow.FontFamily = family;
        TopStackedSecondaryText.FontWeight = weight;
        TopStackedSecondaryShadow.FontWeight = weight;
        TopStackedSecondaryText.Foreground = secBrush;

        bool isShadow = string.Equals(spec.BackdropStyle, "cinemaShadow", StringComparison.OrdinalIgnoreCase);
        bool isHighContrast = string.Equals(spec.BackdropStyle, "highContrastBox", StringComparison.OrdinalIgnoreCase);
        Microsoft.UI.Xaml.Media.Brush transparent = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent);
        Microsoft.UI.Xaml.Media.Brush bg = isShadow
            ? transparent
            : LookupThemeBrush(isHighContrast ? "ScenaBrushSubtitleHighContrast" : "ScenaBrushCinemaScrim");
        Microsoft.UI.Xaml.Media.Brush border = isShadow
            ? transparent
            : LookupThemeBrush(isHighContrast ? "ScenaBrushSubtitleHighContrastRim" : "ScenaBrushCinemaRim");
        Thickness borderThickness = isShadow ? new Thickness(0) : new Thickness(1);
        Thickness padding = isShadow ? new Thickness(4, 2, 4, 2) : new Thickness(14, 6, 14, 6);
        CornerRadius radius = isHighContrast ? new CornerRadius(4) : new CornerRadius(10);

        foreach (var overlay in new[] { SubtitleOverlayBorder, TopSecondarySubtitleBorder, TopPrimarySubtitleBorder, TopStackedSecondaryBorder })
        {
            overlay.Background = bg;
            overlay.BorderBrush = border;
            overlay.BorderThickness = borderThickness;
            overlay.Padding = padding;
            overlay.CornerRadius = radius;
        }

        Visibility shadowVis = isShadow ? Visibility.Visible : Visibility.Collapsed;
        PrimarySubtitleShadow.Visibility = shadowVis;
        SecondarySubtitleShadow.Visibility = shadowVis;
        TopSecondarySubtitleShadow.Visibility = shadowVis;
        TopPrimarySubtitleShadow.Visibility = shadowVis;
        TopStackedSecondaryShadow.Visibility = shadowVis;

        double surfaceH = CinemaVideoSurface.ActualHeight > 0 ? CinemaVideoSurface.ActualHeight : 560;
        var layout = SubtitleOverlayHelper.ResolveOverlayLayout(spec, surfaceH);
        TopSubtitlesHost.Spacing = layout.DualGapPx;
        TopSubtitlesHost.Margin = new Thickness(24, layout.TopMarginPx, 24, 0);
        // Smooth subtitle lift: stay cleanly above floating bottom HUD when visible, settle down when hidden.
        double bottomOffset = _hudVisible ? Math.Max(layout.BottomMarginPx, 118.0) : layout.BottomMarginPx;
        SubtitleOverlayBorder.VerticalAlignment = VerticalAlignment.Bottom;
        SubtitleOverlayBorder.Margin = new Thickness(24, 0, 24, bottomOffset);
    }

    private static Microsoft.UI.Xaml.Media.Brush LookupThemeBrush(string key) =>
        Application.Current.Resources.TryGetValue(key, out object? res) && res is Microsoft.UI.Xaml.Media.Brush b
            ? b
            : new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent);

    private static Microsoft.UI.Xaml.Media.Brush ParseColorBrush(string hex, string fallbackKey)
    {
        try
        {
            string clean = hex.TrimStart('#');
            if (clean.Length == 6)
            {
                byte r = Convert.ToByte(clean[..2], 16);
                byte g = Convert.ToByte(clean[2..4], 16);
                byte b = Convert.ToByte(clean[4..6], 16);
                return new Microsoft.UI.Xaml.Media.SolidColorBrush(global::Windows.UI.Color.FromArgb(255, r, g, b));
            }
            if (clean.Length == 8)
            {
                byte a = Convert.ToByte(clean[..2], 16);
                byte r = Convert.ToByte(clean[2..4], 16);
                byte g = Convert.ToByte(clean[4..6], 16);
                byte b = Convert.ToByte(clean[6..8], 16);
                return new Microsoft.UI.Xaml.Media.SolidColorBrush(global::Windows.UI.Color.FromArgb(a, r, g, b));
            }
        }
        catch
        {
            // Fall through to theme token.
        }
        return LookupThemeBrush(fallbackKey);
    }

    private void CompactTracksFlyout_Opening(object sender, object e)
    {
        CompactTracksFlyout.Items.Clear();

        var audioMenu = new MenuFlyoutSubItem { Text = LocalizedStrings.Get("audio_menuTitle", "Audio Track") };
        if (ViewModel.AudioTracks.Count == 0)
        {
            audioMenu.Items.Add(new MenuFlyoutItem { Text = LocalizedStrings.Get("audio_none", "No Audio Tracks"), IsEnabled = false });
        }
        else
        {
            foreach (var tr in ViewModel.AudioTracks)
            {
                var item = new MenuFlyoutItem { Text = tr.DisplayLabel };
                item.Click += (_, _) => App.Services.CinemaPlayer.SetAudioTrack(tr.Id);
                audioMenu.Items.Add(item);
            }
        }
        CompactTracksFlyout.Items.Add(audioMenu);

        var sub1Menu = new MenuFlyoutSubItem { Text = LocalizedStrings.Get("cinema_subSlot1", "Sub 1") };
        var loadSub1 = new MenuFlyoutItem { Text = LocalizedStrings.Get("cinema_loadPrimarySubtitle", "Load Primary Subtitle…") };
        loadSub1.Click += LoadPrimarySubButton_Click;
        sub1Menu.Items.Add(loadSub1);
        sub1Menu.Items.Add(new MenuFlyoutSeparator());
        foreach (var opt in ViewModel.SubtitleOptions)
        {
            var item = new MenuFlyoutItem { Text = opt.Label };
            item.Click += (_, _) => ViewModel.SelectPrimarySubtitle(opt);
            sub1Menu.Items.Add(item);
        }
        CompactTracksFlyout.Items.Add(sub1Menu);

        var sub2Menu = new MenuFlyoutSubItem { Text = LocalizedStrings.Get("cinema_subSlot2", "Sub 2") };
        var loadSub2 = new MenuFlyoutItem { Text = LocalizedStrings.Get("cinema_loadSecondarySubtitle", "Load Secondary Subtitle…") };
        loadSub2.Click += LoadSecondarySubButton_Click;
        sub2Menu.Items.Add(loadSub2);
        sub2Menu.Items.Add(new MenuFlyoutSeparator());
        foreach (var opt in ViewModel.SubtitleOptions)
        {
            var item = new MenuFlyoutItem { Text = opt.Label };
            item.Click += (_, _) => ViewModel.SelectSecondarySubtitle(opt);
            sub2Menu.Items.Add(item);
        }
        CompactTracksFlyout.Items.Add(sub2Menu);

        CompactTracksFlyout.Items.Add(new MenuFlyoutSeparator());
        var autoNextItem = new ToggleMenuFlyoutItem
        {
            Text = LocalizedStrings.Get("settings_autoNextEpisode", "Auto-Next"),
            IsChecked = ViewModel.AutoNext,
        };
        autoNextItem.Click += (_, _) => ViewModel.AutoNext = autoNextItem.IsChecked;
        CompactTracksFlyout.Items.Add(autoNextItem);

        var loopItem = new ToggleMenuFlyoutItem
        {
            Text = LocalizedStrings.Get("settings_loopPlayback", "Loop Playback"),
            IsChecked = ViewModel.LoopEnabled,
        };
        loopItem.Click += (_, _) => ViewModel.LoopEnabled = loopItem.IsChecked;
        CompactTracksFlyout.Items.Add(loopItem);
    }

    private void ProControlsFlyout_Opening(object sender, object e)
    {
        AudioDeviceSubMenu.Items.Clear();
        var devices = App.Services.CinemaPlayer.GetAudioDevices();
        if (devices.Count == 0)
        {
            AudioDeviceSubMenu.Items.Add(new MenuFlyoutItem { Text = LocalizedStrings.Get("audio_outputSystemDefault", "System Default"), IsEnabled = false });
            return;
        }
        foreach (var (name, desc) in devices)
        {
            var item = new MenuFlyoutItem { Text = desc, Tag = name };
            item.Click += (_, _) => App.Services.CinemaPlayer.SetAudioDevice(name);
            AudioDeviceSubMenu.Items.Add(item);
        }
    }

    private void EqPresetMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (sender is MenuFlyoutItem item && item.Tag is string tag)
        {
            bool enabled = !string.Equals(tag, "off", StringComparison.OrdinalIgnoreCase);
            string preset = enabled ? tag : "flat";
            App.Services.Preferences.Update(p =>
            {
                p.AudioEQEnabled = enabled;
                p.AudioEQPreset = preset;
            });
            App.Services.CinemaPlayer.SetAudioFilterChain(AudioDspPresets.BuildFilterString(preset, enabled));
            ViewModel.ShowStatus(enabled ? $"Audio EQ: {item.Text}" : "Audio EQ disabled.", "Informational");
        }
    }

    private void Sub1OffsetItem_Click(object sender, RoutedEventArgs e)
    {
        if (sender is MenuFlyoutItem item && double.TryParse(item.Tag as string, NumberStyles.Float, CultureInfo.InvariantCulture, out double delta))
        {
            ViewModel.PrimarySubOffsetSeconds = delta == 0 ? 0 : ViewModel.PrimarySubOffsetSeconds + delta;
            ViewModel.ShowStatus($"Sub 1 offset: {ViewModel.PrimarySubOffsetLabel}", "Informational");
        }
    }

    private void Sub2OffsetItem_Click(object sender, RoutedEventArgs e)
    {
        if (sender is MenuFlyoutItem item && double.TryParse(item.Tag as string, NumberStyles.Float, CultureInfo.InvariantCulture, out double delta))
        {
            ViewModel.SecondarySubOffsetSeconds = delta == 0 ? 0 : ViewModel.SecondarySubOffsetSeconds + delta;
            ViewModel.ShowStatus($"Sub 2 offset: {ViewModel.SecondarySubOffsetLabel}", "Informational");
        }
    }

    private void AbLoopA_Click(object sender, RoutedEventArgs e) => ViewModel.SetAbLoopA();
    private void AbLoopB_Click(object sender, RoutedEventArgs e) => ViewModel.SetAbLoopB();
    private void AbLoopClear_Click(object sender, RoutedEventArgs e) => ViewModel.ClearAbLoop();

    private void SleepTimerItem_Click(object sender, RoutedEventArgs e)
    {
        _sleepTimer?.Stop();
        _sleepTimer = null;
        ViewModel.SleepAtEndOfItem = false;

        if (sender is not MenuFlyoutItem item || item.Tag is not string tag) return;
        if (tag == "eof")
        {
            ViewModel.SleepAtEndOfItem = true;
            ViewModel.SleepTimerLabel = "EOF";
            ViewModel.ShowStatus(LocalizedStrings.Get("sleepTimer_endOfItem", "Sleep timer set for end of item."), "Informational");
            return;
        }
        if (!int.TryParse(tag, out int minutes) || minutes <= 0)
        {
            ViewModel.SleepTimerLabel = LocalizedStrings.Get("sleepTimer_off", "Off");
            ViewModel.ShowStatus(LocalizedStrings.Get("sleepTimer_cancelled", "Sleep timer off."), "Informational");
            return;
        }
        ViewModel.SleepTimerLabel = $"{minutes}m";
        _sleepTimer = new DispatcherTimer { Interval = TimeSpan.FromMinutes(minutes) };
        _sleepTimer.Tick += (_, _) =>
        {
            _sleepTimer?.Stop();
            _sleepTimer = null;
            ViewModel.SleepTimerLabel = LocalizedStrings.Get("sleepTimer_off", "Off");
            App.Services.CinemaPlayer.Pause();
            ViewModel.ShowStatus(LocalizedStrings.Get("sleepTimer_triggered", "Sleep timer paused playback."), "Informational");
        };
        _sleepTimer.Start();
        ViewModel.ShowStatus(LocalizedStrings.Format("cinema_winCinemastagepageSleepTimer0Min", "Sleep timer: {0} min", minutes), "Informational");
    }

    private async void CinemaPage_PreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        var focused = FocusManager.GetFocusedElement(XamlRoot);
        if (focused is TextBox or AutoSuggestBox or ComboBox)
        {
            return;
        }
        bool shift = Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Shift)
            .HasFlag(global::Windows.UI.Core.CoreVirtualKeyStates.Down);
        bool ctrl = Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Control)
            .HasFlag(global::Windows.UI.Core.CoreVirtualKeyStates.Down);
        switch (e.Key)
        {
            case VirtualKey.I when ctrl:
                ViewModel.IsInspectorVisible = !ViewModel.IsInspectorVisible;
                if (ViewModel.IsInspectorVisible) InspectorView.RefreshAll();
                ShowOsd(ViewModel.IsInspectorVisible ? "Inspector" : "Inspector Off");
                WakeHud();
                e.Handled = true;
                break;
            case VirtualKey.U when ctrl:
                e.Handled = true;
                if (XamlRoot is not null)
                {
                    var resolved = await OpenStreamDialog.ShowAsync(XamlRoot);
                    if (resolved is { Ok: true, StreamUrl: not null })
                    {
                        App.Services.ScrubThumbnails.Clear();
                        ViewModel.LoadMedia(resolved.StreamUrl);
                        SyncSubtitleSelectors();
                    }
                }
                break;
            case (VirtualKey)191 when ctrl || shift: // Ctrl+/ or ?
                e.Handled = true;
                await KeyboardShortcutsDialog.ShowAsync(XamlRoot, "cinema");
                break;
            case VirtualKey.Space:
                if (TryToggleSpacePlayPause())
                {
                    e.Handled = true;
                }
                break;
            case VirtualKey.Left:
                App.Services.CinemaPlayer.SeekRelative(shift ? -30 : -10);
                ShowOsd(shift ? "−30s" : "−10s");
                e.Handled = true;
                break;
            case VirtualKey.Right:
                App.Services.CinemaPlayer.SeekRelative(shift ? 30 : 10);
                ShowOsd(shift ? "+30s" : "+10s");
                e.Handled = true;
                break;
            case VirtualKey.Up:
                ViewModel.VolumePercent = Math.Min(200, ViewModel.VolumePercent + 5);
                ShowOsd($"Volume {Math.Round(ViewModel.VolumePercent)}%");
                e.Handled = true;
                break;
            case VirtualKey.Down:
                ViewModel.VolumePercent = Math.Max(0, ViewModel.VolumePercent - 5);
                ShowOsd($"Volume {Math.Round(ViewModel.VolumePercent)}%");
                e.Handled = true;
                break;
            case VirtualKey.M:
                ViewModel.ToggleMute();
                ShowOsd(ViewModel.IsMuted ? "Muted" : "Audio On");
                e.Handled = true;
                break;
            case (VirtualKey)219: // [
                ViewModel.PlaybackSpeed = Math.Max(MpvPlayerService.MinSpeed, ViewModel.PlaybackSpeed - 0.25);
                SyncSpeedSelector(ViewModel.PlaybackSpeed);
                ShowOsd($"{ViewModel.PlaybackSpeed:0.00}×");
                e.Handled = true;
                break;
            case (VirtualKey)221: // ]
                ViewModel.PlaybackSpeed = Math.Min(MpvPlayerService.MaxSpeed, ViewModel.PlaybackSpeed + 0.25);
                SyncSpeedSelector(ViewModel.PlaybackSpeed);
                ShowOsd($"{ViewModel.PlaybackSpeed:0.00}×");
                e.Handled = true;
                break;
            case VirtualKey.A:
                ViewModel.SetAbLoopA();
                RenderScrubberOverlay();
                ShowOsd($"A: {SubtitleOverlayHelper.FormatTimestamp(ViewModel.PositionSeconds)}");
                e.Handled = true;
                break;
            case VirtualKey.B:
                ViewModel.SetAbLoopB();
                RenderScrubberOverlay();
                ShowOsd($"Loop {ViewModel.AbLoopBadge}");
                e.Handled = true;
                break;
            case VirtualKey.X:
                ViewModel.ClearAbLoop();
                RenderScrubberOverlay();
                ShowOsd("A–B Loop Cleared");
                e.Handled = true;
                break;
            case VirtualKey.F:
            case VirtualKey.F11:
                SetFullscreen(!ViewModel.IsFullscreen);
                e.Handled = true;
                break;
            case VirtualKey.P:
                SetMiniPlayer(!ViewModel.IsMiniPlayer);
                e.Handled = true;
                break;
        }
    }

    private void CinemaVideoSurface_Loaded(object sender, RoutedEventArgs e)
    {
        SyncVideoSurfaceMode();
        UpdateRenderViewportSize();
    }

    private void CinemaVideoSurface_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        UpdateRenderViewportSize(e.NewSize.Width, e.NewSize.Height);
        ApplySubtitleStyle();
    }

    private void SyncVideoSurfaceMode()
    {
        bool useGpu = App.Services.CinemaPlayer.IsGpuRenderActive;
        VideoSwapChainPanel.Visibility = useGpu ? Visibility.Visible : Visibility.Collapsed;
        VideoImage.Visibility = useGpu ? Visibility.Collapsed : Visibility.Visible;
    }

    private IntPtr GetSwapChainPanelNativePtr()
    {
        if (VideoSwapChainPanel is WinRT.IWinRTObject winRtObj && winRtObj.NativeObject is { } nativeObj)
        {
            return nativeObj.ThisPtr;
        }
        return IntPtr.Zero;
    }

    private void AttachOrResizeGpuSurface(double width, double height, double scale)
    {
        var player = App.Services.CinemaPlayer;
        if (!player.IsGpuRenderActive)
        {
            return;
        }
        if (!_gpuSurfaceAttached)
        {
            IntPtr panelPtr = GetSwapChainPanelNativePtr();
            if (panelPtr != IntPtr.Zero && player.AttachSwapChainPanel(panelPtr, width, height, scale))
            {
                _gpuSurfaceAttached = true;
            }
            return;
        }
        player.SetSwapChainSize(width, height, scale);
    }

    private void DetachGpuSurface()
    {
        if (!_gpuSurfaceAttached)
        {
            return;
        }
        _gpuSurfaceAttached = false;
        IntPtr panelPtr = IntPtr.Zero;
        try
        {
            panelPtr = GetSwapChainPanelNativePtr();
        }
        catch
        {
            panelPtr = IntPtr.Zero;
        }
        App.Services.CinemaPlayer.DetachSwapChainPanel(panelPtr);
    }

    private void UpdateRenderViewportSize(double width = 0, double height = 0)
    {
        double w = width > 0 ? width : CinemaVideoSurface.ActualWidth;
        double h = height > 0 ? height : CinemaVideoSurface.ActualHeight;
        if (w <= 0 || h <= 0)
        {
            return;
        }
        double scale = XamlRoot?.RasterizationScale ?? 1.0;
        if (!double.IsFinite(scale) || scale <= 0)
        {
            scale = 1.0;
        }
        var player = App.Services.CinemaPlayer;
        if (player.IsGpuRenderActive)
        {
            AttachOrResizeGpuSurface(w, h, scale);
        }
        else
        {
            player.SetRenderSize(
                (int)Math.Round(w * scale),
                (int)Math.Round(h * scale));
        }
    }

    private void VideoSurface_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        SetFullscreen(!ViewModel.IsFullscreen);
    }

    private void BackToLibraryButton_Click(object sender, RoutedEventArgs e)
    {
        if (ViewModel.IsFullscreen)
        {
            SetFullscreen(false);
        }
        WindowHelper.MainWindow?.OpenLocalLibrary();
    }

    private async void OpenMediaButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var picker = new FileOpenPicker
            {
                SuggestedStartLocation = PickerLocationId.VideosLibrary,
            };
            foreach (string ext in LocalLibraryService.AllSupportedMediaExtensions)
            {
                picker.FileTypeFilter.Add(ext);
            }
            if (WindowHelper.MainWindow is { } win)
            {
                InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(win));
            }
            var file = await picker.PickSingleFileAsync();
            if (file is not null)
            {
                ViewModel.LoadMedia(file.Path);
                SyncSubtitleSelectors();
            }
        }
        catch (Exception ex)
        {
            ViewModel.ShowStatus($"Failed to open media picker: {ex.Message}", "Error");
        }
    }

    private async void LoadPrimarySubButton_Click(object sender, RoutedEventArgs e) =>
        await PickSubtitleAsync(isSecondary: false);

    private async void LoadSecondarySubButton_Click(object sender, RoutedEventArgs e) =>
        await PickSubtitleAsync(isSecondary: true);

    private async Task PickSubtitleAsync(bool isSecondary)
    {
        try
        {
            var picker = new FileOpenPicker();
            foreach (string ext in new[] { ".srt", ".vtt", ".ass", ".ssa" })
            {
                picker.FileTypeFilter.Add(ext);
            }
            if (WindowHelper.MainWindow is { } win)
            {
                InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(win));
            }
            var file = await picker.PickSingleFileAsync();
            if (file is not null)
            {
                if (ViewModel.LoadSubtitleFile(file.Path, isSecondary))
                {
                    var opt = ViewModel.SubtitleOptions.FirstOrDefault(
                        o => o.Id.EndsWith(Path.GetFullPath(file.Path), StringComparison.OrdinalIgnoreCase));
                    if (isSecondary)
                    {
                        SecondarySubComboBox.SelectedItem = opt;
                    }
                    else
                    {
                        PrimarySubComboBox.SelectedItem = opt;
                    }
                }
            }
        }
        catch (Exception ex)
        {
            ViewModel.ShowStatus($"Failed to open subtitle picker: {ex.Message}", "Error");
        }
    }

    private void ScreenshotButton_Click(object sender, RoutedEventArgs e) => ViewModel.CaptureScreenshot();
    private void PlayPauseButton_Click(object sender, RoutedEventArgs e) => ViewModel.TogglePlayPause();
    private void PreviousButton_Click(object sender, RoutedEventArgs e) => ViewModel.PlayPrevious();
    private void NextButton_Click(object sender, RoutedEventArgs e) => ViewModel.PlayNext();
    private void MuteButton_Click(object sender, RoutedEventArgs e) => ViewModel.ToggleMute();
    private void FullscreenButton_Click(object sender, RoutedEventArgs e) => SetFullscreen(!ViewModel.IsFullscreen);

    private void SpeedComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressSpeedChange)
        {
            return;
        }
        if (SpeedComboBox.SelectedItem is ComboBoxItem item
            && double.TryParse(item.Tag as string, NumberStyles.Float, CultureInfo.InvariantCulture, out double val))
        {
            ViewModel.PlaybackSpeed = val;
        }
    }

    private void AudioTrackComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (AudioTrackComboBox.SelectedItem is MediaTrackInfo track)
        {
            App.Services.CinemaPlayer.SetAudioTrack(track.Id);
        }
    }

    private void PrimarySubComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (PrimarySubComboBox.SelectedItem is SubtitleTrackOption opt)
        {
            ViewModel.SelectPrimarySubtitle(opt);
        }
    }

    private void SecondarySubComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (SecondarySubComboBox.SelectedItem is SubtitleTrackOption opt)
        {
            ViewModel.SelectSecondarySubtitle(opt);
        }
    }

    private void SeekSlider_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        ViewModel.IsScrubbing = true;
    }

    private void SeekSlider_PointerReleased(object sender, PointerRoutedEventArgs e)
    {
        if (ViewModel.IsScrubbing)
        {
            ViewModel.IsScrubbing = false;
            if (ViewModel.HasMediaLoaded)
            {
                App.Services.CinemaPlayer.Seek(SeekSlider.Value);
            }
        }
    }

    private void SeekSlider_ManipulationStarted(object sender, ManipulationStartedRoutedEventArgs e)
    {
        ViewModel.IsScrubbing = true;
    }

    private void SeekSlider_ManipulationCompleted(object sender, ManipulationCompletedRoutedEventArgs e)
    {
        ViewModel.IsScrubbing = false;
        if (ViewModel.HasMediaLoaded)
        {
            App.Services.CinemaPlayer.Seek(SeekSlider.Value);
        }
    }

    private void SeekSlider_PointerCaptureLost(object sender, PointerRoutedEventArgs e)
    {
        if (ViewModel.IsScrubbing)
        {
            ViewModel.IsScrubbing = false;
            if (ViewModel.HasMediaLoaded)
            {
                App.Services.CinemaPlayer.Seek(SeekSlider.Value);
            }
        }
    }

    private void SeekSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (_suppressSeekChange || !ViewModel.HasMediaLoaded)
        {
            return;
        }
        // During active thumb drag, preview timestamp smoothly and commit seek strictly on release.
        if (ViewModel.IsScrubbing)
        {
            ViewModel.PositionSeconds = e.NewValue;
            return;
        }
        if (Math.Abs(e.NewValue - e.OldValue) >= 0.05)
        {
            App.Services.CinemaPlayer.Seek(e.NewValue);
        }
    }

    public void FocusSearch() { }
    public void RefreshContent() => ViewModel.RefreshTracks();
    public bool TryNavigateBack() => false;
    public bool TryNavigateForward() => false;

    public void HandleEscape()
    {
        if (ViewModel.IsFullscreen)
        {
            SetFullscreen(false);
        }
        else if (ViewModel.IsStatusOpen)
        {
            ViewModel.IsStatusOpen = false;
        }
    }
}

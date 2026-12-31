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
    private DispatcherTimer? _singleTapTimer;
    private global::Windows.Graphics.SizeInt32? _preMiniWindowSize;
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
        ToolTipService.SetToolTip(ProControlsButton, LocalizedStrings.Get("audio_dspSection", "Audio, Subtitle Offset, A–B Loop & Sleep Timer"));
        ToolTipService.SetToolTip(MiniPlayerButton, $"{LocalizedStrings.Get("nav_miniPlayer", "Mini-Player")} (P)");
        ToolTipService.SetToolTip(InspectorToggleButton, $"{LocalizedStrings.Get("nav_inspector", "Inspector")} (Ctrl+I)");
        ToolTipService.SetToolTip(CinemaShortcutsButton, $"{LocalizedStrings.Get("shortcuts_title", "Keyboard Shortcuts")} (?)");
        ToolTipService.SetToolTip(PreviousButton, LocalizedStrings.Get("tray_previousTrack", "Previous"));
        ToolTipService.SetToolTip(PlayPauseButton, $"{LocalizedStrings.Get("tray_playPause", "Play / Pause")} (Space)");
        ToolTipService.SetToolTip(NextButton, LocalizedStrings.Get("tray_nextTrack", "Next"));
        ToolTipService.SetToolTip(MuteButton, $"{LocalizedStrings.Get("shortcuts_muteToggle", "Mute / Unmute")} (M)");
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
        _singleTapTimer?.Stop();
        _singleTapTimer = null;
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
        if (WindowHelper.MainWindow is not { } win)
        {
            return;
        }
        bool alwaysOnTop = App.Services.Preferences.Current.MiniPlayerAlwaysOnTop;
        if (enabled)
        {
            _preMiniWindowSize ??= win.AppWindow.Size;
            if (alwaysOnTop)
            {
                win.AppWindow.SetPresenter(AppWindowPresenterKind.CompactOverlay);
            }
            else
            {
                win.AppWindow.SetPresenter(AppWindowPresenterKind.Overlapped);
                if (win.AppWindow.Presenter is OverlappedPresenter op)
                {
                    op.IsAlwaysOnTop = false;
                }
                double scale = XamlRoot?.RasterizationScale ?? 1.0;
                if (!double.IsFinite(scale) || scale <= 0) scale = 1.0;
                int miniW = (int)Math.Round(SpinaResources.Double("ScenaSpaceMiniDefaultWidth", 420) * scale);
                int miniH = (int)Math.Round(SpinaResources.Double("ScenaSpaceMiniDefaultHeight", 236) * scale);
                win.AppWindow.Resize(new global::Windows.Graphics.SizeInt32(miniW, miniH));
            }
            ViewModel.IsMiniPlayer = true;
            ViewModel.IsFullscreen = false;
        }
        else
        {
            win.AppWindow.SetPresenter(AppWindowPresenterKind.Overlapped);
            if (win.AppWindow.Presenter is OverlappedPresenter op)
            {
                op.IsAlwaysOnTop = false;
            }
            if (_preMiniWindowSize is { } prev)
            {
                win.AppWindow.Resize(prev);
                _preMiniWindowSize = null;
            }
            ViewModel.IsMiniPlayer = false;
        }
    }

    private void MiniPlayerButton_Click(object sender, RoutedEventArgs e) => SetMiniPlayer(!ViewModel.IsMiniPlayer);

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

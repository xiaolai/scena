using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;
using Scena.Windows.Models;
using Scena.Windows.Services;
using Windows.ApplicationModel.Activation;

namespace Scena.Windows;

public sealed partial class App : Application
{
    public static AppServices Services { get; private set; } = null!;
    public static LaunchOptions InitialLaunchOptions { get; private set; } =
        new(DeepLinkRouter.DefaultRoute, null, null, null, null);

    private MainWindow? _window;
    private AppInstance? _appInstance;
    private readonly object _pendingActivationsLock = new();
    private readonly Queue<LaunchOptions> _pendingActivations = new();

    public App()
    {
        InitializeComponent();
        UnhandledException += OnUnhandledException;
        AppDomain.CurrentDomain.UnhandledException += (_, args) =>
            WriteStartupError($"AppDomain unhandled: {args.ExceptionObject}");
        TaskScheduler.UnobservedTaskException += (_, args) =>
        {
            WriteStartupError($"Unobserved task exception: {args.Exception}");
            args.SetObserved();
        };
    }

    private static void WriteStartupError(string text) => RotatingLogWriter.AppendLine(text);

    private static string BuildInstanceKey(LaunchOptions options)
    {
        if (string.IsNullOrWhiteSpace(options.SupportDir))
        {
            return "Scena.Windows.MainInstance";
        }
        string normalized = Path.GetFullPath(options.SupportDir).ToLowerInvariant();
        byte[] hash = System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(normalized));
        return $"Scena.Windows.Support.{Convert.ToHexString(hash)[..12]}";
    }

    private void OnAppInstanceActivated(object? sender, AppActivationArguments activatedArgs)
    {
        var opts = ExtractLaunchOptions(activatedArgs);
        MainWindow? win;
        lock (_pendingActivationsLock)
        {
            win = _window;
            if (win is null)
            {
                // Buffer activations arriving before MainWindow finishes initializing.
                _pendingActivations.Enqueue(opts);
                return;
            }
        }
        win.DispatcherQueue.TryEnqueue(() =>
        {
            win.HandleExternalActivation(opts);
        });
    }

    private static LaunchOptions ExtractLaunchOptions(AppActivationArguments activatedArgs)
    {
        if (activatedArgs.Kind == ExtendedActivationKind.Protocol
            && activatedArgs.Data is IProtocolActivatedEventArgs protoArgs
            && protoArgs.Uri is { } uri)
        {
            return DeepLinkRouter.Parse(["--", uri.ToString()]);
        }

        if (activatedArgs.Kind == ExtendedActivationKind.Launch
            && activatedArgs.Data is ILaunchActivatedEventArgs launchData
            && !string.IsNullOrWhiteSpace(launchData.Arguments))
        {
            var split = SplitCommandLine(launchData.Arguments);
            if (split.Length > 0)
            {
                return DeepLinkRouter.Parse(split);
            }
        }

        return new LaunchOptions(DeepLinkRouter.DefaultRoute, null, null, null, null);
    }

    private static string[] SplitCommandLine(string commandLine)
    {
        var parts = new List<string>();
        var current = new System.Text.StringBuilder();
        bool inQuotes = false;
        foreach (char c in commandLine)
        {
            if (c == '"')
            {
                inQuotes = !inQuotes;
            }
            else if (char.IsWhiteSpace(c) && !inQuotes)
            {
                if (current.Length > 0)
                {
                    parts.Add(current.ToString());
                    current.Clear();
                }
            }
            else
            {
                current.Append(c);
            }
        }
        if (current.Length > 0)
        {
            parts.Add(current.ToString());
        }
        return [.. parts];
    }

    protected override void OnLaunched(Microsoft.UI.Xaml.LaunchActivatedEventArgs args)
    {
        try
        {
            string[] rawArgs = Environment.GetCommandLineArgs();
            var cliArgs = rawArgs.Length > 1 ? rawArgs[1..] : [];
            InitialLaunchOptions = DeepLinkRouter.Parse(cliArgs);

            try
            {
                string key = BuildInstanceKey(InitialLaunchOptions);
                var currentArgs = AppInstance.GetCurrent().GetActivatedEventArgs();
                var mainInstance = AppInstance.FindOrRegisterForKey(key);
                if (!mainInstance.IsCurrent)
                {
                    mainInstance.RedirectActivationToAsync(currentArgs).AsTask().GetAwaiter().GetResult();
                    Exit();
                    return;
                }
                _appInstance = mainInstance;
                _appInstance.Activated += OnAppInstanceActivated;
            }
            catch (Exception ex)
            {
                // Keep launch functional on restricted shells where AppLifecycle registration isn't available.
                WriteStartupError($"Single-instance registration skipped: {ex.Message}");
            }

            Services = new AppServices(InitialLaunchOptions);

            var window = new MainWindow(Services, InitialLaunchOptions);
            Views.WindowHelper.MainWindow = window;
            window.Closed += (_, _) =>
            {
                if (_appInstance is not null)
                {
                    _appInstance.Activated -= OnAppInstanceActivated;
                }
                Views.WindowHelper.MainWindow = null;
                Services.Dispose();
            };
            window.Activate();

            List<LaunchOptions> queued = [];
            lock (_pendingActivationsLock)
            {
                _window = window;
                while (_pendingActivations.Count > 0)
                {
                    queued.Add(_pendingActivations.Dequeue());
                }
            }
            foreach (var pending in queued)
            {
                window.DispatcherQueue.TryEnqueue(() => window.HandleExternalActivation(pending));
            }
        }
        catch (Exception ex)
        {
            WriteStartupError($"OnLaunched failed: {ex}");
            throw;
        }
    }

    private void OnUnhandledException(object sender, Microsoft.UI.Xaml.UnhandledExceptionEventArgs e)
    {
        WriteStartupError($"UI unhandled: {e.Message}\n{e.Exception}");
        System.Diagnostics.Debug.WriteLine($"Unhandled UI exception: {e.Exception}");
    }
}

public sealed class AppServices : IDisposable
{
    public CoreKernelService Kernel { get; }
    public AppPreferencesStore Preferences { get; }
    public ChannelsStateService ChannelsState { get; }
    public ChannelCatalogService Channels { get; }
    public WatchHistoryService WatchHistory { get; }
    public LocalLibraryService Library { get; }
    public RatingsService Ratings { get; }
    public PlaybackCoordinator Playback { get; }
    public MpvPlayerService CinemaPlayer { get; }
    public MpvPlayerService PodcastPlayer { get; }
    public PodcastService Podcasts { get; }
    public VideoWallService VideoWall { get; }
    public FeedConfigStore VideoWallFeeds { get; }
    public TasteProfileStore TasteProfile { get; }
    public FavoritesStore Favorites { get; private set; }
    public AudioDeviceMonitorService AudioDeviceMonitor { get; }
    public ScrubThumbnailService ScrubThumbnails { get; }
    public ExternalStdioPluginHost ExternalPlugins { get; }

    public event EventHandler? PreferencesChanged;
    public event EventHandler<PodcastEpisode>? PodcastAutoAdvanced;
    public event EventHandler? WebAudioResyncRequested;
    public event EventHandler? VideoWallAudioReloadRequested;
    public Func<bool>? IsWebChannelPlayingProvider { get; set; }
    public void NotifyPreferencesChanged() => PreferencesChanged?.Invoke(this, EventArgs.Empty);

    public void RebuildFavoritesStore()
    {
        Favorites = new FavoritesStore(Preferences.Current.TubeWallFavoritesDir);
    }

    // App-lifetime Cinema playlist delegates wired when CinemaStageViewModel is active,
    // keeping playback sync & SMTC/tray controls intact even after navigating away.
    public Action? CinemaNextHandler { get; set; }
    public Action? CinemaPreviousHandler { get; set; }
    public Func<bool>? CinemaCanNext { get; set; }
    public Func<bool>? CinemaCanPrevious { get; set; }

    // App-lifetime watch-history navigation keys & pending resume state so leaving a page mid-load never loses progress.
    public string? ActiveCinemaNavKey { get; set; }
    public string? ActiveCinemaMediaPath { get; set; }
    public bool ActiveCinemaRecorded { get; set; }
    public bool CinemaAwaitingFileLoaded { get; set; }
    public bool CinemaSleepAtEndOfItem { get; set; }
    public bool CinemaSleepTriggeredPending { get; set; }
    public double? PendingCinemaResumePositionSeconds { get; set; }
    public double ActiveCinemaLastRecordedPos { get; set; } = -1;
    public double ActiveCinemaLastKnownDuration { get; set; }
    public string? ActiveCinemaTitle { get; set; }
    public string? ActiveCinemaSubtitle { get; set; }

    public AppServices(LaunchOptions launchOptions)
    {
        Preferences = new AppPreferencesStore(launchOptions.SupportDir);
        Preferences.Load(launchOptions.Theme);
        LocalizedStrings.SetLanguageOverride(Preferences.Current.UiLanguage);

        Kernel = new CoreKernelService();
        ChannelsState = new ChannelsStateService(Kernel, Preferences);
        ChannelsState.Load();

        Channels = new ChannelCatalogService(Kernel);
        Channels.LoadCatalog(customChannels: ChannelsState.State.CustomChannels);

        WatchHistory = new WatchHistoryService(Kernel, Preferences);
        WatchHistory.Load();

        Library = new LocalLibraryService(Kernel, Preferences);
        Ratings = new RatingsService(Kernel, Preferences);

        Playback = new PlaybackCoordinator
        {
            ShouldAutoPauseOthers = () => Preferences.Current.AutoPauseAudioFocus,
        };
        CinemaPlayer = new MpvPlayerService(MpvRenderMode.Video);
        PodcastPlayer = new MpvPlayerService(MpvRenderMode.AudioOnly);

        Podcasts = new PodcastService(Kernel, Preferences);
        Podcasts.Load();

        VideoWall = new VideoWallService(Preferences);
        VideoWall.Load();
        VideoWallFeeds = new FeedConfigStore(VideoWall);
        TasteProfile = new TasteProfileStore(Preferences);
        TasteProfile.Load();
        Favorites = new FavoritesStore(Preferences.Current.TubeWallFavoritesDir);
        _ = Favorites.MigrateLegacyFavoritesIfNeeded();

        AudioDeviceMonitor = new AudioDeviceMonitorService();
        AudioDeviceMonitor.DeviceChanged += OnAudioDeviceHotPlugChanged;
        _ = AudioDeviceMonitor.Start();

        ScrubThumbnails = new ScrubThumbnailService();
        ExternalPlugins = new ExternalStdioPluginHost(Preferences.SupportDirectory);

        // Keep synchronous mutual-exclusion handlers and coordinator state listeners alive app-wide.
        Playback.RegisterSource(new PlaybackSourceRegistration(
            PlaybackSourceKind.Cinema,
            pauseOrStop: () => CinemaPlayer.Pause(),
            play: () =>
            {
                if (!string.IsNullOrWhiteSpace(CinemaPlayer.State.CurrentSource))
                {
                    if (Playback.ActivateSource(
                            PlaybackSourceKind.Cinema,
                            CinemaPlayer.State.MediaTitle ?? Path.GetFileNameWithoutExtension(CinemaPlayer.State.CurrentSource!),
                            isPlaying: true))
                    {
                        CinemaPlayer.Play();
                    }
                }
            },
            togglePlayPause: () =>
            {
                if (CinemaPlayer.State.IsPaused)
                {
                    if (!string.IsNullOrWhiteSpace(CinemaPlayer.State.CurrentSource)
                        && Playback.ActivateSource(
                            PlaybackSourceKind.Cinema,
                            CinemaPlayer.State.MediaTitle ?? Path.GetFileNameWithoutExtension(CinemaPlayer.State.CurrentSource!),
                            isPlaying: true))
                    {
                        CinemaPlayer.Play();
                    }
                }
                else
                {
                    CinemaPlayer.Pause();
                    Playback.ReportPaused(PlaybackSourceKind.Cinema);
                }
            },
            next: () => CinemaNextHandler?.Invoke(),
            previous: () => CinemaPreviousHandler?.Invoke(),
            canNext: () => CinemaCanNext?.Invoke() ?? false,
            canPrevious: () => CinemaCanPrevious?.Invoke() ?? false));

        Playback.RegisterSource(new PlaybackSourceRegistration(
            PlaybackSourceKind.Podcast,
            pauseOrStop: () => PodcastPlayer.Pause(),
            play: () =>
            {
                if (Podcasts.ActiveEpisode is { } ep)
                {
                    if (Playback.ActivateSource(
                            PlaybackSourceKind.Podcast,
                            ep.Title,
                            Podcasts.ActiveShowTitle,
                            ep.ArtworkUrl,
                            isPlaying: true))
                    {
                        PodcastPlayer.Play();
                    }
                }
            },
            togglePlayPause: () =>
            {
                if (Podcasts.ActiveEpisode is not { } ep)
                {
                    return;
                }
                if (PodcastPlayer.State.IsPaused)
                {
                    if (Playback.ActivateSource(
                            PlaybackSourceKind.Podcast,
                            ep.Title,
                            Podcasts.ActiveShowTitle,
                            ep.ArtworkUrl,
                            isPlaying: true))
                    {
                        PodcastPlayer.Play();
                    }
                }
                else
                {
                    PodcastPlayer.Pause();
                    Playback.ReportPaused(PlaybackSourceKind.Podcast);
                }
            }));

        CinemaPlayer.StateChanged += OnCinemaStateChanged;
        CinemaPlayer.FileLoaded += OnCinemaFileLoaded;
        CinemaPlayer.PlaybackError += OnCinemaPlaybackError;
        CinemaPlayer.EndOfFileReached += OnCinemaEof;
        CinemaPlayer.RenderTelemetryChanged += OnCinemaRenderTelemetryChanged;
        PodcastPlayer.StateChanged += OnPodcastStateChanged;
        PodcastPlayer.FileLoaded += OnPodcastFileLoaded;
        PodcastPlayer.PlaybackError += OnPodcastPlaybackError;
        PodcastPlayer.EndOfFileReached += OnPodcastEof;
        WriteCinemaRenderTelemetry();
    }

    private readonly object _telemetryLock = new();

    private void OnCinemaRenderTelemetryChanged(object? sender, EventArgs e) => WriteCinemaRenderTelemetry();

    private void WriteCinemaRenderTelemetry()
    {
        lock (_telemetryLock)
        {
            try
            {
                Directory.CreateDirectory(Preferences.SupportDirectory);
                string path = Path.Combine(Preferences.SupportDirectory, "render-state.json");
                var snap = CinemaPlayer.State;
                var payload = new
                {
                    renderBackend = CinemaPlayer.ActiveRenderBackend,
                    isGpuRenderActive = CinemaPlayer.IsGpuRenderActive,
                    mpvRenderer = CinemaPlayer.RenderMpvRenderer,
                    adapter = CinemaPlayer.RenderAdapterName,
                    featureLevel = CinemaPlayer.RenderFeatureLevel,
                    hwdec = snap.HwdecCurrent,
                    videoCodec = snap.VideoCodec,
                    videoWidth = snap.VideoWidth,
                    videoHeight = snap.VideoHeight,
                    swapChainWidth = CinemaPlayer.SwapChainWidth,
                    swapChainHeight = CinemaPlayer.SwapChainHeight,
                    swapChainScale = CinemaPlayer.SwapChainScale,
                    hdrOutputSupported = CinemaPlayer.HdrOutputSupported,
                    isHdrSwapChain = CinemaPlayer.IsHdrSwapChain,
                    swapChainFormat = CinemaPlayer.SwapChainFormatName,
                    gpuFrameCount = CinemaPlayer.RenderedFrameCount,
                    fallbackReason = CinemaPlayer.RenderFallbackReason,
                    source = snap.CurrentSource,
                    updatedAt = DateTimeOffset.UtcNow.ToString("O"),
                };
                string json = System.Text.Json.JsonSerializer.Serialize(payload, new System.Text.Json.JsonSerializerOptions { WriteIndented = true });
                string tmp = path + ".tmp";
                File.WriteAllText(tmp, json);
                File.Move(tmp, path, overwrite: true);
            }
            catch
            {
                // Telemetry write is best-effort and must never interrupt playback.
            }
        }
    }

    private void OnCinemaFileLoaded(object? sender, string path)
    {
        if (string.IsNullOrWhiteSpace(ActiveCinemaMediaPath))
        {
            return;
        }
        if (!string.IsNullOrWhiteSpace(path)
            && !string.Equals(path.Trim(), ActiveCinemaMediaPath.Trim(), StringComparison.OrdinalIgnoreCase))
        {
            return;
        }

        CinemaAwaitingFileLoaded = false;
        double initialPos = 0;
        if (PendingCinemaResumePositionSeconds is > 0.5 && double.IsFinite(PendingCinemaResumePositionSeconds.Value))
        {
            initialPos = PendingCinemaResumePositionSeconds.Value;
            PendingCinemaResumePositionSeconds = null;
            CinemaPlayer.Seek(initialPos);
        }
        else
        {
            PendingCinemaResumePositionSeconds = null;
        }

        if (!ActiveCinemaRecorded && !string.IsNullOrWhiteSpace(ActiveCinemaNavKey))
        {
            ActiveCinemaRecorded = true;
            ActiveCinemaLastRecordedPos = initialPos;
            string title = !string.IsNullOrWhiteSpace(ActiveCinemaTitle)
                ? ActiveCinemaTitle!
                : Path.GetFileNameWithoutExtension(ActiveCinemaMediaPath);
            string? localPoster = LocalLibraryService.FindSidecarPosterForMedia(ActiveCinemaMediaPath);
            WatchHistory.RecordLocalMediaVisit(
                ActiveCinemaMediaPath,
                title,
                subtitle: ActiveCinemaSubtitle ?? Path.GetFileName(ActiveCinemaMediaPath),
                artworkUrl: localPoster,
                positionSeconds: initialPos,
                durationSeconds: ActiveCinemaLastKnownDuration > 0 ? ActiveCinemaLastKnownDuration : null,
                navigationKey: ActiveCinemaNavKey);
        }
    }

    private void OnCinemaPlaybackError(object? sender, string message)
    {
        CinemaAwaitingFileLoaded = false;
        PendingCinemaResumePositionSeconds = null;
    }

    private void OnCinemaStateChanged(object? sender, MpvStateSnapshot snap)
    {
        if (snap.DurationSeconds > 0
            && !string.IsNullOrWhiteSpace(ActiveCinemaMediaPath)
            && string.Equals(snap.CurrentSource?.Trim(), ActiveCinemaMediaPath.Trim(), StringComparison.OrdinalIgnoreCase))
        {
            ActiveCinemaLastKnownDuration = snap.DurationSeconds;
        }
        Playback.UpdateState(
            PlaybackSourceKind.Cinema,
            isPlaying: snap.IsPlaying,
            positionSeconds: snap.PositionSeconds,
            durationSeconds: snap.DurationSeconds,
            volumePercent: snap.VolumePercent,
            speed: snap.Speed);
    }

    private void OnCinemaEof(object? sender, string path)
    {
        // Record completion strictly BEFORE PlayNext replaces ActiveCinemaMediaPath.
        string finishedPath = !string.IsNullOrWhiteSpace(path) ? path : (ActiveCinemaMediaPath ?? string.Empty);
        if (ActiveCinemaRecorded
            && !string.IsNullOrWhiteSpace(finishedPath)
            && !string.IsNullOrWhiteSpace(ActiveCinemaNavKey)
            && string.Equals(finishedPath.Trim(), ActiveCinemaMediaPath?.Trim(), StringComparison.OrdinalIgnoreCase)
            && ActiveCinemaLastKnownDuration > 0)
        {
            double dur = ActiveCinemaLastKnownDuration;
            ActiveCinemaLastRecordedPos = dur;
            string title = !string.IsNullOrWhiteSpace(ActiveCinemaTitle)
                ? ActiveCinemaTitle!
                : Path.GetFileNameWithoutExtension(finishedPath);
            string? localPoster = LocalLibraryService.FindSidecarPosterForMedia(finishedPath);
            WatchHistory.RecordLocalMediaVisit(
                finishedPath,
                title,
                subtitle: ActiveCinemaSubtitle ?? Path.GetFileName(finishedPath),
                artworkUrl: localPoster,
                positionSeconds: dur,
                durationSeconds: dur,
                navigationKey: ActiveCinemaNavKey,
                isCompletedOverride: true);
        }

        bool sleepAtEnd = CinemaSleepAtEndOfItem;
        if (sleepAtEnd)
        {
            CinemaSleepAtEndOfItem = false;
            CinemaSleepTriggeredPending = true;
        }
        PlaylistHelper.HandleCinemaEof(
            Preferences.Current.AutoNextEpisode,
            CinemaCanNext,
            CinemaNextHandler,
            Playback,
            sleepAtEndOfItem: sleepAtEnd,
            pauseHandler: () => CinemaPlayer.Pause());
    }

    private void OnPodcastFileLoaded(object? sender, string path)
    {
        if (Podcasts.ActiveEpisode is not { } ep)
        {
            return;
        }
        if (!string.IsNullOrWhiteSpace(path) && !Podcasts.MatchesEpisodeSource(ep, path))
        {
            return;
        }

        Podcasts.AwaitingFileLoaded = false;
        double initialPos = 0;
        if (Podcasts.PendingResumePositionSeconds is > 0.5 && double.IsFinite(Podcasts.PendingResumePositionSeconds.Value))
        {
            initialPos = Podcasts.PendingResumePositionSeconds.Value;
            Podcasts.PendingResumePositionSeconds = null;
            PodcastPlayer.Seek(initialPos);
        }
        else
        {
            Podcasts.PendingResumePositionSeconds = null;
        }

        if (!Podcasts.ActiveRecorded && !string.IsNullOrWhiteSpace(Podcasts.ActiveNavKey))
        {
            Podcasts.ActiveRecorded = true;
            Podcasts.ActiveLastRecordedPos = initialPos;
            double? dur = Podcasts.ActiveLastKnownDuration > 0 ? Podcasts.ActiveLastKnownDuration : ep.Duration;
            WatchHistory.RecordPodcastVisit(
                ep,
                Podcasts.ActiveShowTitle,
                positionSeconds: initialPos,
                durationSeconds: dur,
                navigationKey: Podcasts.ActiveNavKey);
        }
    }

    private void OnPodcastPlaybackError(object? sender, string message)
    {
        Podcasts.AwaitingFileLoaded = false;
        Podcasts.PendingResumePositionSeconds = null;
    }

    private void OnPodcastStateChanged(object? sender, MpvStateSnapshot snap)
    {
        if (snap.DurationSeconds > 0
            && Podcasts.ActiveEpisode is { } ep
            && Podcasts.MatchesEpisodeSource(ep, snap.CurrentSource))
        {
            Podcasts.ActiveLastKnownDuration = snap.DurationSeconds;
        }
        Playback.UpdateState(
            PlaybackSourceKind.Podcast,
            isPlaying: snap.IsPlaying,
            positionSeconds: snap.PositionSeconds,
            durationSeconds: snap.DurationSeconds,
            volumePercent: snap.VolumePercent,
            speed: snap.Speed);
    }

    private void OnPodcastEof(object? sender, string path)
    {
        if (Podcasts.ActiveRecorded
            && Podcasts.ActiveEpisode is { } ep
            && (string.IsNullOrWhiteSpace(path) || Podcasts.MatchesEpisodeSource(ep, path))
            && !string.IsNullOrWhiteSpace(Podcasts.ActiveNavKey)
            && Podcasts.ActiveLastKnownDuration > 0)
        {
            double dur = Podcasts.ActiveLastKnownDuration;
            Podcasts.ActiveLastRecordedPos = dur;
            WatchHistory.RecordPodcastVisit(
                ep,
                Podcasts.ActiveShowTitle,
                positionSeconds: dur,
                durationSeconds: dur,
                navigationKey: Podcasts.ActiveNavKey,
                isCompletedOverride: true);
            _ = Podcasts.UpdateEpisodeProgress(ep.ShowId, ep.Id, dur, durationSeconds: dur, markPlayed: true);
        }
        if (Preferences.Current.AutoNextEpisode && Podcasts.TryPeekNextEpisode(out var next) && next is not null)
        {
            var advanced = Podcasts.AdvanceToNextEpisode();
            if (advanced is not null)
            {
                string target = Podcasts.IsEpisodeDownloaded(advanced)
                    ? Podcasts.GetEpisodeDownloadPath(advanced)
                    : advanced.AudioUrl;
                var show = Podcasts.Document.Shows.FirstOrDefault(s =>
                    string.Equals(s.Id, advanced.ShowId, StringComparison.OrdinalIgnoreCase));
                double speed = MpvPlayerService.ClampSpeed(show?.PlaybackSpeedOverride ?? Preferences.Current.PlaybackSpeed);
                double vol = Math.Round(Math.Clamp(Preferences.Current.Volume * 100.0, 0.0, 200.0));
                if (Playback.ActivateSource(
                        PlaybackSourceKind.Podcast,
                        advanced.Title,
                        Podcasts.ActiveShowTitle,
                        advanced.ArtworkUrl ?? show?.ArtworkUrl,
                        isPlaying: true,
                        durationSeconds: advanced.Duration ?? 0,
                        volumePercent: vol,
                        speed: speed))
                {
                    PodcastPlayer.SetVolume(vol);
                    PodcastPlayer.SetSpeed(speed);
                    PodcastPlayer.SetAudioFilterChain(AudioDspPresets.BuildVoiceClarityFilter(Preferences.Current.PodcastVoiceClarityEnabled));
                    if (PodcastPlayer.Load(target, autoPlay: true))
                    {
                        PodcastAutoAdvanced?.Invoke(this, advanced);
                        return;
                    }
                }
            }
        }
        Playback.ReportStopped(PlaybackSourceKind.Podcast);
    }

    private void OnAudioDeviceHotPlugChanged(object? sender, AudioDeviceChangeEvent e)
    {
        CinemaPlayer.NotifyAudioDevicesChanged(e);
        PodcastPlayer.NotifyAudioDevicesChanged(e);

        bool activeWebChannelPlaying = (IsWebChannelPlayingProvider?.Invoke() ?? false)
            || (Playback.ActiveSource == PlaybackSourceKind.WebChannel && Playback.Snapshot.IsPlaying);
        bool isAnyMediaPlaying = Playback.Snapshot.IsPlaying
            || CinemaPlayer.State.IsPlaying
            || PodcastPlayer.State.IsPlaying
            || activeWebChannelPlaying;
        bool usingLibmpv = CinemaPlayer.State.IsPlaying
            || PodcastPlayer.State.IsPlaying
            || Playback.ActiveSource == PlaybackSourceKind.VideoWall;
        string? selectedDeviceUid = Playback.ActiveSource switch
        {
            PlaybackSourceKind.Cinema => CinemaPlayer.ActiveAudioDevice,
            PlaybackSourceKind.Podcast => PodcastPlayer.ActiveAudioDevice,
            _ when CinemaPlayer.State.IsPlaying => CinemaPlayer.ActiveAudioDevice,
            _ when PodcastPlayer.State.IsPlaying => PodcastPlayer.ActiveAudioDevice,
            _ => "auto",
        };

        bool? selectedDeviceStillPresent =
            e.Kind == AudioDeviceChangeKind.DefaultChanged
            && !string.IsNullOrWhiteSpace(selectedDeviceUid)
            && !string.Equals(selectedDeviceUid, "auto", StringComparison.OrdinalIgnoreCase)
                ? AudioDeviceMonitor.IsEndpointPresent(selectedDeviceUid)
                : null;

        var client = Kernel.IsAvailable ? new AudioSessionCoreClient(Kernel) : null;
        var decision = AudioDeviceMonitorService.EvaluateRouteChange(
            e,
            isAnyMediaPlaying: isAnyMediaPlaying,
            selectedDeviceUid: selectedDeviceUid,
            activeWebChannelPlaying: activeWebChannelPlaying,
            usingLibmpv: usingLibmpv,
            client: client,
            selectedDeviceStillPresent: selectedDeviceStillPresent);

        AudioDeviceMonitorService.ExecuteRouteCommands(decision, new RouteChangeActionHandlers(
            AutoPauseAll: () => Playback.PauseAll(),
            ReloadMpvAo: () =>
            {
                if (CinemaPlayer.State.IsLoaded) CinemaPlayer.ReloadAudioOutput();
                if (PodcastPlayer.State.IsLoaded) PodcastPlayer.ReloadAudioOutput();
                VideoWallAudioReloadRequested?.Invoke(this, EventArgs.Empty);
            },
            ResyncWebAudio: () => WebAudioResyncRequested?.Invoke(this, EventArgs.Empty),
            ClearStaleDeviceOverride: () =>
            {
                string? staleId = e.Kind == AudioDeviceChangeKind.DefaultChanged
                    ? (selectedDeviceStillPresent == false ? selectedDeviceUid : (e.PreviousDeviceId ?? e.DeviceId))
                    : e.DeviceId;
                if (!string.Equals(CinemaPlayer.ActiveAudioDevice, "auto", StringComparison.OrdinalIgnoreCase)
                    && AudioDeviceMonitorService.DeviceIdsMatch(CinemaPlayer.ActiveAudioDevice, staleId))
                {
                    CinemaPlayer.SetAudioDevice("auto");
                }
                if (!string.Equals(PodcastPlayer.ActiveAudioDevice, "auto", StringComparison.OrdinalIgnoreCase)
                    && AudioDeviceMonitorService.DeviceIdsMatch(PodcastPlayer.ActiveAudioDevice, staleId))
                {
                    PodcastPlayer.SetAudioDevice("auto");
                }
            },
            ReregisterListeners: () => _ = AudioDeviceMonitor.Reregister()));

        // Evaluate Cinema's explicit output override separately when another source holds focus (#53).
        if (CinemaPlayer.State.IsPlaying
            && !string.IsNullOrWhiteSpace(CinemaPlayer.ActiveAudioDevice)
            && !string.Equals(CinemaPlayer.ActiveAudioDevice, "auto", StringComparison.OrdinalIgnoreCase)
            && !AudioDeviceMonitorService.DeviceIdsMatch(CinemaPlayer.ActiveAudioDevice, selectedDeviceUid))
        {
            bool? cinemaDeviceStillPresent = e.Kind == AudioDeviceChangeKind.DefaultChanged
                ? AudioDeviceMonitor.IsEndpointPresent(CinemaPlayer.ActiveAudioDevice)
                : null;
            var cinemaDecision = AudioDeviceMonitorService.EvaluateRouteChange(
                e,
                isAnyMediaPlaying: true,
                selectedDeviceUid: CinemaPlayer.ActiveAudioDevice,
                activeWebChannelPlaying: false,
                usingLibmpv: true,
                client: client,
                selectedDeviceStillPresent: cinemaDeviceStillPresent);
            AudioDeviceMonitorService.ExecuteRouteCommands(cinemaDecision, new RouteChangeActionHandlers(
                AutoPauseAll: () => CinemaPlayer.Pause(),
                ReloadMpvAo: () => { if (CinemaPlayer.State.IsLoaded) CinemaPlayer.ReloadAudioOutput(); },
                ClearStaleDeviceOverride: () =>
                {
                    string? staleId = e.Kind == AudioDeviceChangeKind.DefaultChanged
                        ? (cinemaDeviceStillPresent == false ? CinemaPlayer.ActiveAudioDevice : (e.PreviousDeviceId ?? e.DeviceId))
                        : e.DeviceId;
                    if (!string.Equals(CinemaPlayer.ActiveAudioDevice, "auto", StringComparison.OrdinalIgnoreCase)
                        && AudioDeviceMonitorService.DeviceIdsMatch(CinemaPlayer.ActiveAudioDevice, staleId))
                    {
                        CinemaPlayer.SetAudioDevice("auto");
                    }
                }));
        }
    }

    public void Dispose()
    {
        AudioDeviceMonitor.DeviceChanged -= OnAudioDeviceHotPlugChanged;
        AudioDeviceMonitor.Dispose();
        ScrubThumbnails.Dispose();
        ExternalPlugins.Dispose();
        CinemaPlayer.StateChanged -= OnCinemaStateChanged;
        CinemaPlayer.FileLoaded -= OnCinemaFileLoaded;
        CinemaPlayer.PlaybackError -= OnCinemaPlaybackError;
        CinemaPlayer.EndOfFileReached -= OnCinemaEof;
        CinemaPlayer.RenderTelemetryChanged -= OnCinemaRenderTelemetryChanged;
        PodcastPlayer.StateChanged -= OnPodcastStateChanged;
        PodcastPlayer.FileLoaded -= OnPodcastFileLoaded;
        PodcastPlayer.PlaybackError -= OnPodcastPlaybackError;
        PodcastPlayer.EndOfFileReached -= OnPodcastEof;
        Playback.PauseAll();
        CinemaPlayer.Dispose();
        PodcastPlayer.Dispose();
        Ratings.Dispose();
        Kernel.Dispose();
    }
}

using System.Collections.Concurrent;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;
using Microsoft.Web.WebView2.Core;
using Scena.Windows.Models;
using Scena.Windows.Services;
using Scena.Windows.ViewModels;

namespace Scena.Windows.Views;

public sealed record WebChannelNavArgs(ChannelInfo Channel, string? InitialUrl);

public sealed partial class WebChannelStagePage : Page, IStagePageActions
{
    private static readonly ConcurrentDictionary<string, Task<CoreWebView2Environment>> EnvCache = new(StringComparer.OrdinalIgnoreCase);
    private static WeakReference<WebChannelStagePage>? s_liveInstance;

    private sealed class WebViewHostHandle
    {
        public required WebView2 WebView { get; set; }
        public CoreWebView2Environment? Env { get; set; }
        public List<AuthPopupWindow> AuthPopups { get; } = [];
        public global::Windows.Foundation.TypedEventHandler<CoreWebView2, CoreWebView2NavigationStartingEventArgs>? NavigationStartingHandler { get; set; }
        public global::Windows.Foundation.TypedEventHandler<CoreWebView2, CoreWebView2NavigationStartingEventArgs>? FrameNavigationStartingHandler { get; set; }
        public global::Windows.Foundation.TypedEventHandler<CoreWebView2, CoreWebView2DownloadStartingEventArgs>? DownloadStartingHandler { get; set; }
        public global::Windows.Foundation.TypedEventHandler<CoreWebView2, CoreWebView2NavigationCompletedEventArgs>? NavigationCompletedHandler { get; set; }
        public global::Windows.Foundation.TypedEventHandler<CoreWebView2, CoreWebView2NewWindowRequestedEventArgs>? NewWindowRequestedHandler { get; set; }
        public global::Windows.Foundation.TypedEventHandler<CoreWebView2, CoreWebView2WebMessageReceivedEventArgs>? WebMessageReceivedHandler { get; set; }
        public global::Windows.Foundation.TypedEventHandler<CoreWebView2, CoreWebView2SourceChangedEventArgs>? SourceChangedHandler { get; set; }
        public global::Windows.Foundation.TypedEventHandler<CoreWebView2, object>? HistoryChangedHandler { get; set; }
        public global::Windows.Foundation.TypedEventHandler<CoreWebView2, CoreWebView2ProcessFailedEventArgs>? ProcessFailedHandler { get; set; }
        public global::Windows.Foundation.TypedEventHandler<CoreWebView2, object>? ContainsFullScreenElementChangedHandler { get; set; }
    }

    private readonly Dictionary<WebChannelSessionState, WebViewHostHandle> _hosts = new();
    private bool _suppressRegionSelection;
    private bool _isDisposed;
    private bool _resyncSubscribed;

    public WebChannelStageViewModel ViewModel { get; }
    public ChannelInfo? ActiveChannel => ViewModel.ActiveChannel;
    public bool CanGoBack =>
        ViewModel.ActiveSession is { Initialized: true, TornDown: false } s
        && TryGetHost(s, out var h)
        && h.WebView.CoreWebView2?.CanGoBack == true;
    public int PooledSessionCount => ViewModel.PooledSessionCount;

    public WebChannelStagePage()
    {
        ViewModel = new WebChannelStageViewModel(App.Services);
        InitializeComponent();
        s_liveInstance = new WeakReference<WebChannelStagePage>(this);
        LegacyProfileInfoBar.Title = LocalizedStrings.Get("webChannel_profileSharedDefault", "Shared SSO Profile");
        RuntimeInfoBar.Title = LocalizedStrings.Get("webChannel_webview2Required", "WebView2 Runtime Required");
        RecoveryInfoBar.Title = LocalizedStrings.Get("webChannel_pageFailedTitle", "Page Failed to Load");
        BlockedHostInfoBar.Title = LocalizedStrings.Get("webChannel_navHeldTitle", "Navigation Held by Channel Allowlist");
        AllowHostButton.Content = LocalizedStrings.Get("webChannel_allowHost", "Allow Host");
        OpenBlockedExternalButton.Content = LocalizedStrings.Get("webChannel_openInBrowser", "Open in Browser");
        RetryButton.Content = LocalizedStrings.Get("wall_tile_retry", "Retry");
        FindTextBox.PlaceholderText = LocalizedStrings.Get("webChannel_winWebchannelstagepageFindInPage", "Find in page…");
        ToolTipService.SetToolTip(BackButton, LocalizedStrings.Get("tray_backShortcut", "Back (Alt+Left)"));
        ToolTipService.SetToolTip(ForwardButton, LocalizedStrings.Get("tray_forwardShortcut", "Forward (Alt+Right)"));
        ToolTipService.SetToolTip(ReloadButton, LocalizedStrings.Get("tray_reloadShortcut", "Reload (F5)"));
        ToolTipService.SetToolTip(HomeButton, LocalizedStrings.Get("webChannel_home", "Home"));
        ToolTipService.SetToolTip(ZoomOutButton, LocalizedStrings.Get("menu_zoomOut", "Zoom Out"));
        ToolTipService.SetToolTip(ZoomInButton, LocalizedStrings.Get("menu_zoomIn", "Zoom In"));
        ToolTipService.SetToolTip(LightsDownToggle, LocalizedStrings.Get("webChannel_winWebchannelstagepageLightsDownBackdrop", "Lights-Down Backdrop"));
        ToolTipService.SetToolTip(CopyLinkButton, LocalizedStrings.Get("podcasts_winPodcastspageCopyLink", "Copy Link"));
        ToolTipService.SetToolTip(SendToWallButton, LocalizedStrings.Get("webChannel_sendToVideoWall", "Send to Wall"));
        ToolTipService.SetToolTip(SignOutButton, LocalizedStrings.Get("webChannel_signOut", "Sign Out / Clear Session"));
        ToolTipService.SetToolTip(OpenExternalButton, LocalizedStrings.Get("webChannel_openInBrowser", "Open in System Browser"));
        ToolTipService.SetToolTip(MoreOptionsButton, LocalizedStrings.Get("webChannel_more", "Channel Actions"));
        ToolTipService.SetToolTip(FindPrevButton, LocalizedStrings.Get("tray_previousTrack", "Previous match (Shift+Enter)"));
        ToolTipService.SetToolTip(FindNextButton, LocalizedStrings.Get("tray_nextTrack", "Next match (Enter)"));
        ToolTipService.SetToolTip(FindCloseButton, LocalizedStrings.Get("panel_close", "Close (Esc)"));

        LightsDownToggle.IsChecked = ViewModel.IsLightsDown;
        ApplyLightsDownVisual(ViewModel.IsLightsDown);
        Unloaded += WebChannelStagePage_Unloaded;
    }

    private bool TryGetHost(WebChannelSessionState session, out WebViewHostHandle host) =>
        _hosts.TryGetValue(session, out host!);

    public bool IsChannelMuted(string pluginId) => ViewModel.IsChannelMuted(pluginId);
    public bool IsChannelPlaying(string pluginId) => ViewModel.IsChannelPlaying(pluginId);
    public bool HasAnyAudiblePlayingChannel() => ViewModel.HasAnyAudiblePlayingChannel();
    public string? GetNowPlayingWebChannelId() => ViewModel.GetNowPlayingChannelId();
    public string? GetActiveUrlForChannel(string pluginId) => ViewModel.GetActiveUrlForChannel(pluginId);

    public void ToggleMuteChannel(string pluginId)
    {
        var (session, commands) = ViewModel.ToggleMuteChannelWithCommands(pluginId);
        if (session is null) return;
        if (commands.Count > 0)
        {
            ApplyAudioCommands(commands);
        }
        else
        {
            ApplyMuteToSession(session);
        }
        WindowHelper.MainWindow?.RefreshSidebarIndicators();
    }

    private void ApplyMuteToSession(WebChannelSessionState session)
    {
        if (!session.Initialized || session.TornDown || !TryGetHost(session, out var host)) return;
        try
        {
            if (host.WebView.CoreWebView2 is { } core)
            {
                bool isActive = ReferenceEquals(ViewModel.ActiveSession, session);
                var client = App.Services.Kernel.IsAvailable ? new AudioSessionCoreClient(App.Services.Kernel) : null;
                core.IsMuted = WebChannelAudioPolicy.ResolveEffectiveMute(
                    session.IsMuted,
                    isActive,
                    session.Channel,
                    App.Services.Preferences.Current.WebChannelBackgroundAudio,
                    client);
            }
        }
        catch { }
    }

    private void ApplyAudioCommands(IReadOnlyList<AudioSessionCommandDto> commands)
    {
        bool indicatorChanged = false;
        var client = App.Services.Kernel.IsAvailable ? new AudioSessionCoreClient(App.Services.Kernel) : null;
        bool allowVideoBg = App.Services.Preferences.Current.WebChannelBackgroundAudio;

        foreach (var cmd in commands)
        {
            string? channelId = cmd.ChannelId ?? WebChannelAudioSessionController.TryExtractChannelId(cmd.Source);
            if (string.IsNullOrWhiteSpace(channelId)
                || !ViewModel.TryGetSession(channelId, out var session)
                || session is null
                || session.TornDown)
            {
                continue;
            }

            switch (cmd.Type)
            {
                case "pauseSource":
                    if (session.IsPlaying) indicatorChanged = true;
                    PauseSessionMedia(session);
                    break;
                case "suspendWebMedia":
                    if (cmd.Suspended == true)
                    {
                        if (session.IsPlaying) indicatorChanged = true;
                        PauseSessionMedia(session);
                    }
                    else
                    {
                        ApplyMuteToSession(session);
                    }
                    break;
                case "enforceMute":
                    if (session.Initialized && TryGetHost(session, out var muteHost) && muteHost.WebView.CoreWebView2 is { } muteCore)
                    {
                        bool isActive = ReferenceEquals(ViewModel.ActiveSession, session);
                        bool requestedMuted = cmd.Muted ?? session.IsMuted;
                        bool effectiveMuted = requestedMuted
                            || WebChannelAudioPolicy.ResolveEffectiveMute(session.IsMuted, isActive, session.Channel, allowVideoBg, client);
                        try { muteCore.IsMuted = effectiveMuted; } catch { }
                    }
                    break;
                case "ensureNonZeroVolume":
                {
                    bool isActive = ReferenceEquals(ViewModel.ActiveSession, session);
                    if (!WebChannelAudioPolicy.ResolveEffectiveMute(session.IsMuted, isActive, session.Channel, allowVideoBg, client)
                        && session.Initialized
                        && TryGetHost(session, out var volHost)
                        && volHost.WebView.CoreWebView2 is { } volCore)
                    {
                        double fallback = cmd.FallbackVolume ?? 1.0;
                        try { _ = volCore.ExecuteScriptAsync(WebChannelAudioScripts.BuildEnsureNonZeroVolumeScript(fallback)); } catch { }
                    }
                    break;
                }
                case "resyncVolume":
                {
                    bool isActive = ReferenceEquals(ViewModel.ActiveSession, session);
                    if (!WebChannelAudioPolicy.ResolveEffectiveMute(session.IsMuted, isActive, session.Channel, allowVideoBg, client)
                        && session.Initialized
                        && TryGetHost(session, out var rsHost)
                        && rsHost.WebView.CoreWebView2 is { } rsCore)
                    {
                        try { _ = rsCore.ExecuteScriptAsync(WebChannelAudioScripts.ResyncVolumeScript); } catch { }
                    }
                    break;
                }
                case "resumeAudioContext":
                {
                    bool isActive = ReferenceEquals(ViewModel.ActiveSession, session);
                    if (!WebChannelAudioPolicy.ResolveEffectiveMute(session.IsMuted, isActive, session.Channel, allowVideoBg, client)
                        && session.Initialized
                        && TryGetHost(session, out var ctxHost)
                        && ctxHost.WebView.CoreWebView2 is { } ctxCore)
                    {
                        try { _ = ctxCore.ExecuteScriptAsync(WebChannelAudioScripts.ResumeAudioContextScript); } catch { }
                    }
                    break;
                }
            }
        }

        if (indicatorChanged)
        {
            WindowHelper.MainWindow?.RefreshSidebarIndicators();
        }
    }

    private void PauseSessionMedia(WebChannelSessionState session)
    {
        session.IsPlaying = false;
        if (!session.Initialized || session.TornDown || !TryGetHost(session, out var host)) return;
        try
        {
            if (host.WebView.CoreWebView2 is { } core)
            {
                core.IsMuted = true;
                _ = core.ExecuteScriptAsync(WebChannelAudioScripts.PauseAllMediaScript);
            }
        }
        catch { }
    }

    private void PauseAndMuteOtherSessions(string activePluginId)
    {
        bool changed = false;
        bool allowVideoBg = App.Services.Preferences.Current.WebChannelBackgroundAudio;
        var client = App.Services.Kernel.IsAvailable ? new AudioSessionCoreClient(App.Services.Kernel) : null;
        foreach (string key in ViewModel.GetKeysMostRecentFirst())
        {
            if (string.Equals(key, activePluginId, StringComparison.OrdinalIgnoreCase)) continue;
            if (!ViewModel.TryGetSession(key, out var other) || other is null || other.TornDown) continue;
            if (WebChannelAudioPolicy.ShouldPauseOnSwitch(other.Channel, allowVideoBg, client))
            {
                if (other.IsPlaying) changed = true;
                PauseSessionMedia(other);
            }
            else
            {
                ApplyMuteToSession(other);
            }
            ReleaseSessionFullscreen(other, requestScriptExit: true);
            if (TryGetHost(other, out var host))
            {
                host.WebView.Visibility = Visibility.Collapsed;
            }
        }
        if (changed) WindowHelper.MainWindow?.RefreshSidebarIndicators();
    }

    private void ClearSessionRatings(WebChannelSessionState session)
    {
        if (ViewModel.ClearSessionRatings(session))
        {
            DispatcherQueue.TryEnqueue(() =>
            {
                if (ViewModel.IsStageVisible && ReferenceEquals(ViewModel.ActiveSession, session))
                {
                    UpdateImdbBadgeUi(null);
                    WindowHelper.MainWindow?.SetContextualRatings(null);
                }
            });
        }
    }

    public void SetStageVisible(bool visible)
    {
        if (!visible)
        {
            ReleaseAllFullscreenSessions(requestScriptExit: true);
        }
        bool hadActive = ViewModel.SetStageVisible(visible, ApplyAudioCommands);
        Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
        if (hadActive)
        {
            WindowHelper.MainWindow?.SetContextualRatings(ViewModel.CurrentRatings);
            UpdateImdbBadgeUi(ViewModel.CurrentRatings);
        }
    }

    public void ActivateChannel(ChannelInfo channel, string? initialUrl) =>
        _ = ActivateChannelAsync(channel, initialUrl);

    public async Task ActivateChannelAsync(ChannelInfo channel, string? initialUrl)
    {
        if (_isDisposed) return;
        try
        {
            Visibility = Visibility.Visible;
            BlockedHostInfoBar.IsOpen = false;
            RecoveryInfoBar.IsOpen = false;
            RuntimeInfoBar.IsOpen = false;
            FindBar.Visibility = Visibility.Collapsed;

            await ViewModel.ActivateChannelAsync(
                channel,
                initialUrl,
                pauseOthers: PauseAndMuteOtherSessions,
                onReuseExisting: (existing, url) =>
                {
                    if (TryGetHost(existing, out var host))
                    {
                        host.WebView.Visibility = Visibility.Visible;
                    }
                    ApplyMuteToSession(existing);
                    SyncToolbarForSession(existing);
                    WindowHelper.MainWindow?.SetContextualRatings(existing.CurrentRatings);
                    UpdateImdbBadgeUi(existing.CurrentRatings);
                    if (!string.IsNullOrWhiteSpace(url)
                        && existing.Initialized
                        && TryGetHost(existing, out var existingHost)
                        && existingHost.WebView.CoreWebView2 is { } core
                        && !string.Equals(existing.LastObservedUrl, url, StringComparison.OrdinalIgnoreCase))
                    {
                        ClearSessionRatings(existing);
                        existing.LastRequestedUrl = url!;
                        ViewModel.AddressText = url!;
                        AddressTextBlock.Text = url!;
                        core.Navigate(url!);
                    }
                    UpdateNavButtons();
                },
                onRegisterNewHost: session =>
                {
                    var webView = CreateWebViewElement();
                    WebViewHost.Children.Add(webView);
                    _hosts[session] = new WebViewHostHandle { WebView = webView };
                },
                initializeHostAsync: async (session, homeUrl) =>
                {
                    SyncToolbarForSession(session);
                    WindowHelper.MainWindow?.SetContextualRatings(null);
                    UpdateImdbBadgeUi(null);
                    SyncLegacyProfileNoticeUi();
                    await InitializeSessionAsync(session, homeUrl);
                },
                disposeHost: DisposeSession,
                onAudioCommands: ApplyAudioCommands);

            if (ViewModel.IsRuntimeInfoOpen && !App.Services.ChannelsState.IsChannelEnabled(channel.PluginId))
            {
                ReleaseAllFullscreenSessions(requestScriptExit: true);
                RuntimeInfoBar.Message = ViewModel.RuntimeInfoMessage;
                RuntimeInfoBar.IsOpen = true;
                if (ViewModel.ActiveSession is { } active && TryGetHost(active, out var h))
                {
                    h.WebView.Visibility = Visibility.Collapsed;
                }
                RegionComboBox.Visibility = Visibility.Collapsed;
                SignOutButton.IsEnabled = false;
            }
        }
        catch (Exception ex)
        {
            ShowRuntimeMissing($"Failed to activate channel '{channel.Name}': {ex.Message}");
        }
    }

    private void SyncToolbarForSession(WebChannelSessionState session)
    {
        ViewModel.SyncToolbarState(session);
        IsolationBadgeTextBlock.Text = ViewModel.IsolationBadgeText;
        ConfigureRegionPicker(session.Channel, session.RegionId);
        AddressTextBlock.Text = ViewModel.AddressText;
        RegionComboBox.IsEnabled = session.Initialized;
        SignOutButton.IsEnabled = session.Initialized;
        UpdateNavButtons();
    }

    private static WebView2 CreateWebViewElement()
    {
        var wv = new WebView2
        {
            HorizontalAlignment = HorizontalAlignment.Stretch,
            VerticalAlignment = VerticalAlignment.Stretch,
        };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(wv, "ChannelWebView2");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(wv, "Web channel stage");
        return wv;
    }

    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        base.OnNavigatedTo(e);
        if (e.Parameter is WebChannelNavArgs navArgs)
        {
            _ = ActivateChannelAsync(navArgs.Channel, navArgs.InitialUrl);
        }
    }

    public void DisposeAllSessions()
    {
        if (_isDisposed) return;
        _isDisposed = true;
        if (_resyncSubscribed)
        {
            App.Services.WebAudioResyncRequested -= OnWebAudioResyncRequested;
            _resyncSubscribed = false;
        }
        App.Services.IsWebChannelPlayingProvider = null;
        App.Services.Playback.UnregisterSource(PlaybackSourceKind.WebChannel);
        foreach (var session in ViewModel.DrainAllSessions())
        {
            DisposeSession(session);
        }
        _hosts.Clear();
    }

    private void DisposeSession(WebChannelSessionState session)
    {
        if (session.TornDown) return;
        bool wasFullscreen = session.IsElementFullscreen;
        session.TornDown = true;
        session.IsPlaying = false;
        session.IsElementFullscreen = false;
        session.RatingState.Invalidate();
        session.CurrentRatings = null;
        string? staleScriptId = session.DarkThemeRegistration.TakeForDispose();
        if (!_hosts.Remove(session, out var host))
        {
            if (wasFullscreen)
            {
                WindowHelper.MainWindow?.ReleaseWebChannelFullscreen(session.PageInstanceId);
            }
            return;
        }

        foreach (var popup in host.AuthPopups.ToList()) popup.SafeClose();
        host.AuthPopups.Clear();

        try
        {
            if (session.Initialized && host.WebView.CoreWebView2 is { } core)
            {
                if (!string.IsNullOrEmpty(staleScriptId))
                {
                    try { core.RemoveScriptToExecuteOnDocumentCreated(staleScriptId); } catch { }
                }
                DetachHandlers(host, core);
                if (wasFullscreen)
                {
                    TryExecuteExitFullscreenScript(core);
                }
                try
                {
                    core.IsMuted = true;
                    _ = core.ExecuteScriptAsync(WebChannelAudioScripts.PauseAllMediaScript);
                }
                catch { }
                try { core.Stop(); } catch { }
            }
        }
        catch { }

        if (wasFullscreen)
        {
            WindowHelper.MainWindow?.ReleaseWebChannelFullscreen(session.PageInstanceId);
        }

        session.Initialized = false;
        host.Env = null;
        try { host.WebView.Close(); } catch { }
        try { WebViewHost.Children.Remove(host.WebView); } catch { }
    }

    public void EvictChannel(string pluginId)
    {
        if (_isDisposed || string.IsNullOrWhiteSpace(pluginId)) return;
        bool wasActive = string.Equals(ViewModel.ActiveChannel?.PluginId, pluginId, StringComparison.OrdinalIgnoreCase);
        if (ViewModel.RemoveSession(pluginId, out var removed) && removed is not null)
        {
            if (wasActive || ViewModel.ActiveSession is null)
            {
                WindowHelper.MainWindow?.SetContextualRatings(null);
                UpdateImdbBadgeUi(null);
            }
            DisposeSession(removed);
            WindowHelper.MainWindow?.RefreshSidebarIndicators();
        }
    }

    private CoreWebView2? FindLiveCoreForProfileDir(string normalizedProfileDir)
    {
        foreach (string key in ViewModel.GetKeysMostRecentFirst())
        {
            if (ViewModel.TryGetSession(key, out var s)
                && s is { Initialized: true, TornDown: false }
                && !string.IsNullOrWhiteSpace(s.ProfileDir)
                && string.Equals(NormalizePathKey(s.ProfileDir), normalizedProfileDir, StringComparison.OrdinalIgnoreCase)
                && TryGetHost(s, out var host)
                && host.WebView.CoreWebView2 is { } core)
            {
                return core;
            }
        }
        return null;
    }

    private async Task RunWithParentedProbeAsync(CoreWebView2Environment env, Func<CoreWebView2, Task> action)
    {
        var probe = new WebView2
        {
            Width = 1,
            Height = 1,
            Opacity = 0,
            IsHitTestVisible = false,
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Top,
        };
        WebViewHost.Children.Add(probe);
        try
        {
            await probe.EnsureCoreWebView2Async(env);
            if (probe.CoreWebView2 is { } core)
            {
                await action(core);
            }
        }
        finally
        {
            try { probe.Close(); } catch { }
            try { WebViewHost.Children.Remove(probe); } catch { }
        }
    }

    public static async Task<(bool Ok, string Message)> ResetSharedProfileAsync(AppPreferencesStore prefs)
    {
        string defaultDir = Path.Combine(prefs.WebChannelsRootPath, WebChannelPolicyService.SharedDefaultProfileFolder);
        string normalized = NormalizePathKey(defaultDir);

        const CoreWebView2BrowsingDataKinds clearKinds =
            CoreWebView2BrowsingDataKinds.AllDomStorage
            | CoreWebView2BrowsingDataKinds.Cookies
            | CoreWebView2BrowsingDataKinds.CacheStorage
            | CoreWebView2BrowsingDataKinds.DiskCache
            | CoreWebView2BrowsingDataKinds.IndexedDb
            | CoreWebView2BrowsingDataKinds.LocalStorage
            | CoreWebView2BrowsingDataKinds.ServiceWorkers;

        if (EnvCache.TryGetValue(normalized, out var envTask))
        {
            try
            {
                WebChannelStagePage? livePage = null;
                s_liveInstance?.TryGetTarget(out livePage);
                if (livePage is { _isDisposed: false })
                {
                    if (livePage.FindLiveCoreForProfileDir(normalized) is { } existingCore)
                    {
                        await existingCore.Profile.ClearBrowsingDataAsync(clearKinds);
                    }
                    else
                    {
                        var env = await envTask;
                        await livePage.RunWithParentedProbeAsync(env, async core =>
                            await core.Profile.ClearBrowsingDataAsync(clearKinds));
                    }
                    return (true, LocalizedStrings.Get(
                        "settings_resetSharedProfileDone",
                        "Shared profile reset. Default channels will ask to sign in again."));
                }
                return (false, "Could not clear live shared profile because the WebChannel host is unavailable. Restart Scena and retry.");
            }
            catch (Exception ex)
            {
                return (false, $"Failed to clear live shared profile: {ex.Message}");
            }
        }

        try
        {
            if (Directory.Exists(defaultDir)) Directory.Delete(defaultDir, recursive: true);
            return (true, LocalizedStrings.Get(
                "settings_resetSharedProfileDone",
                "Shared profile reset. Default channels will ask to sign in again."));
        }
        catch (Exception ex)
        {
            return (false, $"Could not reset shared profile folder: {ex.Message}. Close active web channels and retry.");
        }
    }

    private static string NormalizePathKey(string path) =>
        Path.GetFullPath(path).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar).ToLowerInvariant();

    private static Task<CoreWebView2Environment> GetOrCreateEnvironmentAsync(string userDataDir)
    {
        Directory.CreateDirectory(userDataDir);
        string key = NormalizePathKey(userDataDir);
        return EnvCache.GetOrAdd(key, _ =>
            CoreWebView2Environment.CreateWithOptionsAsync(
                browserExecutableFolder: null,
                userDataFolder: userDataDir,
                options: new CoreWebView2EnvironmentOptions()).AsTask());
    }

    private static void InvalidateCachedEnvironment(string? userDataDir)
    {
        if (!string.IsNullOrWhiteSpace(userDataDir)) EnvCache.TryRemove(NormalizePathKey(userDataDir), out _);
    }

    private static CoreWebView2PreferredColorScheme MapPreferredColorScheme(string? theme) =>
        theme?.Trim().ToLowerInvariant() switch
        {
            "light" => CoreWebView2PreferredColorScheme.Light,
            "system" => CoreWebView2PreferredColorScheme.Auto,
            _ => CoreWebView2PreferredColorScheme.Dark,
        };

    public void ApplyTheme(string theme)
    {
        var scheme = MapPreferredColorScheme(theme);
        bool isDark = MainWindow.ResolveEffectiveIsDark(theme);
        foreach (string key in ViewModel.GetKeysMostRecentFirst())
        {
            if (!ViewModel.TryGetSession(key, out var s) || s is null || !s.Initialized || s.TornDown || !TryGetHost(s, out var host)) continue;
            try
            {
                if (host.WebView.CoreWebView2 is { } core)
                {
                    if (core.Profile is { } profile) profile.PreferredColorScheme = scheme;
                    _ = ReconcileDarkThemeScriptAsync(s, core, isDark, updateLiveDocument: true);
                }
            }
            catch { }
            foreach (var popup in host.AuthPopups.ToList()) popup.ApplyColorScheme(scheme);
        }
    }

    private static async Task ReconcileDarkThemeScriptAsync(
        WebChannelSessionState session,
        CoreWebView2 core,
        bool isDark,
        bool updateLiveDocument)
    {
        var (gen, previousScriptId) = session.DarkThemeRegistration.BeginReconcile();
        if (!string.IsNullOrEmpty(previousScriptId))
        {
            try { core.RemoveScriptToExecuteOnDocumentCreated(previousScriptId); } catch { }
        }
        if (session.TornDown) return;

        var darkSpec = WebChannelDarkThemeHelper.LoadFromManifest(session.Channel);
        string? newScriptId = null;
        if (WebChannelDarkThemeHelper.BuildInjectionScript(darkSpec, isDark) is { } darkJs)
        {
            try
            {
                newScriptId = await core.AddScriptToExecuteOnDocumentCreatedAsync(darkJs);
            }
            catch
            {
                newScriptId = null;
            }
        }

        if (session.TornDown || !session.DarkThemeRegistration.TryCommit(gen, newScriptId))
        {
            if (!string.IsNullOrEmpty(newScriptId))
            {
                try { core.RemoveScriptToExecuteOnDocumentCreated(newScriptId); } catch { }
            }
            return;
        }

        if (updateLiveDocument && darkSpec is not null && !session.TornDown)
        {
            string schemeLiteral = isDark ? "dark" : "light";
            try
            {
                _ = core.ExecuteScriptAsync($"try{{if(document.documentElement)document.documentElement.style.colorScheme='{schemeLiteral}';const m=document.querySelector('meta[name=\"color-scheme\"]');if(m)m.content='{schemeLiteral}';}}catch(_){{}}");
            }
            catch { }
        }
    }

    private void SyncLegacyProfileNoticeUi()
    {
        if (ViewModel.UpdateLegacyProfileNotice())
        {
            LegacyProfileInfoBar.Message = ViewModel.LegacyProfileNoticeMessage;
            LegacyProfileInfoBar.IsOpen = true;
        }
        else
        {
            LegacyProfileInfoBar.IsOpen = false;
        }
    }

    private void LegacyProfileInfoBar_Closed(InfoBar sender, InfoBarClosedEventArgs args)
    {
        if (args.Reason == InfoBarCloseReason.CloseButton)
        {
            ViewModel.DismissLegacyProfileNotice();
        }
    }

    private void OnWebAudioResyncRequested(object? sender, EventArgs e)
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            if (_isDisposed) return;
            foreach (string key in ViewModel.GetKeysMostRecentFirst())
            {
                if (!ViewModel.TryGetSession(key, out var s) || s is null || s.TornDown || !s.Initialized) continue;
                ApplyMuteToSession(s);
                if (s.IsPlaying && !s.IsMuted && TryGetHost(s, out var host) && host.WebView.CoreWebView2 is { } core)
                {
                    try
                    {
                        _ = core.ExecuteScriptAsync(WebChannelAudioScripts.ResyncVolumeScript);
                        _ = core.ExecuteScriptAsync(WebChannelAudioScripts.ResumeAudioContextScript);
                    }
                    catch { }
                }
            }
        });
    }

    private void RegisterPlaybackSource()
    {
        App.Services.IsWebChannelPlayingProvider = HasAnyAudiblePlayingChannel;
        if (!_resyncSubscribed)
        {
            App.Services.WebAudioResyncRequested += OnWebAudioResyncRequested;
            _resyncSubscribed = true;
        }
        App.Services.Playback.RegisterSource(new PlaybackSourceRegistration(
            PlaybackSourceKind.WebChannel,
            pauseOrStop: () => DispatcherQueue.TryEnqueue(() =>
            {
                bool anyChanged = false;
                foreach (string key in ViewModel.GetKeysMostRecentFirst())
                {
                    if (!ViewModel.TryGetSession(key, out var s) || s is null || s.TornDown) continue;
                    if (s.IsPlaying) anyChanged = true;
                    PauseSessionMedia(s);
                    _ = ViewModel.NotifySourceStopped(s);
                }
                if (anyChanged) WindowHelper.MainWindow?.RefreshSidebarIndicators();
            }),
            play: () => DispatcherQueue.TryEnqueue(() =>
            {
                if (ViewModel.ActiveSession is { Initialized: true, TornDown: false } s
                    && TryGetHost(s, out var host)
                    && host.WebView.CoreWebView2 is { } core)
                {
                    ApplyMuteToSession(s);
                    _ = core.ExecuteScriptAsync("(() => { const els = window.__scenaCollectMediaElements ? window.__scenaCollectMediaElements(window) : Array.from(document.querySelectorAll('video,audio')); const target = els.find(el => el.readyState > 0) || els[0]; if (target) target.play().catch(()=>{}); })();");
                }
            }),
            togglePlayPause: () => DispatcherQueue.TryEnqueue(() =>
            {
                if (ViewModel.ActiveSession is { Initialized: true, TornDown: false } s
                    && TryGetHost(s, out var host)
                    && host.WebView.CoreWebView2 is { } core)
                {
                    ApplyMuteToSession(s);
                    _ = core.ExecuteScriptAsync("(() => { const els = window.__scenaCollectMediaElements ? window.__scenaCollectMediaElements(window) : Array.from(document.querySelectorAll('video,audio')); const playing = els.filter(el => !el.paused && !el.ended); if (playing.length) { playing.forEach(el => { try { el.pause(); } catch (_) {} }); } else { const t = els.find(el => el.readyState > 0) || els[0]; if (t) t.play().catch(()=>{}); } })();");
                }
            })));
    }

    private void ConfigureRegionPicker(ChannelInfo channel, string? activeRegionId)
    {
        _suppressRegionSelection = true;
        RegionComboBox.Items.Clear();
        if (channel.Descriptor.RegionPresets.Count > 0)
        {
            RegionComboBox.Visibility = Visibility.Visible;
            int selectedIdx = 0;
            for (int i = 0; i < channel.Descriptor.RegionPresets.Count; i++)
            {
                var preset = channel.Descriptor.RegionPresets[i];
                RegionComboBox.Items.Add(new ComboBoxItem { Content = preset.Label, Tag = preset.Id });
                if (string.Equals(preset.Id, activeRegionId, StringComparison.OrdinalIgnoreCase)) selectedIdx = i;
            }
            RegionComboBox.SelectedIndex = selectedIdx;
        }
        else
        {
            RegionComboBox.Visibility = Visibility.Collapsed;
        }
        _suppressRegionSelection = false;
    }

    private async Task InitializeSessionAsync(WebChannelSessionState session, string initialUrl)
    {
        if (!TryGetHost(session, out var host)) return;
        if (!App.Services.Kernel.IsAvailable)
        {
            ShowRuntimeMissing(App.Services.Kernel.UnavailableReason ?? "Native Rust core DLL unavailable.");
            return;
        }
        try
        {
            if (string.IsNullOrWhiteSpace(CoreWebView2Environment.GetAvailableBrowserVersionString()))
            {
                ShowRuntimeMissing("Microsoft Edge WebView2 Runtime is not installed on this machine.");
                return;
            }
        }
        catch (Exception ex)
        {
            ShowRuntimeMissing($"Microsoft Edge WebView2 Runtime is unavailable: {ex.Message}");
            return;
        }

        try
        {
            SetLoading(true);
            host.WebView.Visibility = Visibility.Visible;
            string userDataDir = ViewModel.PrepareSessionProfileDirectory(session);

            CoreWebView2Environment env;
            try { env = await GetOrCreateEnvironmentAsync(userDataDir); }
            catch { InvalidateCachedEnvironment(userDataDir); throw; }
            if (session.TornDown) return;
            host.Env = env;

            await host.WebView.EnsureCoreWebView2Async(env);
            if (session.TornDown) { try { host.WebView.Close(); } catch { } return; }
            var core = host.WebView.CoreWebView2;
#if DEBUG
            core.Settings.AreDevToolsEnabled = true;
#else
            core.Settings.AreDevToolsEnabled = false;
#endif
            core.Settings.AreHostObjectsAllowed = false;
            core.Settings.IsStatusBarEnabled = false;

            AttachHandlers(session, host, core);

            string effectiveTheme = WindowHelper.MainWindow?.ActiveTheme ?? App.Services.Preferences.Current.Theme;
            bool isDark = MainWindow.ResolveEffectiveIsDark(effectiveTheme);
            if (core.Profile is { } profile) profile.PreferredColorScheme = MapPreferredColorScheme(effectiveTheme);
            if (!string.IsNullOrWhiteSpace(session.Channel.Descriptor.UserAgent)) core.Settings.UserAgent = session.Channel.Descriptor.UserAgent;

            // Inject media bridge, WebChannelMediaIdentity observer, descriptor.darkTheme, and channel custom assets.
            await core.AddScriptToExecuteOnDocumentCreatedAsync(BuildMediaBridgeScript(session.Channel));
            await core.AddScriptToExecuteOnDocumentCreatedAsync(WebChannelMediaIdentityParser.BuildMediaIdentityScript());
            await ReconcileDarkThemeScriptAsync(session, core, isDark, updateLiveDocument: false);
            await InjectChannelCustomAssetsAsync(core, session.Channel);
            if (session.TornDown) { try { host.WebView.Close(); } catch { } return; }

            session.Initialized = true;
            ApplyMuteToSession(session);
            RegisterPlaybackSource();

            if (Uri.TryCreate(initialUrl, UriKind.Absolute, out var uri)) core.Navigate(uri.ToString());
        }
        catch (Exception ex)
        {
            ShowRuntimeMissing($"Failed to initialize WebView2 session: {ex.Message}");
        }
        finally
        {
            if (ReferenceEquals(ViewModel.ActiveSession, session))
            {
                RegionComboBox.IsEnabled = session.Initialized;
                SignOutButton.IsEnabled = session.Initialized;
                SetLoading(false);
            }
        }
    }

    private void SetLoading(bool loading)
    {
        ViewModel.IsLoading = loading;
        LoadingProgressBar.Visibility = loading ? Visibility.Visible : Visibility.Collapsed;
    }

    private void ShowRuntimeMissing(string message)
    {
        ViewModel.ShowRuntimeMissing(message);
        RuntimeInfoBar.Message = message;
        RuntimeInfoBar.IsOpen = true;
        if (ViewModel.ActiveSession is { } active && TryGetHost(active, out var host))
        {
            host.WebView.Visibility = Visibility.Collapsed;
        }
    }

    private void ShowRecoveryBanner(WebChannelSessionState session, string title, string message, bool requiresReinit)
    {
        if (!ViewModel.ShowRecoveryBanner(session, title, message, requiresReinit)) return;
        RecoveryInfoBar.Title = ViewModel.RecoveryInfoTitle;
        RecoveryInfoBar.Message = ViewModel.RecoveryInfoMessage;
        RecoveryInfoBar.IsOpen = true;
        SetLoading(false);
    }

    private void ShowBlockedNavigation(string url, NavigationDecisionResult decision)
    {
        ViewModel.ShowBlockedNavigation(url, decision);
        AllowHostButton.Visibility = ViewModel.ShowAllowHostButton ? Visibility.Visible : Visibility.Collapsed;
        OpenBlockedExternalButton.Visibility = ViewModel.ShowOpenBlockedExternalButton ? Visibility.Visible : Visibility.Collapsed;
        BlockedHostInfoBar.Message = ViewModel.BlockedHostMessage;
        BlockedHostInfoBar.IsOpen = true;
    }

    public void SignOutChannel(string pluginId)
    {
        _ = ClearChannelProfileAsync(pluginId);
    }

    private void SignOutButton_Click(object sender, RoutedEventArgs e)
    {
        if (ViewModel.ActiveSession is { } active)
        {
            _ = ClearChannelProfileAsync(active.Channel.PluginId);
        }
    }

    private async Task ClearChannelProfileAsync(string pluginId)
    {
        var channel = App.Services.Channels.Channels.FirstOrDefault(
            c => string.Equals(c.PluginId, pluginId, StringComparison.OrdinalIgnoreCase));
        if (channel is null) return;

        var dialogRoot = XamlRoot ?? WindowHelper.MainWindow?.Content?.XamlRoot;
        if (dialogRoot is null) return;

        try
        {
            var (isSecret, isIsolated) = ViewModel.GetChannelPrivacyFlags(channel);
            bool hasLivePooled = ViewModel.TryGetSession(channel.PluginId, out var initialPooled)
                && initialPooled is { Initialized: true, TornDown: false }
                && TryGetHost(initialPooled, out var initialHost)
                && initialHost.WebView.CoreWebView2 is not null;
            WebChannelProfileMode? liveMode = hasLivePooled ? initialPooled!.ProfileMode : null;
            bool isShared = WebChannelSignOutScope.ResolveIsShared(liveMode, isSecret, isIsolated);

            var dialog = new ContentDialog
            {
                Title = LocalizedStrings.Get("webChannel_signOutConfirmTitle", "Clear Session Data?"),
                Content = isShared
                    ? LocalizedStrings.Format("webChannel_signOutMessageFormat", "This removes cookies and site data only for {0}.", channel.Name)
                    : $"This clears all cookies and site data inside {channel.Name}'s isolated profile.",
                PrimaryButtonText = LocalizedStrings.Get("webChannel_signOutConfirmAction", "Clear Session"),
                CloseButtonText = LocalizedStrings.Get("panel_cancel", "Cancel"),
                DefaultButton = ContentDialogButton.Close,
                XamlRoot = dialogRoot,
            };
            if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;

            bool currentLiveExists = ViewModel.TryGetSession(channel.PluginId, out var pooled)
                && pooled is { Initialized: true, TornDown: false }
                && TryGetHost(pooled, out var pooledHost)
                && pooledHost.WebView.CoreWebView2 is not null;
            if (hasLivePooled)
            {
                if (!currentLiveExists || !ReferenceEquals(pooled, initialPooled))
                {
                    WindowHelper.MainWindow?.ShowNotice(LocalizedStrings.Get("webChannel_winWebchannelstagepageChannelSessionChangedPlease", "Channel session changed; please retry Sign Out."));
                    return;
                }
                var core = _hosts[pooled!].WebView.CoreWebView2!;
                await ClearCoreChannelDataAsync(core, channel, isShared);
                ClearSessionRatings(pooled!);
                if (ReferenceEquals(pooled, ViewModel.ActiveSession))
                {
                    core.Navigate(WebChannelStageViewModel.GetEffectiveHomeUrl(channel, pooled!.RegionId));
                }
                else if (ViewModel.RemoveSession(channel.PluginId, out var removed) && removed is not null)
                {
                    DisposeSession(removed);
                }
            }
            else if (currentLiveExists && pooled is not null)
            {
                bool liveIsShared = WebChannelSignOutScope.ResolveIsShared(pooled.ProfileMode, isSecret, isIsolated);
                if (liveIsShared != isShared)
                {
                    WindowHelper.MainWindow?.ShowNotice(LocalizedStrings.Get("webChannel_winWebchannelstagepageChannelProfileChangedPlease", "Channel profile changed; please retry Sign Out."));
                    return;
                }
                var core = _hosts[pooled].WebView.CoreWebView2!;
                await ClearCoreChannelDataAsync(core, channel, liveIsShared);
                ClearSessionRatings(pooled);
                if (ReferenceEquals(pooled, ViewModel.ActiveSession))
                {
                    core.Navigate(WebChannelStageViewModel.GetEffectiveHomeUrl(channel, pooled.RegionId));
                }
                else if (ViewModel.RemoveSession(channel.PluginId, out var removed) && removed is not null)
                {
                    DisposeSession(removed);
                }
            }
            else
            {
                string storeFolder = WebChannelPolicyService.ResolveProfileFolder(channel, isSecret, isIsolated);
                string userDataDir = Path.Combine(App.Services.Preferences.WebChannelsRootPath, storeFolder);
                string normalized = NormalizePathKey(userDataDir);

                if (!isShared && !EnvCache.ContainsKey(normalized))
                {
                    if (Directory.Exists(userDataDir)) Directory.Delete(userDataDir, recursive: true);
                }
                else if (Directory.Exists(userDataDir) || EnvCache.ContainsKey(normalized))
                {
                    if (FindLiveCoreForProfileDir(normalized) is { } existingCore)
                    {
                        await ClearCoreChannelDataAsync(existingCore, channel, isShared);
                    }
                    else
                    {
                        var env = await GetOrCreateEnvironmentAsync(userDataDir);
                        await RunWithParentedProbeAsync(env, core => ClearCoreChannelDataAsync(core, channel, isShared));
                    }
                }
                if (ViewModel.RemoveSession(channel.PluginId, out var uninit) && uninit is not null)
                {
                    DisposeSession(uninit);
                }
            }

            WindowHelper.MainWindow?.RefreshSidebarIndicators();
            WindowHelper.MainWindow?.ShowNotice(LocalizedStrings.Format("webChannel_clearedSessionFormat", "Cleared session data for {0}.", channel.Name));
        }
        catch (Exception ex)
        {
            if (ViewModel.ActiveSession is { } active)
            {
                ShowRecoveryBanner(active, "Clear Session Failed", ex.Message, false);
            }
            else
            {
                WindowHelper.MainWindow?.ShowNotice($"Clear Session Failed: {ex.Message}");
            }
        }
    }

    private static async Task ClearCoreChannelDataAsync(CoreWebView2 core, ChannelInfo channel, bool isShared)
    {
        if (!isShared)
        {
            await core.Profile.ClearBrowsingDataAsync(
                CoreWebView2BrowsingDataKinds.AllDomStorage
                | CoreWebView2BrowsingDataKinds.Cookies
                | CoreWebView2BrowsingDataKinds.CacheStorage
                | CoreWebView2BrowsingDataKinds.DiskCache
                | CoreWebView2BrowsingDataKinds.IndexedDb
                | CoreWebView2BrowsingDataKinds.LocalStorage
                | CoreWebView2BrowsingDataKinds.ServiceWorkers);
        }
        else
        {
            var cookies = await core.CookieManager.GetCookiesAsync(null);
            foreach (var c in cookies)
            {
                if (WebChannelPolicyService.BelongsToChannelDomains(c.Domain, channel))
                {
                    core.CookieManager.DeleteCookie(c);
                }
            }
        }
    }
}

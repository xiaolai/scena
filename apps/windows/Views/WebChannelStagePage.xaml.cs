using System.Collections.Concurrent;
using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Navigation;
using Microsoft.Web.WebView2.Core;
using Scena.Windows.Models;
using Scena.Windows.Services;
using Windows.ApplicationModel.DataTransfer;
using Windows.System;

namespace Scena.Windows.Views;

public sealed record WebChannelNavArgs(ChannelInfo Channel, string? InitialUrl);

public sealed partial class WebChannelStagePage : Page, IStagePageActions
{
    private static readonly ConcurrentDictionary<string, Task<CoreWebView2Environment>> EnvCache = new(StringComparer.OrdinalIgnoreCase);
    private static WeakReference<WebChannelStagePage>? s_liveInstance;

    private sealed class PooledSession
    {
        public required ChannelInfo Channel { get; init; }
        public required WebView2 WebView { get; set; }
        public CoreWebView2Environment? Env { get; set; }
        public string? ProfileDir { get; set; }
        public WebChannelProfileMode ProfileMode { get; set; } = WebChannelProfileMode.SharedDefault;
        public string? RegionId { get; set; }
        public string LastRequestedUrl { get; set; } = string.Empty;
        public string LastObservedUrl { get; set; } = string.Empty;
        public bool Initialized { get; set; }
        public bool TornDown { get; set; }
        public bool IsMuted { get; set; }
        public bool IsPlaying { get; set; }
        public bool NeedsReinitOnRetry { get; set; }
        public double ZoomFactor { get; set; } = 1.0;
        public long NavSequence;
        public ContextualRatingState? CurrentRatings { get; set; }
        public WebChannelSessionRatingState RatingState { get; } = new();
        public WebChannelDarkThemeRegistration DarkThemeRegistration { get; } = new();
        public string PageInstanceId { get; } = Guid.NewGuid().ToString("N")[..8];
        public List<AuthPopupWindow> AuthPopups { get; } = [];
        public global::Windows.Foundation.TypedEventHandler<CoreWebView2, CoreWebView2NavigationStartingEventArgs>? NavigationStartingHandler { get; set; }
        public global::Windows.Foundation.TypedEventHandler<CoreWebView2, CoreWebView2NavigationCompletedEventArgs>? NavigationCompletedHandler { get; set; }
        public global::Windows.Foundation.TypedEventHandler<CoreWebView2, CoreWebView2NewWindowRequestedEventArgs>? NewWindowRequestedHandler { get; set; }
        public global::Windows.Foundation.TypedEventHandler<CoreWebView2, CoreWebView2WebMessageReceivedEventArgs>? WebMessageReceivedHandler { get; set; }
        public global::Windows.Foundation.TypedEventHandler<CoreWebView2, CoreWebView2SourceChangedEventArgs>? SourceChangedHandler { get; set; }
        public global::Windows.Foundation.TypedEventHandler<CoreWebView2, object>? HistoryChangedHandler { get; set; }
        public global::Windows.Foundation.TypedEventHandler<CoreWebView2, CoreWebView2ProcessFailedEventArgs>? ProcessFailedHandler { get; set; }
    }

    private readonly WebChannelSessionPool<PooledSession> _pool = new(WebChannelSessionPool<PooledSession>.DefaultMaxSessions);
    private PooledSession? _activeSession;
    private string? _pendingBlockedUrl;
    private string? _pendingBlockedHost;
    private bool _suppressRegionSelection;
    private bool _isDisposed;
    private bool _isStageVisible;

    public ChannelInfo? ActiveChannel => _activeSession?.Channel;
    public bool CanGoBack => _activeSession is { Initialized: true, TornDown: false } s && s.WebView.CoreWebView2?.CanGoBack == true;
    public int PooledSessionCount => _pool.Count;

    public WebChannelStagePage()
    {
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

        LightsDownToggle.IsChecked = App.Services?.Preferences.Current.WebChannelLightsDown ?? true;
        ApplyLightsDownVisual(LightsDownToggle.IsChecked == true);
    }

    public bool IsChannelMuted(string pluginId) =>
        _pool.TryGet(pluginId, out var s) && s is { IsMuted: true };

    public bool IsChannelPlaying(string pluginId) =>
        _pool.TryGet(pluginId, out var s) && s is { IsPlaying: true };

    public string? GetActiveUrlForChannel(string pluginId) =>
        _pool.TryGet(pluginId, out var s) && s is not null
            ? (!string.IsNullOrWhiteSpace(s.LastObservedUrl) ? s.LastObservedUrl : s.LastRequestedUrl)
            : null;

    public void ToggleMuteChannel(string pluginId)
    {
        if (!_pool.TryGet(pluginId, out var session) || session is null) return;
        session.IsMuted = !session.IsMuted;
        ApplyMuteToSession(session);
        WindowHelper.MainWindow?.RefreshSidebarIndicators();
    }

    private void ApplyMuteToSession(PooledSession session)
    {
        if (!session.Initialized || session.TornDown) return;
        try
        {
            if (session.WebView.CoreWebView2 is { } core)
            {
                bool isActive = ReferenceEquals(_activeSession, session);
                core.IsMuted = WebChannelAudioPolicy.ResolveEffectiveMute(session.IsMuted, isActive);
            }
        }
        catch { }
    }

    private static void PauseSessionMedia(PooledSession session)
    {
        session.IsPlaying = false;
        if (!session.Initialized || session.TornDown) return;
        try
        {
            if (session.WebView.CoreWebView2 is { } core)
            {
                core.IsMuted = true;
                _ = core.ExecuteScriptAsync("document.querySelectorAll('video,audio').forEach(el => { try { el.pause(); } catch (_) {} });");
            }
        }
        catch { }
    }

    private void PauseAndMuteOtherSessions(string activePluginId)
    {
        bool changed = false;
        foreach (string key in _pool.GetKeysMostRecentFirst())
        {
            if (string.Equals(key, activePluginId, StringComparison.OrdinalIgnoreCase)) continue;
            if (!_pool.TryGet(key, out var other) || other is null || other.TornDown) continue;
            if (other.IsPlaying) changed = true;
            PauseSessionMedia(other);
            other.WebView.Visibility = Visibility.Collapsed;
        }
        if (changed) WindowHelper.MainWindow?.RefreshSidebarIndicators();
    }

    private void ClearSessionRatings(PooledSession session)
    {
        session.RatingState.Invalidate();
        session.CurrentRatings = null;
        if (_isStageVisible && ReferenceEquals(_activeSession, session))
        {
            DispatcherQueue.TryEnqueue(() =>
            {
                if (_isStageVisible && ReferenceEquals(_activeSession, session))
                {
                    UpdateImdbBadgeUi(null);
                    WindowHelper.MainWindow?.SetContextualRatings(null);
                }
            });
        }
    }

    public void SetStageVisible(bool visible)
    {
        _isStageVisible = visible;
        Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
        if (visible && _activeSession is { } s)
        {
            WindowHelper.MainWindow?.SetContextualRatings(s.CurrentRatings);
            UpdateImdbBadgeUi(s.CurrentRatings);
        }
    }

    public async void ActivateChannel(ChannelInfo channel, string? initialUrl)
    {
        if (_isDisposed) return;
        SetStageVisible(true);
        BlockedHostInfoBar.IsOpen = false;
        RecoveryInfoBar.IsOpen = false;
        RuntimeInfoBar.IsOpen = false;
        FindBar.Visibility = Visibility.Collapsed;

        if (!App.Services.ChannelsState.IsChannelEnabled(channel.PluginId))
        {
            ShowRuntimeMissing($"Channel '{channel.Name}' is disabled. Enable it in Settings → Channels to open it.");
            RegionComboBox.Visibility = Visibility.Collapsed;
            SignOutButton.IsEnabled = false;
            return;
        }

        PauseAndMuteOtherSessions(channel.PluginId);

        if (_pool.TryGet(channel.PluginId, out var existing) && existing is not null && !existing.TornDown)
        {
            _activeSession = existing;
            existing.WebView.Visibility = Visibility.Visible;
            ApplyMuteToSession(existing);
            SyncToolbarForSession(existing);
            WindowHelper.MainWindow?.SetContextualRatings(existing.CurrentRatings);
            UpdateImdbBadgeUi(existing.CurrentRatings);
            if (!string.IsNullOrWhiteSpace(initialUrl)
                && existing.Initialized
                && existing.WebView.CoreWebView2 is { } core
                && !string.Equals(existing.LastObservedUrl, initialUrl, StringComparison.OrdinalIgnoreCase))
            {
                ClearSessionRatings(existing);
                existing.LastRequestedUrl = initialUrl!;
                AddressTextBlock.Text = initialUrl!;
                core.Navigate(initialUrl!);
            }
            UpdateNavButtons();
            return;
        }

        var regionId = App.Services.Preferences.GetSelectedRegion(channel.PluginId, channel.Descriptor.DefaultRegionID);
        bool isSecret = App.Services.ChannelsState.IsChannelSecret(channel.PluginId);
        bool isIsolated = App.Services.Preferences.IsChannelIsolated(channel.PluginId);
        string homeUrl = !string.IsNullOrWhiteSpace(initialUrl) ? initialUrl! : GetEffectiveHomeUrl(channel, regionId);

        var webView = CreateWebViewElement();
        WebViewHost.Children.Add(webView);
        var session = new PooledSession
        {
            Channel = channel,
            WebView = webView,
            RegionId = regionId,
            ProfileMode = WebChannelPolicyService.ResolveProfileMode(isSecret, isIsolated),
            LastRequestedUrl = homeUrl,
            LastObservedUrl = homeUrl,
        };

        var evicted = _pool.Put(channel.PluginId, session);
        foreach (var (_, oldSession) in evicted)
        {
            DisposeSession(oldSession);
        }

        _activeSession = session;
        SyncToolbarForSession(session);
        WindowHelper.MainWindow?.SetContextualRatings(null);
        UpdateImdbBadgeUi(null);
        MaybeShowLegacyProfileNotice();
        await InitializeSessionAsync(session, homeUrl);
    }

    private void SyncToolbarForSession(PooledSession session)
    {
        bool isSecret = App.Services.ChannelsState.IsChannelSecret(session.Channel.PluginId);
        bool isIsolated = App.Services.Preferences.IsChannelIsolated(session.Channel.PluginId);
        IsolationBadgeTextBlock.Text = WebChannelPolicyService.FormatProfileBadge(session.Channel, isSecret, isIsolated);
        ConfigureRegionPicker(session.Channel, session.RegionId);
        AddressTextBlock.Text = !string.IsNullOrWhiteSpace(session.LastObservedUrl) ? session.LastObservedUrl : session.LastRequestedUrl;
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
            ActivateChannel(navArgs.Channel, navArgs.InitialUrl);
        }
    }

    public void DisposeAllSessions()
    {
        if (_isDisposed) return;
        _isDisposed = true;
        App.Services.Playback.UnregisterSource(PlaybackSourceKind.WebChannel);
        foreach (var session in _pool.DrainAll())
        {
            DisposeSession(session);
        }
        _activeSession = null;
    }

    private void DisposeSession(PooledSession session)
    {
        if (session.TornDown) return;
        session.TornDown = true;
        session.IsPlaying = false;
        session.RatingState.Invalidate();
        session.CurrentRatings = null;
        string? staleScriptId = session.DarkThemeRegistration.TakeForDispose();
        foreach (var popup in session.AuthPopups.ToList()) popup.SafeClose();
        session.AuthPopups.Clear();

        try
        {
            if (session.Initialized && session.WebView.CoreWebView2 is { } core)
            {
                if (!string.IsNullOrEmpty(staleScriptId))
                {
                    try { core.RemoveScriptToExecuteOnDocumentCreated(staleScriptId); } catch { }
                }
                DetachHandlers(session, core);
                try { _ = core.ExecuteScriptAsync("document.querySelectorAll('video,audio').forEach(el => { try { el.pause(); el.muted = true; } catch (_) {} });"); } catch { }
                try { core.Stop(); } catch { }
            }
        }
        catch { }

        session.Initialized = false;
        session.Env = null;
        try { session.WebView.Close(); } catch { }
        try { WebViewHost.Children.Remove(session.WebView); } catch { }
    }

    public void EvictChannel(string pluginId)
    {
        if (_isDisposed || string.IsNullOrWhiteSpace(pluginId)) return;
        if (_pool.Remove(pluginId, out var removed) && removed is not null)
        {
            if (ReferenceEquals(_activeSession, removed))
            {
                _activeSession = null;
                WindowHelper.MainWindow?.SetContextualRatings(null);
                UpdateImdbBadgeUi(null);
            }
            DisposeSession(removed);
            WindowHelper.MainWindow?.RefreshSidebarIndicators();
        }
    }

    private CoreWebView2? FindLiveCoreForProfileDir(string normalizedProfileDir)
    {
        foreach (string key in _pool.GetKeysMostRecentFirst())
        {
            if (_pool.TryGet(key, out var s)
                && s is { Initialized: true, TornDown: false }
                && !string.IsNullOrWhiteSpace(s.ProfileDir)
                && string.Equals(NormalizePathKey(s.ProfileDir), normalizedProfileDir, StringComparison.OrdinalIgnoreCase)
                && s.WebView.CoreWebView2 is { } core)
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
        foreach (string key in _pool.GetKeysMostRecentFirst())
        {
            if (!_pool.TryGet(key, out var s) || s is null || !s.Initialized || s.TornDown) continue;
            try
            {
                if (s.WebView.CoreWebView2 is { } core)
                {
                    if (core.Profile is { } profile) profile.PreferredColorScheme = scheme;
                    _ = ReconcileDarkThemeScriptAsync(s, core, isDark, updateLiveDocument: true);
                }
            }
            catch { }
            foreach (var popup in s.AuthPopups.ToList()) popup.ApplyColorScheme(scheme);
        }
    }

    private static async Task ReconcileDarkThemeScriptAsync(
        PooledSession session,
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

    private void ApplyLightsDownVisual(bool enabled)
    {
        ChannelRootGrid.Background = enabled
            ? (Brush)Application.Current.Resources["ScenaCinemaSurfaceBrush"]
            : new SolidColorBrush(Microsoft.UI.Colors.Transparent);
        WebStageHost.Padding = enabled ? new Thickness(0) : new Thickness(0);
    }

    private void LightsDownToggle_Click(object sender, RoutedEventArgs e)
    {
        bool enabled = LightsDownToggle.IsChecked == true;
        App.Services.Preferences.Update(p => p.WebChannelLightsDown = enabled);
        ApplyLightsDownVisual(enabled);
    }

    private void MaybeShowLegacyProfileNotice()
    {
        if (App.Services.Preferences.Current.LegacyProfileNoticeDismissed)
        {
            LegacyProfileInfoBar.IsOpen = false;
            return;
        }
        var isolatedSet = new HashSet<string>(App.Services.Preferences.Current.IsolatedProfilePluginIds, StringComparer.OrdinalIgnoreCase);
        if (WebChannelPolicyService.DetectLegacyPerChannelProfiles(
                App.Services.Preferences.WebChannelsRootPath,
                App.Services.Channels.Channels,
                isolatedSet))
        {
            LegacyProfileInfoBar.Message = LocalizedStrings.Get(
                "settings_legacyProfilesNotice",
                "Legacy per-channel profiles were detected. Default channels now share one SSO profile, so a one-time sign-in may be needed.");
            LegacyProfileInfoBar.IsOpen = true;
        }
    }

    private void LegacyProfileInfoBar_Closed(InfoBar sender, InfoBarClosedEventArgs args)
    {
        if (args.Reason == InfoBarCloseReason.CloseButton)
        {
            App.Services.Preferences.Update(p => p.LegacyProfileNoticeDismissed = true);
        }
    }

    private void RegisterPlaybackSource()
    {
        App.Services.Playback.RegisterSource(new PlaybackSourceRegistration(
            PlaybackSourceKind.WebChannel,
            pauseOrStop: () => DispatcherQueue.TryEnqueue(() =>
            {
                bool anyChanged = false;
                foreach (string key in _pool.GetKeysMostRecentFirst())
                {
                    if (!_pool.TryGet(key, out var s) || s is null || s.TornDown) continue;
                    if (s.IsPlaying) anyChanged = true;
                    s.IsPlaying = false;
                    if (s.Initialized && s.WebView.CoreWebView2 is { } core)
                    {
                        try { _ = core.ExecuteScriptAsync("document.querySelectorAll('video,audio').forEach(el => { try { el.pause(); } catch (_) {} });"); } catch { }
                    }
                }
                if (anyChanged) WindowHelper.MainWindow?.RefreshSidebarIndicators();
            }),
            play: () => DispatcherQueue.TryEnqueue(() =>
            {
                if (_activeSession is { Initialized: true, TornDown: false } s && s.WebView.CoreWebView2 is { } core)
                {
                    ApplyMuteToSession(s);
                    _ = core.ExecuteScriptAsync("(() => { const els = Array.from(document.querySelectorAll('video,audio')); const target = els.find(el => el.readyState > 0) || els[0]; if (target) target.play().catch(()=>{}); })();");
                }
            }),
            togglePlayPause: () => DispatcherQueue.TryEnqueue(() =>
            {
                if (_activeSession is { Initialized: true, TornDown: false } s && s.WebView.CoreWebView2 is { } core)
                {
                    ApplyMuteToSession(s);
                    _ = core.ExecuteScriptAsync("(() => { const els = Array.from(document.querySelectorAll('video,audio')); const playing = els.filter(el => !el.paused && !el.ended); if (playing.length) { playing.forEach(el => { try { el.pause(); } catch (_) {} }); } else { const t = els.find(el => el.readyState > 0) || els[0]; if (t) t.play().catch(()=>{}); } })();");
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

    private async Task InitializeSessionAsync(PooledSession session, string initialUrl)
    {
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
            session.WebView.Visibility = Visibility.Visible;
            bool isSecret = App.Services.ChannelsState.IsChannelSecret(session.Channel.PluginId);
            bool isIsolated = App.Services.Preferences.IsChannelIsolated(session.Channel.PluginId);
            session.ProfileMode = WebChannelPolicyService.ResolveProfileMode(isSecret, isIsolated);
            string storeFolder = WebChannelPolicyService.ResolveProfileFolder(session.Channel, isSecret, isIsolated);
            string userDataDir = Path.Combine(App.Services.Preferences.WebChannelsRootPath, storeFolder);
            session.ProfileDir = userDataDir;

            CoreWebView2Environment env;
            try { env = await GetOrCreateEnvironmentAsync(userDataDir); }
            catch { InvalidateCachedEnvironment(userDataDir); throw; }
            if (session.TornDown) return;
            session.Env = env;

            await session.WebView.EnsureCoreWebView2Async(env);
            if (session.TornDown) { try { session.WebView.Close(); } catch { } return; }
            var core = session.WebView.CoreWebView2;

            AttachHandlers(session, core);

            string effectiveTheme = WindowHelper.MainWindow?.ActiveTheme ?? App.Services.Preferences.Current.Theme;
            bool isDark = MainWindow.ResolveEffectiveIsDark(effectiveTheme);
            if (core.Profile is { } profile) profile.PreferredColorScheme = MapPreferredColorScheme(effectiveTheme);
            if (!string.IsNullOrWhiteSpace(session.Channel.Descriptor.UserAgent)) core.Settings.UserAgent = session.Channel.Descriptor.UserAgent;

            // Inject media bridge, WebChannelMediaIdentity observer, descriptor.darkTheme, and channel custom assets.
            await core.AddScriptToExecuteOnDocumentCreatedAsync(BuildMediaBridgeScript(session.Channel));
            await core.AddScriptToExecuteOnDocumentCreatedAsync(WebChannelMediaIdentityParser.BuildMediaIdentityScript());
            await ReconcileDarkThemeScriptAsync(session, core, isDark, updateLiveDocument: false);
            await InjectChannelCustomAssetsAsync(core, session.Channel);
            if (session.TornDown) { try { session.WebView.Close(); } catch { } return; }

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
            if (ReferenceEquals(_activeSession, session))
            {
                RegionComboBox.IsEnabled = session.Initialized;
                SignOutButton.IsEnabled = session.Initialized;
                SetLoading(false);
            }
        }
    }

    private void SetLoading(bool loading) =>
        LoadingProgressBar.Visibility = loading ? Visibility.Visible : Visibility.Collapsed;

    private void ShowRuntimeMissing(string message)
    {
        RuntimeInfoBar.Message = message;
        RuntimeInfoBar.IsOpen = true;
        if (_activeSession is not null) _activeSession.WebView.Visibility = Visibility.Collapsed;
    }

    private void ShowRecoveryBanner(PooledSession session, string title, string message, bool requiresReinit)
    {
        session.NeedsReinitOnRetry = requiresReinit;
        if (!ReferenceEquals(_activeSession, session)) return;
        RecoveryInfoBar.Title = title;
        RecoveryInfoBar.Message = message;
        RecoveryInfoBar.IsOpen = true;
        SetLoading(false);
    }

    private void AttachHandlers(PooledSession session, CoreWebView2 core)
    {
        DetachHandlers(session, core);
        session.NavigationStartingHandler = (_, a) => Core_NavigationStarting(session, a);
        session.NavigationCompletedHandler = (_, a) => Core_NavigationCompleted(session, core, a);
        session.NewWindowRequestedHandler = (_, a) => Core_NewWindowRequested(session, core, a);
        session.WebMessageReceivedHandler = (_, a) => Core_WebMessageReceived(session, a);
        session.SourceChangedHandler = (_, _) => Core_SourceChanged(session, core);
        session.HistoryChangedHandler = (_, _) => Core_HistoryChanged(session, core);
        session.ProcessFailedHandler = (_, a) => Core_ProcessFailed(session, a);

        core.NavigationStarting += session.NavigationStartingHandler;
        core.NavigationCompleted += session.NavigationCompletedHandler;
        core.NewWindowRequested += session.NewWindowRequestedHandler;
        core.WebMessageReceived += session.WebMessageReceivedHandler;
        core.SourceChanged += session.SourceChangedHandler;
        core.HistoryChanged += session.HistoryChangedHandler;
        core.ProcessFailed += session.ProcessFailedHandler;
    }

    private static void DetachHandlers(PooledSession session, CoreWebView2 core)
    {
        if (session.NavigationStartingHandler is { } navStart)
        {
            core.NavigationStarting -= navStart;
            session.NavigationStartingHandler = null;
        }
        if (session.NavigationCompletedHandler is { } navDone)
        {
            core.NavigationCompleted -= navDone;
            session.NavigationCompletedHandler = null;
        }
        if (session.NewWindowRequestedHandler is { } newWin)
        {
            core.NewWindowRequested -= newWin;
            session.NewWindowRequestedHandler = null;
        }
        if (session.WebMessageReceivedHandler is { } webMsg)
        {
            core.WebMessageReceived -= webMsg;
            session.WebMessageReceivedHandler = null;
        }
        if (session.SourceChangedHandler is { } srcChanged)
        {
            core.SourceChanged -= srcChanged;
            session.SourceChangedHandler = null;
        }
        if (session.HistoryChangedHandler is { } histChanged)
        {
            core.HistoryChanged -= histChanged;
            session.HistoryChangedHandler = null;
        }
        if (session.ProcessFailedHandler is { } procFailed)
        {
            core.ProcessFailed -= procFailed;
            session.ProcessFailedHandler = null;
        }
    }

    private void Core_ProcessFailed(PooledSession session, CoreWebView2ProcessFailedEventArgs args)
    {
        if (session.TornDown) return;
        bool browserDied = args.ProcessFailedKind == CoreWebView2ProcessFailedKind.BrowserProcessExited;
        if (browserDied) InvalidateCachedEnvironment(session.ProfileDir);
        string detail = args.ProcessFailedKind switch
        {
            CoreWebView2ProcessFailedKind.BrowserProcessExited => "The WebView2 browser process exited unexpectedly.",
            CoreWebView2ProcessFailedKind.RenderProcessExited => "This channel tab stopped unexpectedly.",
            CoreWebView2ProcessFailedKind.RenderProcessUnresponsive => "This channel tab stopped responding.",
            _ => $"WebView2 process issue ({args.ProcessFailedKind}).",
        };
        DispatcherQueue.TryEnqueue(() =>
        {
            if (!session.TornDown) ShowRecoveryBanner(session, "Channel Process Interrupted", detail, browserDied);
        });
    }

    private bool TryRouteCrossPlugin(PooledSession session, string url)
    {
        var target = WebChannelPolicyService.FindCrossPluginTarget(
            url, session.Channel.PluginId, App.Services.Channels.Channels,
            App.Services.ChannelsState.IsChannelEnabled, App.Services.ChannelsState.IsChannelSecret);
        if (target is null) return false;
        DispatcherQueue.TryEnqueue(() =>
        {
            WindowHelper.MainWindow?.OpenChannelByPluginIdOrUrl(target.PluginId, url);
            WindowHelper.MainWindow?.ShowNotice(LocalizedStrings.Format("webChannel_openedInFormat", "Opened in {0}", target.Name));
        });
        return true;
    }

    private void Core_NavigationStarting(PooledSession session, CoreWebView2NavigationStartingEventArgs args)
    {
        if (session.TornDown || !App.Services.Kernel.IsAvailable) { args.Cancel = true; return; }
        var extraHosts = App.Services.ChannelsState.GetExtraAllowedHosts(session.Channel.PluginId);
        var decision = App.Services.Kernel.DecideNavigation(
            args.Uri, session.Channel.Descriptor, session.RegionId,
            isMainFrame: true, allowCommonAuthHosts: true, extraAllowedHosts: extraHosts);
        if (!decision.IsAllowed)
        {
            if (!TryRouteCrossPlugin(session, args.Uri) && ReferenceEquals(_activeSession, session))
                ShowBlockedNavigation(args.Uri, decision);
            args.Cancel = true;
            return;
        }
        Interlocked.Increment(ref session.NavSequence);
        if (!string.Equals(args.Uri, session.LastObservedUrl, StringComparison.Ordinal))
        {
            ClearSessionRatings(session);
        }
        session.LastRequestedUrl = args.Uri;
        if (ReferenceEquals(_activeSession, session))
        {
            BlockedHostInfoBar.IsOpen = false;
            RecoveryInfoBar.IsOpen = false;
            SetLoading(true);
            AddressTextBlock.Text = args.Uri;
        }
    }

    private async void Core_NewWindowRequested(PooledSession session, CoreWebView2 sender, CoreWebView2NewWindowRequestedEventArgs args)
    {
        if (session.TornDown || !App.Services.Kernel.IsAvailable || session.Env is null) { args.Handled = true; return; }
        var extraHosts = App.Services.ChannelsState.GetExtraAllowedHosts(session.Channel.PluginId);
        var decision = string.Equals(args.Uri, "about:blank", StringComparison.OrdinalIgnoreCase)
            ? new NavigationDecisionResult { Decision = "allow" }
            : App.Services.Kernel.DecideNavigation(args.Uri, session.Channel.Descriptor, session.RegionId, true, true, extraHosts);
        if (!WebChannelPolicyService.CanOpenPopup(args.Uri, decision.IsAllowed))
        {
            args.Handled = true;
            if (!TryRouteCrossPlugin(session, args.Uri) && ReferenceEquals(_activeSession, session))
                ShowBlockedNavigation(args.Uri, decision);
            return;
        }
        using var deferral = args.GetDeferral();
        try
        {
            string effectiveTheme = WindowHelper.MainWindow?.ActiveTheme ?? App.Services.Preferences.Current.Theme;
            var popup = new AuthPopupWindow(
                session.Channel, session.Env, session.RegionId, MapPreferredColorScheme(effectiveTheme),
                sender.Settings.UserAgent,
                onBlocked: (u, d) => DispatcherQueue.TryEnqueue(() => { if (ReferenceEquals(_activeSession, session)) ShowBlockedNavigation(u, d); }),
                onCrossPluginRoute: u => TryRouteCrossPlugin(session, u),
                onClosed: p => session.AuthPopups.Remove(p));
            session.AuthPopups.Add(popup);
            var popupCore = await popup.InitializeAsync();
            if (session.TornDown || popupCore is null) { session.AuthPopups.Remove(popup); popup.SafeClose(); args.Handled = true; return; }
            popup.Activate();
            args.NewWindow = popupCore;
            args.Handled = true;
        }
        catch (Exception ex)
        {
            args.Handled = true;
            ShowRecoveryBanner(session, "Sign-In Window Failed", ex.Message, false);
        }
    }

    private static bool IsHttpsUrl(string? url) =>
        RatingsUrlHelper.ValidateHttpsUrl(url) is not null;

    private void ShowBlockedNavigation(string url, NavigationDecisionResult decision)
    {
        _pendingBlockedUrl = url;
        bool isHttpsExternal = decision.ShouldOpenExternally && IsHttpsUrl(url);
        _pendingBlockedHost = isHttpsExternal && Uri.TryCreate(url, UriKind.Absolute, out var uri) ? uri.Host : null;
        AllowHostButton.Visibility = isHttpsExternal && !string.IsNullOrEmpty(_pendingBlockedHost) ? Visibility.Visible : Visibility.Collapsed;
        OpenBlockedExternalButton.Visibility = isHttpsExternal ? Visibility.Visible : Visibility.Collapsed;
        BlockedHostInfoBar.Message = isHttpsExternal
            ? $"Host '{_pendingBlockedHost ?? url}' is outside {_activeSession?.Channel.Name}'s allowlist."
            : (decision.Reason ?? $"Blocked navigation to {url}");
        BlockedHostInfoBar.IsOpen = true;
    }

    private void Core_NavigationCompleted(PooledSession session, CoreWebView2 sender, CoreWebView2NavigationCompletedEventArgs args)
    {
        if (session.TornDown) return;
        session.LastObservedUrl = sender.Source ?? string.Empty;
        if (ReferenceEquals(_activeSession, session))
        {
            SetLoading(false);
            AddressTextBlock.Text = session.LastObservedUrl;
            UpdateNavButtons();
        }
        if (args.IsSuccess)
        {
            if (ReferenceEquals(_activeSession, session)) RecoveryInfoBar.IsOpen = false;
            if (Math.Abs(session.ZoomFactor - 1.0) > 0.01)
            {
                _ = sender.ExecuteScriptAsync($"document.documentElement.style.zoom='{session.ZoomFactor.ToString("0.00", System.Globalization.CultureInfo.InvariantCulture)}';");
            }
            _ = sender.ExecuteScriptAsync("window.__scenaMedia && window.__scenaMedia.report();");
            _ = sender.ExecuteScriptAsync("window.__scenaReportIdentity && window.__scenaReportIdentity();");
            return;
        }
        if (args.WebErrorStatus == CoreWebView2WebErrorStatus.OperationCanceled) return;
        ShowRecoveryBanner(session, LocalizedStrings.Get("webChannel_pageFailedTitle", "Page Failed to Load"),
            $"Could not load {session.Channel.Name} ({args.WebErrorStatus}).", requiresReinit: false);
    }

    private void Core_SourceChanged(PooledSession session, CoreWebView2 sender)
    {
        if (session.TornDown) return;
        string current = sender.Source ?? string.Empty;
        if (!string.Equals(current, session.LastObservedUrl, StringComparison.Ordinal))
        {
            session.LastObservedUrl = current;
            ClearSessionRatings(session);
            if (ReferenceEquals(_activeSession, session)) AddressTextBlock.Text = current;
            Interlocked.Increment(ref session.NavSequence);
            _ = sender.ExecuteScriptAsync("window.__scenaMedia && window.__scenaMedia.report();");
            _ = sender.ExecuteScriptAsync("window.__scenaReportIdentity && window.__scenaReportIdentity();");
        }
        if (ReferenceEquals(_activeSession, session)) UpdateNavButtons();
    }

    private void Core_HistoryChanged(PooledSession session, CoreWebView2 sender) => Core_SourceChanged(session, sender);

    private static bool OriginsMatch(Uri a, Uri b) =>
        string.Equals(a.Scheme, b.Scheme, StringComparison.OrdinalIgnoreCase)
        && string.Equals(a.Host, b.Host, StringComparison.OrdinalIgnoreCase)
        && a.Port == b.Port;

    private void Core_WebMessageReceived(PooledSession session, CoreWebView2WebMessageReceivedEventArgs args)
    {
        if (session.TornDown || !App.Services.Kernel.IsAvailable) return;
        try
        {
            if (!Uri.TryCreate(args.Source, UriKind.Absolute, out var sourceUri)
                || !string.Equals(sourceUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)) return;

            var extraHosts = App.Services.ChannelsState.GetExtraAllowedHosts(session.Channel.PluginId);
            if (!App.Services.Kernel.DecideNavigation(sourceUri.ToString(), session.Channel.Descriptor, session.RegionId, true, true, extraHosts).IsAllowed)
                return;

            string raw = args.TryGetWebMessageAsString();
            using var doc = JsonDocument.Parse(raw);
            var root = doc.RootElement;

            if (root.TryGetProperty("type", out var typeProp) && typeProp.GetString() == "mediaIdentity")
            {
                var identity = WebChannelMediaIdentityParser.Parse(raw, session.Channel, sourceUri.ToString());
                if (identity is not null)
                {
                    _ = ResolveIdentityRatingsAsync(session, identity);
                }
                else
                {
                    ClearSessionRatings(session);
                }
                return;
            }

            string reportedUrl = root.TryGetProperty("url", out var u) ? u.GetString() ?? string.Empty : string.Empty;
            string pageTitle = root.TryGetProperty("pageTitle", out var t) ? t.GetString() ?? string.Empty : string.Empty;
            string? subtitle = root.TryGetProperty("subtitle", out var s) ? s.GetString() : null;
            string? ogImage = root.TryGetProperty("ogImageURL", out var og) ? og.GetString() : null;
            string? strategy = root.TryGetProperty("artworkStrategy", out var st) ? st.GetString() : null;
            if (!Uri.TryCreate(reportedUrl, UriKind.Absolute, out var reportedUri) || !OriginsMatch(sourceUri, reportedUri)) return;

            string url = reportedUri.ToString();
            var parsed = App.Services.Kernel.ParseWatchURL(url, pageTitle, ogImage, session.Channel.Descriptor, subtitle, strategy);
            bool isPlayingTrue = root.TryGetProperty("isPlaying", out var ip) && ip.ValueKind == JsonValueKind.True;
            bool isPlayingFalse = root.TryGetProperty("isPlaying", out var ipf) && ipf.ValueKind == JsonValueKind.False;

            bool isActiveSession = WebChannelAudioPolicy.ShouldAllowPlaybackReport(
                _activeSession?.Channel.PluginId,
                session.Channel.PluginId);
            if (isPlayingTrue && !isActiveSession)
            {
                PauseSessionMedia(session);
                DispatcherQueue.TryEnqueue(() => WindowHelper.MainWindow?.RefreshSidebarIndicators());
                return;
            }

            if (session.IsPlaying != isPlayingTrue && (isPlayingTrue || isPlayingFalse))
            {
                session.IsPlaying = isPlayingTrue;
                DispatcherQueue.TryEnqueue(() => WindowHelper.MainWindow?.RefreshSidebarIndicators());
            }

            ResolvedCoverResult? cover = (parsed is not null || isPlayingTrue)
                ? App.Services.Kernel.ResolveCover(session.Channel.Descriptor, url, session.Channel.Descriptor.RecentlyEnjoyed?.RefererPolicy ?? "none", session.RegionId)
                : null;
            string? chosenArtwork = cover?.TemplateCoverURL ?? parsed?.ArtworkURL ?? (parsed is null && IsHttpsUrl(ogImage) ? ogImage : null);

            if (isPlayingTrue && isActiveSession)
            {
                App.Services.Playback.ActivateSource(
                    PlaybackSourceKind.WebChannel,
                    parsed?.Title ?? (string.IsNullOrWhiteSpace(pageTitle) ? session.Channel.Name : pageTitle),
                    session.Channel.Name,
                    chosenArtwork,
                    isPlaying: true);
            }
            else if (isPlayingFalse && isActiveSession)
            {
                App.Services.Playback.ReportPaused(PlaybackSourceKind.WebChannel);
            }

            if (parsed is null || cover is null) return;
            string? chosenProv = cover.TemplateCoverURL is not null ? "url_template" : strategy;
            if (session.Channel.DrmProtected || !cover.AllowsWebViewSnapshot)
            {
                if (chosenProv is not ("url_template" or "json_ld" or "og_image" or "media_session" or "official_poster") || !IsHttpsUrl(chosenArtwork))
                {
                    chosenArtwork = null;
                    chosenProv = null;
                }
            }
            string navKey = root.TryGetProperty("navKey", out var nk) && nk.GetString() is { Length: > 0 } jsNav
                ? $"{session.PageInstanceId}:nav-{Interlocked.Read(ref session.NavSequence)}-{jsNav}"
                : $"{session.PageInstanceId}:nav-{Interlocked.Read(ref session.NavSequence)}";
            App.Services.WatchHistory.RecordWebChannelVisit(session.Channel, parsed, chosenArtwork, chosenProv, navKey);
        }
        catch { }
    }

    private async Task ResolveIdentityRatingsAsync(PooledSession session, WebChannelMediaIdentity identity)
    {
        var (gen, cts) = session.RatingState.BeginLookup();
        try
        {
            var resolved = await App.Services.Ratings.ResolveMediaRatingsAsync(
                title: identity.Title,
                year: identity.Year,
                kind: identity.Kind,
                knownImdbId: identity.ImdbId,
                knownDoubanId: identity.DoubanId,
                originalTitle: identity.OriginalTitle,
                domProviders: identity.WatchProviders,
                ct: cts.Token);
            if (session.TornDown || !session.RatingState.CanCommit(gen, cts)) return;
            session.CurrentRatings = resolved;
            DispatcherQueue.TryEnqueue(() =>
            {
                if (!session.TornDown && session.RatingState.CanCommit(gen, cts)
                    && _isStageVisible && ReferenceEquals(_activeSession, session))
                {
                    UpdateImdbBadgeUi(resolved);
                    WindowHelper.MainWindow?.SetContextualRatings(resolved);
                }
            });
        }
        catch { }
    }

    private void UpdateImdbBadgeUi(ContextualRatingState? state)
    {
        if (state is { HasImdb: true })
        {
            ImdbOverlayText.Text = state.ImdbPillLabel;
            ToolTipService.SetToolTip(ImdbOverlayBadge, state.ImdbTooltip);
            ImdbOverlayBadge.Visibility = Visibility.Visible;
        }
        else
        {
            ImdbOverlayBadge.Visibility = Visibility.Collapsed;
        }
    }

    private void ImdbOverlayBadge_Click(object sender, RoutedEventArgs e)
    {
        if (_activeSession?.CurrentRatings is { } state)
        {
            WindowHelper.MainWindow?.OpenChannelByPluginIdOrUrl("com.scenaplayer.plugin.imdb", state.ImdbTargetUrl);
        }
    }

    private void ChannelMenuFlyout_Opening(object sender, object e)
    {
        if (_activeSession?.Channel is not { } ch) return;
        bool pinned = App.Services.ChannelsState.IsChannelPinned(ch.PluginId);
        bool secret = App.Services.ChannelsState.IsChannelSecret(ch.PluginId);
        MenuPinItem.Text = pinned ? LocalizedStrings.Get("webChannel_unpin", "Unpin from Sidebar") : LocalizedStrings.Get("webChannel_pin", "Pin to Sidebar");
        MenuSecretItem.Text = secret ? LocalizedStrings.Get("settings_secretHide", "Remove Secret Mark") : LocalizedStrings.Get("settings_secretChannel", "Mark as Secret");
        MenuCopyLinkItem.Text = LocalizedStrings.Get("podcasts_winPodcastspageCopyLink", "Copy Link");
        MenuSendToWallItem.Text = LocalizedStrings.Get("webChannel_sendToVideoWall", "Send to Wall");
        MenuZoomResetItem.Text = LocalizedStrings.Get("webChannel_winWebchannelstagepageResetZoom100", "Reset Zoom (100%)");
        MenuClearSessionItem.Text = LocalizedStrings.Get("webChannel_signOutConfirmAction", "Clear Session Data…");
        MenuOpenExternalItem.Text = LocalizedStrings.Get("webChannel_openInBrowser", "Open in Browser");
    }

    private void MenuPinItem_Click(object sender, RoutedEventArgs e)
    {
        if (_activeSession?.Channel is not { } ch) return;
        App.Services.ChannelsState.SetChannelPinned(ch.PluginId, !App.Services.ChannelsState.IsChannelPinned(ch.PluginId));
        WindowHelper.MainWindow?.OnCatalogChanged();
    }

    private void MenuSecretItem_Click(object sender, RoutedEventArgs e)
    {
        if (_activeSession?.Channel is not { } ch) return;
        bool next = !App.Services.ChannelsState.IsChannelSecret(ch.PluginId);
        App.Services.ChannelsState.SetChannelSecret(ch.PluginId, next);
        IsolationBadgeTextBlock.Text = WebChannelPolicyService.FormatProfileBadge(ch, next, App.Services.Preferences.IsChannelIsolated(ch.PluginId));
        WindowHelper.MainWindow?.OnCatalogChanged();
    }

    private void CopyLinkButton_Click(object sender, RoutedEventArgs e)
    {
        string? url = _activeSession?.WebView.CoreWebView2?.Source ?? AddressTextBlock.Text;
        if (string.IsNullOrWhiteSpace(url)) return;
        var pkg = new DataPackage();
        pkg.SetText(url);
        Clipboard.SetContent(pkg);
        WindowHelper.MainWindow?.ShowNotice(LocalizedStrings.Get("webChannel_winWebchannelstagepageCopiedLinkToClipboard", "Copied link to clipboard."));
    }

    private void SendToWallButton_Click(object sender, RoutedEventArgs e)
    {
        if (_activeSession is null) return;
        string url = _activeSession.WebView.CoreWebView2?.Source ?? _activeSession.LastObservedUrl;
        if (string.IsNullOrWhiteSpace(url)) return;
        if (App.Services.VideoWall.AddTile(_activeSession.Channel.Name, url, "web") is not null)
        {
            WindowHelper.MainWindow?.ShowNotice(LocalizedStrings.Format("window_winMainwindowSent0ToVideo", "Sent {0} to Wall.", _activeSession.Channel.Name));
        }
    }

    private void ZoomInButton_Click(object sender, RoutedEventArgs e) => AdjustZoom(0.1);
    private void ZoomOutButton_Click(object sender, RoutedEventArgs e) => AdjustZoom(-0.1);
    private void ZoomResetButton_Click(object sender, RoutedEventArgs e)
    {
        if (_activeSession is null) return;
        _activeSession.ZoomFactor = 1.0;
        ApplyZoomToSession(_activeSession);
    }

    private void AdjustZoom(double delta)
    {
        if (_activeSession is null) return;
        _activeSession.ZoomFactor = Math.Clamp(_activeSession.ZoomFactor + delta, 0.5, 2.5);
        ApplyZoomToSession(_activeSession);
    }

    private static void ApplyZoomToSession(PooledSession session)
    {
        if (!session.Initialized || session.TornDown || session.WebView.CoreWebView2 is not { } core) return;
        try
        {
            string factor = session.ZoomFactor.ToString("0.00", System.Globalization.CultureInfo.InvariantCulture);
            _ = core.ExecuteScriptAsync($"document.documentElement.style.zoom='{factor}';");
        }
        catch { }
    }

    // Floating Ctrl+F Find-in-Page
    private void FindTextBox_TextChanged(object sender, TextChangedEventArgs e) => ExecuteFind(backwards: false);

    private void FindTextBox_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter)
        {
            bool shift = Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Shift)
                .HasFlag(global::Windows.UI.Core.CoreVirtualKeyStates.Down);
            ExecuteFind(backwards: shift);
            e.Handled = true;
        }
        else if (e.Key == VirtualKey.Escape)
        {
            FindBar.Visibility = Visibility.Collapsed;
            e.Handled = true;
        }
    }

    private void FindPrevButton_Click(object sender, RoutedEventArgs e) => ExecuteFind(backwards: true);
    private void FindNextButton_Click(object sender, RoutedEventArgs e) => ExecuteFind(backwards: false);
    private void FindCloseButton_Click(object sender, RoutedEventArgs e) => FindBar.Visibility = Visibility.Collapsed;

    private void ExecuteFind(bool backwards)
    {
        if (_activeSession is not { Initialized: true, TornDown: false } s || s.WebView.CoreWebView2 is not { } core) return;
        string q = FindTextBox.Text;
        if (string.IsNullOrEmpty(q)) return;
        string encoded = JsonSerializer.Serialize(q);
        _ = core.ExecuteScriptAsync($"window.find({encoded}, false, {(backwards ? "true" : "false")}, true, false, false, false);");
    }

    private static async Task InjectChannelCustomAssetsAsync(CoreWebView2 core, ChannelInfo channel)
    {
        if (string.IsNullOrWhiteSpace(channel.ManifestPath)) return;
        string? manifestDir = Path.GetDirectoryName(channel.ManifestPath);
        if (string.IsNullOrEmpty(manifestDir)) return;
        string fullRoot = Path.GetFullPath(manifestDir).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar) + Path.DirectorySeparatorChar;

        static string? ResolveContained(string rootWithSep, string? relativePath)
        {
            if (string.IsNullOrWhiteSpace(relativePath) || Path.IsPathRooted(relativePath)) return null;
            try
            {
                string candidate = Path.GetFullPath(Path.Combine(rootWithSep, relativePath));
                if (!candidate.StartsWith(rootWithSep, StringComparison.OrdinalIgnoreCase) || !File.Exists(candidate)) return null;
                var info = new FileInfo(candidate);
                return (info.Attributes & FileAttributes.ReparsePoint) != 0 ? null : candidate;
            }
            catch { return null; }
        }

        if (ResolveContained(fullRoot, channel.Descriptor.CustomCSSPath) is { } cssFile)
        {
            try
            {
                string encodedCss = JsonSerializer.Serialize(await File.ReadAllTextAsync(cssFile));
                await core.AddScriptToExecuteOnDocumentCreatedAsync(
                    $"(() => {{ const s = document.createElement('style'); s.textContent = {encodedCss}; (document.head || document.documentElement).appendChild(s); }})();");
            }
            catch { }
        }
        if (ResolveContained(fullRoot, channel.Descriptor.UserScriptPath) is { } jsFile)
        {
            try { await core.AddScriptToExecuteOnDocumentCreatedAsync(await File.ReadAllTextAsync(jsFile)); } catch { }
        }
    }

    private static string BuildMediaBridgeScript(ChannelInfo channel)
    {
        var selectors = channel.Descriptor.RecentlyEnjoyed?.DomSelectors ?? new WebChannelDOMSelectors();
        string titleSelectors = JsonSerializer.Serialize(selectors.Title);
        string subtitleSelectors = JsonSerializer.Serialize(selectors.Subtitle);
        string coverSelectors = JsonSerializer.Serialize(selectors.CoverImage);

        return $$"""
            (() => {
              if (window.__scenaMedia) return;
              const titleSel = {{titleSelectors}};
              const subSel = {{subtitleSelectors}};
              const imgSel = {{coverSelectors}};
              function firstText(list) {
                for (const s of list) { try { const el = document.querySelector(s); if (el && el.textContent && el.textContent.trim()) return el.textContent.trim(); } catch (_) {} }
                return null;
              }
              function firstImg(list) {
                for (const s of list) { try { const el = document.querySelector(s); if (el && el.src && el.src.startsWith('https://')) return el.src; } catch (_) {} }
                return null;
              }
              function jsonLdImage() {
                for (const sc of document.querySelectorAll('script[type="application/ld+json"]')) {
                  try {
                    const data = JSON.parse(sc.textContent || '{}');
                    const img = data.image || (data['@graph'] && data['@graph'][0] && data['@graph'][0].image);
                    if (typeof img === 'string' && img.startsWith('https://')) return img;
                    if (img && typeof img.url === 'string' && img.url.startsWith('https://')) return img.url;
                  } catch (_) {}
                }
                return null;
              }
              function isElementAudible(el) {
                try { return !el.paused && !el.ended && !el.muted && (typeof el.volume !== 'number' || el.volume > 0); } catch (_) { return false; }
              }
              let spaSeq = 0;
              window.__scenaMedia = {
                report() {
                  try {
                    const ms = navigator.mediaSession && navigator.mediaSession.metadata;
                    const msArt = ms && ms.artwork && ms.artwork.length ? ms.artwork[ms.artwork.length - 1].src : null;
                    const og = document.querySelector('meta[property="og:image"]');
                    const ogUrl = og && og.content && og.content.startsWith('https://') ? og.content : null;
                    const ldUrl = jsonLdImage();
                    const domImg = firstImg(imgSel);
                    const art = (msArt && msArt.startsWith('https://') ? msArt : null) || ldUrl || ogUrl || domImg;
                    const strat = (msArt && msArt.startsWith('https://')) ? 'media_session' : (ldUrl ? 'json_ld' : (ogUrl ? 'og_image' : (domImg ? 'dom_selector' : null)));
                    const mediaEls = Array.from(document.querySelectorAll('video,audio'));
                    const audiblePlaying = mediaEls.some(isElementAudible);
                    if (window.chrome && window.chrome.webview) {
                      window.chrome.webview.postMessage(JSON.stringify({
                        url: location.href, navKey: 's' + spaSeq,
                        pageTitle: firstText(titleSel) || (ms && ms.title) || document.title || '',
                        subtitle: firstText(subSel) || (ms && ms.artist) || null,
                        ogImageURL: art, artworkStrategy: strat, isPlaying: audiblePlaying
                      }));
                    }
                  } catch (_) {}
                }
              };
              window.addEventListener('load', () => window.__scenaMedia.report());
              window.addEventListener('play', () => window.__scenaMedia.report(), true);
              window.addEventListener('pause', () => window.__scenaMedia.report(), true);
              window.addEventListener('ended', () => window.__scenaMedia.report(), true);
              window.addEventListener('volumechange', () => window.__scenaMedia.report(), true);
              window.addEventListener('popstate', () => { spaSeq++; setTimeout(() => window.__scenaMedia.report(), 300); });
            })();
            """;
    }

    private static string GetEffectiveHomeUrl(ChannelInfo channel, string? regionId)
    {
        if (!string.IsNullOrEmpty(regionId))
        {
            var match = channel.Descriptor.RegionPresets.FirstOrDefault(r => string.Equals(r.Id, regionId, StringComparison.OrdinalIgnoreCase));
            if (match is not null) return match.HomeURL;
        }
        return channel.Descriptor.HomeURL;
    }

    private void UpdateNavButtons()
    {
        bool ok = _activeSession is { Initialized: true, TornDown: false };
        BackButton.IsEnabled = ok && _activeSession!.WebView.CoreWebView2?.CanGoBack == true;
        ForwardButton.IsEnabled = ok && _activeSession!.WebView.CoreWebView2?.CanGoForward == true;
        WindowHelper.MainWindow?.RefreshBackButtonState();
    }

    private void BackButton_Click(object sender, RoutedEventArgs e) => TryNavigateBack();
    private void ForwardButton_Click(object sender, RoutedEventArgs e) => TryNavigateForward();
    private void ReloadButton_Click(object sender, RoutedEventArgs e) => RefreshContent();
    private void HomeButton_Click(object sender, RoutedEventArgs e)
    {
        if (_activeSession is { Initialized: true, TornDown: false } s && s.WebView.CoreWebView2 is { } core)
            core.Navigate(GetEffectiveHomeUrl(s.Channel, s.RegionId));
    }

    private async void RetryButton_Click(object sender, RoutedEventArgs e)
    {
        if (_activeSession is not { } s) return;
        RecoveryInfoBar.IsOpen = false;
        string retryUrl = !string.IsNullOrWhiteSpace(s.LastRequestedUrl) ? s.LastRequestedUrl : GetEffectiveHomeUrl(s.Channel, s.RegionId);
        if (s.NeedsReinitOnRetry || !s.Initialized || s.WebView.CoreWebView2 is null)
        {
            s.Initialized = false;
            try { s.WebView.Close(); } catch { }
            WebViewHost.Children.Remove(s.WebView);
            s.WebView = CreateWebViewElement();
            WebViewHost.Children.Add(s.WebView);
            await InitializeSessionAsync(s, retryUrl);
            return;
        }
        s.WebView.CoreWebView2.Navigate(retryUrl);
    }

    public void SignOutChannel(string pluginId)
    {
        _ = ClearChannelProfileAsync(pluginId);
    }

    private void SignOutButton_Click(object sender, RoutedEventArgs e)
    {
        if (_activeSession is not null)
        {
            _ = ClearChannelProfileAsync(_activeSession.Channel.PluginId);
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
            bool isSecret = App.Services.ChannelsState.IsChannelSecret(channel.PluginId);
            bool isIsolated = App.Services.Preferences.IsChannelIsolated(channel.PluginId);
            bool hasLivePooled = _pool.TryGet(channel.PluginId, out var initialPooled)
                && initialPooled is { Initialized: true, TornDown: false }
                && initialPooled.WebView.CoreWebView2 is not null;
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

            bool currentLiveExists = _pool.TryGet(channel.PluginId, out var pooled)
                && pooled is { Initialized: true, TornDown: false }
                && pooled.WebView.CoreWebView2 is not null;
            if (hasLivePooled)
            {
                if (!currentLiveExists || !ReferenceEquals(pooled, initialPooled))
                {
                    WindowHelper.MainWindow?.ShowNotice(LocalizedStrings.Get("webChannel_winWebchannelstagepageChannelSessionChangedPlease", "Channel session changed; please retry Sign Out."));
                    return;
                }
                var core = pooled!.WebView.CoreWebView2!;
                await ClearCoreChannelDataAsync(core, channel, isShared);
                ClearSessionRatings(pooled);
                if (ReferenceEquals(pooled, _activeSession))
                {
                    core.Navigate(GetEffectiveHomeUrl(channel, pooled.RegionId));
                }
                else if (_pool.Remove(channel.PluginId, out var removed) && removed is not null)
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
                var core = pooled.WebView.CoreWebView2!;
                await ClearCoreChannelDataAsync(core, channel, liveIsShared);
                ClearSessionRatings(pooled);
                if (ReferenceEquals(pooled, _activeSession))
                {
                    core.Navigate(GetEffectiveHomeUrl(channel, pooled.RegionId));
                }
                else if (_pool.Remove(channel.PluginId, out var removed) && removed is not null)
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
                if (_pool.Remove(channel.PluginId, out var uninit) && uninit is not null)
                {
                    DisposeSession(uninit);
                }
            }

            WindowHelper.MainWindow?.RefreshSidebarIndicators();
            WindowHelper.MainWindow?.ShowNotice(LocalizedStrings.Format("webChannel_clearedSessionFormat", "Cleared session data for {0}.", channel.Name));
        }
        catch (Exception ex)
        {
            if (_activeSession is { } active)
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

    private void RegionComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressRegionSelection || _activeSession is not { } s) return;
        if (RegionComboBox.SelectedItem is ComboBoxItem item && item.Tag is string regionId)
        {
            if (App.Services.Preferences.SetSelectedRegion(s.Channel.PluginId, regionId))
            {
                s.RegionId = regionId;
                if (s.Initialized && !s.TornDown && s.WebView.CoreWebView2 is { } core)
                    core.Navigate(GetEffectiveHomeUrl(s.Channel, regionId));
            }
        }
    }

    private void OpenExternalButton_Click(object sender, RoutedEventArgs e)
    {
        string target = _activeSession?.WebView.CoreWebView2?.Source ?? AddressTextBlock.Text;
        if (Uri.TryCreate(target, UriKind.Absolute, out var uri)) _ = global::Windows.System.Launcher.LaunchUriAsync(uri);
    }

    private void AllowHostButton_Click(object sender, RoutedEventArgs e)
    {
        if (_activeSession is not { } s || string.IsNullOrEmpty(_pendingBlockedHost)) return;
        if (App.Services.ChannelsState.AddExtraAllowedHost(s.Channel.PluginId, _pendingBlockedHost))
        {
            BlockedHostInfoBar.IsOpen = false;
            if (s.Initialized && !string.IsNullOrEmpty(_pendingBlockedUrl) && s.WebView.CoreWebView2 is { } core)
                core.Navigate(_pendingBlockedUrl);
        }
    }

    private void OpenBlockedExternalButton_Click(object sender, RoutedEventArgs e)
    {
        if (IsHttpsUrl(_pendingBlockedUrl) && Uri.TryCreate(_pendingBlockedUrl, UriKind.Absolute, out var uri))
            _ = global::Windows.System.Launcher.LaunchUriAsync(uri);
        BlockedHostInfoBar.IsOpen = false;
    }

    public void FocusSearch()
    {
        FindBar.Visibility = Visibility.Visible;
        FindTextBox.Focus(FocusState.Programmatic);
        FindTextBox.SelectAll();
    }

    public void RefreshContent()
    {
        if (_activeSession is { Initialized: true, TornDown: false } s && s.WebView.CoreWebView2 is { } core)
        {
            RecoveryInfoBar.IsOpen = false;
            core.Reload();
        }
    }

    public bool TryNavigateBack()
    {
        if (_activeSession is { Initialized: true, TornDown: false } s && s.WebView.CoreWebView2 is { CanGoBack: true } core)
        {
            core.GoBack();
            return true;
        }
        return false;
    }

    public bool TryNavigateForward()
    {
        if (_activeSession is { Initialized: true, TornDown: false } s && s.WebView.CoreWebView2 is { CanGoForward: true } core)
        {
            core.GoForward();
            return true;
        }
        return false;
    }

    public void HandleEscape()
    {
        if (FindBar.Visibility == Visibility.Visible) FindBar.Visibility = Visibility.Collapsed;
        else if (BlockedHostInfoBar.IsOpen) BlockedHostInfoBar.IsOpen = false;
        else if (RecoveryInfoBar.IsOpen) RecoveryInfoBar.IsOpen = false;
    }

    private sealed class AuthPopupWindow : Window
    {
        private readonly ChannelInfo _channel;
        private readonly CoreWebView2Environment _env;
        private readonly string? _regionId;
        private readonly CoreWebView2PreferredColorScheme _initialScheme;
        private readonly string? _userAgent;
        private readonly Action<string, NavigationDecisionResult> _onBlocked;
        private readonly Func<string, bool> _onCrossPluginRoute;
        private readonly Action<AuthPopupWindow> _onClosed;
        private readonly WebView2 _webView;
        private bool _closing;

        public AuthPopupWindow(ChannelInfo channel, CoreWebView2Environment env, string? regionId, CoreWebView2PreferredColorScheme initialScheme, string? userAgent, Action<string, NavigationDecisionResult> onBlocked, Func<string, bool> onCrossPluginRoute, Action<AuthPopupWindow> onClosed)
        {
            _channel = channel; _env = env; _regionId = regionId; _initialScheme = initialScheme;
            _userAgent = userAgent; _onBlocked = onBlocked; _onCrossPluginRoute = onCrossPluginRoute; _onClosed = onClosed;
            Title = LocalizedStrings.Format("webChannel_signInTitleFormat", "Sign In — {0}", channel.Name);
            _webView = new WebView2 { HorizontalAlignment = HorizontalAlignment.Stretch, VerticalAlignment = VerticalAlignment.Stretch };
            Content = _webView;
            IntPtr hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
            double scale = GetDpiForWindow(hwnd) / 96.0;
            if (scale <= 0) scale = 1.0;
            AppWindow.Resize(new global::Windows.Graphics.SizeInt32((int)Math.Round(540 * scale), (int)Math.Round(720 * scale)));
            Closed += OnWindowClosed;
        }

        [System.Runtime.InteropServices.DllImport("User32.dll")]
        private static extern uint GetDpiForWindow(IntPtr hwnd);

        private global::Windows.Foundation.TypedEventHandler<CoreWebView2, object>? _windowCloseHandler;
        private global::Windows.Foundation.TypedEventHandler<CoreWebView2, CoreWebView2ProcessFailedEventArgs>? _processFailedHandler;
        private global::Windows.Foundation.TypedEventHandler<CoreWebView2, CoreWebView2NavigationStartingEventArgs>? _navigationStartingHandler;

        public async Task<CoreWebView2?> InitializeAsync()
        {
            await _webView.EnsureCoreWebView2Async(_env);
            if (_closing) { try { _webView.Close(); } catch { } return null; }
            var core = _webView.CoreWebView2;
            if (core.Profile is { } profile) profile.PreferredColorScheme = _initialScheme;
            if (!string.IsNullOrWhiteSpace(_userAgent)) core.Settings.UserAgent = _userAgent;
            DetachPopupHandlers(core);
            _windowCloseHandler = (_, _) => DispatcherQueue.TryEnqueue(SafeClose);
            _processFailedHandler = (_, _) => DispatcherQueue.TryEnqueue(SafeClose);
            _navigationStartingHandler = (_, args) =>
            {
                if (string.Equals(args.Uri, "about:blank", StringComparison.OrdinalIgnoreCase)) return;
                if (!App.Services.Kernel.IsAvailable) { args.Cancel = true; return; }
                var extraHosts = App.Services.ChannelsState.GetExtraAllowedHosts(_channel.PluginId);
                var d = App.Services.Kernel.DecideNavigation(args.Uri, _channel.Descriptor, _regionId, true, true, extraHosts);
                if (!WebChannelPolicyService.CanOpenPopup(args.Uri, d.IsAllowed))
                {
                    args.Cancel = true;
                    if (!_onCrossPluginRoute(args.Uri)) _onBlocked(args.Uri, d);
                }
            };
            core.WindowCloseRequested += _windowCloseHandler;
            core.ProcessFailed += _processFailedHandler;
            core.NavigationStarting += _navigationStartingHandler;
            return core;
        }

        private void DetachPopupHandlers(CoreWebView2? core)
        {
            if (core is null) return;
            if (_windowCloseHandler is { } wc) { core.WindowCloseRequested -= wc; _windowCloseHandler = null; }
            if (_processFailedHandler is { } pf) { core.ProcessFailed -= pf; _processFailedHandler = null; }
            if (_navigationStartingHandler is { } ns) { core.NavigationStarting -= ns; _navigationStartingHandler = null; }
        }

        public void ApplyColorScheme(CoreWebView2PreferredColorScheme scheme)
        {
            if (!_closing && _webView.CoreWebView2?.Profile is { } profile) try { profile.PreferredColorScheme = scheme; } catch { }
        }

        public void SafeClose()
        {
            if (_closing) return;
            _closing = true;
            Closed -= OnWindowClosed;
            try { DetachPopupHandlers(_webView.CoreWebView2); } catch { }
            try { _webView.Close(); } catch { }
            try { Close(); } catch { }
        }

        private void OnWindowClosed(object sender, WindowEventArgs args)
        {
            Closed -= OnWindowClosed;
            if (!_closing)
            {
                _closing = true;
                try { DetachPopupHandlers(_webView.CoreWebView2); } catch { }
                try { _webView.Close(); } catch { }
            }
            _onClosed(this);
        }
    }
}

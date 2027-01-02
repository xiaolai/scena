using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;
using Scena.Windows.Models;
using Scena.Windows.Services;
using Scena.Windows.ViewModels;

namespace Scena.Windows.Views;

public sealed partial class WebChannelStagePage
{
    private const long MaxCustomAssetBytes = 512 * 1024;

    private void AttachHandlers(WebChannelSessionState session, WebViewHostHandle host, CoreWebView2 core)
    {
        DetachHandlers(host, core);
        host.NavigationStartingHandler = (_, a) => Core_NavigationStarting(session, a);
        host.FrameNavigationStartingHandler = (_, a) => Core_FrameNavigationStarting(session, a);
        host.DownloadStartingHandler = (_, a) => Core_DownloadStarting(a);
        host.NavigationCompletedHandler = (_, a) => Core_NavigationCompleted(session, host, core, a);
        host.NewWindowRequestedHandler = (_, a) => Core_NewWindowRequested(session, host, core, a);
        host.WebMessageReceivedHandler = (_, a) => Core_WebMessageReceived(session, a);
        host.SourceChangedHandler = (_, _) => Core_SourceChanged(session, core);
        host.HistoryChangedHandler = (_, _) => Core_HistoryChanged(session, core);
        host.ProcessFailedHandler = (_, a) => Core_ProcessFailed(session, a);
        host.ContainsFullScreenElementChangedHandler = (_, _) => Core_ContainsFullScreenElementChanged(session, core);

        core.NavigationStarting += host.NavigationStartingHandler;
        core.FrameNavigationStarting += host.FrameNavigationStartingHandler;
        core.DownloadStarting += host.DownloadStartingHandler;
        core.NavigationCompleted += host.NavigationCompletedHandler;
        core.NewWindowRequested += host.NewWindowRequestedHandler;
        core.WebMessageReceived += host.WebMessageReceivedHandler;
        core.SourceChanged += host.SourceChangedHandler;
        core.HistoryChanged += host.HistoryChangedHandler;
        core.ProcessFailed += host.ProcessFailedHandler;
        core.ContainsFullScreenElementChanged += host.ContainsFullScreenElementChangedHandler;
    }

    private static void DetachHandlers(WebViewHostHandle host, CoreWebView2 core)
    {
        if (host.NavigationStartingHandler is { } navStart)
        {
            core.NavigationStarting -= navStart;
            host.NavigationStartingHandler = null;
        }
        if (host.FrameNavigationStartingHandler is { } frameNavStart)
        {
            core.FrameNavigationStarting -= frameNavStart;
            host.FrameNavigationStartingHandler = null;
        }
        if (host.DownloadStartingHandler is { } dlStart)
        {
            core.DownloadStarting -= dlStart;
            host.DownloadStartingHandler = null;
        }
        if (host.NavigationCompletedHandler is { } navDone)
        {
            core.NavigationCompleted -= navDone;
            host.NavigationCompletedHandler = null;
        }
        if (host.NewWindowRequestedHandler is { } newWin)
        {
            core.NewWindowRequested -= newWin;
            host.NewWindowRequestedHandler = null;
        }
        if (host.WebMessageReceivedHandler is { } webMsg)
        {
            core.WebMessageReceived -= webMsg;
            host.WebMessageReceivedHandler = null;
        }
        if (host.SourceChangedHandler is { } srcChanged)
        {
            core.SourceChanged -= srcChanged;
            host.SourceChangedHandler = null;
        }
        if (host.HistoryChangedHandler is { } histChanged)
        {
            core.HistoryChanged -= histChanged;
            host.HistoryChangedHandler = null;
        }
        if (host.ProcessFailedHandler is { } procFailed)
        {
            core.ProcessFailed -= procFailed;
            host.ProcessFailedHandler = null;
        }
        if (host.ContainsFullScreenElementChangedHandler is { } fsChanged)
        {
            core.ContainsFullScreenElementChanged -= fsChanged;
            host.ContainsFullScreenElementChangedHandler = null;
        }
    }

    private const string ExitFullscreenScript =
        "(() => { try { if (document.fullscreenElement) { const r = document.exitFullscreen(); if (r && typeof r.catch === 'function') r.catch(() => {}); } } catch (_) {} })();";

    private void WebChannelStagePage_Unloaded(object sender, RoutedEventArgs e)
    {
        ReleaseAllFullscreenSessions(requestScriptExit: true);
    }

    public void SetElementFullscreenChrome(bool active)
    {
        ChannelCommandBar.Visibility = active ? Visibility.Collapsed : Visibility.Visible;
    }

    public void ExitElementFullscreen(string? ownerPageInstanceId = null)
    {
        WebChannelSessionState? target = !string.IsNullOrEmpty(ownerPageInstanceId)
            ? FindSessionByPageInstanceId(ownerPageInstanceId)
            : ViewModel.ActiveSession;
        if (target is null) return;
        target.IsElementFullscreen = false;
        if (!target.Initialized || target.TornDown || !TryGetHost(target, out var host)) return;
        TryExecuteExitFullscreenScript(host.WebView.CoreWebView2);
    }

    private WebChannelSessionState? FindSessionByPageInstanceId(string pageInstanceId)
    {
        foreach (var session in _hosts.Keys)
        {
            if (string.Equals(session.PageInstanceId, pageInstanceId, StringComparison.Ordinal))
            {
                return session;
            }
        }
        return null;
    }

    private static void TryExecuteExitFullscreenScript(CoreWebView2? core)
    {
        if (core is null) return;
        try
        {
            _ = core.ExecuteScriptAsync(ExitFullscreenScript);
        }
        catch
        {
            // CoreWebView2 may already be shutting down or detached.
        }
    }

    private void ReleaseSessionFullscreen(WebChannelSessionState session, bool requestScriptExit)
    {
        if (!session.IsElementFullscreen) return;
        session.IsElementFullscreen = false;
        if (requestScriptExit
            && session.Initialized
            && !session.TornDown
            && TryGetHost(session, out var host))
        {
            TryExecuteExitFullscreenScript(host.WebView.CoreWebView2);
        }
        WindowHelper.MainWindow?.ReleaseWebChannelFullscreen(session.PageInstanceId);
    }

    private void ReleaseAllFullscreenSessions(bool requestScriptExit)
    {
        foreach (var session in _hosts.Keys.ToList())
        {
            ReleaseSessionFullscreen(session, requestScriptExit);
        }
    }

    private void Core_ContainsFullScreenElementChanged(WebChannelSessionState session, CoreWebView2 core)
    {
        if (session.TornDown) return;
        bool containsFullscreen;
        try
        {
            containsFullscreen = core.ContainsFullScreenElement;
        }
        catch
        {
            return;
        }

        void Apply()
        {
            if (session.TornDown) return;
            if (containsFullscreen && (!ViewModel.IsStageVisible || !ReferenceEquals(ViewModel.ActiveSession, session)))
            {
                session.IsElementFullscreen = false;
                TryExecuteExitFullscreenScript(core);
                WindowHelper.MainWindow?.ReleaseWebChannelFullscreen(session.PageInstanceId);
                return;
            }

            session.IsElementFullscreen = containsFullscreen;
            WindowHelper.MainWindow?.SetWebChannelFullscreen(session.PageInstanceId, containsFullscreen);
        }

        if (DispatcherQueue.HasThreadAccess) Apply();
        else DispatcherQueue.TryEnqueue(Apply);
    }

    private void Core_ProcessFailed(WebChannelSessionState session, CoreWebView2ProcessFailedEventArgs args)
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
            if (!session.TornDown)
            {
                if (browserDied || args.ProcessFailedKind == CoreWebView2ProcessFailedKind.RenderProcessExited)
                {
                    ReleaseSessionFullscreen(session, requestScriptExit: false);
                }
                ShowRecoveryBanner(session, "Channel Process Interrupted", detail, browserDied);
            }
        });
    }

    private bool TryRouteCrossPlugin(WebChannelSessionState session, string url)
    {
        var target = ViewModel.FindCrossPluginTarget(session, url);
        if (target is null) return false;
        DispatcherQueue.TryEnqueue(() =>
        {
            WindowHelper.MainWindow?.OpenChannelByPluginIdOrUrl(target.PluginId, url);
            WindowHelper.MainWindow?.ShowNotice(LocalizedStrings.Format("webChannel_openedInFormat", "Opened in {0}", target.Name));
        });
        return true;
    }

    private void Core_FrameNavigationStarting(WebChannelSessionState session, CoreWebView2NavigationStartingEventArgs args)
    {
        if (session.TornDown || !App.Services.Kernel.IsAvailable)
        {
            args.Cancel = true;
            return;
        }
        var decision = ViewModel.DecideNavigation(session, args.Uri, isMainFrame: false);
        if (!decision.IsAllowed)
        {
            args.Cancel = true;
        }
    }

    private static void Core_DownloadStarting(CoreWebView2DownloadStartingEventArgs args)
    {
        // Cancel unsolicited WebChannel downloads cleanly.
        args.Cancel = true;
        args.Handled = true;
    }

    private void Core_NavigationStarting(WebChannelSessionState session, CoreWebView2NavigationStartingEventArgs args)
    {
        if (session.TornDown || !App.Services.Kernel.IsAvailable) { args.Cancel = true; return; }
        var decision = ViewModel.DecideNavigation(session, args.Uri);
        if (!decision.IsAllowed)
        {
            if (!TryRouteCrossPlugin(session, args.Uri) && ReferenceEquals(ViewModel.ActiveSession, session))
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
        if (ReferenceEquals(ViewModel.ActiveSession, session))
        {
            ViewModel.IsBlockedHostInfoOpen = false;
            ViewModel.IsRecoveryInfoOpen = false;
            BlockedHostInfoBar.IsOpen = false;
            RecoveryInfoBar.IsOpen = false;
            SetLoading(true);
            ViewModel.AddressText = args.Uri;
            AddressTextBlock.Text = args.Uri;
        }
    }

    private async void Core_NewWindowRequested(WebChannelSessionState session, WebViewHostHandle host, CoreWebView2 sender, CoreWebView2NewWindowRequestedEventArgs args)
    {
        if (session.TornDown || !App.Services.Kernel.IsAvailable || host.Env is null) { args.Handled = true; return; }
        var decision = string.Equals(args.Uri, "about:blank", StringComparison.OrdinalIgnoreCase)
            ? new NavigationDecisionResult { Decision = "allow" }
            : ViewModel.DecideNavigation(session, args.Uri);
        if (!WebChannelPolicyService.CanOpenPopup(args.Uri, decision.IsAllowed))
        {
            args.Handled = true;
            if (!TryRouteCrossPlugin(session, args.Uri) && ReferenceEquals(ViewModel.ActiveSession, session))
                ShowBlockedNavigation(args.Uri, decision);
            return;
        }
        using var deferral = args.GetDeferral();
        try
        {
            string effectiveTheme = WindowHelper.MainWindow?.ActiveTheme ?? App.Services.Preferences.Current.Theme;
            var popup = new AuthPopupWindow(
                session.Channel, host.Env, session.RegionId, MapPreferredColorScheme(effectiveTheme),
                sender.Settings.UserAgent,
                onBlocked: (u, d) => DispatcherQueue.TryEnqueue(() => { if (ReferenceEquals(ViewModel.ActiveSession, session)) ShowBlockedNavigation(u, d); }),
                onCrossPluginRoute: u => TryRouteCrossPlugin(session, u),
                onClosed: p => host.AuthPopups.Remove(p));
            host.AuthPopups.Add(popup);
            var popupCore = await popup.InitializeAsync();
            if (session.TornDown || popupCore is null) { host.AuthPopups.Remove(popup); popup.SafeClose(); args.Handled = true; return; }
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

    private void Core_NavigationCompleted(WebChannelSessionState session, WebViewHostHandle host, CoreWebView2 sender, CoreWebView2NavigationCompletedEventArgs args)
    {
        if (session.TornDown) return;
        session.LastObservedUrl = sender.Source ?? string.Empty;
        if (ReferenceEquals(ViewModel.ActiveSession, session))
        {
            SetLoading(false);
            ViewModel.AddressText = session.LastObservedUrl;
            AddressTextBlock.Text = session.LastObservedUrl;
            UpdateNavButtons();
        }
        if (args.IsSuccess)
        {
            if (ReferenceEquals(ViewModel.ActiveSession, session))
            {
                ViewModel.IsRecoveryInfoOpen = false;
                RecoveryInfoBar.IsOpen = false;
            }
            if (Math.Abs(session.ZoomFactor - 1.0) > 0.01)
            {
                ApplyZoomFactorToCore(sender, session.ZoomFactor);
            }
            _ = sender.ExecuteScriptAsync("window.__scenaMedia && window.__scenaMedia.report();");
            _ = sender.ExecuteScriptAsync("window.__scenaReportIdentity && window.__scenaReportIdentity();");
            return;
        }
        if (args.WebErrorStatus == CoreWebView2WebErrorStatus.OperationCanceled) return;
        ShowRecoveryBanner(session, LocalizedStrings.Get("webChannel_pageFailedTitle", "Page Failed to Load"),
            $"Could not load {session.Channel.Name} ({args.WebErrorStatus}).", requiresReinit: false);
    }

    private void Core_SourceChanged(WebChannelSessionState session, CoreWebView2 sender)
    {
        if (session.TornDown) return;
        string current = sender.Source ?? string.Empty;
        if (!string.Equals(current, session.LastObservedUrl, StringComparison.Ordinal))
        {
            session.LastObservedUrl = current;
            ClearSessionRatings(session);
            if (ReferenceEquals(ViewModel.ActiveSession, session))
            {
                ViewModel.AddressText = current;
                AddressTextBlock.Text = current;
            }
            Interlocked.Increment(ref session.NavSequence);
            _ = sender.ExecuteScriptAsync("window.__scenaMedia && window.__scenaMedia.report();");
            _ = sender.ExecuteScriptAsync("window.__scenaReportIdentity && window.__scenaReportIdentity();");
        }
        if (ReferenceEquals(ViewModel.ActiveSession, session)) UpdateNavButtons();
    }

    private void Core_HistoryChanged(WebChannelSessionState session, CoreWebView2 sender) => Core_SourceChanged(session, sender);

    private static bool OriginsMatch(Uri a, Uri b) =>
        string.Equals(a.Scheme, b.Scheme, StringComparison.OrdinalIgnoreCase)
        && string.Equals(a.Host, b.Host, StringComparison.OrdinalIgnoreCase)
        && a.Port == b.Port;

    private void Core_WebMessageReceived(WebChannelSessionState session, CoreWebView2WebMessageReceivedEventArgs args)
    {
        if (session.TornDown || !App.Services.Kernel.IsAvailable) return;
        try
        {
            if (!Uri.TryCreate(args.Source, UriKind.Absolute, out var sourceUri)
                || !string.Equals(sourceUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)) return;

            if (!ViewModel.DecideNavigation(session, sourceUri.ToString()).IsAllowed)
                return;

            string raw = args.TryGetWebMessageAsString();
            using var doc = JsonDocument.Parse(raw);
            var root = doc.RootElement;

            if (root.TryGetProperty("type", out var typeProp) && typeProp.GetString() == "mediaIdentity")
            {
                var identity = WebChannelMediaIdentityParser.Parse(raw, session.Channel, sourceUri.ToString());
                if (identity is not null)
                {
                    _ = ViewModel.ResolveIdentityRatingsAsync(session, identity, (resolvedSession, resolved) =>
                    {
                        DispatcherQueue.TryEnqueue(() =>
                        {
                            if (!resolvedSession.TornDown
                                && ViewModel.IsStageVisible
                                && ReferenceEquals(ViewModel.ActiveSession, resolvedSession)
                                && ReferenceEquals(resolvedSession.CurrentRatings, resolved))
                            {
                                UpdateImdbBadgeUi(resolved);
                                WindowHelper.MainWindow?.SetContextualRatings(resolved);
                            }
                        });
                    });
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
            bool hasMutedProp = root.TryGetProperty("muted", out var mutedProp) && mutedProp.ValueKind is JsonValueKind.True or JsonValueKind.False;
            bool reportedMuted = hasMutedProp && mutedProp.GetBoolean();
            bool hasVolumeProp = root.TryGetProperty("volume", out var volProp) && volProp.ValueKind == JsonValueKind.Number && volProp.TryGetDouble(out double parsedVol) && double.IsFinite(parsedVol);
            double reportedVolume = hasVolumeProp ? Math.Clamp(volProp.GetDouble(), 0.0, 1.0) : 1.0;

            if (hasMutedProp || hasVolumeProp)
            {
                var volCmds = ViewModel.NotifyPageVolumeEvent(session, reportedMuted, reportedVolume);
                if (volCmds.Count > 0)
                {
                    DispatcherQueue.TryEnqueue(() => ApplyAudioCommands(volCmds));
                }
            }

            var audioClient = App.Services.Kernel.IsAvailable ? new AudioSessionCoreClient(App.Services.Kernel) : null;
            bool isForegroundSession = ViewModel.IsStageVisible
                && ReferenceEquals(ViewModel.ActiveSession, session)
                && WebChannelAudioPolicy.ShouldAllowPlaybackReport(
                    ViewModel.ActiveChannel?.PluginId,
                    session.Channel.PluginId);
            string? activeKeyForPolicy = ViewModel.IsStageVisible ? ViewModel.ActiveChannel?.PluginId : null;
            bool allowPlayback = WebChannelAudioPolicy.ShouldAllowPlaybackReport(
                activeKeyForPolicy,
                session.Channel.PluginId,
                session.Channel,
                App.Services.Preferences.Current.WebChannelBackgroundAudio,
                audioClient);
            if (isPlayingTrue && !allowPlayback)
            {
                PauseSessionMedia(session);
                DispatcherQueue.TryEnqueue(() => WindowHelper.MainWindow?.RefreshSidebarIndicators());
                return;
            }

            bool isAudible = !session.IsMuted && !reportedMuted && reportedVolume > 0.0;
            if (session.IsPlaying != isPlayingTrue && (isPlayingTrue || isPlayingFalse))
            {
                session.IsPlaying = isPlayingTrue;
                if (isPlayingTrue)
                {
                    var startCmds = ViewModel.NotifySourceStartedPlaying(session, isAudible);
                    bool shouldReapplyMute = !session.IsMuted;
                    if (shouldReapplyMute || startCmds.Count > 0)
                    {
                        DispatcherQueue.TryEnqueue(() =>
                        {
                            if (session.TornDown) return;
                            if (shouldReapplyMute && ViewModel.IsStageVisible && ReferenceEquals(ViewModel.ActiveSession, session))
                            {
                                ApplyMuteToSession(session);
                            }
                            if (startCmds.Count > 0)
                            {
                                ApplyAudioCommands(startCmds);
                            }
                        });
                    }
                }
                else
                {
                    _ = ViewModel.NotifySourceStopped(session);
                }
                DispatcherQueue.TryEnqueue(() => WindowHelper.MainWindow?.RefreshSidebarIndicators());
            }

            ResolvedCoverResult? cover = (parsed is not null || isPlayingTrue)
                ? App.Services.Kernel.ResolveCover(session.Channel.Descriptor, url, session.Channel.Descriptor.RecentlyEnjoyed?.RefererPolicy ?? "none", session.RegionId)
                : null;
            string? chosenArtwork = cover?.TemplateCoverURL ?? parsed?.ArtworkURL ?? (parsed is null && IsHttpsUrl(ogImage) ? ogImage : null);

            if (isPlayingTrue && isAudible && isForegroundSession)
            {
                App.Services.Playback.ActivateSource(
                    PlaybackSourceKind.WebChannel,
                    parsed?.Title ?? (string.IsNullOrWhiteSpace(pageTitle) ? session.Channel.Name : pageTitle),
                    session.Channel.Name,
                    chosenArtwork,
                    isPlaying: true);
            }
            else if (isPlayingFalse && isForegroundSession)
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
                if ((info.Attributes & FileAttributes.ReparsePoint) != 0 || info.Length > MaxCustomAssetBytes) return null;
                return candidate;
            }
            catch { return null; }
        }

        if (ResolveContained(fullRoot, channel.Descriptor.CustomCSSPath) is { } cssFile)
        {
            try
            {
                string encodedCss = JsonSerializer.Serialize(await File.ReadAllTextAsync(cssFile));
                await core.AddScriptToExecuteOnDocumentCreatedAsync(
                    $"(() => {{ if (window !== window.top) return; const s = document.createElement('style'); s.textContent = {encodedCss}; (document.head || document.documentElement).appendChild(s); }})();");
            }
            catch { }
        }
        if (ResolveContained(fullRoot, channel.Descriptor.UserScriptPath) is { } jsFile)
        {
            try
            {
                string scriptBody = await File.ReadAllTextAsync(jsFile);
                await core.AddScriptToExecuteOnDocumentCreatedAsync(
                    $"(() => {{ if (window !== window.top) return;\n{scriptBody}\n}})();");
            }
            catch { }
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
              {{WebChannelAudioScripts.AudioContextPatchScript}}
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
                    const mediaEls = window.__scenaCollectMediaElements
                      ? window.__scenaCollectMediaElements(window)
                      : Array.from(document.querySelectorAll('video,audio'));
                    const audibleEl = mediaEls.find(isElementAudible) || null;
                    const audiblePlaying = Boolean(audibleEl);
                    const primary = audibleEl || mediaEls.find(el => !el.paused && !el.ended) || mediaEls[0] || null;
                    const reportedMuted = primary ? Boolean(primary.muted) : false;
                    const reportedVolume = (primary && typeof primary.volume === 'number' && Number.isFinite(primary.volume)) ? primary.volume : 1.0;
                    if (window.chrome && window.chrome.webview) {
                      window.chrome.webview.postMessage(JSON.stringify({
                        url: location.href, navKey: 's' + spaSeq,
                        pageTitle: firstText(titleSel) || (ms && ms.title) || document.title || '',
                        subtitle: firstText(subSel) || (ms && ms.artist) || null,
                        ogImageURL: art, artworkStrategy: strat,
                        isPlaying: audiblePlaying,
                        muted: reportedMuted,
                        volume: reportedVolume
                      }));
                    }
                  } catch (_) {}
                }
              };
              window.addEventListener('load', () => window.__scenaMedia.report());
              window.addEventListener('play', () => window.__scenaMedia.report(), true);
              window.addEventListener('pause', () => window.__scenaMedia.report(), true);
              window.addEventListener('ended', () => window.__scenaMedia.report(), true);
              window.addEventListener('volumechange', (ev) => {
                if (window.__scenaResyncingVolume || (ev && ev.target && ev.target.__scenaResyncingVolume)) return;
                window.__scenaMedia.report();
              }, true);
              window.addEventListener('popstate', () => { spaSeq++; setTimeout(() => window.__scenaMedia.report(), 300); });
            })();
            """;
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
#if DEBUG
            core.Settings.AreDevToolsEnabled = true;
#else
            core.Settings.AreDevToolsEnabled = false;
#endif
            core.Settings.AreHostObjectsAllowed = false;
            core.Settings.IsStatusBarEnabled = false;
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

using Microsoft.UI.Xaml;
using Scena.Windows.Models;
using Scena.Windows.Services;
using Scena.Windows.ViewModels;

namespace Scena.Windows.Views;

public sealed partial class WebChannelStagePage
{
    private bool IsForegroundActive(WebChannelSessionState session) =>
        ViewModel.IsStageVisible && ReferenceEquals(ViewModel.ActiveSession, session);

    private void ApplyMuteToSession(WebChannelSessionState session)
    {
        if (!session.Initialized || session.TornDown || !TryGetHost(session, out var host)) return;
        try
        {
            if (host.WebView.CoreWebView2 is { } core)
            {
                bool isActive = IsForegroundActive(session);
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
                        bool isActive = IsForegroundActive(session);
                        bool requestedMuted = cmd.Muted ?? session.IsMuted;
                        bool effectiveMuted = requestedMuted
                            || WebChannelAudioPolicy.ResolveEffectiveMute(session.IsMuted, isActive, session.Channel, allowVideoBg, client);
                        try { muteCore.IsMuted = effectiveMuted; } catch { }
                    }
                    break;
                case "ensureNonZeroVolume":
                {
                    bool isActive = IsForegroundActive(session);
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
                    bool isActive = IsForegroundActive(session);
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
                    bool isActive = IsForegroundActive(session);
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
}

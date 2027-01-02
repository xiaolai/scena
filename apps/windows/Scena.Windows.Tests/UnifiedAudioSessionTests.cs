using System.Reflection;
using Scena.Windows.Models;
using Scena.Windows.Services;
using Xunit;

namespace Scena.Windows.Tests;

public sealed class UnifiedAudioSessionTests
{
    [Fact]
    public void ClassifyEndpointTransport_MapsWasapiMetadataAccurately()
    {
        Assert.Equal(AudioSessionTransports.Bluetooth,
            AudioDeviceMonitorService.ClassifyEndpointTransport("BTHENUM", 3, "AirPods Pro Stereo", "Headphones (AirPods Pro)", "Bluetooth Audio"));
        Assert.Equal(AudioSessionTransports.Bluetooth,
            AudioDeviceMonitorService.ClassifyEndpointTransport("BTHHFEnum", 5, "Hands-Free", "Headset", null));
        Assert.Equal(AudioSessionTransports.Display,
            AudioDeviceMonitorService.ClassifyEndpointTransport("HDAUDIO", 9, "NVIDIA High Definition Audio", "LG HDR 4K", "HDMI"));
        Assert.Equal(AudioSessionTransports.Display,
            AudioDeviceMonitorService.ClassifyEndpointTransport("DISPLAY", 1, "Display Audio", "Studio Display Speakers", null));
        Assert.Equal(AudioSessionTransports.Usb,
            AudioDeviceMonitorService.ClassifyEndpointTransport("USB", 1, "USB Audio Device", "Focusrite Scarlett", "USB Audio"));
        Assert.Equal(AudioSessionTransports.Virtual,
            AudioDeviceMonitorService.ClassifyEndpointTransport("ROOT", 1, "VB-Audio Virtual Cable", "CABLE Input", null));
        Assert.Equal(AudioSessionTransports.BuiltIn,
            AudioDeviceMonitorService.ClassifyEndpointTransport("HDAUDIO", 1, "Realtek(R) Audio", "Speakers", "High Definition Audio Device"));
        Assert.Equal(AudioSessionTransports.Unknown,
            AudioDeviceMonitorService.ClassifyEndpointTransport(null, null, null, null, null));
    }

    [Fact]
    public void EvaluateRouteChange_DelegatesToRustCoreAndFixesWindowsGaps()
    {
        Assert.True(CoreKernelService.Shared.IsAvailable, CoreKernelService.Shared.UnavailableReason);
        var now = DateTimeOffset.UtcNow;

        // Bluetooth -> Display Speakers triggers autoPauseAll + resyncWebAudio + reloadMpvAo.
        var btToDisplay = new AudioDeviceChangeEvent(
            AudioDeviceChangeKind.DefaultChanged,
            DeviceId: "studio-display-speakers",
            TimestampUtc: now,
            PreviousDeviceId: "airpods-bt",
            PreviousTransport: AudioSessionTransports.Bluetooth,
            NewTransport: AudioSessionTransports.Display);
        var btRes = AudioDeviceMonitorService.EvaluateRouteChange(
            btToDisplay,
            isAnyMediaPlaying: true,
            selectedDeviceUid: "auto",
            activeWebChannelPlaying: true,
            usingLibmpv: true);
        Assert.True(btRes.ShouldAutoPause);
        Assert.Equal("bluetooth_disconnected_to_other", btRes.Reason);
        Assert.Contains(btRes.Commands, c => c.Type == "autoPauseAll");
        Assert.Contains(btRes.Commands, c => c.Type == "reloadMpvAo");
        Assert.Contains(btRes.Commands, c => c.Type == "resyncWebAudio");

        // Unrelated endpoint removed while on "auto" MUST be noop (fixes false-pause bug).
        var unrelatedRemoved = new AudioDeviceChangeEvent(
            AudioDeviceChangeKind.Removed,
            DeviceId: "secondary-usb-mic",
            TimestampUtc: now,
            PreviousDeviceId: "realtek-speakers",
            PreviousTransport: AudioSessionTransports.BuiltIn);
        var unrelatedRes = AudioDeviceMonitorService.EvaluateRouteChange(
            unrelatedRemoved,
            isAnyMediaPlaying: true,
            selectedDeviceUid: "auto");
        Assert.False(unrelatedRes.ShouldAutoPause);
        Assert.Equal("unrelated_device_removed", unrelatedRes.Reason);
        Assert.Equal(["noop"], unrelatedRes.Commands.Select(c => c.Type).ToArray());

        // Explicit selected device removed clears stale override AND pauses.
        var selectedRemoved = new AudioDeviceChangeEvent(
            AudioDeviceChangeKind.Removed,
            DeviceId: "dac-explicit",
            TimestampUtc: now,
            PreviousDeviceId: "dac-explicit",
            PreviousTransport: AudioSessionTransports.Usb);
        var selectedRes = AudioDeviceMonitorService.EvaluateRouteChange(
            selectedRemoved,
            isAnyMediaPlaying: true,
            selectedDeviceUid: "dac-explicit");
        Assert.True(selectedRes.ShouldAutoPause);
        Assert.Contains(selectedRes.Commands, c => c.Type == "clearStaleDeviceOverride");
        Assert.Contains(selectedRes.Commands, c => c.Type == "autoPauseAll");

        // Audio service restart emits reregisterListeners + reloadMpvAo + resyncWebAudio without forcing pause.
        var restarted = new AudioDeviceChangeEvent(
            AudioDeviceChangeKind.ServiceRestarted,
            DeviceId: string.Empty,
            TimestampUtc: now,
            PreviousDeviceId: "realtek-speakers",
            PreviousTransport: AudioSessionTransports.BuiltIn);
        var restartRes = AudioDeviceMonitorService.EvaluateRouteChange(
            restarted,
            isAnyMediaPlaying: true,
            activeWebChannelPlaying: true,
            usingLibmpv: true);
        Assert.False(restartRes.ShouldAutoPause);
        Assert.Contains(restartRes.Commands, c => c.Type == "reregisterListeners");
        Assert.Contains(restartRes.Commands, c => c.Type == "reloadMpvAo");
        Assert.Contains(restartRes.Commands, c => c.Type == "resyncWebAudio");
    }

    [Fact]
    public void RouteChangeExecution_AutoPauseAllPausesCinemaPodcastWebChannelAndVideoWall()
    {
        Assert.True(CoreKernelService.Shared.IsAvailable, CoreKernelService.Shared.UnavailableReason);
        var coord = new PlaybackCoordinator();
        int cinemaPaused = 0;
        int podcastPaused = 0;
        int webPaused = 0;
        int wallPaused = 0;
        int mpvReloaded = 0;
        int webResynced = 0;
        int clearedOverride = 0;
        int reregistered = 0;

        coord.RegisterSource(new PlaybackSourceRegistration(PlaybackSourceKind.Cinema, () => cinemaPaused++));
        coord.RegisterSource(new PlaybackSourceRegistration(PlaybackSourceKind.Podcast, () => podcastPaused++));
        coord.RegisterSource(new PlaybackSourceRegistration(PlaybackSourceKind.WebChannel, () => webPaused++));
        coord.RegisterSource(new PlaybackSourceRegistration(PlaybackSourceKind.VideoWall, () => wallPaused++));

        var ev = new AudioDeviceChangeEvent(
            AudioDeviceChangeKind.DefaultChanged,
            DeviceId: "built-in-speakers",
            TimestampUtc: DateTimeOffset.UtcNow,
            PreviousDeviceId: "bt-headphones",
            PreviousTransport: AudioSessionTransports.Bluetooth,
            NewTransport: AudioSessionTransports.BuiltIn);
        var res = AudioDeviceMonitorService.EvaluateRouteChange(
            ev,
            isAnyMediaPlaying: true,
            selectedDeviceUid: "bt-headphones",
            activeWebChannelPlaying: true,
            usingLibmpv: true,
            selectedDeviceStillPresent: false);

        AudioDeviceMonitorService.ExecuteRouteCommands(res, new RouteChangeActionHandlers(
            AutoPauseAll: () => coord.PauseAll(),
            ReloadMpvAo: () => mpvReloaded++,
            ResyncWebAudio: () => webResynced++,
            ClearStaleDeviceOverride: () => clearedOverride++,
            ReregisterListeners: () => reregistered++));

        Assert.Equal(1, cinemaPaused);
        Assert.Equal(1, podcastPaused);
        Assert.Equal(1, webPaused);
        Assert.Equal(1, wallPaused);
        Assert.Equal(1, webResynced);
        Assert.Equal(1, clearedOverride);
        // When an explicit device override is active on DefaultChanged, Rust does not emit reloadMpvAo.
        Assert.Equal(0, mpvReloaded);
        Assert.Equal(0, reregistered);

        // On ServiceRestarted, reloadMpvAo + reregisterListeners + resyncWebAudio fire cleanly.
        var restartRes = AudioDeviceMonitorService.EvaluateRouteChange(
            new AudioDeviceChangeEvent(AudioDeviceChangeKind.ServiceRestarted, "", DateTimeOffset.UtcNow),
            isAnyMediaPlaying: true,
            activeWebChannelPlaying: true,
            usingLibmpv: true);
        AudioDeviceMonitorService.ExecuteRouteCommands(restartRes, new RouteChangeActionHandlers(
            ReloadMpvAo: () => mpvReloaded++,
            ResyncWebAudio: () => webResynced++,
            ReregisterListeners: () => reregistered++));
        Assert.Equal(1, mpvReloaded);
        Assert.Equal(1, reregistered);
        Assert.Equal(2, webResynced);
    }

    [Fact]
    public void WebChannelAudioPolicy_DelegatesToRustCoreWithoutHardcodedSlugs()
    {
        Assert.True(CoreKernelService.Shared.IsAvailable, CoreKernelService.Shared.UnavailableReason);

        // Net-Subtraction check: hardcoded AudioChannelSlugs must be deleted.
        var field = typeof(WebChannelAudioPolicy).GetField("AudioChannelSlugs", BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static);
        var prop = typeof(WebChannelAudioPolicy).GetProperty("AudioChannelSlugs", BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static);
        Assert.Null(field);
        Assert.Null(prop);

        var spotify = new ChannelInfo
        {
            Slug = "spotify",
            Section = ChannelSection.Watching, // proves classification comes from Rust, not just Section enum
            Descriptor = new WebChannelDescriptor { Id = "com.scenaplayer.plugin.spotify", Name = "Spotify" },
        };
        var tidal = new ChannelInfo
        {
            Slug = "tidal", // present in Rust core canonical list (was missing from old C# AudioChannelSlugs!)
            Section = ChannelSection.Watching,
            Descriptor = new WebChannelDescriptor { Id = "com.scenaplayer.plugin.tidal", Name = "Tidal" },
        };
        var netflix = new ChannelInfo
        {
            Slug = "netflix",
            Section = ChannelSection.Watching,
            Descriptor = new WebChannelDescriptor { Id = "com.scenaplayer.plugin.netflix", Name = "Netflix" },
        };
        var ximalaya = new ChannelInfo
        {
            Slug = "ximalaya",
            Section = ChannelSection.Listening,
            Descriptor = new WebChannelDescriptor
            {
                Id = "com.scenaplayer.plugin.ximalaya",
                Name = "Ximalaya",
                Category = "music",
                RecentlyEnjoyed = new WebChannelRecentlyEnjoyedConfig { MediaKind = "podcast" },
            },
        };

        Assert.True(WebChannelAudioPolicy.IsAudioChannel(spotify));
        Assert.True(WebChannelAudioPolicy.IsAudioChannel(tidal));
        Assert.True(WebChannelAudioPolicy.IsAudioChannel(ximalaya));
        Assert.False(WebChannelAudioPolicy.IsAudioChannel(netflix));
    }

    [Fact]
    public void WebChannelAudioSessionController_EnforcesTransitionAndMuteInvariants()
    {
        Assert.True(CoreKernelService.Shared.IsAvailable, CoreKernelService.Shared.UnavailableReason);
        var ctrl = new WebChannelAudioSessionController();

        // Fast switch-away before poll: netflix not yet in playingSources MUST still pause + suspend.
        _ = ctrl.OnChannelActivated("com.scenaplayer.plugin.netflix", isAudioChannel: false, allowBackgroundVideoAudio: false, autoPauseAudioFocus: true);
        var leaveCmds = ctrl.OnChannelDeactivated("com.scenaplayer.plugin.netflix", isAudioChannel: false, allowBackgroundVideoAudio: false, autoPauseAudioFocus: true);
        Assert.Contains(leaveCmds, c => c.Type == "pauseSource" && c.Source == "webChannel:com.scenaplayer.plugin.netflix");
        Assert.Contains(leaveCmds, c => c.Type == "suspendWebMedia" && c.ChannelId == "com.scenaplayer.plugin.netflix" && c.Suspended == true);

        // Audio channel keeps playing when deactivated.
        _ = ctrl.OnChannelActivated("com.scenaplayer.plugin.spotify", isAudioChannel: true, allowBackgroundVideoAudio: false, autoPauseAudioFocus: true);
        _ = ctrl.OnSourceStartedPlaying("webChannel:com.scenaplayer.plugin.spotify", isAudioChannel: true, isAudible: true, allowBackgroundVideoAudio: false, autoPauseAudioFocus: true);
        var spotifyLeave = ctrl.OnChannelDeactivated("com.scenaplayer.plugin.spotify", isAudioChannel: true, allowBackgroundVideoAudio: false, autoPauseAudioFocus: true);
        Assert.DoesNotContain(spotifyLeave, c => c.Type == "pauseSource");
        Assert.DoesNotContain(spotifyLeave, c => c.Type == "suspendWebMedia" && c.Suspended == true);

        // User mute authority: page volume event CANNOT unmute user-muted channel.
        var muteCmds = ctrl.OnUserMuteToggled("com.scenaplayer.plugin.spotify", muted: true, allowBackgroundVideoAudio: false, autoPauseAudioFocus: true);
        Assert.Contains(muteCmds, c => c.Type == "enforceMute" && c.Muted == true);
        Assert.True(ctrl.IsChannelUserMuted("com.scenaplayer.plugin.spotify"));
        var pageOverrideAttempt = ctrl.OnPageVolumeEvent("com.scenaplayer.plugin.spotify", muted: false, volume: 1.0, allowBackgroundVideoAudio: false, autoPauseAudioFocus: true);
        Assert.True(ctrl.IsChannelUserMuted("com.scenaplayer.plugin.spotify"));
        Assert.Contains(pageOverrideAttempt, c => c.Type == "enforceMute" && c.Muted == true);

        // Unmuting emits enforceMute(false) + ensureNonZeroVolume(1.0) + resyncVolume.
        var unmuteCmds = ctrl.OnUserMuteToggled("com.scenaplayer.plugin.spotify", muted: false, allowBackgroundVideoAudio: false, autoPauseAudioFocus: true);
        Assert.False(ctrl.IsChannelUserMuted("com.scenaplayer.plugin.spotify"));
        Assert.Contains(unmuteCmds, c => c.Type == "enforceMute" && c.Muted == false);
        Assert.Contains(unmuteCmds, c => c.Type == "ensureNonZeroVolume" && Math.Abs((c.FallbackVolume ?? 0) - 1.0) < 0.001);
        Assert.Contains(unmuteCmds, c => c.Type == "resyncVolume");
    }

    [Fact]
    public void NowPlayingArbitrationHelper_YieldsPausedCinemaToBackgroundWebChannel()
    {
        Assert.True(CoreKernelService.Shared.IsAvailable, CoreKernelService.Shared.UnavailableReason);
        var res = NowPlayingArbitrationHelper.Arbitrate(new ArbitrateNowPlayingRequest(
            WorkspaceMode: "library",
            CinemaHasItem: true,
            CinemaIsPlaying: false,
            WebChannelAudiblePlaying: true,
            ActiveWebChannelId: "com.scenaplayer.plugin.spotify",
            WallAudiblePlaying: false));

        Assert.Equal(AudioSessionNowPlayingOwners.WebChannel, res.Owner);
        Assert.Equal("com.scenaplayer.plugin.spotify", res.OwnerChannelId);
        Assert.Equal(AudioSessionPlaybackStates.Playing, res.PlaybackState);
        Assert.True(res.ShouldClearNativeCenter);

        var cinemaPlaying = NowPlayingArbitrationHelper.Arbitrate(new ArbitrateNowPlayingRequest(
            WorkspaceMode: "cinema",
            CinemaHasItem: true,
            CinemaIsPlaying: true,
            WebChannelAudiblePlaying: false,
            WallAudiblePlaying: false));
        Assert.Equal(AudioSessionNowPlayingOwners.Cinema, cinemaPlaying.Owner);
        Assert.Equal(AudioSessionPlaybackStates.Playing, cinemaPlaying.PlaybackState);
        Assert.False(cinemaPlaying.ShouldClearNativeCenter);
    }

    [Fact]
    public void VideoWallTileAudioHelper_SetsAidNoWhenMutedAndAidAutoWhenUnmuted()
    {
        Assert.Equal("no", VideoWallTileAudioHelper.ResolveAidProperty(muted: true));
        Assert.Equal("auto", VideoWallTileAudioHelper.ResolveAidProperty(muted: false));

        var log = new List<string>();
        VideoWallTileAudioHelper.Apply(
            muted: true,
            volumePercent: 0.0,
            setMuted: m => log.Add($"mute={m}"),
            setAudioTrackEnabled: en => log.Add($"aid={(en ? "auto" : "no")}"),
            setVolume: v => log.Add($"vol={v}"));
        Assert.Equal(["mute=True", "aid=no", "vol=0"], log);

        log.Clear();
        VideoWallTileAudioHelper.Apply(
            muted: false,
            volumePercent: 85.0,
            setMuted: m => log.Add($"mute={m}"),
            setAudioTrackEnabled: en => log.Add($"aid={(en ? "auto" : "no")}"),
            setVolume: v => log.Add($"vol={v}"));
        Assert.Equal(["aid=auto", "vol=85", "mute=False"], log);
    }

    [Fact]
    public void WebChannelAudioScripts_TraverseShadowDomIframesAndAudioContexts()
    {
        Assert.Contains("shadowRoot", WebChannelAudioScripts.PauseAllMediaScript);
        Assert.Contains("iframe,frame", WebChannelAudioScripts.PauseAllMediaScript);
        Assert.Contains("__scenaAudioContexts", WebChannelAudioScripts.PauseAllMediaScript);
        Assert.Contains(".suspend()", WebChannelAudioScripts.PauseAllMediaScript);
        Assert.Contains("AudioContext", WebChannelAudioScripts.AudioContextPatchScript);
        Assert.Contains("webkitAudioContext", WebChannelAudioScripts.AudioContextPatchScript);
        Assert.Contains("ev.source !== window.parent", WebChannelAudioScripts.AudioContextPatchScript);
        Assert.Contains("__scenaResumeLocalTree", WebChannelAudioScripts.AudioContextPatchScript);
        Assert.Contains("__scenaAudioCmd === 'resume'", WebChannelAudioScripts.AudioContextPatchScript);
        Assert.Contains("postMessage({ __scenaAudioCmd: 'resume' }, '*')", WebChannelAudioScripts.ResumeAudioContextScript);
        Assert.Contains("nudged !== v", WebChannelAudioScripts.ResyncVolumeScript);
        Assert.Contains("__scenaResyncingVolume", WebChannelAudioScripts.ResyncVolumeScript);
        string ensureVol = WebChannelAudioScripts.BuildEnsureNonZeroVolumeScript(0.9);
        Assert.Contains("const fallback = 0.9;", ensureVol);
        Assert.Contains("el.volume <= 0", ensureVol);
    }

    [Fact]
    public void NowPlayingArbitrationHelper_PreservesPodcastSmtcUnlessCompetingSourcePlaying()
    {
        var podcastPlaying = new PlaybackSnapshot(
            PlaybackSourceKind.Podcast, "Episode 1", "Show", null, true, 12, 120, 100, 1.0);
        var podcastPaused = podcastPlaying with { IsPlaying = false };
        var cinemaPaused = podcastPaused with { SourceKind = PlaybackSourceKind.Cinema };
        var noneStopped = podcastPaused with { SourceKind = PlaybackSourceKind.None };

        var noneResp = new ArbitrateNowPlayingResponse(
            AudioSessionNowPlayingOwners.None, null, AudioSessionPlaybackStates.Stopped, ShouldClearNativeCenter: true);
        var cinemaPausedResp = new ArbitrateNowPlayingResponse(
            AudioSessionNowPlayingOwners.Cinema, null, AudioSessionPlaybackStates.Paused, ShouldClearNativeCenter: false);
        var webPlayingResp = new ArbitrateNowPlayingResponse(
            AudioSessionNowPlayingOwners.WebChannel, "com.scenaplayer.plugin.spotify", AudioSessionPlaybackStates.Playing, ShouldClearNativeCenter: true);
        var wallPlayingResp = new ArbitrateNowPlayingResponse(
            AudioSessionNowPlayingOwners.Wall, null, AudioSessionPlaybackStates.Playing, ShouldClearNativeCenter: true);

        Assert.False(NowPlayingArbitrationHelper.ShouldClearNativeCenter(podcastPlaying, noneResp));
        Assert.False(NowPlayingArbitrationHelper.ShouldClearNativeCenter(podcastPlaying, cinemaPausedResp));
        Assert.False(NowPlayingArbitrationHelper.ShouldClearNativeCenter(podcastPaused, noneResp));
        Assert.True(NowPlayingArbitrationHelper.ShouldClearNativeCenter(podcastPaused, webPlayingResp));
        Assert.True(NowPlayingArbitrationHelper.ShouldClearNativeCenter(podcastPaused, wallPlayingResp));
        Assert.True(NowPlayingArbitrationHelper.ShouldClearNativeCenter(podcastPlaying, webPlayingResp));
        Assert.True(NowPlayingArbitrationHelper.ShouldClearNativeCenter(noneStopped, noneResp));
        Assert.True(NowPlayingArbitrationHelper.ShouldClearNativeCenter(cinemaPaused, webPlayingResp));
    }

    [Fact]
    public async Task AudioDeviceMonitorService_CoalescesDuplicateDefaultChangedCallbacks()
    {
        const string builtInId = "{0.0.0.00000000}.{11111111-1111-1111-1111-111111111111}";
        const string usbId = "{0.0.0.00000000}.{22222222-2222-2222-2222-222222222222}";
        const string btId = "{0.0.0.00000000}.{33333333-3333-3333-3333-333333333333}";

        using var monitor = new AudioDeviceMonitorService(debounceMs: 60);
        var received = new List<AudioDeviceChangeEvent>();
        var tcs = new TaskCompletionSource<AudioDeviceChangeEvent>(TaskCreationOptions.RunContinuationsAsynchronously);
        monitor.DeviceChanged += (_, ev) =>
        {
            received.Add(ev);
            tcs.TrySetResult(ev);
        };

        // Built-in -> USB delivered for both Console and Multimedia, followed by Added(USB).
        monitor.SeedDefaultDevice(builtInId, AudioSessionTransports.BuiltIn);
        monitor.RegisterDeviceTransport(usbId, AudioSessionTransports.Usb);
        monitor.ReportChange(AudioDeviceChangeKind.DefaultChanged, usbId);
        monitor.ReportChange(AudioDeviceChangeKind.DefaultChanged, usbId);
        monitor.ReportChange(AudioDeviceChangeKind.Added, usbId);

        var usbEv = await tcs.Task.WaitAsync(TimeSpan.FromSeconds(2));
        Assert.Single(received);
        Assert.Equal(AudioDeviceChangeKind.DefaultChanged, usbEv.Kind);
        Assert.Equal(builtInId, usbEv.PreviousDeviceId);
        Assert.Equal(AudioSessionTransports.BuiltIn, usbEv.PreviousTransport);
        Assert.Equal(usbId, usbEv.DeviceId);
        Assert.Equal(AudioSessionTransports.Usb, usbEv.NewTransport);

        if (CoreKernelService.Shared.IsAvailable)
        {
            var routeRes = AudioDeviceMonitorService.EvaluateRouteChange(
                usbEv, isAnyMediaPlaying: true, selectedDeviceUid: "auto", activeWebChannelPlaying: true, usingLibmpv: true);
            Assert.Contains(routeRes.Commands, c => c.Type == "reloadMpvAo");
            Assert.Contains(routeRes.Commands, c => c.Type == "resyncWebAudio");
        }

        // Bluetooth -> null delivered twice within debounce window preserves Bluetooth origin.
        received.Clear();
        tcs = new TaskCompletionSource<AudioDeviceChangeEvent>(TaskCreationOptions.RunContinuationsAsynchronously);
        monitor.SeedDefaultDevice(btId, AudioSessionTransports.Bluetooth);
        monitor.ReportChange(AudioDeviceChangeKind.DefaultChanged, null);
        monitor.ReportChange(AudioDeviceChangeKind.DefaultChanged, null);

        var btNullEv = await tcs.Task.WaitAsync(TimeSpan.FromSeconds(2));
        Assert.Single(received);
        Assert.Equal(AudioDeviceChangeKind.DefaultChanged, btNullEv.Kind);
        Assert.Equal(btId, btNullEv.PreviousDeviceId);
        Assert.Equal(AudioSessionTransports.Bluetooth, btNullEv.PreviousTransport);
        Assert.Equal(string.Empty, btNullEv.DeviceId);
        Assert.Equal(AudioSessionTransports.Unknown, btNullEv.NewTransport);
    }

    [Fact]
    public async Task AudioDeviceMonitorService_PreservesServiceRestartedOverActiveDisconnect()
    {
        const string btId = "{0.0.0.00000000}.{44444444-4444-4444-4444-444444444444}";
        using var monitor = new AudioDeviceMonitorService(debounceMs: 60);
        var received = new List<AudioDeviceChangeEvent>();
        var tcs = new TaskCompletionSource<AudioDeviceChangeEvent>(TaskCreationOptions.RunContinuationsAsynchronously);
        monitor.DeviceChanged += (_, ev) =>
        {
            received.Add(ev);
            tcs.TrySetResult(ev);
        };

        monitor.SeedDefaultDevice(btId, AudioSessionTransports.Bluetooth);
        monitor.ReportChange(AudioDeviceChangeKind.ServiceRestarted, null);
        monitor.ReportChange(AudioDeviceChangeKind.DefaultChanged, null);
        monitor.ReportChange(AudioDeviceChangeKind.Removed, btId);

        var ev = await tcs.Task.WaitAsync(TimeSpan.FromSeconds(2));
        Assert.Single(received);
        Assert.Equal(AudioDeviceChangeKind.ServiceRestarted, ev.Kind);
    }

    [Fact]
    public void AudioDeviceMonitorService_CanonicalizesWasapiIdsAndTracksAirPlay()
    {
        Assert.Equal("airPlay", AudioSessionTransports.AirPlay);
        const string mpvId = "wasapi/{ABCDEF01-2345-6789-ABCD-EF0123456789}";
        const string renderId = "{0.0.0.00000000}.{abcdef01-2345-6789-abcd-ef0123456789}";
        const string captureId = "{0.0.1.00000000}.{abcdef01-2345-6789-abcd-ef0123456789}";

        Assert.Equal("{abcdef01-2345-6789-abcd-ef0123456789}", AudioDeviceMonitorService.CanonicalizeDeviceId(mpvId));
        Assert.Equal("{abcdef01-2345-6789-abcd-ef0123456789}", AudioDeviceMonitorService.CanonicalizeDeviceId(renderId));
        Assert.True(AudioDeviceMonitorService.DeviceIdsMatch(mpvId, renderId));
        Assert.False(AudioDeviceMonitorService.DeviceIdsMatch(mpvId, captureId));

        string omittedJson = System.Text.Json.JsonSerializer.Serialize(new EvaluateRouteChangeRequest(AudioSessionRouteEventKinds.DefaultChanged));
        Assert.DoesNotContain("selectedDeviceStillPresent", omittedJson);
        string presentJson = System.Text.Json.JsonSerializer.Serialize(new EvaluateRouteChangeRequest(
            AudioSessionRouteEventKinds.DefaultChanged, SelectedDeviceStillPresent: false));
        Assert.Contains("\"selectedDeviceStillPresent\":false", presentJson);

        if (CoreKernelService.Shared.IsAvailable)
        {
            var removedEv = new AudioDeviceChangeEvent(
                AudioDeviceChangeKind.Removed,
                DeviceId: renderId,
                TimestampUtc: DateTimeOffset.UtcNow,
                PreviousDeviceId: "{0.0.0.00000000}.{99999999-9999-9999-9999-999999999999}",
                PreviousTransport: AudioSessionTransports.BuiltIn);
            var removedRes = AudioDeviceMonitorService.EvaluateRouteChange(
                removedEv, isAnyMediaPlaying: true, selectedDeviceUid: mpvId);
            Assert.True(removedRes.ShouldAutoPause);
            Assert.Equal("selected_device_removed", removedRes.Reason);
            Assert.Contains(removedRes.Commands, c => c.Type == "clearStaleDeviceOverride");
            Assert.Contains(removedRes.Commands, c => c.Type == "autoPauseAll");

            var defaultEv = new AudioDeviceChangeEvent(
                AudioDeviceChangeKind.DefaultChanged,
                DeviceId: "{0.0.0.00000000}.{99999999-9999-9999-9999-999999999999}",
                TimestampUtc: DateTimeOffset.UtcNow,
                PreviousDeviceId: renderId,
                PreviousTransport: AudioSessionTransports.Usb,
                NewTransport: AudioSessionTransports.BuiltIn);
            var stillPresentRes = AudioDeviceMonitorService.EvaluateRouteChange(
                defaultEv, isAnyMediaPlaying: true, selectedDeviceUid: mpvId, selectedDeviceStillPresent: true);
            Assert.DoesNotContain(stillPresentRes.Commands, c => c.Type == "clearStaleDeviceOverride");
            Assert.False(stillPresentRes.ShouldAutoPause);

            var goneRes = AudioDeviceMonitorService.EvaluateRouteChange(
                defaultEv, isAnyMediaPlaying: true, selectedDeviceUid: mpvId, selectedDeviceStillPresent: false);
            Assert.Contains(goneRes.Commands, c => c.Type == "clearStaleDeviceOverride");
            Assert.True(goneRes.ShouldAutoPause);
        }
    }

    private sealed class DummySession(string id, bool playing)
    {
        public string Id { get; } = id;
        public bool Playing { get; } = playing;
    }

    [Fact]
    public async Task WebChannelSessionPool_ConcurrentPutAndNonMutatingAny_IsThreadSafe()
    {
        var pool = new WebChannelSessionPool<DummySession>(maxSessions: 3);
        pool.Put("a", new DummySession("a", playing: false));
        pool.Put("b", new DummySession("b", playing: true));
        var beforeOrder = pool.GetKeysMostRecentFirst();

        // Any must inspect entries without reordering MRU keys.
        Assert.True(pool.Any(s => s.Id == "a"));
        Assert.False(pool.Any(s => s.Id == "missing"));
        Assert.Equal(beforeOrder, pool.GetKeysMostRecentFirst());

        using var cts = new CancellationTokenSource();
        var writer = Task.Run(() =>
        {
            for (int i = 0; i < 400; i++)
            {
                string key = $"ch-{i % 6}";
                pool.Put(key, new DummySession(key, playing: i % 2 == 0));
                if (i % 5 == 0) pool.Remove($"ch-{(i + 2) % 6}", out _);
            }
        });
        var reader = Task.Run(() =>
        {
            while (!cts.IsCancellationRequested)
            {
                _ = pool.Any(s => s.Playing);
                _ = pool.GetKeysMostRecentFirst();
            }
        });

        await writer;
        cts.Cancel();
        await reader;
    }

    [Fact]
    public async Task AudioDeviceMonitorService_RawCallbackEnqueuesOffCallingThreadInFifoOrder()
    {
        const string usbId = "{0.0.0.00000000}.{55555555-5555-5555-5555-555555555555}";
        using var monitor = new AudioDeviceMonitorService(debounceMs: 0);
        int callerThread = Environment.CurrentManagedThreadId;
        var seen = new List<(AudioDeviceChangeKind Kind, string Id, int ThreadId)>();
        var gate = new object();
        var bothReceived = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        bool returnedFromEnqueue = false;
        bool firedSynchronously = false;

        monitor.DeviceChanged += (_, ev) =>
        {
            if (!Volatile.Read(ref returnedFromEnqueue)) firedSynchronously = true;
            lock (gate)
            {
                seen.Add((ev.Kind, ev.DeviceId, Environment.CurrentManagedThreadId));
                if (seen.Count == 2) bothReceived.TrySetResult();
            }
        };

        monitor.EnqueueFromCallback(AudioDeviceChangeKind.Added, usbId);
        monitor.EnqueueFromCallback(AudioDeviceChangeKind.DefaultChanged, usbId);
        Volatile.Write(ref returnedFromEnqueue, true);

        await bothReceived.Task.WaitAsync(TimeSpan.FromSeconds(2));
        Assert.False(firedSynchronously);
        lock (gate)
        {
            Assert.Equal(2, seen.Count);
            Assert.Equal(AudioDeviceChangeKind.Added, seen[0].Kind);
            Assert.Equal(AudioDeviceChangeKind.DefaultChanged, seen[1].Kind);
            Assert.All(seen, item => Assert.NotEqual(callerThread, item.ThreadId));
        }
    }

    [Fact]
    public async Task AudioDeviceMonitorService_W4_NullDefaultCaptureRemovalAndRemovedToDefaultCoalescing()
    {
        const string builtInId = "{0.0.0.00000000}.{11111111-1111-1111-1111-111111111111}";
        const string usbRenderId = "{0.0.0.00000000}.{22222222-2222-2222-2222-222222222222}";
        const string usbCaptureId = "{0.0.1.00000000}.{22222222-2222-2222-2222-222222222222}";
        const string displayId = "{0.0.0.00000000}.{66666666-6666-6666-6666-666666666666}";

        // #58: Empty DefaultChanged (last non-BT output lost) auto-pauses even for USB/Display.
        var lostUsb = new AudioDeviceChangeEvent(
            AudioDeviceChangeKind.DefaultChanged,
            DeviceId: string.Empty,
            TimestampUtc: DateTimeOffset.UtcNow,
            PreviousDeviceId: usbRenderId,
            PreviousTransport: AudioSessionTransports.Usb,
            NewTransport: AudioSessionTransports.Unknown);
        var lostRes = AudioDeviceMonitorService.EvaluateRouteChange(lostUsb, isAnyMediaPlaying: true, selectedDeviceUid: "auto");
        Assert.True(lostRes.ShouldAutoPause);
        Assert.Equal("default_device_lost", lostRes.Reason);
        Assert.Contains(lostRes.Commands, c => c.Type == "autoPauseAll");

        var explicitLostRes = AudioDeviceMonitorService.EvaluateRouteChange(
            lostUsb, isAnyMediaPlaying: true, selectedDeviceUid: usbRenderId, selectedDeviceStillPresent: false);
        Assert.True(explicitLostRes.ShouldAutoPause);
        Assert.Contains(explicitLostRes.Commands, c => c.Type == "clearStaleDeviceOverride");

        var explicitKeptRes = AudioDeviceMonitorService.EvaluateRouteChange(
            lostUsb, isAnyMediaPlaying: true, selectedDeviceUid: displayId, selectedDeviceStillPresent: true);
        Assert.False(explicitKeptRes.ShouldAutoPause);

        // #57: Non-active capture removal must NOT overwrite a pending render removal.
        using (var monitor = new AudioDeviceMonitorService(debounceMs: 60))
        {
            var tcs = new TaskCompletionSource<AudioDeviceChangeEvent>(TaskCreationOptions.RunContinuationsAsynchronously);
            monitor.DeviceChanged += (_, ev) => tcs.TrySetResult(ev);
            monitor.SeedDefaultDevice(builtInId, AudioSessionTransports.BuiltIn);
            monitor.RegisterDeviceTransport(usbRenderId, AudioSessionTransports.Usb);
            monitor.ReportChange(AudioDeviceChangeKind.Removed, usbRenderId);
            monitor.ReportChange(AudioDeviceChangeKind.Removed, usbCaptureId);
            var ev = await tcs.Task.WaitAsync(TimeSpan.FromSeconds(2));
            Assert.Equal(AudioDeviceChangeKind.Removed, ev.Kind);
            Assert.Equal(usbRenderId, ev.DeviceId);
        }

        // #60: Active Removed followed by DefaultChanged preserves origin and keeps DefaultChanged recovery.
        using (var monitor = new AudioDeviceMonitorService(debounceMs: 60))
        {
            var tcs = new TaskCompletionSource<AudioDeviceChangeEvent>(TaskCreationOptions.RunContinuationsAsynchronously);
            monitor.DeviceChanged += (_, ev) => tcs.TrySetResult(ev);
            monitor.SeedDefaultDevice(usbRenderId, AudioSessionTransports.Usb);
            monitor.RegisterDeviceTransport(displayId, AudioSessionTransports.Display);
            monitor.ReportChange(AudioDeviceChangeKind.Removed, usbRenderId);
            monitor.ReportChange(AudioDeviceChangeKind.DefaultChanged, displayId);
            var ev = await tcs.Task.WaitAsync(TimeSpan.FromSeconds(2));
            Assert.Equal(AudioDeviceChangeKind.DefaultChanged, ev.Kind);
            Assert.Equal(usbRenderId, ev.PreviousDeviceId);
            Assert.Equal(AudioSessionTransports.Usb, ev.PreviousTransport);
            Assert.Equal(displayId, ev.DeviceId);
            Assert.Equal(AudioSessionTransports.Display, ev.NewTransport);

            if (CoreKernelService.Shared.IsAvailable)
            {
                var routeRes = AudioDeviceMonitorService.EvaluateRouteChange(
                    ev, isAnyMediaPlaying: true, selectedDeviceUid: "auto", activeWebChannelPlaying: true, usingLibmpv: true);
                Assert.Contains(routeRes.Commands, c => c.Type == "reloadMpvAo");
                Assert.Contains(routeRes.Commands, c => c.Type == "resyncWebAudio");
            }
        }
    }

    [Fact]
    public void NowPlayingArbitrationHelper_W6_MissingCoreAndCinemaOwnerPrecedence()
    {
        // #64: Missing core keeps playing/loaded Cinema in SMTC instead of clearing.
        var playingFallback = NowPlayingArbitrationHelper.ArbitrateWithoutCore(new ArbitrateNowPlayingRequest(
            WorkspaceMode: "cinema", CinemaHasItem: true, CinemaIsPlaying: true));
        Assert.False(playingFallback.ShouldClearNativeCenter);
        Assert.Equal(AudioSessionNowPlayingOwners.Cinema, playingFallback.Owner);
        Assert.Equal(AudioSessionPlaybackStates.Playing, playingFallback.PlaybackState);

        var pausedFallback = NowPlayingArbitrationHelper.ArbitrateWithoutCore(new ArbitrateNowPlayingRequest(
            WorkspaceMode: "cinema", CinemaHasItem: true, CinemaIsPlaying: false));
        Assert.False(pausedFallback.ShouldClearNativeCenter);
        Assert.Equal(AudioSessionNowPlayingOwners.Cinema, pausedFallback.Owner);
        Assert.Equal(AudioSessionPlaybackStates.Paused, pausedFallback.PlaybackState);

        var webFallback = NowPlayingArbitrationHelper.ArbitrateWithoutCore(new ArbitrateNowPlayingRequest(
            WorkspaceMode: "library", CinemaHasItem: true, CinemaIsPlaying: false, WebChannelAudiblePlaying: true));
        Assert.True(webFallback.ShouldClearNativeCenter);

        // #54/#63: ResolveSmtcTarget honors Cinema owner over stale Podcast/WebChannel coordinator snapshot.
        var podcastSnap = new PlaybackSnapshot(
            PlaybackSourceKind.Podcast, "Episode", "Show", null, true, 10, 100, 100, 1.0);
        var cinemaPlayingArb = new ArbitrateNowPlayingResponse(
            AudioSessionNowPlayingOwners.Cinema, null, AudioSessionPlaybackStates.Playing, ShouldClearNativeCenter: false);
        var resolvedPlaying = NowPlayingArbitrationHelper.ResolveSmtcTarget(podcastSnap, cinemaPlayingArb);
        Assert.False(resolvedPlaying.ShouldClear);
        Assert.Equal(PlaybackSourceKind.Cinema, resolvedPlaying.EffectiveSourceKind);
        Assert.True(resolvedPlaying.EffectiveIsPlaying);

        var pausedWebSnap = new PlaybackSnapshot(
            PlaybackSourceKind.WebChannel, "Stream", "Channel", null, false, 0, 0, 100, 1.0);
        var cinemaPausedArb = new ArbitrateNowPlayingResponse(
            AudioSessionNowPlayingOwners.Cinema, null, AudioSessionPlaybackStates.Paused, ShouldClearNativeCenter: false);
        var resolvedPaused = NowPlayingArbitrationHelper.ResolveSmtcTarget(pausedWebSnap, cinemaPausedArb);
        Assert.False(resolvedPaused.ShouldClear);
        Assert.Equal(PlaybackSourceKind.Cinema, resolvedPaused.EffectiveSourceKind);
        Assert.False(resolvedPaused.EffectiveIsPlaying);
    }

    [Fact]
    public void WebChannelAudioScripts_W7_ClearsResyncFlagAsynchronouslyWithSetTimeout()
    {
        string js = WebChannelAudioScripts.ResyncVolumeScript;
        Assert.Contains("setTimeout(", js);
        Assert.Contains(", 0);", js);
        Assert.DoesNotContain("} finally {", js);
        Assert.Contains("__scenaResyncToken", js);
    }
}

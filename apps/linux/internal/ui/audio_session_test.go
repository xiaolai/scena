package ui

import (
	"os"
	"slices"
	"strings"
	"testing"

	"github.com/xiaolai/scena/apps/linux/internal/cefclient"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/mpv"
)

func openTestKernelForUI(t *testing.T) *coreabi.Kernel {
	t.Helper()
	libPath := coreabi.ResolveLibraryPath()
	if libPath == "" {
		t.Skip("libscena_core.so not built yet")
	}
	k, err := coreabi.Open(libPath, `{"platform":"linux"}`)
	if err != nil {
		t.Fatalf("coreabi.Open(%s): %v", libPath, err)
	}
	t.Cleanup(k.Close)
	return k
}

func TestClassifyAudioChannelDelegatesToRustCore(t *testing.T) {
	k := openTestKernelForUI(t)
	prev := coreabi.Shared()
	coreabi.SetShared(k)
	t.Cleanup(func() { coreabi.SetShared(prev) })

	// Known audio slug even with Watching section and empty MediaKind proves Rust KNOWN_AUDIO_SLUGS is used.
	spotify := &models.ChannelInfo{
		Slug:    "spotify",
		Section: models.SectionWatching,
		Descriptor: coreabi.WebChannelDescriptor{
			ID:   "com.scenaplayer.plugin.spotify",
			Name: "Spotify",
		},
	}
	if !ClassifyAudioChannelWithKernel(k, spotify) || !IsAudioChannel(spotify) {
		t.Fatal("expected spotify classified as audio via Rust core")
	}

	xiaoyuzhou := &models.ChannelInfo{
		Slug: "xiaoyuzhou",
		Descriptor: coreabi.WebChannelDescriptor{
			ID:   "com.scenaplayer.plugin.xiaoyuzhou",
			Name: "Xiaoyuzhou",
		},
	}
	if !ClassifyAudioChannelWithKernel(k, xiaoyuzhou) {
		t.Fatal("expected xiaoyuzhou classified as audio via Rust core")
	}

	// Explicit video MediaKind overrides Listening section via Rust precedence rules.
	videoOverride := &models.ChannelInfo{
		Slug:      "custom-video",
		Section:   models.SectionListening,
		MediaKind: "video",
		Descriptor: coreabi.WebChannelDescriptor{
			ID:   "com.scenaplayer.plugin.customvideo",
			Name: "Custom Video",
		},
	}
	if ClassifyAudioChannelWithKernel(k, videoOverride) {
		t.Fatal("expected explicit MediaKind=video to override SectionListening")
	}

	// Fail-closed video default when kernel is nil (no hardcoded local slug list).
	if ClassifyAudioChannelWithKernel(nil, spotify) {
		t.Fatal("expected nil kernel to fail closed as non-audio")
	}

	// Verify net-subtraction invariants: no local slug list in view_webchannel_pool.go and no PlanStageAudio in policy.go.
	poolSrc, err := os.ReadFile("view_webchannel_pool.go")
	if err != nil {
		t.Fatalf("read view_webchannel_pool.go: %v", err)
	}
	for _, forbidden := range []string{`"spotify"`, `"apple-music"`, `"podcast"`, `"music"`} {
		if strings.Contains(string(poolSrc), forbidden) {
			t.Fatalf("view_webchannel_pool.go still contains hardcoded audio token %s", forbidden)
		}
	}
	policySrc, err := os.ReadFile("policy.go")
	if err != nil {
		t.Fatalf("read policy.go: %v", err)
	}
	if strings.Contains(string(policySrc), "func PlanStageAudio(") {
		t.Fatal("legacy PlanStageAudio should be removed from policy.go")
	}
}

func TestAudioSessionStageSwitchAndExclusiveFocus(t *testing.T) {
	k := openTestKernelForUI(t)
	netflix := models.ChannelInfo{
		Slug:      "netflix",
		MediaKind: "video",
		Descriptor: coreabi.WebChannelDescriptor{
			ID:   "com.scenaplayer.plugin.netflix",
			Name: "Netflix",
		},
	}
	spotify := models.ChannelInfo{
		Slug:      "spotify",
		MediaKind: "audio",
		Descriptor: coreabi.WebChannelDescriptor{
			ID:   "com.scenaplayer.plugin.spotify",
			Name: "Spotify",
		},
	}

	var sent []cefclient.Command
	mw := &MainWindow{
		App: &AppController{
			Kernel: k,
		},
		activeRoute:  models.Route{Kind: "channel", ChannelID: "netflix"},
		audioSession: coreabi.DefaultAudioSessionState(),
	}
	mw.WebChannel = &WebChannelView{
		app:           mw.App,
		mw:            mw,
		activeChannel: &netflix,
		activeChannelID: netflix.PluginID(),
		sendCmdFn: func(cmd cefclient.Command) error {
			sent = append(sent, cmd)
			return nil
		},
	}

	// 1. Fast switch away from un-polled video channel (playingSources empty) MUST pause & suspend immediately.
	mw.TransitionAudioSession(channelActivatedEvent(netflix.PluginID(), false))
	sent = nil
	mw.applyAudioExclusionForChannel("local-media", "")
	var pausedNetflix, mutedNetflix bool
	for _, c := range sent {
		if c.Type == "pause_media" && c.ChannelID == netflix.PluginID() {
			pausedNetflix = true
		}
		if c.Type == "mute" && c.ChannelID == netflix.PluginID() && c.Muted != nil && *c.Muted {
			mutedNetflix = true
		}
	}
	if !pausedNetflix || !mutedNetflix {
		t.Fatalf("expected fast switch-away from video channel to pause+mute immediately, got cmds=%+v", sent)
	}

	// 2. Audio channel (Spotify) stays alive when navigating away to library/idle cinema.
	mw.WebChannel.activeChannel = &spotify
	mw.WebChannel.activeChannelID = spotify.PluginID()
	mw.WebChannel.setChannelPlaying(spotify.PluginID(), true)
	mw.TransitionAudioSession(channelActivatedEvent(spotify.PluginID(), true))
	mw.TransitionAudioSession(sourceStartedPlayingEvent(audioSessionSourceWebChannel(spotify.PluginID()), true))
	sent = nil
	mw.applyAudioExclusionForChannel("local-media", "")
	for _, c := range sent {
		if c.Type == "pause_media" && c.ChannelID == spotify.PluginID() {
			t.Fatalf("audio channel must stay alive when navigating to library, got %+v", sent)
		}
	}
	if !mw.WebChannel.hasAudiblePlayingChannel() {
		t.Fatal("expected spotify to remain audibly playing in background")
	}

	// 3. New audible Cinema source pauses background Spotify via Rust audio focus.
	sent = nil
	mw.TransitionAudioSession(sourceStartedPlayingEvent("cinema", true))
	var pausedSpotify bool
	for _, c := range sent {
		if c.Type == "pause_media" && c.ChannelID == spotify.PluginID() {
			pausedSpotify = true
		}
	}
	if !pausedSpotify || mw.WebChannel.hasAudiblePlayingChannel() {
		t.Fatalf("expected audible cinema start to pause background spotify, sent=%+v", sent)
	}
}

func TestMPRISArbitrationOnOpenChannelAndMediaEvents(t *testing.T) {
	k := openTestKernelForUI(t)
	netflix := models.ChannelInfo{
		Slug:      "netflix",
		MediaKind: "video",
		Descriptor: coreabi.WebChannelDescriptor{
			ID:   "com.scenaplayer.plugin.netflix",
			Name: "Netflix",
		},
	}
	spotify := models.ChannelInfo{
		Slug:      "spotify",
		MediaKind: "audio",
		Descriptor: coreabi.WebChannelDescriptor{
			ID:   "com.scenaplayer.plugin.spotify",
			Name: "Spotify",
		},
	}

	mw := &MainWindow{
		App:          &AppController{Kernel: k},
		activeRoute:  models.Route{Kind: "channel", ChannelID: "netflix"},
		audioSession: coreabi.DefaultAudioSessionState(),
		Cinema:       &CinemaView{},
	}
	mw.WebChannel = &WebChannelView{
		app:             mw.App,
		mw:              mw,
		activeChannel:   &netflix,
		activeChannelID: netflix.PluginID(),
		sendCmdFn:       func(cefclient.Command) error { return nil },
	}

	// Opening an idle channel MUST stay Stopped (never premature "Playing").
	mw.WebChannel.syncOpenChannelAudioState(&netflix, "open", false)
	resp, ok := mw.arbitrateNowPlaying()
	if !ok || resp.Owner != coreabi.NowPlayingOwnerNone || resp.PlaybackState != coreabi.NowPlayingStateStopped {
		t.Fatalf("expected Stopped on idle OpenChannel, got ok=%v resp=%+v", ok, resp)
	}

	// Actual audible media event switches arbitration to WebChannel Playing.
	mw.WebChannel.applyMediaPlaybackState(&netflix, true)
	resp, ok = mw.arbitrateNowPlaying()
	if !ok || resp.Owner != coreabi.NowPlayingOwnerWebChannel || resp.PlaybackState != coreabi.NowPlayingStatePlaying || derefString(resp.OwnerChannelID) != netflix.PluginID() {
		t.Fatalf("expected WebChannel Playing after real media event, got ok=%v resp=%+v", ok, resp)
	}

	// Media pause/ended event returns arbitration to Stopped.
	mw.WebChannel.applyMediaPlaybackState(&netflix, false)
	resp, ok = mw.arbitrateNowPlaying()
	if !ok || resp.PlaybackState != coreabi.NowPlayingStateStopped {
		t.Fatalf("expected Stopped after media paused/ended, got ok=%v resp=%+v", ok, resp)
	}

	// Paused Cinema in library MUST yield to playing background Spotify.
	mw.Cinema.activeURI = "/movies/sample.mp4"
	mw.Cinema.isPlaying = false
	mw.activeRoute = models.Route{Kind: "local-media"}
	mw.WebChannel.applyMediaPlaybackState(&spotify, true)
	resp, ok = mw.arbitrateNowPlaying()
	if !ok || resp.Owner != coreabi.NowPlayingOwnerWebChannel || resp.PlaybackState != coreabi.NowPlayingStatePlaying || derefString(resp.OwnerChannelID) != spotify.PluginID() {
		t.Fatalf("paused Cinema must yield to playing background Spotify, got ok=%v resp=%+v", ok, resp)
	}

	// Active Cinema playback wins ownership.
	mw.Cinema.isPlaying = true
	resp, ok = mw.arbitrateNowPlaying()
	if !ok || resp.Owner != coreabi.NowPlayingOwnerCinema || resp.PlaybackState != coreabi.NowPlayingStatePlaying {
		t.Fatalf("playing Cinema must own MPRIS, got ok=%v resp=%+v", ok, resp)
	}
}

func TestRouteChangePropagatesToCEFWebChannelsAndVideoWall(t *testing.T) {
	k := openTestKernelForUI(t)
	var sent []cefclient.Command
	mw := &MainWindow{
		App:          &AppController{Kernel: k},
		activeRoute:  models.Route{Kind: "cinema"},
		audioSession: coreabi.DefaultAudioSessionState(),
		Cinema:       &CinemaView{activeURI: "/movies/a.mp4", isPlaying: true},
		VideoWall:    &VideoWallView{stageActive: true, wallPaused: false},
	}
	mw.WebChannel = &WebChannelView{
		app:             mw.App,
		mw:              mw,
		activeChannelID: "com.scenaplayer.plugin.spotify",
		poolSessions: []coreabi.PoolSessionEntry{
			{ChannelID: "com.scenaplayer.plugin.spotify"},
			{ChannelID: "com.scenaplayer.plugin.youtube"},
		},
		channelPlaying: map[string]bool{
			"com.scenaplayer.plugin.spotify": true,
		},
		sendCmdFn: func(cmd cefclient.Command) error {
			sent = append(sent, cmd)
			return nil
		},
	}

	// Simulate BT -> Display drop arriving from libmpv PollEvents.
	ev := mpv.EventOutcome{
		AudioDeviceLost: "pipewire/bluez_output.AA_BB",
		AudioDeviceNew:  "alsa/hdmi:CARD=NVidia",
		RouteRequest: &coreabi.AudioRouteChangeRequest{
			PrevDeviceUID:     strPtr("pipewire/bluez_output.AA_BB"),
			PrevTransport:     coreabi.AudioTransportBluetooth,
			NewDeviceUID:      strPtr("alsa/hdmi:CARD=NVidia"),
			NewTransport:      coreabi.AudioTransportDisplay,
			EventKind:         coreabi.AudioRouteEventDefaultChanged,
			IsAnyMediaPlaying: true,
			UsingLibmpv:       true,
		},
	}
	mw.HandleAudioRouteChange(ev, nil)

	if mw.Cinema.isPlaying {
		t.Fatal("expected Cinema paused on sink loss")
	}
	if !mw.VideoWall.wallPaused {
		t.Fatal("expected VideoWall paused on sink loss")
	}
	if mw.WebChannel.hasAudiblePlayingChannel() {
		t.Fatal("expected all WebChannels cleared from playing state on sink loss")
	}
	var pausedIDs []string
	var resyncIDs []string
	for _, c := range sent {
		if c.Type == "pause_media" {
			pausedIDs = append(pausedIDs, c.ChannelID)
		}
		if c.Type == "mute" && c.Muted != nil && !*c.Muted {
			resyncIDs = append(resyncIDs, c.ChannelID)
		}
	}
	if !slices.Contains(pausedIDs, "com.scenaplayer.plugin.spotify") || !slices.Contains(pausedIDs, "com.scenaplayer.plugin.youtube") {
		t.Fatalf("expected pause_media propagated to all pooled WebChannels, got %+v", sent)
	}
	if !slices.Contains(resyncIDs, "com.scenaplayer.plugin.spotify") {
		t.Fatalf("expected resyncWebAudio mute sync sent when activeWebChannelPlaying=true, got %+v", sent)
	}
}

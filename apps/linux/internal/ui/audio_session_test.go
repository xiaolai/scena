package ui

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/xiaolai/scena/apps/linux/internal/cefclient"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/mpv"
	"github.com/xiaolai/scena/apps/linux/internal/state"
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

func TestAuditFixesWebChannelPlaybackEvictionHiddenMuteAndRecovery(t *testing.T) {
	k := openTestKernelForUI(t)
	spotify := models.ChannelInfo{
		Slug:      "spotify",
		MediaKind: "audio",
		Descriptor: coreabi.WebChannelDescriptor{
			ID:      "com.scenaplayer.plugin.spotify",
			Name:    "Spotify",
			HomeURL: "https://open.spotify.com/",
		},
	}
	netflix := models.ChannelInfo{
		Slug:      "netflix",
		MediaKind: "video",
		Descriptor: coreabi.WebChannelDescriptor{
			ID:      "com.scenaplayer.plugin.netflix",
			Name:    "Netflix",
			HomeURL: "https://www.netflix.com/browse",
		},
	}

	var sent []cefclient.Command
	tmpDir := t.TempDir()
	mw := &MainWindow{
		App: &AppController{
			Kernel: k,
			Prefs:  state.NewPreferencesStore(tmpDir, tmpDir),
			Catalog: &state.ChannelCatalog{
				Channels: []models.ChannelInfo{spotify, netflix},
			},
		},
		activeRoute:  models.Route{Kind: "channel", ChannelID: "spotify"},
		audioSession: coreabi.DefaultAudioSessionState(),
		Cinema:       &CinemaView{},
	}
	wc := &WebChannelView{
		app:             mw.App,
		mw:              mw,
		activeChannel:   &spotify,
		activeChannelID: spotify.PluginID(),
		poolSessions: []coreabi.PoolSessionEntry{
			{ChannelID: spotify.PluginID()},
			{ChannelID: netflix.PluginID()},
		},
		sendCmdFn: func(cmd cefclient.Command) error {
			sent = append(sent, cmd)
			return nil
		},
	}
	mw.WebChannel = wc

	// Finding #24 [P0]: Spotify home URL matches no watch-history pattern, yet recordMediaEvent MUST track playing=true/false.
	wc.recordMediaEvent(cefclient.Event{
		Type:      "media",
		ChannelID: spotify.PluginID(),
		URL:       "https://open.spotify.com/",
		Playing:   cefclient.BoolPtr(true),
	})
	if !wc.channelPlaying[spotify.PluginID()] || !slices.Contains(mw.audioSession.PlayingSources, audioSessionSourceWebChannel(spotify.PluginID())) {
		t.Fatalf("expected home URL playback tracked in channelPlaying and Rust state, playing=%+v sources=%+v", wc.channelPlaying, mw.audioSession.PlayingSources)
	}
	resp, ok := mw.arbitrateNowPlaying()
	if !ok || resp.Owner != coreabi.NowPlayingOwnerWebChannel || derefString(resp.OwnerChannelID) != spotify.PluginID() {
		t.Fatalf("expected Spotify home URL playback to own MPRIS, got ok=%v resp=%+v", ok, resp)
	}

	// Findings #17/#26: MPRIS Pause while on Local Media or idle Netflix MUST target background Spotify owner.
	mw.activeRoute = models.Route{Kind: "local-media"}
	mw.activeMediaStage = "cinema"
	sent = nil
	mw.ActiveStageSetPaused(true)
	var pausedSpotify, pausedNetflix bool
	for _, c := range sent {
		if c.Type == "pause_media" && c.ChannelID == spotify.PluginID() {
			pausedSpotify = true
		}
		if c.Type == "pause_media" && c.ChannelID == netflix.PluginID() {
			pausedNetflix = true
		}
	}
	if !pausedSpotify || pausedNetflix {
		t.Fatalf("expected MPRIS Pause on Local Media to target Spotify only, got %+v", sent)
	}

	// Same check when idle Netflix is visible (Spotify resumed & unmuted after Pause above).
	wc.muteChannelForSession(spotify.PluginID(), false)
	wc.recordMediaEvent(cefclient.Event{Type: "media", ChannelID: spotify.PluginID(), URL: "https://open.spotify.com/", Playing: cefclient.BoolPtr(true)})
	wc.activeChannel = &netflix
	wc.activeChannelID = netflix.PluginID()
	mw.activeRoute = models.Route{Kind: "channel", ChannelID: "netflix"}
	mw.activeMediaStage = "webchannel"
	sent = nil
	mw.ActiveStagePlayPause()
	var toggledSpotify, toggledNetflix bool
	for _, c := range sent {
		if c.Type == "toggle_play_pause" && c.ChannelID == spotify.PluginID() {
			toggledSpotify = true
		}
		if c.Type == "toggle_play_pause" && c.ChannelID == netflix.PluginID() {
			toggledNetflix = true
		}
	}
	if !toggledSpotify || toggledNetflix {
		t.Fatalf("expected MPRIS PlayPause with idle Netflix visible to toggle background Spotify, got %+v", sent)
	}

	// Finding #24: Pause reported on non-history URL clears stale Playing state.
	wc.recordMediaEvent(cefclient.Event{Type: "media", ChannelID: spotify.PluginID(), URL: "https://open.spotify.com/", Playing: cefclient.BoolPtr(true)})
	if !wc.channelPlaying[spotify.PluginID()] || !slices.Contains(mw.audioSession.PlayingSources, audioSessionSourceWebChannel(spotify.PluginID())) {
		t.Fatalf("expected Spotify playing in Go and Rust before pause check, playing=%+v sources=%+v", wc.channelPlaying, mw.audioSession.PlayingSources)
	}
	wc.recordMediaEvent(cefclient.Event{Type: "media", ChannelID: spotify.PluginID(), URL: "https://open.spotify.com/", Playing: cefclient.BoolPtr(false)})
	if wc.channelPlaying[spotify.PluginID()] || slices.Contains(mw.audioSession.PlayingSources, audioSessionSourceWebChannel(spotify.PluginID())) {
		t.Fatalf("expected pause on home URL to clear playing state, playing=%+v sources=%+v", wc.channelPlaying, mw.audioSession.PlayingSources)
	}

	// Finding #25: channel_evicted / channel_closed clears channelPlaying and Rust playing_sources.
	wc.recordMediaEvent(cefclient.Event{Type: "media", ChannelID: spotify.PluginID(), URL: "https://open.spotify.com/", Playing: cefclient.BoolPtr(true)})
	if !wc.channelPlaying[spotify.PluginID()] || !slices.Contains(mw.audioSession.PlayingSources, audioSessionSourceWebChannel(spotify.PluginID())) {
		t.Fatalf("expected Spotify playing in Go and Rust before eviction check, playing=%+v sources=%+v", wc.channelPlaying, mw.audioSession.PlayingSources)
	}
	wc.handlePoolChannelRemoved(spotify.PluginID())
	if wc.channelPlaying[spotify.PluginID()] || slices.Contains(mw.audioSession.PlayingSources, audioSessionSourceWebChannel(spotify.PluginID())) {
		t.Fatalf("expected evicted channel cleared from playing state, playing=%+v sources=%+v", wc.channelPlaying, mw.audioSession.PlayingSources)
	}

	// Finding #11/#16: SuspendWebMedia(false) resumes AudioContext; unmute forwards EnsureNonZeroVolume + ResyncVolume.
	sent = nil
	mw.TransitionAudioSession(channelActivatedEvent(netflix.PluginID(), false))
	var sawResumeCtx bool
	for _, c := range sent {
		if c.Type == "resume_audio_context" && c.ChannelID == netflix.PluginID() {
			sawResumeCtx = true
		}
	}
	if !sawResumeCtx {
		t.Fatalf("expected ChannelActivated / SuspendWebMedia(false) to emit resume_audio_context, got %+v", sent)
	}
	sent = nil
	mw.TransitionAudioSession(userMuteToggledEvent(netflix.PluginID(), true))
	mw.TransitionAudioSession(userMuteToggledEvent(netflix.PluginID(), false))
	var sawEnsureVol, sawResyncVol bool
	for _, c := range sent {
		if c.Type == "ensure_nonzero_volume" && c.ChannelID == netflix.PluginID() && c.FallbackVolume != nil && *c.FallbackVolume > 0 {
			sawEnsureVol = true
		}
		if c.Type == "resync_volume" && c.ChannelID == netflix.PluginID() {
			sawResyncVol = true
		}
	}
	if !sawEnsureVol || !sawResyncVol {
		t.Fatalf("expected unmute to forward ensure_nonzero_volume and resync_volume, got %+v", sent)
	}

	// Finding #15: ResyncWebAudio preserves hidden-to-tray mute while mw.hiddenMutedWeb=true.
	wc.activeChannelID = netflix.PluginID()
	wc.backgroundMuted = true
	mw.hiddenMutedWeb = true
	sent = nil
	wc.ResyncWebAudio()
	var keptMuted bool
	for _, c := range sent {
		if c.Type == "mute" && c.ChannelID == netflix.PluginID() {
			if c.Muted == nil || !*c.Muted {
				t.Fatalf("ResyncWebAudio dropped hidden-to-tray mute: %+v", c)
			}
			keptMuted = true
		}
	}
	if !keptMuted || !wc.backgroundMuted {
		t.Fatalf("expected ResyncWebAudio to keep active hidden channel muted, sent=%+v backgroundMuted=%v", sent, wc.backgroundMuted)
	}
}

func TestAuditFixesCinemaAndVideoWallOwnership(t *testing.T) {
	k := openTestKernelForUI(t)
	spotify := models.ChannelInfo{
		Slug:      "spotify",
		MediaKind: "audio",
		Descriptor: coreabi.WebChannelDescriptor{
			ID:   "com.scenaplayer.plugin.spotify",
			Name: "Spotify",
		},
	}

	p, err := mpv.NewCore(320, 180)
	if err != nil {
		t.Fatalf("mpv.NewCore: %v", err)
	}
	defer p.Close()

	mw := &MainWindow{
		App:          &AppController{Kernel: k},
		activeRoute:  models.Route{Kind: "local-media"},
		audioSession: coreabi.DefaultAudioSessionState(),
		Cinema:       &CinemaView{player: p, activeURI: ""},
	}
	mw.WebChannel = &WebChannelView{
		app:             mw.App,
		mw:              mw,
		activeChannel:   &spotify,
		activeChannelID: spotify.PluginID(),
		sendCmdFn:       func(cefclient.Command) error { return nil },
	}
	mw.Cinema.mw = mw
	mw.Cinema.app = mw.App

	// Finding #30: Empty Cinema SetPaused(false) must NOT steal focus from playing Spotify.
	mw.WebChannel.applyMediaPlaybackState(&spotify, true)
	mw.Cinema.SetPaused(false)
	if mw.Cinema.isPlaying || !mw.WebChannel.channelPlaying[spotify.PluginID()] {
		t.Fatalf("empty Cinema must not steal focus on Play, cinemaPlaying=%v webPlaying=%+v", mw.Cinema.isPlaying, mw.WebChannel.channelPlaying)
	}

	// Finding #31: Muted Cinema passes isAudible=false so background Spotify stays playing.
	mw.Cinema.muted = true
	mw.TransitionAudioSession(sourceStartedPlayingEvent("cinema", !mw.Cinema.IsMuted()))
	if !mw.WebChannel.channelPlaying[spotify.PluginID()] {
		t.Fatal("muted Cinema start must preserve background Spotify playback")
	}

	// Finding #20: Cinema queue capabilities computed accurately for MPRIS restore.
	mw.Cinema.SetQueue([]string{"/a.mp4", "/b.mp4"}, 0)
	canNext, canPrev := mw.Cinema.queueCapabilities()
	if !canNext || canPrev {
		t.Fatalf("expected queueCapabilities=(true,false) at idx 0 of 2, got (%v,%v)", canNext, canPrev)
	}
	mw.Cinema.SetQueue([]string{"/a.mp4", "/b.mp4"}, 1)
	canNext, canPrev = mw.Cinema.queueCapabilities()
	if canNext || !canPrev {
		t.Fatalf("expected queueCapabilities=(false,true) at idx 1 of 2, got (%v,%v)", canNext, canPrev)
	}

	// Finding #19: Muted Wall page (activeTileID belongs to another page) must NOT claim ownership.
	wp, err := mpv.NewCore(320, 180)
	if err != nil {
		t.Fatalf("mpv.NewCore(wall): %v", err)
	}
	defer wp.Close()

	vw := &VideoWallView{
		app:          mw.App,
		mw:           mw,
		stageActive:  true,
		wallPaused:   false,
		activeTileID: "page1-tile",
		pageTiles:    []models.TubeWallTile{{ID: "page2-tile", Title: "Page 2 Muted", IsAudioOn: false}},
	}
	vw.slots[0] = &wallSlot{player: wp, hasError: false}
	mw.VideoWall = vw
	if vw.IsActivelyPlaying() {
		t.Fatal("muted Wall page with off-page activeTileID must not report IsActivelyPlaying")
	}
	mw.activeRoute = models.Route{Kind: "videowall"}
	mw.Cinema.activeURI = ""
	mw.Cinema.isPlaying = false
	resp, ok := mw.arbitrateNowPlaying()
	if !ok || resp.Owner == coreabi.NowPlayingOwnerWall {
		t.Fatalf("muted Wall page must not claim MPRIS ownership, got ok=%v resp=%+v", ok, resp)
	}

	// Finding #33: Failed Wall tile cannot claim or retain playing ownership via SelectAudioTile.
	healthyP, err := mpv.NewCore(320, 180)
	if err != nil {
		t.Fatalf("mpv.NewCore(healthy): %v", err)
	}
	defer healthyP.Close()
	vw.tiles = []models.TubeWallTile{
		{ID: "failed-tile", Title: "Broken"},
		{ID: "healthy-tile", Title: "Healthy", IsAudioOn: true},
	}
	vw.pageTiles = []models.TubeWallTile{
		{ID: "failed-tile", Title: "Broken", IsAudioOn: false},
		{ID: "healthy-tile", Title: "Healthy", IsAudioOn: true},
	}
	vw.activeTileID = "healthy-tile"
	vw.slots[0] = &wallSlot{player: wp, hasError: true}
	vw.slots[1] = &wallSlot{player: healthyP, hasError: false}
	vw.SelectAudioTile("failed-tile")
	if vw.activeTileID != "healthy-tile" || !vw.pageTiles[1].IsAudioOn || vw.pageTiles[0].IsAudioOn {
		t.Fatalf("SelectAudioTile on failed slot must leave healthy slot active, active=%q pageTiles=%+v", vw.activeTileID, vw.pageTiles)
	}
	// If active slot itself becomes errored, IsActivelyPlaying drops to false immediately.
	vw.slots[1].hasError = true
	if vw.IsActivelyPlaying() {
		t.Fatal("errored active Wall tile must not retain IsActivelyPlaying ownership")
	}

	// Finding #32: Adding first audible local tile routes through audio-session arbitration and pauses competing audio.
	mw.WebChannel.applyMediaPlaybackState(&spotify, true)
	vw.activeTileID = "healthy-tile"
	vw.slots[1].hasError = false
	vw.syncAddTileAudioSession(false)
	if mw.WebChannel.channelPlaying[spotify.PluginID()] || !slices.Contains(mw.audioSession.PlayingSources, "wall") {
		t.Fatalf("expected first Wall tile arbitration to pause background Spotify and claim wall focus, web=%+v sources=%+v", mw.WebChannel.channelPlaying, mw.audioSession.PlayingSources)
	}
}

func TestTier1LinuxAudioSessionFixes(t *testing.T) {
	k := openTestKernelForUI(t)
	tmpDir := t.TempDir()
	spotify := models.ChannelInfo{
		Slug:      "spotify",
		MediaKind: "audio",
		Descriptor: coreabi.WebChannelDescriptor{
			ID:              "com.scenaplayer.plugin.spotify",
			Name:            "Spotify",
			HomeURL:         "https://open.spotify.com/",
			AllowedHosts:    []string{"open.spotify.com"},
			HistoryPatterns: []string{"/track/"},
		},
	}
	var sent []cefclient.Command
	prefs := state.NewPreferencesStore(tmpDir, tmpDir)
	hist := state.NewWatchHistoryStore(k, filepath.Join(tmpDir, "history.json"))
	mw := &MainWindow{
		App: &AppController{
			Kernel:  k,
			Prefs:   prefs,
			History: hist,
			Catalog: &state.ChannelCatalog{Channels: []models.ChannelInfo{spotify}},
		},
		activeRoute:  models.Route{Kind: "channel", ChannelID: "spotify"},
		activeMediaStage: "webchannel",
		audioSession: coreabi.DefaultAudioSessionState(),
		Cinema:       &CinemaView{},
	}
	wc := &WebChannelView{
		app:             mw.App,
		mw:              mw,
		activeChannel:   &spotify,
		activeChannelID: spotify.PluginID(),
		sendCmdFn: func(c cefclient.Command) error {
			sent = append(sent, c)
			return nil
		},
	}
	mw.WebChannel = wc

	// L1 (#31): MPRIS Pause mutes host; subsequent PlayPause on unmuted user pref clears host mute before toggle.
	wc.recordMediaEvent(cefclient.Event{Type: "media", ChannelID: spotify.PluginID(), URL: "https://open.spotify.com/", Playing: cefclient.BoolPtr(true)})
	mw.ActiveStageSetPaused(true)
	if !wc.isChannelMuted(spotify.PluginID()) {
		t.Fatal("expected MPRIS Pause to apply CEF host mute")
	}
	sent = nil
	mw.ActiveStagePlayPause()
	var unmuted, toggled bool
	unmuteIdx, toggleIdx := -1, -1
	for i, c := range sent {
		if c.Type == "mute" && c.ChannelID == spotify.PluginID() && c.Muted != nil && !*c.Muted {
			unmuted, unmuteIdx = true, i
		}
		if c.Type == "toggle_play_pause" && c.ChannelID == spotify.PluginID() {
			toggled, toggleIdx = true, i
		}
	}
	if !unmuted || !toggled || unmuteIdx > toggleIdx || wc.isChannelMuted(spotify.PluginID()) {
		t.Fatalf("expected PlayPause to clear CEF host mute before toggle_play_pause, sent=%+v", sent)
	}

	// L5 (#46): browser-muted playback must not claim audible ownership.
	mw.ActiveStageSetPaused(true)
	wc.recordMediaEvent(cefclient.Event{Type: "media", ChannelID: spotify.PluginID(), URL: "https://open.spotify.com/", Playing: cefclient.BoolPtr(true)})
	if wc.audiblePlayingChannelID() != "" {
		t.Fatalf("browser-muted channel must not claim audible ownership, got %q", wc.audiblePlayingChannelID())
	}
	wc.muteChannelForSession(spotify.PluginID(), false)

	// L3 (#22, #23, #50): repeat playing=true does not increment PlayCount; subframe/empty title never overwrites metadata.
	wc.recordMediaEvent(cefclient.Event{Type: "media", ChannelID: spotify.PluginID(), URL: "https://open.spotify.com/track/abc123", Title: "Blue in Green", Playing: cefclient.BoolPtr(true)})
	wc.recordMediaEvent(cefclient.Event{Type: "media", ChannelID: spotify.PluginID(), URL: "https://open.spotify.com/track/abc123", Title: "Blue in Green", Playing: cefclient.BoolPtr(true)})
	wc.recordMediaEvent(cefclient.Event{Type: "media", ChannelID: spotify.PluginID(), URL: "https://open.spotify.com/track/abc123", Playing: cefclient.BoolPtr(true), Subframe: true})
	wc.recordMediaEvent(cefclient.Event{Type: "media", ChannelID: spotify.PluginID(), URL: "https://open.spotify.com/track/abc123", Playing: cefclient.BoolPtr(true)})
	if meta := wc.lastWebMeta[spotify.PluginID()]; meta.title != "Blue in Green" {
		t.Fatalf("expected metadata title preserved, got %q", meta.title)
	}
	entries := hist.Entries()
	if len(entries) != 1 || entries[0].Title != "Blue in Green" || entries[0].PlayCount != 1 {
		t.Fatalf("expected single history entry with PlayCount=1, got %+v", entries)
	}

	// L5 (#32): tray mute remembers Spotify so second toggle unmutes Spotify instead of falling through to Cinema.
	mw.activeRoute = models.Route{Kind: "local-media"}
	mw.activeMediaStage = "cinema"
	owner, chID := mw.resolvedTrayMuteOwner()
	if owner != coreabi.NowPlayingOwnerWebChannel || chID != spotify.PluginID() {
		t.Fatalf("expected first tray mute owner=spotify, got %s %q", owner, chID)
	}
	mw.toggleWebChannelMuteByID(chID)
	owner2, chID2 := mw.resolvedTrayMuteOwner()
	if owner2 != coreabi.NowPlayingOwnerWebChannel || chID2 != spotify.PluginID() {
		t.Fatalf("expected second tray mute owner=spotify (unmute), got %s %q", owner2, chID2)
	}
	mw.toggleWebChannelMuteByID(chID2)
	if wc.isChannelMuted(spotify.PluginID()) {
		t.Fatal("expected second tray toggle to unmute Spotify")
	}

	// L5 (#38/#40) + L4 (#41): SetStageActive(true) unmutes active tile; hasPlayingSlot tracks muted page playback; HeatDirector ignores paused Wall.
	wp, err := mpv.NewCore(320, 180)
	if err != nil {
		t.Fatalf("mpv.NewCore: %v", err)
	}
	defer wp.Close()
	vw := &VideoWallView{
		app:          mw.App,
		mw:           mw,
		stageActive:  false,
		wallPaused:   false,
		activeTileID: "t1",
		tiles:        []models.TubeWallTile{{ID: "t1", Title: "T1"}, {ID: "t2", Title: "T2"}},
		pageTiles:    []models.TubeWallTile{{ID: "t1", Title: "T1", IsAudioOn: false}, {ID: "t2", Title: "T2", IsAudioOn: false}},
	}
	vw.slots[0] = &wallSlot{player: wp, hasError: false}
	vw.slots[1] = &wallSlot{player: wp, hasError: false, heatCurve: []float64{1, 1}}
	vw.SetStageActive(true)
	if !vw.pageTiles[0].IsAudioOn || !vw.hasAudibleActiveTile() {
		t.Fatalf("expected SetStageActive(true) to unmute active tile t1, pageTiles=%+v", vw.pageTiles)
	}
	vw.activeTileID = "other-page-tile"
	vw.pageTiles[0].IsAudioOn = false
	if vw.IsActivelyPlaying() || !vw.hasPlayingSlot() {
		t.Fatalf("expected muted playing page to have IsActivelyPlaying=false and hasPlayingSlot=true")
	}
	vw.wallPaused = true
	vw.heatDirector = true
	vw.activeTileID = "t1"
	vw.runHeatDirector()
	if !vw.wallPaused || vw.activeTileID != "t1" {
		t.Fatal("expected runHeatDirector to no-op while wallPaused=true")
	}
}

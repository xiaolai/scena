package cefclient

import (
	"bytes"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestIPCFrameRoundTripAndNoAmpEscape(t *testing.T) {
	var buf bytes.Buffer
	in := Command{
		Type:         "open",
		ChannelID:    "com.scenaplayer.plugin.youtube",
		StoreUUID:    "12345678-1234-1234-1234-1234567890ab",
		URL:          "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s",
		AllowedHosts: []string{"youtube.com"},
		Width:        1024,
		Height:       640,
	}
	if err := WriteMessage(&buf, in); err != nil {
		t.Fatalf("WriteMessage: %v", err)
	}
	if strings.Contains(buf.String(), `\u0026`) {
		t.Fatalf("expected raw '&' without HTML escaping, got %q", buf.String())
	}
	var out Command
	if err := ReadMessage(&buf, &out); err != nil {
		t.Fatalf("ReadMessage: %v", err)
	}
	if out.URL != in.URL || out.Width != in.Width || out.ChannelID != in.ChannelID {
		t.Fatalf("mismatch: got %+v want %+v", out, in)
	}
}

func TestWidevineDiscoveryAbsentAndConfigured(t *testing.T) {
	tmp := t.TempDir()
	// Use injected candidate list so host Chrome/Firefox installs never cause false failures.
	st := DiscoverWidevineCDMInDirs([]CandidateDir{
		{Dir: filepath.Join(tmp, "missing"), Source: "User configured"},
		{Dir: filepath.Join(tmp, "empty"), Source: "Scena user directory"},
	})
	if st.Found {
		t.Fatalf("expected absent Widevine CDM for empty dirs, got %+v", st)
	}

	cdmDir := filepath.Join(tmp, "cdm")
	if err := os.MkdirAll(cdmDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(cdmDir, "libwidevinecdm.so"), []byte("stub"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(cdmDir, "manifest.json"), []byte(`{"version":"4.10.2891.0"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	found := DiscoverWidevineCDMInDirs([]CandidateDir{{Dir: cdmDir, Source: "User configured"}})
	if !found.Found || found.Version != "4.10.2891.0" || found.Source != "User configured" {
		t.Fatalf("expected configured CDM discovered, got %+v", found)
	}
}

func TestExplicitFalseSerializedOnWire(t *testing.T) {
	var buf bytes.Buffer
	in := Command{
		Type:     "mute",
		Muted:    BoolPtr(false),
		DarkMode: BoolPtr(false),
	}
	if err := WriteMessage(&buf, in); err != nil {
		t.Fatalf("WriteMessage: %v", err)
	}
	wire := buf.String()
	if !strings.Contains(wire, `"muted":false`) {
		t.Fatalf("expected explicit muted:false on wire, got %q", wire)
	}
	if !strings.Contains(wire, `"darkMode":false`) {
		t.Fatalf("expected explicit darkMode:false on wire, got %q", wire)
	}
	var out Command
	if err := ReadMessage(&buf, &out); err != nil {
		t.Fatalf("ReadMessage: %v", err)
	}
	if out.Muted == nil || *out.Muted != false {
		t.Fatalf("expected Muted=false pointer decoded, got %+v", out.Muted)
	}
	if out.DarkMode == nil || *out.DarkMode != false {
		t.Fatalf("expected DarkMode=false pointer decoded, got %+v", out.DarkMode)
	}

	var findBuf bytes.Buffer
	findCmd := Command{
		Type:     "find_in_page",
		Query:    "scena",
		Forward:  BoolPtr(false),
		FindNext: true,
	}
	if err := WriteMessage(&findBuf, findCmd); err != nil {
		t.Fatalf("WriteMessage find_in_page: %v", err)
	}
	if !strings.Contains(findBuf.String(), `"forward":false`) {
		t.Fatalf("expected explicit forward:false on wire, got %q", findBuf.String())
	}
	var findOut Command
	if err := ReadMessage(&findBuf, &findOut); err != nil {
		t.Fatalf("ReadMessage find_in_page: %v", err)
	}
	if findOut.Forward == nil || *findOut.Forward != false {
		t.Fatalf("expected Forward=false pointer decoded, got %+v", findOut.Forward)
	}
}

func TestReadFrameBGRADoubleBufferAndInvalidSlot(t *testing.T) {
	tmp := filepath.Join(t.TempDir(), "osr.bgra")
	const w, h = 2, 2
	stride := w * 4
	frameSize := stride * h
	buf := make([]byte, frameSize*2)
	for i := 0; i < frameSize; i++ {
		buf[i] = 0x11
		buf[frameSize+i] = 0x22
	}
	if err := os.WriteFile(tmp, buf, 0o600); err != nil {
		t.Fatal(err)
	}
	c := &Client{shmPath: tmp}
	f0, err := c.ReadFrameBGRA("", w, h, stride, 0)
	if err != nil || len(f0) != frameSize || f0[0] != 0x11 {
		t.Fatalf("slot 0 mismatch: err=%v len=%d b0=%x", err, len(f0), f0[0])
	}
	f1, err := c.ReadFrameBGRA("", w, h, stride, 1)
	if err != nil || len(f1) != frameSize || f1[0] != 0x22 {
		t.Fatalf("slot 1 mismatch: err=%v len=%d b0=%x", err, len(f1), f1[0])
	}
	if _, err := c.ReadFrameBGRA("", w, h, stride, 2); err == nil {
		t.Fatal("expected invalid bufferIndex=2 rejected")
	}
	// Symlink must be refused by O_NOFOLLOW.
	link := filepath.Join(t.TempDir(), "link.bgra")
	if err := os.Symlink(tmp, link); err == nil {
		if _, err := c.ReadFrameBGRA(link, w, h, stride, 0); err == nil {
			t.Fatal("expected symlink SHM file rejected by O_NOFOLLOW")
		}
	}
}

func TestFullscreenEventDispatchAndExitCommand(t *testing.T) {
	server, clientConn := net.Pipe()
	defer server.Close()
	defer clientConn.Close()

	events := make(chan Event, 2)
	done := make(chan struct{})
	cli := &Client{
		conn: clientConn,
		onEvent: func(_ *Client, ev Event) {
			events <- ev
		},
	}
	go func() {
		defer close(done)
		cli.readLoop(clientConn)
	}()

	const chID = "com.scenaplayer.plugin.youtube"
	if err := WriteMessage(server, Event{Type: "fullscreen", ChannelID: chID, Fullscreen: true}); err != nil {
		t.Fatalf("write enter: %v", err)
	}
	if err := WriteMessage(server, Event{Type: "fullscreen", ChannelID: chID, Fullscreen: false}); err != nil {
		t.Fatalf("write exit: %v", err)
	}

	ev1 := <-events
	if ev1.Type != "fullscreen" || !ev1.Fullscreen || ev1.ChannelID != chID {
		t.Fatalf("unexpected enter event: %+v", ev1)
	}
	ev2 := <-events
	if ev2.Type != "fullscreen" || ev2.Fullscreen || ev2.ChannelID != chID {
		t.Fatalf("unexpected exit event: %+v", ev2)
	}

	var nilClient *Client
	if err := nilClient.ExitFullscreen(); err == nil {
		t.Fatal("expected nil client ExitFullscreen to return error")
	}

	cmdCh := make(chan Command, 1)
	go func() {
		var cmd Command
		if err := ReadMessage(server, &cmd); err == nil {
			cmdCh <- cmd
		}
		_ = server.Close()
	}()
	if err := cli.ExitFullscreen(); err != nil {
		t.Fatalf("ExitFullscreen: %v", err)
	}
	cmd := <-cmdCh
	if cmd.Type != "exit_fullscreen" {
		t.Fatalf("expected exit_fullscreen command, got %+v", cmd)
	}
	<-done
}

type fakeDirEntry struct {
	name string
}

func (d fakeDirEntry) Name() string               { return d.name }
func (d fakeDirEntry) IsDir() bool                { return true }
func (d fakeDirEntry) Type() os.FileMode          { return os.ModeDir }
func (d fakeDirEntry) Info() (os.FileInfo, error) { return nil, os.ErrNotExist }

func TestWidevineFlatpakSnapAndEdgeCandidatePaths(t *testing.T) {
	home := "/home/tester"
	fakeTree := map[string][]os.DirEntry{
		filepath.Join(home, ".var/app/org.mozilla.firefox/.mozilla/firefox"): {
			fakeDirEntry{name: "abc.default-release"},
		},
		filepath.Join(home, ".var/app/org.mozilla.firefox/.mozilla/firefox/abc.default-release/gmp-widevinecdm"): {
			fakeDirEntry{name: "4.10.2891.0"},
		},
		filepath.Join(home, "snap/firefox/common/.mozilla/firefox"): {
			fakeDirEntry{name: "xyz.default"},
		},
		filepath.Join(home, "snap/firefox/common/.mozilla/firefox/xyz.default/gmp-widevinecdm"): {
			fakeDirEntry{name: "4.10.2891.0"},
		},
		filepath.Join(home, ".var/app/com.google.Chrome/config/google-chrome/WidevineCdm"): {
			fakeDirEntry{name: "4.10.2891.0"},
		},
		filepath.Join(home, "snap/chromium/common/chromium/WidevineCdm"): {
			fakeDirEntry{name: "4.10.2891.0"},
		},
	}
	readDir := func(p string) ([]os.DirEntry, error) {
		if entries, ok := fakeTree[p]; ok {
			return entries, nil
		}
		return nil, os.ErrNotExist
	}
	cands := candidatePathsForHome(home, "", "", readDir)
	has := func(dir string) bool {
		for _, c := range cands {
			if c.Dir == dir {
				return true
			}
		}
		return false
	}
	wantDirs := []string{
		"/opt/microsoft/msedge/WidevineCdm",
		filepath.Join(home, ".config/microsoft-edge/WidevineCdm"),
		filepath.Join(home, ".var/app/com.google.Chrome/config/google-chrome/WidevineCdm/4.10.2891.0"),
		filepath.Join(home, ".var/app/com.microsoft.Edge/config/microsoft-edge/WidevineCdm"),
		filepath.Join(home, ".var/app/org.mozilla.firefox/.mozilla/firefox/abc.default-release/gmp-widevinecdm/4.10.2891.0"),
		filepath.Join(home, "snap/firefox/common/.mozilla/firefox/xyz.default/gmp-widevinecdm/4.10.2891.0"),
		filepath.Join(home, "snap/chromium/common/chromium/WidevineCdm/4.10.2891.0"),
	}
	for _, wd := range wantDirs {
		if !has(wd) {
			t.Errorf("missing expected Widevine candidate dir: %s", wd)
		}
	}
}

func TestCloseChannelCommandAndPoolEventRoundTrip(t *testing.T) {
	var nilClient *Client
	if err := nilClient.CloseChannel("com.scenaplayer.plugin.youtube"); err == nil {
		t.Fatal("expected nil client CloseChannel error")
	}

	server, clientConn := net.Pipe()
	defer server.Close()
	defer clientConn.Close()

	cli := &Client{conn: clientConn}
	if err := cli.CloseChannel(""); err == nil {
		t.Fatal("expected empty channelID CloseChannel error")
	}

	cmdCh := make(chan Command, 1)
	go func() {
		var cmd Command
		if err := ReadMessage(server, &cmd); err == nil {
			cmdCh <- cmd
		}
	}()
	const chID = "com.scenaplayer.plugin.bilibili"
	if err := cli.CloseChannel(chID); err != nil {
		t.Fatalf("CloseChannel: %v", err)
	}
	cmd := <-cmdCh
	if cmd.Type != "close_channel" || cmd.ChannelID != chID {
		t.Fatalf("unexpected close_channel command: %+v", cmd)
	}

	var buf bytes.Buffer
	if err := WriteMessage(&buf, Event{Type: "channel_switched", ChannelID: chID, Reused: true}); err != nil {
		t.Fatalf("WriteMessage event: %v", err)
	}
	var ev Event
	if err := ReadMessage(&buf, &ev); err != nil {
		t.Fatalf("ReadMessage event: %v", err)
	}
	if ev.Type != "channel_switched" || ev.ChannelID != chID || !ev.Reused {
		t.Fatalf("unexpected channel_switched event: %+v", ev)
	}

	var swBuf bytes.Buffer
	if err := WriteMessage(&swBuf, Command{Type: "switch_channel", ChannelID: chID, Navigate: true}); err != nil {
		t.Fatalf("WriteMessage switch_channel: %v", err)
	}
	var swCmd Command
	if err := ReadMessage(&swBuf, &swCmd); err != nil {
		t.Fatalf("ReadMessage switch_channel: %v", err)
	}
	if !swCmd.Navigate {
		t.Fatalf("expected Navigate=true round-trip, got %+v", swCmd)
	}
}

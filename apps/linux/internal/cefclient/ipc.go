package cefclient

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"sync"
	"syscall"
	"time"
)

const MaxIPCFrameBytes = 4 * 1024 * 1024

// BoolPtr returns a pointer to b so explicit false values are serialized on the wire.
func BoolPtr(b bool) *bool { return &b }

// Command is sent from the Go GTK shell to scena-cef-helper over Unix domain socket.
type Command struct {
	Type              string   `json:"type"`
	ChannelID         string   `json:"channelID,omitempty"`
	StoreUUID         string   `json:"storeUUID,omitempty"`
	CachePath         string   `json:"cachePath,omitempty"`
	URL               string   `json:"url,omitempty"`
	Host              string   `json:"host,omitempty"`
	Hosts             []string `json:"hosts,omitempty"`
	AllowedHosts      []string `json:"allowedHosts,omitempty"`
	AuthHosts         []string `json:"authHosts,omitempty"`
	ExtraAllowedHosts []string `json:"extraAllowedHosts,omitempty"`
	DarkMode          *bool    `json:"darkMode,omitempty"`
	Width             int      `json:"width,omitempty"`
	Height            int      `json:"height,omitempty"`
	ScaleFactor       float64  `json:"scaleFactor,omitempty"`
	X                 int      `json:"x,omitempty"`
	Y                 int      `json:"y,omitempty"`
	DeltaX            int      `json:"deltaX,omitempty"`
	DeltaY            int      `json:"deltaY,omitempty"`
	Button            int      `json:"button,omitempty"`
	MouseUp           bool     `json:"mouseUp,omitempty"`
	Muted             *bool    `json:"muted,omitempty"`
	FallbackVolume    *float64 `json:"fallbackVolume,omitempty"`
	ClickCount        int      `json:"clickCount,omitempty"`
	KeyCode           int      `json:"keyCode,omitempty"`
	Modifiers         int      `json:"modifiers,omitempty"`
	Text              string   `json:"text,omitempty"`
	WidevinePath      string   `json:"widevinePath,omitempty"`
	TitleSelectors     []string `json:"titleSelectors,omitempty"`
	SubSelectors       []string `json:"subSelectors,omitempty"`
	CoverSelectors     []string `json:"coverSelectors,omitempty"`
	UserAgent          string   `json:"userAgent,omitempty"`
	DarkThemeScheme    string   `json:"darkThemeScheme,omitempty"`
	DarkThemeStorageJS string   `json:"darkThemeStorageJS,omitempty"`
	CoverTemplatesJSON string   `json:"coverTemplatesJSON,omitempty"`
	UserScript         string   `json:"userScript,omitempty"`
	CustomCSS          string   `json:"customCSS,omitempty"`
	Query              string   `json:"query,omitempty"`
	Forward            *bool    `json:"forward,omitempty"`
	MatchCase          bool     `json:"matchCase,omitempty"`
	FindNext           bool     `json:"findNext,omitempty"`
	ZoomLevel          *float64 `json:"zoomLevel,omitempty"`
	Navigate           bool     `json:"navigate,omitempty"`
}

// Event is emitted from scena-cef-helper back to the Go GTK shell.
type Event struct {
	Type         string  `json:"type"`
	ChannelID    string  `json:"channelID,omitempty"`
	URL          string  `json:"url,omitempty"`
	Title        string  `json:"title,omitempty"`
	Subtitle     string  `json:"subtitle,omitempty"`
	OGImageURL   string  `json:"ogImageURL,omitempty"`
	ArtworkStrat string  `json:"artworkStrategy,omitempty"`
	PayloadJSON  string  `json:"payloadJSON,omitempty"`
	Progress     float64 `json:"progress,omitempty"`
	CanGoBack    bool    `json:"canGoBack,omitempty"`
	CanGoForward bool    `json:"canGoForward,omitempty"`
	Fullscreen   bool    `json:"fullscreen,omitempty"`
	Playing      *bool   `json:"playing,omitempty"`
	Subframe     bool    `json:"subframe,omitempty"`
	Reused       bool    `json:"reused,omitempty"`
	Width        int     `json:"width,omitempty"`
	Height       int     `json:"height,omitempty"`
	Stride       int     `json:"stride,omitempty"`
	BufferIndex  int     `json:"bufferIndex,omitempty"`
	ShmPath      string  `json:"shmPath,omitempty"`
	FrameSeq     uint64  `json:"frameSeq,omitempty"`
	BlockedHost  string  `json:"blockedHost,omitempty"`
	Reason       string  `json:"reason,omitempty"`
	ErrorText    string  `json:"error,omitempty"`
}

// MarshalJSONNoEscape encodes JSON with SetEscapeHTML(false) so '&' in URLs is never rewritten as \u0026.
func MarshalJSONNoEscape(v any) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return nil, err
	}
	return bytes.TrimSuffix(buf.Bytes(), []byte("\n")), nil
}

// WriteMessage writes a 4-byte big-endian length-prefixed JSON frame.
func WriteMessage(w io.Writer, v any) error {
	payload, err := MarshalJSONNoEscape(v)
	if err != nil {
		return err
	}
	if len(payload) > MaxIPCFrameBytes {
		return fmt.Errorf("IPC frame too large: %d bytes", len(payload))
	}
	var hdr [4]byte
	binary.BigEndian.PutUint32(hdr[:], uint32(len(payload)))
	if _, err := w.Write(hdr[:]); err != nil {
		return err
	}
	_, err = w.Write(payload)
	return err
}

// ReadMessage reads a 4-byte big-endian length-prefixed JSON frame.
func ReadMessage(r io.Reader, out any) error {
	var hdr [4]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return err
	}
	n := binary.BigEndian.Uint32(hdr[:])
	if n == 0 || n > MaxIPCFrameBytes {
		return fmt.Errorf("invalid IPC frame length: %d", n)
	}
	buf := make([]byte, n)
	if _, err := io.ReadFull(r, buf); err != nil {
		return err
	}
	return json.Unmarshal(buf, out)
}

// Client manages the lifecycle of a scena-cef-helper subprocess bound to a single isolated channel context.
type Client struct {
	mu          sync.Mutex
	cleanupOnce sync.Once
	cmd         *exec.Cmd
	conn        net.Conn
	sockPath    string
	shmPath     string
	storeUUID   string
	widevineDir string
	onEvent     func(*Client, Event)
	closed      bool
}

// ResolveHelperBinary locates scena-cef-helper next to the main executable or build directory.
func ResolveHelperBinary() string {
	if env := os.Getenv("SCENA_CEF_HELPER"); env != "" {
		if st, err := os.Stat(env); err == nil && !st.IsDir() {
			return env
		}
	}
	cands := make([]string, 0, 8)
	if exe, err := os.Executable(); err == nil {
		dir := filepath.Dir(exe)
		cands = append(cands,
			filepath.Join(dir, "scena-cef-helper"),
			filepath.Join(dir, "..", "lib", "scena", "scena-cef-helper"),
		)
	}
	if wd, err := os.Getwd(); err == nil {
		cur := wd
		for i := 0; i < 6; i++ {
			cands = append(cands,
				filepath.Join(cur, "apps", "linux", "build", "scena-cef-helper"),
				filepath.Join(cur, "apps", "linux", "cef-helper", "build", "scena-cef-helper"),
			)
			parent := filepath.Dir(cur)
			if parent == cur {
				break
			}
			cur = parent
		}
	}
	for _, p := range cands {
		if st, err := os.Stat(p); err == nil && !st.IsDir() {
			return p
		}
	}
	return ""
}

// Start spawns scena-cef-helper bound to a fresh Unix domain socket and opens the IPC session.
func Start(helperBin, widevineDir, storeUUID string, darkMode bool, onEvent func(*Client, Event)) (*Client, error) {
	if helperBin == "" {
		helperBin = ResolveHelperBinary()
	}
	if helperBin == "" {
		return nil, errors.New("scena-cef-helper binary not found")
	}

	runDir := os.Getenv("XDG_RUNTIME_DIR")
	if runDir == "" {
		runDir = os.TempDir()
	}
	sockPath := filepath.Join(runDir, fmt.Sprintf("scena-cef-%d-%d.sock", os.Getpid(), time.Now().UnixNano()))
	shmPath := filepath.Join(runDir, fmt.Sprintf("scena-cef-%d-%d.bgra", os.Getpid(), time.Now().UnixNano()))
	_ = os.Remove(sockPath)

	themeArg := "light"
	if darkMode {
		themeArg = "dark"
	}
	args := []string{"--socket", sockPath, "--shm", shmPath, "--theme", themeArg}
	if widevineDir != "" {
		args = append(args, "--widevine", widevineDir)
	}
	proc := exec.Command(helperBin, args...)
	proc.Stdout = os.Stdout
	proc.Stderr = os.Stderr
	helperDir := filepath.Dir(helperBin)
	ldPath := helperDir
	if prev := os.Getenv("LD_LIBRARY_PATH"); prev != "" {
		ldPath = helperDir + ":" + prev
	}
	proc.Env = append(os.Environ(), "LD_LIBRARY_PATH="+ldPath)

	if err := proc.Start(); err != nil {
		return nil, fmt.Errorf("start scena-cef-helper: %w", err)
	}

	var conn net.Conn
	var dialErr error
	deadline := time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) {
		conn, dialErr = net.DialTimeout("unix", sockPath, 300*time.Millisecond)
		if dialErr == nil {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if conn == nil {
		_ = proc.Process.Kill()
		_, _ = proc.Process.Wait()
		_ = os.Remove(sockPath)
		_ = os.Remove(shmPath)
		return nil, fmt.Errorf("connect to scena-cef-helper socket %s: %w", sockPath, dialErr)
	}

	c := &Client{
		cmd:         proc,
		conn:        conn,
		sockPath:    sockPath,
		shmPath:     shmPath,
		storeUUID:   storeUUID,
		widevineDir: widevineDir,
		onEvent:     onEvent,
	}
	go c.readLoop(conn)
	return c, nil
}

func (c *Client) StoreUUID() string   { return c.storeUUID }
func (c *Client) WidevineDir() string { return c.widevineDir }

func (c *Client) readLoop(conn net.Conn) {
	for {
		var ev Event
		if err := ReadMessage(conn, &ev); err != nil {
			c.mu.Lock()
			wasClosed := c.closed
			cb := c.onEvent
			c.mu.Unlock()
			c.cleanup(false)
			if !wasClosed && cb != nil {
				cb(c, Event{Type: "disconnected", ErrorText: err.Error()})
			}
			return
		}
		c.mu.Lock()
		cb := c.onEvent
		c.mu.Unlock()
		if cb != nil {
			cb(c, ev)
		}
	}
}

func (c *Client) Send(cmd Command) error {
	if c == nil {
		return errors.New("cef helper closed")
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed || c.conn == nil {
		return errors.New("cef helper closed")
	}
	return WriteMessage(c.conn, cmd)
}

// ExitFullscreen asks the active CEF browser to run
// `if (document.fullscreenElement) document.exitFullscreen();`.
func (c *Client) ExitFullscreen() error {
	return c.Send(Command{Type: "exit_fullscreen"})
}

// CloseChannel closes and evicts the pooled live CEF browser for channelID.
func (c *Client) CloseChannel(channelID string) error {
	if c == nil {
		return errors.New("cef helper closed")
	}
	if channelID == "" {
		return errors.New("empty channelID")
	}
	return c.Send(Command{Type: "close_channel", ChannelID: channelID})
}

func (c *Client) ShmPath() string { return c.shmPath }

// ReadFrameBGRA copies the latest OSR BGRA frame from the requested double-buffered SHM slot.
func (c *Client) ReadFrameBGRA(path string, width, height, stride, bufferIndex int) ([]byte, error) {
	if path == "" {
		path = c.shmPath
	}
	if width <= 0 || height <= 0 || stride < width*4 {
		return nil, errors.New("invalid frame dimensions")
	}
	if bufferIndex < 0 || bufferIndex > 1 {
		return nil, errors.New("invalid frame buffer index")
	}
	need := int64(stride) * int64(height)
	offset := int64(bufferIndex) * need
	if need <= 0 || offset < 0 {
		return nil, errors.New("invalid frame size")
	}
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if !st.Mode().IsRegular() || st.Size() < offset+need {
		return nil, errors.New("shm buffer smaller than frame")
	}
	data, err := syscall.Mmap(int(f.Fd()), 0, int(offset+need), syscall.PROT_READ, syscall.MAP_SHARED)
	if err != nil {
		return nil, err
	}
	out := make([]byte, int(need))
	copy(out, data[int(offset):int(offset+need)])
	_ = syscall.Munmap(data)
	return out, nil
}

func (c *Client) cleanup(sendShutdown bool) {
	c.cleanupOnce.Do(func() {
		c.mu.Lock()
		c.closed = true
		conn := c.conn
		cmd := c.cmd
		sock := c.sockPath
		shm := c.shmPath
		c.conn = nil
		c.cmd = nil
		c.mu.Unlock()

		if conn != nil {
			if sendShutdown {
				_ = WriteMessage(conn, Command{Type: "shutdown"})
			}
			_ = conn.Close()
		}
		if cmd != nil && cmd.Process != nil {
			done := make(chan struct{})
			go func() {
				_, _ = cmd.Process.Wait()
				close(done)
			}()
			select {
			case <-done:
			case <-time.After(1500 * time.Millisecond):
				_ = cmd.Process.Kill()
				<-done
			}
		}
		_ = os.Remove(sock)
		_ = os.Remove(shm)
	})
}

func (c *Client) Close() {
	c.cleanup(true)
}

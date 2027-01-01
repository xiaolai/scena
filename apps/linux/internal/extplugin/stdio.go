package extplugin

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
)

const (
	MaxResponseBytes = 4 * 1024 * 1024
	MaxStderrBytes   = 256 * 1024
)

var allowedPluginEnvKeys = []string{
	"PATH",
	"HOME",
	"LANG",
	"LC_ALL",
	"LC_CTYPE",
	"TMPDIR",
	"XDG_CONFIG_HOME",
	"XDG_DATA_HOME",
	"XDG_CACHE_HOME",
	"XDG_RUNTIME_DIR",
	"SSL_CERT_FILE",
	"SSL_CERT_DIR",
	"HTTP_PROXY",
	"HTTPS_PROXY",
	"NO_PROXY",
	"http_proxy",
	"https_proxy",
	"no_proxy",
}

func sanitizedPluginEnv() []string {
	env := make([]string, 0, len(allowedPluginEnvKeys))
	for _, k := range allowedPluginEnvKeys {
		if v, ok := os.LookupEnv(k); ok {
			env = append(env, k+"="+v)
		}
	}
	return env
}

// cappedBuffer bounds captured stderr to MaxStderrBytes without allocating unbounded memory.
type cappedBuffer struct {
	mu        sync.Mutex
	buf       bytes.Buffer
	limit     int
	truncated bool
}

func newCappedBuffer(limit int) *cappedBuffer {
	if limit <= 0 {
		limit = MaxStderrBytes
	}
	return &cappedBuffer{limit: limit}
}

func (b *cappedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	origLen := len(p)
	rem := b.limit - b.buf.Len()
	if rem > 0 {
		if len(p) > rem {
			_, _ = b.buf.Write(p[:rem])
			b.truncated = true
		} else {
			_, _ = b.buf.Write(p)
		}
	} else if len(p) > 0 {
		b.truncated = true
	}
	return origLen, nil
}

func (b *cappedBuffer) Len() int {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Len()
}

func (b *cappedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.truncated {
		return strings.TrimSpace(b.buf.String()) + " [stderr truncated]"
	}
	return b.buf.String()
}

func killProcessGroup(cmd *exec.Cmd, sig syscall.Signal) {
	if cmd == nil || cmd.Process == nil || cmd.Process.Pid <= 0 {
		return
	}
	if err := syscall.Kill(-cmd.Process.Pid, sig); err != nil && !errors.Is(err, syscall.ESRCH) {
		_ = cmd.Process.Signal(sig)
	}
}

// Request encodes a JSON-RPC 2.0 request sent over stdin to an external plugin.
type Request struct {
	JSONRPC string `json:"jsonrpc"`
	ID      int    `json:"id"`
	Method  string `json:"method"`
	Params  any    `json:"params,omitempty"`
}

// RPCError describes a JSON-RPC 2.0 error payload.
type RPCError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

func (e *RPCError) Error() string {
	return fmt.Sprintf("plugin rpc %d: %s", e.Code, e.Message)
}

// Response decodes a JSON-RPC 2.0 stdout response.
type Response struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      int             `json:"id"`
	Result  json.RawMessage `json:"result,omitempty"`
	Error   *RPCError       `json:"error,omitempty"`
}

// HeatOverlay summarizes heatmap curve points & peak markers returned by scena-ytdlp media.inspect / url.resolve.
type HeatOverlay struct {
	Curve []float64 `json:"points,omitempty"`
	Peaks []struct {
		Time      float64 `json:"time"`
		Label     string  `json:"label"`
		Intensity float64 `json:"intensity"`
	} `json:"markers,omitempty"`
}

// InspectResult holds sidecar metadata extracted via media.inspect.
type InspectResult struct {
	Overlay   *HeatOverlay    `json:"overlay,omitempty"`
	Inspector json.RawMessage `json:"inspector,omitempty"`
}

// ResolveResult holds playable stream URL & metadata from url.resolve.
type ResolveResult struct {
	StreamURL    string            `json:"streamURL"`
	Title        string            `json:"title,omitempty"`
	Duration     float64           `json:"duration,omitempty"`
	ThumbnailURL string            `json:"thumbnailURL,omitempty"`
	HTTPHeaders  map[string]string `json:"httpHeaders,omitempty"`
	Overlay      *HeatOverlay      `json:"overlay,omitempty"`
}

// LocateYtDlpExecutable discovers plugins/yt-dlp/bin/scena-ytdlp from executable-adjacent bundle paths.
// SCENA_YTDLP_PLUGIN and parent-directory walks are gated to dev builds and go test.
func LocateYtDlpExecutable() string {
	allowDev := devOverridesAllowed()
	if allowDev {
		if env := os.Getenv("SCENA_YTDLP_PLUGIN"); env != "" {
			if st, err := os.Stat(env); err == nil && !st.IsDir() {
				return env
			}
		}
	}
	if exe, err := os.Executable(); err == nil {
		dir := filepath.Dir(exe)
		bundleCandidates := []string{
			filepath.Join(dir, "plugins", "yt-dlp", "bin", "scena-ytdlp"),
			filepath.Join(dir, "..", "lib", "scena", "plugins", "yt-dlp", "bin", "scena-ytdlp"),
			filepath.Join(dir, "..", "share", "scena", "plugins", "yt-dlp", "bin", "scena-ytdlp"),
		}
		for _, cand := range bundleCandidates {
			if st, err := os.Stat(cand); err == nil && !st.IsDir() {
				return cand
			}
		}
	}
	if !allowDev {
		return ""
	}
	roots := make([]string, 0, 2)
	if exe, err := os.Executable(); err == nil {
		roots = append(roots, filepath.Dir(exe))
	}
	if wd, err := os.Getwd(); err == nil {
		roots = append(roots, wd)
	}
	for _, start := range roots {
		cur := start
		for i := 0; i < 7; i++ {
			cand := filepath.Join(cur, "plugins", "yt-dlp", "bin", "scena-ytdlp")
			if st, err := os.Stat(cand); err == nil && !st.IsDir() {
				return cand
			}
			parent := filepath.Dir(cur)
			if parent == cur {
				break
			}
			cur = parent
		}
	}
	return ""
}

// Call invokes an external stdio JSON-RPC 2.0 plugin executable with timeout and stdout cap.
// When the Rust core kernel is available, request framing and response parsing delegate to
// plugins.jsonrpc_frame and plugins.jsonrpc_parse.
func Call(ctx context.Context, executable, method string, params any) (json.RawMessage, error) {
	return CallWithKernel(ctx, coreabi.Shared(), executable, method, params)
}

// CallWithKernel invokes an external stdio JSON-RPC 2.0 plugin executable using k when non-nil.
func CallWithKernel(ctx context.Context, k *coreabi.Kernel, executable, method string, params any) (json.RawMessage, error) {
	if executable == "" {
		return nil, errors.New("plugin executable path empty")
	}
	if ctx == nil {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(context.Background(), 35*time.Second)
		defer cancel()
	}
	var reqBytes []byte
	if k != nil {
		framed, fErr := k.FrameJSONRPC(1, method, params)
		if fErr != nil {
			return nil, fErr
		}
		reqBytes = []byte(framed.Line)
	} else {
		var err error
		reqBytes, err = json.Marshal(Request{
			JSONRPC: "2.0",
			ID:      1,
			Method:  method,
			Params:  params,
		})
		if err != nil {
			return nil, err
		}
		reqBytes = append(reqBytes, '\n')
	}
	cmd := exec.CommandContext(ctx, executable)
	cmd.Env = sanitizedPluginEnv()
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error {
		killProcessGroup(cmd, syscall.SIGKILL)
		return nil
	}
	cmd.WaitDelay = 2 * time.Second
	cmd.Stdin = bytes.NewReader(reqBytes)
	stdoutPipe, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	stderr := newCappedBuffer(MaxStderrBytes)
	cmd.Stderr = stderr
	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("plugin %s failed to start: %w", filepath.Base(executable), err)
	}
	// Stream with strict cap so oversized stdout is rejected BEFORE unbounded buffering.
	rawOut, readErr := io.ReadAll(io.LimitReader(stdoutPipe, MaxResponseBytes+1))
	if len(rawOut) > MaxResponseBytes {
		killProcessGroup(cmd, syscall.SIGKILL)
		_ = cmd.Wait()
		return nil, fmt.Errorf("plugin response exceeded %d bytes", MaxResponseBytes)
	}
	waitErr := cmd.Wait()
	if readErr != nil {
		return nil, fmt.Errorf("plugin %s stdout read failed: %w", filepath.Base(executable), readErr)
	}
	if waitErr != nil {
		if stderr.Len() > 0 {
			return nil, fmt.Errorf("plugin %s failed: %s (%w)", filepath.Base(executable), stderr.String(), waitErr)
		}
		return nil, fmt.Errorf("plugin %s failed: %w", filepath.Base(executable), waitErr)
	}
	if len(rawOut) == 0 {
		return nil, errors.New("plugin returned empty stdout")
	}
	if k != nil {
		parsed, pErr := k.ParseJSONRPC(string(rawOut), 1)
		if pErr != nil {
			return nil, fmt.Errorf("invalid plugin JSON-RPC response: %w", pErr)
		}
		if !parsed.OK {
			if parsed.Error != nil {
				return nil, &RPCError{Code: parsed.Error.Code, Message: parsed.Error.Message}
			}
			return nil, errors.New("plugin returned unspecified JSON-RPC error")
		}
		return parsed.Result, nil
	}
	var resp Response
	if err := json.Unmarshal(rawOut, &resp); err != nil {
		return nil, fmt.Errorf("invalid plugin JSON-RPC response: %w", err)
	}
	if resp.Error != nil {
		return nil, resp.Error
	}
	return resp.Result, nil
}

// InspectSidecar calls media.inspect on scena-ytdlp to extract chapters/heatmap curve from .info.json.
func InspectSidecar(ctx context.Context, executable, mediaPath string, durationSec float64) (*InspectResult, error) {
	raw, err := Call(ctx, executable, "media.inspect", map[string]any{
		"path":     mediaPath,
		"duration": durationSec,
	})
	if err != nil {
		return nil, err
	}
	var res InspectResult
	if err := json.Unmarshal(raw, &res); err != nil {
		return nil, err
	}
	return &res, nil
}

// ResolveURL calls url.resolve on scena-ytdlp.
func ResolveURL(ctx context.Context, executable, targetURL string, maxHeight int) (*ResolveResult, error) {
	if maxHeight <= 0 {
		maxHeight = 1080
	}
	raw, err := Call(ctx, executable, "url.resolve", map[string]any{
		"url":       targetURL,
		"maxHeight": maxHeight,
	})
	if err != nil {
		return nil, err
	}
	var res ResolveResult
	if err := json.Unmarshal(raw, &res); err != nil {
		return nil, err
	}
	return &res, nil
}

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
	"time"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
)

const MaxResponseBytes = 4 * 1024 * 1024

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

// LocateYtDlpExecutable discovers plugins/yt-dlp/bin/scena-ytdlp cleanly.
func LocateYtDlpExecutable() string {
	if env := os.Getenv("SCENA_YTDLP_PLUGIN"); env != "" {
		if st, err := os.Stat(env); err == nil && !st.IsDir() {
			return env
		}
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
	cmd.Stdin = bytes.NewReader(reqBytes)
	stdoutPipe, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("plugin %s failed to start: %w", filepath.Base(executable), err)
	}
	// Stream with strict cap so oversized stdout is rejected BEFORE unbounded buffering.
	rawOut, readErr := io.ReadAll(io.LimitReader(stdoutPipe, MaxResponseBytes+1))
	if len(rawOut) > MaxResponseBytes {
		_ = cmd.Process.Kill()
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

package mpv

import (
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
)

const (
	StartupWaitCapSeconds          = 1.2
	SpinnerDelayMilliseconds       = 400
	BandwidthDecayTTLSeconds       = 86400.0
	EWMAAlpha                      = 0.30
	WarmStartSafetyFactor          = 0.70
	MinWarmStartBitrateBps         = 2_500_000.0
	MaxWarmStartBitrateBps         = 35_000_000.0
	MaxValidSampleBitrateBps       = 2_000_000_000.0
	HighBitrateMaxThresholdBps     = 12_000_000.0
	NextQueuePreconnectLeadSeconds = 30.0
	BandwidthPersistIntervalSec    = 5.0
	PreconnectHostCooldownSeconds  = 60.0
	GlobalBandwidthKey             = "__global__"
)

// ShouldRecordCacheSpeedSample prevents steady-state throttled playback from poisoning EWMA.
func ShouldRecordCacheSpeedSample(pausedForCache bool, hasObservedBufferState bool, bufferPercent int, bitsPerSecond float64) bool {
	if math.IsNaN(bitsPerSecond) || math.IsInf(bitsPerSecond, 0) ||
		bitsPerSecond <= 0 || bitsPerSecond > MaxValidSampleBitrateBps {
		return false
	}
	return pausedForCache || (hasObservedBufferState && bufferPercent < 100)
}

// ShouldReleaseStartupBufferWait returns true when the wall-clock startup wait cap has elapsed.
func ShouldReleaseStartupBufferWait(elapsedSec float64, isRemote, hasRenderedFrame, pausedForCache, alreadyReleased bool) bool {
	if !isRemote || alreadyReleased || math.IsNaN(elapsedSec) || math.IsInf(elapsedSec, 0) || elapsedSec < StartupWaitCapSeconds {
		return false
	}
	return pausedForCache || !hasRenderedFrame
}

// StartupDeadlineReleaseProperties clears mpv initial buffer pause once the 1.2s wall-clock cap expires.
func StartupDeadlineReleaseProperties() [][2]string {
	return [][2]string{
		{"cache-pause-wait", "0"},
		{"cache-pause-initial", "no"},
	}
}

// NextQueueRemotePreconnectURL returns the next queued HTTP(S) URL when within 30s of EOF on a non-private session.
func NextQueueRemotePreconnectURL(queue []string, queueIdx int, loopStatus string, position, duration float64, isPrivate bool) string {
	if isPrivate || duration <= 0 || (duration-position) > NextQueuePreconnectLeadSeconds || len(queue) == 0 || queueIdx < 0 {
		return ""
	}
	var nextIdx int
	if queueIdx+1 < len(queue) {
		nextIdx = queueIdx + 1
	} else if loopStatus == "Playlist" && len(queue) > 1 {
		nextIdx = 0
	} else {
		return ""
	}
	candidate := strings.TrimSpace(queue[nextIdx])
	if !IsRemoteHTTPURI(candidate) {
		return ""
	}
	return candidate
}

var (
	preconnectMu        sync.Mutex
	preconnectCooldowns = make(map[string]time.Time)
	preconnectClient    = &http.Client{Timeout: 5 * time.Second}
)

// PreconnectRemoteURL performs a bounded, cooldown-throttled HTTPS HEAD request to warm DNS/TLS with zero body download.
func PreconnectRemoteURL(rawURL string) {
	target := strings.TrimSpace(rawURL)
	if !strings.HasPrefix(strings.ToLower(target), "https://") {
		return
	}
	host := HostFromURI(target)
	if host == "" {
		return
	}
	now := time.Now()
	preconnectMu.Lock()
	for h, ts := range preconnectCooldowns {
		if now.Sub(ts) >= PreconnectHostCooldownSeconds*time.Second {
			delete(preconnectCooldowns, h)
		}
	}
	if last, ok := preconnectCooldowns[host]; ok && now.Sub(last) < PreconnectHostCooldownSeconds*time.Second {
		preconnectMu.Unlock()
		return
	}
	preconnectCooldowns[host] = now
	preconnectMu.Unlock()

	go func(u string) {
		req, err := http.NewRequest(http.MethodHead, u, nil)
		if err != nil {
			return
		}
		resp, err := preconnectClient.Do(req)
		if err == nil && resp != nil && resp.Body != nil {
			_ = resp.Body.Close()
		}
	}(target)
}

// StreamStartupProfile classifies startup buffering policy.
type StreamStartupProfile string

const (
	ProfileLocalFile       StreamStartupProfile = "localFile"
	ProfileRemoteShortForm StreamStartupProfile = "remoteShortForm"
	ProfileRemoteLongForm  StreamStartupProfile = "remoteLongForm"
)

// StreamStartupPlan holds resolved playback startup options.
type StreamStartupPlan struct {
	Profile                       StreamStartupProfile
	WaitToMinimizeStalling        bool
	InitialCachePauseWaitSeconds  float64
	PreferredForwardBufferSeconds float64
	MPVCacheEnabled               bool
	MPVHLSBitrate                 string
	WarmStartBitrateBps           float64
	HasWarmStartBitrate           bool
}

// IsRemoteHTTPURI reports whether raw uses http:// or https://.
func IsRemoteHTTPURI(raw string) bool {
	lower := strings.ToLower(strings.TrimSpace(raw))
	return strings.HasPrefix(lower, "http://") || strings.HasPrefix(lower, "https://")
}

// HostFromURI extracts a normalized lowercase host from an HTTP(S) URI.
func HostFromURI(raw string) string {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return ""
	}
	return normalizeBandwidthHost(u.Hostname())
}

// WarmStartBitrate computes the clamped 0.70x warm-start bitrate target.
func WarmStartBitrate(estimatedBps float64, hasEstimate bool) (float64, bool) {
	if !hasEstimate || math.IsNaN(estimatedBps) || math.IsInf(estimatedBps, 0) || estimatedBps <= 0 {
		return 0, false
	}
	scaled := estimatedBps * WarmStartSafetyFactor
	if scaled < MinWarmStartBitrateBps {
		scaled = MinWarmStartBitrateBps
	} else if scaled > MaxWarmStartBitrateBps {
		scaled = MaxWarmStartBitrateBps
	}
	return scaled, true
}

// ResolveStreamStartupPlan selects the startup plan for a URI and optional throughput estimate.
func ResolveStreamStartupPlan(uri string, isShortForm bool, estimatedBps float64, hasEstimate bool) StreamStartupPlan {
	if !IsRemoteHTTPURI(uri) {
		return StreamStartupPlan{
			Profile:                       ProfileLocalFile,
			WaitToMinimizeStalling:        false,
			InitialCachePauseWaitSeconds:  0,
			PreferredForwardBufferSeconds: 0,
			MPVCacheEnabled:               false,
			MPVHLSBitrate:                 "max",
		}
	}

	warm, hasWarm := WarmStartBitrate(estimatedBps, hasEstimate)
	if isShortForm {
		hls := "max"
		if hasWarm {
			hls = strconv.FormatInt(int64(math.Round(warm)), 10)
		}
		return StreamStartupPlan{
			Profile:                       ProfileRemoteShortForm,
			WaitToMinimizeStalling:        false,
			InitialCachePauseWaitSeconds:  0,
			PreferredForwardBufferSeconds: 2.0,
			MPVCacheEnabled:               true,
			MPVHLSBitrate:                 hls,
			WarmStartBitrateBps:           warm,
			HasWarmStartBitrate:           hasWarm,
		}
	}

	hls := "max"
	if hasWarm {
		if warm >= HighBitrateMaxThresholdBps {
			hls = "max"
		} else {
			hls = strconv.FormatInt(int64(math.Round(warm)), 10)
		}
	}
	return StreamStartupPlan{
		Profile:                       ProfileRemoteLongForm,
		WaitToMinimizeStalling:        true,
		InitialCachePauseWaitSeconds:  StartupWaitCapSeconds,
		PreferredForwardBufferSeconds: 6.0,
		MPVCacheEnabled:               true,
		MPVHLSBitrate:                 hls,
		WarmStartBitrateBps:           warm,
		HasWarmStartBitrate:           hasWarm,
	}
}

// StartupMPVProperties maps a resolved StreamStartupPlan to libmpv runtime properties.
func StartupMPVProperties(plan StreamStartupPlan) [][2]string {
	if !plan.MPVCacheEnabled {
		return [][2]string{
			{"cache", "no"},
			{"cache-pause-initial", "no"},
		}
	}
	wait := plan.InitialCachePauseWaitSeconds
	if wait < 0 {
		wait = 0
	}
	cachePause := "no"
	if plan.WaitToMinimizeStalling {
		cachePause = "yes"
	}
	return [][2]string{
		{"cache", "yes"},
		{"cache-secs", "15"},
		{"demuxer-readahead-secs", "10"},
		{"demuxer-max-bytes", "64MiB"},
		{"cache-pause", cachePause},
		{"cache-pause-initial", cachePause},
		{"cache-pause-wait", fmt.Sprintf("%.1f", wait)},
		{"hls-bitrate", plan.MPVHLSBitrate},
	}
}

type bandwidthSample struct {
	EWMABps           float64 `json:"ewmaBps"`
	UpdatedAtEpochSec float64 `json:"updatedAtEpochSec"`
}

// BandwidthMemoryStore persists per-host and global EWMA throughput estimates with a 24h TTL.
type BandwidthMemoryStore struct {
	mu                  sync.Mutex
	path                string
	samples             map[string]bandwidthSample
	history             map[string][]coreabi.BandwidthSample
	dirty               bool
	hasPersistedOnce    bool
	lastPersistEpochSec float64
	lastSampleEpochSec  float64
	persistWrites       int
}

// DefaultBandwidthMemoryPath returns the XDG config JSON path for Scena bandwidth memory.
func DefaultBandwidthMemoryPath() string {
	cfgDir, err := os.UserConfigDir()
	if err != nil || strings.TrimSpace(cfgDir) == "" {
		return ""
	}
	return filepath.Join(cfgDir, "scena", "bandwidth-memory.json")
}

// NewBandwidthMemoryStore constructs a store loaded from path (or memory-only when path is empty).
func NewBandwidthMemoryStore(path string) *BandwidthMemoryStore {
	s := &BandwidthMemoryStore{
		path:    strings.TrimSpace(path),
		samples: make(map[string]bandwidthSample),
		history: make(map[string][]coreabi.BandwidthSample),
	}
	if s.path != "" {
		if raw, err := os.ReadFile(s.path); err == nil {
			var decoded map[string]bandwidthSample
			if json.Unmarshal(raw, &decoded) == nil && decoded != nil {
				s.samples = decoded
			}
		}
	}
	return s
}

func (s *BandwidthMemoryStore) RecordSample(host string, bitsPerSecond float64, nowEpochSec float64, isPrivate bool) {
	if s == nil || isPrivate {
		return
	}
	if math.IsNaN(nowEpochSec) || math.IsInf(nowEpochSec, 0) ||
		math.IsNaN(bitsPerSecond) || math.IsInf(bitsPerSecond, 0) ||
		bitsPerSecond <= 0 || bitsPerSecond > MaxValidSampleBitrateBps {
		return
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	s.updateLocked(GlobalBandwidthKey, bitsPerSecond, nowEpochSec)
	if norm := normalizeBandwidthHost(host); norm != "" {
		s.updateLocked(norm, bitsPerSecond, nowEpochSec)
	}
	if nowEpochSec > s.lastSampleEpochSec {
		s.lastSampleEpochSec = nowEpochSec
	}
	s.dirty = true
	if !s.hasPersistedOnce || nowEpochSec < s.lastPersistEpochSec || (nowEpochSec-s.lastPersistEpochSec) >= BandwidthPersistIntervalSec {
		s.persistLocked(nowEpochSec)
	}
}

func (s *BandwidthMemoryStore) Flush() {
	if s == nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.dirty {
		now := s.lastSampleEpochSec
		if now <= 0 {
			now = float64(time.Now().UnixNano()) / 1e9
		}
		s.persistLocked(now)
	}
}

func (s *BandwidthMemoryStore) PersistWriteCount() int {
	if s == nil {
		return 0
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.persistWrites
}

func (s *BandwidthMemoryStore) EstimatedBitrateBps(host string, nowEpochSec float64) (float64, bool) {
	if s == nil || math.IsNaN(nowEpochSec) || math.IsInf(nowEpochSec, 0) {
		return 0, false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if norm := normalizeBandwidthHost(host); norm != "" {
		if sample, ok := s.samples[norm]; ok && isBandwidthSampleFresh(sample, nowEpochSec) {
			return sample.EWMABps, true
		}
	}
	if global, ok := s.samples[GlobalBandwidthKey]; ok && isBandwidthSampleFresh(global, nowEpochSec) {
		return global.EWMABps, true
	}
	return 0, false
}

func (s *BandwidthMemoryStore) updateLocked(key string, sampleBps float64, nowEpochSec float64) {
	if s.history == nil {
		s.history = make(map[string][]coreabi.BandwidthSample)
	}
	next := sampleBps
	existing, hasExisting := s.samples[key]
	existingFresh := hasExisting && isBandwidthSampleFresh(existing, nowEpochSec)
	if k := coreabi.Shared(); k != nil && sampleBps >= 0 {
		halfLife := -1.0 / math.Log2(1.0-EWMAAlpha)
		sampleBytes := uint64(math.Round(sampleBps))
		var seedHistory []coreabi.BandwidthSample
		if existingFresh && len(s.history[key]) == 0 {
			if estRes, err := k.EstimateBandwidthBps(coreabi.BandwidthEstimateRequest{
				PreviousBps:           existing.EWMABps,
				ElapsedSeconds:        1.0,
				HalfLifeSeconds:       halfLife,
				SampleBytes:           sampleBytes,
				SampleDurationSeconds: 8.0,
			}); err == nil && !math.IsNaN(estRes.EstimatedBps) && !math.IsInf(estRes.EstimatedBps, 0) && estRes.EstimatedBps > 0 {
				next = estRes.EstimatedBps
				seedHistory = []coreabi.BandwidthSample{{
					Bytes:                 uint64(math.Round(existing.EWMABps)),
					DurationSeconds:       8.0,
					TimestampEpochSeconds: 0.0,
				}}
			}
		} else {
			seedHistory = s.history[key]
		}
		// Advance unit-step logical timestamps inside the bounded sample window so Rust applies exact alpha=EWMAAlpha per sample;
		// real wall-clock nowEpochSec is persisted separately on s.samples[key].UpdatedAtEpochSec for 24h TTL decay.
		stepTS := 0.0
		if len(seedHistory) > 0 {
			stepTS = seedHistory[len(seedHistory)-1].TimestampEpochSeconds + 1.0
		}
		if recRes, err := k.RecordBandwidthSample(coreabi.BandwidthRecordSampleRequest{
			Samples: seedHistory,
			NewSample: coreabi.BandwidthSample{
				Bytes:                 sampleBytes,
				DurationSeconds:       8.0,
				TimestampEpochSeconds: stepTS,
			},
			MaxSamples:      32,
			HalfLifeSeconds: halfLife,
		}); err == nil && !math.IsNaN(recRes.EWMABps) && !math.IsInf(recRes.EWMABps, 0) && recRes.EWMABps > 0 {
			s.history[key] = recRes.Samples
			next = recRes.EWMABps
			s.samples[key] = bandwidthSample{
				EWMABps:           next,
				UpdatedAtEpochSec: nowEpochSec,
			}
			return
		}
	}
	if existingFresh {
		next = EWMAAlpha*sampleBps + (1.0-EWMAAlpha)*existing.EWMABps
	}
	s.samples[key] = bandwidthSample{
		EWMABps:           next,
		UpdatedAtEpochSec: nowEpochSec,
	}
}

func (s *BandwidthMemoryStore) persistLocked(nowEpochSec float64) {
	if s.path == "" {
		return
	}
	for k, sample := range s.samples {
		if !isBandwidthSampleFresh(sample, nowEpochSec) {
			delete(s.samples, k)
		}
	}
	raw, err := json.Marshal(s.samples)
	if err != nil {
		return
	}
	dir := filepath.Dir(s.path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return
	}
	tmp, err := os.CreateTemp(dir, ".bandwidth-memory-*.tmp")
	if err != nil {
		return
	}
	tmpName := tmp.Name()
	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
		return
	}
	if _, err := tmp.Write(raw); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
		return
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpName)
		return
	}
	if err := os.Rename(tmpName, s.path); err != nil {
		_ = os.Remove(tmpName)
		return
	}
	s.dirty = false
	s.hasPersistedOnce = true
	s.lastPersistEpochSec = nowEpochSec
	s.persistWrites++
}

func isBandwidthSampleFresh(sample bandwidthSample, nowEpochSec float64) bool {
	if math.IsNaN(sample.EWMABps) || math.IsInf(sample.EWMABps, 0) || sample.EWMABps <= 0 ||
		math.IsNaN(sample.UpdatedAtEpochSec) || math.IsInf(sample.UpdatedAtEpochSec, 0) {
		return false
	}
	age := nowEpochSec - sample.UpdatedAtEpochSec
	return age >= 0 && age < BandwidthDecayTTLSeconds
}

func normalizeBandwidthHost(raw string) string {
	return strings.ToLower(strings.TrimSpace(raw))
}

// AudioDevice describes an audio output device exposed by libmpv.
type AudioDevice struct {
	Name        string
	Description string
}

// Chapter describes an embedded media chapter reported by libmpv.
type Chapter struct {
	Title string
	Time  float64
}

func (p *Player) SetAudioDelay(sec float64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.closed {
		p.setDoubleLocked("audio-delay", sec)
	}
}

func (p *Player) AudioDelay() float64 {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return 0
	}
	return p.getDoubleLocked("audio-delay")
}

const maxVideoTrackRestoreRetries = 2

// videoTrackRecoveryGuard bounds pause/resume & render-context VO restoration attempts per media load.
type videoTrackRecoveryGuard struct {
	attempts int
	max      int
}

func newVideoTrackRecoveryGuard(maxRetries int) videoTrackRecoveryGuard {
	if maxRetries <= 0 {
		maxRetries = maxVideoTrackRestoreRetries
	}
	return videoTrackRecoveryGuard{max: maxRetries}
}

func (g *videoTrackRecoveryGuard) reset() {
	g.attempts = 0
}

func (g *videoTrackRecoveryGuard) shouldRestore(hasMedia, hasRenderCtx bool, vid int64, voConfigured bool) bool {
	if !hasMedia || !hasRenderCtx || g.attempts >= g.max {
		return false
	}
	return vid <= 0 || !voConfigured
}

func (g *videoTrackRecoveryGuard) recordAttempt() {
	g.attempts++
}

// ClassifyAudioTransport infers the hardware transport bucket for a Linux PipeWire/Pulse/ALSA audio device.
func ClassifyAudioTransport(name, description string) coreabi.AudioTransport {
	s := strings.ToLower(strings.TrimSpace(name + " " + description))
	switch {
	case s == "":
		return coreabi.AudioTransportUnknown
	case strings.Contains(s, "bluez"),
		strings.Contains(s, "bluetooth"),
		strings.Contains(s, "a2dp"),
		strings.Contains(s, "airpods"),
		strings.Contains(s, "hfp"):
		return coreabi.AudioTransportBluetooth
	case strings.Contains(s, "hdmi"),
		strings.Contains(s, "displayport"),
		strings.Contains(s, "display audio"),
		strings.Contains(s, "-dp-"):
		return coreabi.AudioTransportDisplay
	case strings.Contains(s, "usb"):
		return coreabi.AudioTransportUSB
	case strings.Contains(s, "null"),
		strings.Contains(s, "virtual"),
		strings.Contains(s, "dummy"),
		strings.Contains(s, "loopback"),
		strings.Contains(s, "easyeffects"):
		return coreabi.AudioTransportVirtual
	case strings.Contains(s, "builtin"),
		strings.Contains(s, "built-in"),
		strings.Contains(s, "internal"),
		strings.Contains(s, "analog-stereo"),
		strings.Contains(s, "speaker"),
		strings.Contains(s, "pci-"),
		strings.Contains(s, "pch"),
		strings.Contains(s, "alc"):
		return coreabi.AudioTransportBuiltIn
	default:
		return coreabi.AudioTransportUnknown
	}
}

func nonAutoAudioDevices(devs []AudioDevice) []AudioDevice {
	out := make([]AudioDevice, 0, len(devs))
	for _, d := range devs {
		name := strings.TrimSpace(d.Name)
		if name == "" || name == "auto" {
			continue
		}
		out = append(out, AudioDevice{Name: name, Description: d.Description})
	}
	return out
}

func containsAudioDevice(devs []AudioDevice, name string) bool {
	for _, d := range devs {
		if d.Name == name {
			return true
		}
	}
	return false
}

func findAudioDeviceDesc(devs []AudioDevice, name string) string {
	for _, d := range devs {
		if d.Name == name {
			return d.Description
		}
	}
	return ""
}

func strPtrOrNil(s string) *string {
	t := strings.TrimSpace(s)
	if t == "" {
		return nil
	}
	return &t
}

// evaluateAudioRouteChange detects PipeWire/Pulse/libmpv sink removals and default-output switches
// and delegates all auto-pause, override-clearing, ao-reload, and WebAudio resync decisions to Rust
// audio_session.evaluate_route_change.
func evaluateAudioRouteChange(
	k *coreabi.Kernel,
	selectedDevice string,
	prevResolved string,
	prevNonAuto []AudioDevice,
	currentAudioDevice string,
	available []AudioDevice,
	isLoaded, isPaused bool,
) (lostDevice, newDevice string, resp *coreabi.AudioRouteChangeResponse, req *coreabi.AudioRouteChangeRequest, nextResolved string, nextNonAuto []AudioDevice) {
	if len(available) == 0 {
		return "", "", nil, nil, prevResolved, prevNonAuto
	}
	currNonAuto := nonAutoAudioDevices(available)
	currResolved := strings.TrimSpace(currentAudioDevice)
	if currResolved == "auto" {
		currResolved = ""
	}
	if currResolved == "" && len(currNonAuto) > 0 {
		currResolved = currNonAuto[0].Name
	}

	sel := strings.TrimSpace(selectedDevice)
	isExplicit := sel != "" && sel != "auto"
	isPlaying := isLoaded && !isPaused

	buildAndEval := func(r coreabi.AudioRouteChangeRequest) (*coreabi.AudioRouteChangeResponse, *coreabi.AudioRouteChangeRequest) {
		if k == nil {
			return nil, &r
		}
		out, err := k.EvaluateAudioRouteChange(r)
		if err != nil {
			return nil, &r
		}
		return &out, &r
	}

	if isExplicit {
		if !containsAudioDevice(available, sel) {
			prevT := ClassifyAudioTransport(sel, findAudioDeviceDesc(prevNonAuto, sel))
			newT := ClassifyAudioTransport(currResolved, findAudioDeviceDesc(currNonAuto, currResolved))
			r := coreabi.AudioRouteChangeRequest{
				PrevDeviceUID:     strPtrOrNil(sel),
				PrevTransport:     prevT,
				NewDeviceUID:      strPtrOrNil(currResolved),
				NewTransport:      newT,
				SelectedDeviceUID: strPtrOrNil(sel),
				AffectedDeviceUID: strPtrOrNil(sel),
				EventKind:         coreabi.AudioRouteEventDeviceRemoved,
				IsAnyMediaPlaying: isPlaying,
				UsingLibmpv:       true,
			}
			evalResp, evalReq := buildAndEval(r)
			return sel, currResolved, evalResp, evalReq, currResolved, currNonAuto
		}
		return "", currResolved, nil, nil, currResolved, currNonAuto
	}

	if prevResolved == "" {
		return "", currResolved, nil, nil, currResolved, currNonAuto
	}

	prevLost := !containsAudioDevice(currNonAuto, prevResolved)
	prevT := ClassifyAudioTransport(prevResolved, findAudioDeviceDesc(prevNonAuto, prevResolved))
	newT := ClassifyAudioTransport(currResolved, findAudioDeviceDesc(currNonAuto, currResolved))
	removedOther := ""
	for _, old := range prevNonAuto {
		if old.Name != prevResolved && !containsAudioDevice(currNonAuto, old.Name) {
			removedOther = old.Name
			break
		}
	}

	if prevLost {
		isSwitchPause := currResolved != "" && currResolved != prevResolved &&
			((prevT == coreabi.AudioTransportBluetooth && newT != coreabi.AudioTransportBluetooth) ||
				((prevT == coreabi.AudioTransportUSB || prevT == coreabi.AudioTransportDisplay) && newT == coreabi.AudioTransportBuiltIn))
		evKind := coreabi.AudioRouteEventDeviceRemoved
		var affected *string
		if isSwitchPause {
			evKind = coreabi.AudioRouteEventDefaultChanged
		} else {
			affected = strPtrOrNil(prevResolved)
		}
		r := coreabi.AudioRouteChangeRequest{
			PrevDeviceUID:     strPtrOrNil(prevResolved),
			PrevTransport:     prevT,
			NewDeviceUID:      strPtrOrNil(currResolved),
			NewTransport:      newT,
			AffectedDeviceUID: affected,
			EventKind:         evKind,
			IsAnyMediaPlaying: isPlaying,
			UsingLibmpv:       true,
		}
		evalResp, evalReq := buildAndEval(r)
		return prevResolved, currResolved, evalResp, evalReq, currResolved, currNonAuto
	}

	if currResolved != "" && currResolved != prevResolved {
		r := coreabi.AudioRouteChangeRequest{
			PrevDeviceUID:     strPtrOrNil(prevResolved),
			PrevTransport:     prevT,
			NewDeviceUID:      strPtrOrNil(currResolved),
			NewTransport:      newT,
			EventKind:         coreabi.AudioRouteEventDefaultChanged,
			IsAnyMediaPlaying: isPlaying,
			UsingLibmpv:       true,
		}
		evalResp, evalReq := buildAndEval(r)
		return prevResolved, currResolved, evalResp, evalReq, currResolved, currNonAuto
	}

	if removedOther != "" {
		r := coreabi.AudioRouteChangeRequest{
			PrevDeviceUID:     strPtrOrNil(prevResolved),
			PrevTransport:     prevT,
			NewDeviceUID:      strPtrOrNil(currResolved),
			NewTransport:      newT,
			AffectedDeviceUID: strPtrOrNil(removedOther),
			EventKind:         coreabi.AudioRouteEventDeviceRemoved,
			IsAnyMediaPlaying: isPlaying,
			UsingLibmpv:       true,
		}
		evalResp, evalReq := buildAndEval(r)
		return "", currResolved, evalResp, evalReq, currResolved, currNonAuto
	}

	return "", currResolved, nil, nil, currResolved, currNonAuto
}

func (p *Player) AudioDevices() []AudioDevice {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return nil
	}
	return p.audioDevicesLocked()
}

func (p *Player) audioDevicesLocked() []AudioDevice {
	n := p.getInt64Locked("audio-device-list/count")
	out := make([]AudioDevice, 0, n)
	for i := int64(0); i < n && i < 32; i++ {
		prefix := fmt.Sprintf("audio-device-list/%d", i)
		name := p.getStringLocked(prefix + "/name")
		desc := p.getStringLocked(prefix + "/description")
		if name != "" {
			if desc == "" {
				desc = name
			}
			out = append(out, AudioDevice{Name: name, Description: desc})
		}
	}
	return out
}

func (p *Player) SetAudioDevice(name string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return
	}
	name = strings.TrimSpace(name)
	if name == "" {
		name = "auto"
	}
	p.selectedAudioDevice = name
	p.audioDisconnectFired = false
	p.lastResolvedAudioDevice = ""
	p.lastAudioDevices = nil
	p.lastAudioDevCheck = time.Time{}
	p.setStringLocked("audio-device", name)
}

// ReloadAudioOutput asks libmpv to reopen the active audio output sink after a route or daemon change.
func (p *Player) ReloadAudioOutput() {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed || p.ctx == 0 {
		return
	}
	_ = p.fn.execCommand(p.ctx, "ao-reload")
}

func (p *Player) Chapters() []Chapter {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return nil
	}
	n := p.getInt64Locked("chapter-list/count")
	out := make([]Chapter, 0, n)
	for i := int64(0); i < n && i < 128; i++ {
		prefix := fmt.Sprintf("chapter-list/%d", i)
		t := p.getDoubleLocked(prefix + "/time")
		title := p.getStringLocked(prefix + "/title")
		if title == "" {
			title = fmt.Sprintf("Chapter %d", i+1)
		}
		out = append(out, Chapter{Title: title, Time: t})
	}
	return out
}

func (p *Player) SetAspectRatio(ratio string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return
	}
	if ratio == "" || ratio == "auto" {
		ratio = "-1"
	}
	p.setStringLocked("video-aspect-override", ratio)
}

func (p *Player) SetVideoZoom(zoom float64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.closed {
		if zoom < -1 {
			zoom = -1
		}
		if zoom > 2 {
			zoom = 2
		}
		p.setDoubleLocked("video-zoom", zoom)
	}
}

func (p *Player) SetVideoRotate(deg int) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.closed {
		norm := ((deg % 360) + 360) % 360
		p.setInt64Locked("video-rotate", int64(norm))
	}
}

func (p *Player) SetVideoFilter(vf string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.baseVideoFilter = vf
	p.applyVideoFilterLocked()
}

func (p *Player) ScreenshotToFile(destPath string) error {
	return p.ScreenshotToFileWithSubtitles(destPath, false)
}

func (p *Player) ScreenshotToFileWithSubtitles(destPath string, includeSubtitles bool) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed || p.ctx == 0 {
		return errors.New("player closed")
	}
	if destPath == "" {
		return errors.New("empty screenshot path")
	}
	mode := "video"
	if includeSubtitles {
		mode = "subtitles"
	}
	return p.fn.execCommand(p.ctx, "screenshot-to-file", destPath, mode)
}

func (p *Player) VideoDimensions() (w, h int64, codec string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return 0, 0, ""
	}
	return p.getInt64Locked("width"), p.getInt64Locked("height"), p.getStringLocked("video-codec")
}

// AudioMetadata describes active audio codec telemetry reported by libmpv.
type AudioMetadata struct {
	Codec        string
	BitrateBps   float64
	SampleRateHz int64
}

// VideoColorParams reports the active stream's color primaries, transfer gamma, and HDR status.
type VideoColorParams struct {
	Primaries string
	Gamma     string
	IsHDR     bool
}

// ClassifyHDRColorParams returns true for PQ, HLG, or BT.2020 video signaling.
func ClassifyHDRColorParams(primaries, gamma string) bool {
	p := strings.ToLower(strings.TrimSpace(primaries))
	g := strings.ToLower(strings.TrimSpace(gamma))
	return g == "pq" || g == "hlg" || p == "bt.2020"
}

// VideoColorParams reads video-params/primaries and video-params/gamma from libmpv.
func (p *Player) VideoColorParams() VideoColorParams {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed || p.ctx == 0 {
		return VideoColorParams{}
	}
	prim := strings.TrimSpace(p.getStringLocked("video-params/primaries"))
	gamma := strings.TrimSpace(p.getStringLocked("video-params/gamma"))
	return VideoColorParams{
		Primaries: prim,
		Gamma:     gamma,
		IsHDR:     ClassifyHDRColorParams(prim, gamma),
	}
}

// AudioMetadata reads the active audio codec name, bitrate, and sample rate from libmpv.
func (p *Player) AudioMetadata() AudioMetadata {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return AudioMetadata{}
	}
	return AudioMetadata{
		Codec:        p.getStringLocked("audio-codec-name"),
		BitrateBps:   p.getDoubleLocked("audio-bitrate"),
		SampleRateHz: p.getInt64Locked("audio-params/samplerate"),
	}
}

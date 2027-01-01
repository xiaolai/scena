package mpv

import (
	"encoding/json"
	"fmt"
	"regexp"
	"strconv"
	"strings"
)

const (
	// CropDetectFilterLabel labels Scena's opt-in cropdetect filter inside mpv's vf chain.
	CropDetectFilterLabel = "scena_cropdetect"
	// ApplyCropFilterLabel labels Scena's downstream lavfi crop filter inside mpv's vf chain.
	ApplyCropFilterLabel = "scena_apply_crop"
	// CropDetectFilterExpr is the opt-in FFmpeg lavfi filter expression for black-bar detection.
	CropDetectFilterExpr = "lavfi=[cropdetect=limit=24:round=2:reset=0]"
	// CropDetectLabeledFilter attaches CropDetectFilterLabel so vf-metadata reads stay isolated.
	CropDetectLabeledFilter = "@" + CropDetectFilterLabel + ":" + CropDetectFilterExpr

	defaultLinuxHWDec    = "vaapi,nvdec,vaapi-copy,nvdec-copy"
	cropDetectLinuxHWDec = "vaapi-copy,nvdec-copy,no"

	CropDetectRequiredFrames  = 5
	CropDetectTolerancePx     = 2
	CropDetectMinAreaFraction = 0.40
)

// EffectiveLinuxHWDec selects copy-back hardware decode while cropdetect is active because
// FFmpeg lavfi=cropdetect rejects zero-copy vaapi/nvdec GPU surfaces.
func EffectiveLinuxHWDec(autoCropEnabled bool) string {
	if autoCropEnabled {
		return cropDetectLinuxHWDec
	}
	return defaultLinuxHWDec
}

var cropLineRE = regexp.MustCompile(`crop=(-?\d+):(-?\d+):(-?\d+):(-?\d+)`)

// CropRect represents a detected active video rectangle in coded frame pixel coordinates.
type CropRect struct {
	X int
	Y int
	W int
	H int
}

// MPVCropString formats the crop rectangle for mpv's video-crop property (WxH+X+Y).
func (r CropRect) MPVCropString() string {
	return fmt.Sprintf("%dx%d+%d+%d", r.W, r.H, r.X, r.Y)
}

// LavfiCropFilterSpec formats the crop rectangle as a labeled downstream lavfi crop filter.
func (r CropRect) LavfiCropFilterSpec() string {
	return fmt.Sprintf("@%s:lavfi=[crop=%d:%d:%d:%d]", ApplyCropFilterLabel, r.W, r.H, r.X, r.Y)
}

// ValidFor reports whether r lies within frameW x frameH and preserves >= 40% active area.
func (r CropRect) ValidFor(frameW, frameH int) bool {
	if frameW <= 0 || frameH <= 0 || r.W <= 0 || r.H <= 0 || r.X < 0 || r.Y < 0 {
		return false
	}
	if r.X+r.W > frameW+1 || r.Y+r.H > frameH+1 {
		return false
	}
	activeArea := float64(r.W) * float64(r.H)
	totalArea := float64(frameW) * float64(frameH)
	return activeArea >= CropDetectMinAreaFraction*totalArea
}

// Matches reports whether all rectangle edges agree within tol pixels.
func (r CropRect) Matches(other CropRect, tol int) bool {
	if tol < 0 {
		tol = 0
	}
	return absInt(r.X-other.X) <= tol &&
		absInt(r.Y-other.Y) <= tol &&
		absInt(r.W-other.W) <= tol &&
		absInt(r.H-other.H) <= tol
}

// IsFullFrame reports whether r covers the entire frame within tol pixels.
func (r CropRect) IsFullFrame(frameW, frameH, tol int) bool {
	if frameW <= 0 || frameH <= 0 {
		return false
	}
	return r.Matches(CropRect{X: 0, Y: 0, W: frameW, H: frameH}, tol)
}

func absInt(v int) int {
	if v < 0 {
		return -v
	}
	return v
}

// ParseCropDetectLine extracts a CropRect from an FFmpeg/mpv cropdetect log line (crop=W:H:X:Y).
func ParseCropDetectLine(line string) (CropRect, bool) {
	m := cropLineRE.FindStringSubmatch(line)
	if len(m) != 5 {
		return CropRect{}, false
	}
	w, errW := strconv.Atoi(m[1])
	h, errH := strconv.Atoi(m[2])
	x, errX := strconv.Atoi(m[3])
	y, errY := strconv.Atoi(m[4])
	if errW != nil || errH != nil || errX != nil || errY != nil || w <= 0 || h <= 0 || x < 0 || y < 0 {
		return CropRect{}, false
	}
	return CropRect{X: x, Y: y, W: w, H: h}, true
}

// ParseCropDetectMetadataJSON parses mpv's vf-metadata/scena_cropdetect JSON string.
func ParseCropDetectMetadataJSON(raw string) (CropRect, bool) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return CropRect{}, false
	}
	var fields map[string]any
	if err := json.Unmarshal([]byte(trimmed), &fields); err != nil {
		return CropRect{}, false
	}
	w, okW := parseMetaInt(fields["lavfi.cropdetect.w"])
	h, okH := parseMetaInt(fields["lavfi.cropdetect.h"])
	x, okX := parseMetaInt(fields["lavfi.cropdetect.x"])
	y, okY := parseMetaInt(fields["lavfi.cropdetect.y"])
	if !okW || !okH || !okX || !okY || w <= 0 || h <= 0 || x < 0 || y < 0 {
		return CropRect{}, false
	}
	return CropRect{X: x, Y: y, W: w, H: h}, true
}

func parseMetaInt(v any) (int, bool) {
	switch val := v.(type) {
	case string:
		n, err := strconv.Atoi(strings.TrimSpace(val))
		if err != nil {
			f, errF := strconv.ParseFloat(strings.TrimSpace(val), 64)
			if errF != nil {
				return 0, false
			}
			return int(f), true
		}
		return n, true
	case float64:
		return int(val), true
	case json.Number:
		n, err := val.Int64()
		if err != nil {
			return 0, false
		}
		return int(n), true
	default:
		return 0, false
	}
}

// CropDetectStabilityFilter emits a crop update only after RequiredFrames consecutive agreeing
// frames within TolerancePx and covering >= 40% of the active frame area.
type CropDetectStabilityFilter struct {
	requiredFrames int
	tolerancePx    int
	candidate      *CropRect
	streak         int
	applied        *CropRect
}

// NewCropDetectStabilityFilter constructs a filter with default 5-frame, 2px tolerance policy.
func NewCropDetectStabilityFilter() *CropDetectStabilityFilter {
	return &CropDetectStabilityFilter{
		requiredFrames: CropDetectRequiredFrames,
		tolerancePx:    CropDetectTolerancePx,
	}
}

// Reset clears both candidate streak and applied crop state.
func (f *CropDetectStabilityFilter) Reset() {
	if f == nil {
		return
	}
	f.candidate = nil
	f.streak = 0
	f.applied = nil
}

// Applied returns a copy of the currently stabilized crop, or nil when uncropped.
func (f *CropDetectStabilityFilter) Applied() *CropRect {
	if f == nil || f.applied == nil {
		return nil
	}
	cp := *f.applied
	return &cp
}

// Push records one cropdetect sample against frameW x frameH.
// It returns (newCrop, true) only when the stabilized crop transitions (nil clears video-crop).
func (f *CropDetectStabilityFilter) Push(rect CropRect, frameW, frameH int) (*CropRect, bool) {
	if f == nil {
		return nil, false
	}
	if !rect.ValidFor(frameW, frameH) {
		f.candidate = nil
		f.streak = 0
		return nil, false
	}
	if f.candidate != nil && f.candidate.Matches(rect, f.tolerancePx) {
		f.streak++
	} else {
		cp := rect
		f.candidate = &cp
		f.streak = 1
	}
	if f.streak < f.requiredFrames {
		return nil, false
	}
	if rect.IsFullFrame(frameW, frameH, f.tolerancePx) {
		if f.applied != nil {
			f.applied = nil
			return nil, true
		}
		return nil, false
	}
	if f.applied != nil && f.applied.Matches(rect, f.tolerancePx) {
		return nil, false
	}
	cp := rect
	f.applied = &cp
	out := rect
	return &out, true
}

// BuildVideoFilterChain composes user video filters (e.g., hflip/vflip) with optional cropdetect.
func BuildVideoFilterChain(baseFilter string, autoCrop bool) string {
	base := strings.TrimSpace(baseFilter)
	if !autoCrop {
		return base
	}
	if base == "" {
		return CropDetectLabeledFilter
	}
	return base + "," + CropDetectLabeledFilter
}

// BuildVideoFilterChainWithCrop composes user filters, optional cropdetect, and optional active crop filter.
func BuildVideoFilterChainWithCrop(baseFilter string, autoCrop bool, appliedCrop *CropRect) string {
	chain := BuildVideoFilterChain(baseFilter, autoCrop)
	if !autoCrop || appliedCrop == nil {
		return chain
	}
	return chain + "," + appliedCrop.LavfiCropFilterSpec()
}

// VideoDisplayDims holds true post-rotation/PAR/crop display dimensions reported by libmpv.
type VideoDisplayDims struct {
	DW           float64
	DH           float64
	CodedW       int64
	CodedH       int64
	RotateDeg    int
	HasOutParams bool
	AppliedCrop  *CropRect
}

func (p *Player) triggerUpdateCallbackLocked() {
	if p.updateSlot == nil || !p.updateSlot.active.Load() {
		return
	}
	if fnPtr := p.updateSlot.fn.Load(); fnPtr != nil && *fnPtr != nil {
		(*fnPtr)()
	}
}

func (p *Player) applyCropFilterLocked(next *CropRect) {
	if p.ctx == 0 || p.closed {
		return
	}
	if p.applyCropAttached {
		_ = p.fn.execCommand(p.ctx, "vf", "remove", "@"+ApplyCropFilterLabel)
		p.applyCropAttached = false
	}
	if next != nil {
		if err := p.fn.execCommand(p.ctx, "vf", "add", next.LavfiCropFilterSpec()); err == nil {
			p.applyCropAttached = true
		}
	}
}

func (p *Player) clearCropDetectStateLocked() {
	p.cropFilter.Reset()
	if p.ctx != 0 && !p.closed {
		p.applyCropFilterLocked(nil)
		p.setStringLocked("video-crop", "")
		p.triggerUpdateCallbackLocked()
	}
}

func (p *Player) applyVideoFilterLocked() {
	if p.ctx == 0 || p.closed {
		return
	}
	var applied *CropRect
	if p.autoCropEnabled && p.cropFilter != nil {
		applied = p.cropFilter.Applied()
	}
	p.applyCropAttached = applied != nil
	p.setStringLocked("hwdec", EffectiveLinuxHWDec(p.autoCropEnabled))
	p.setStringLocked("vf", BuildVideoFilterChainWithCrop(p.baseVideoFilter, p.autoCropEnabled, applied))
}

// AutoCropBlackBars reports whether opt-in cropdetect is active.
func (p *Player) AutoCropBlackBars() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.autoCropEnabled
}

// SetAutoCropBlackBars toggles opt-in lavfi cropdetect and clears video-crop cleanly when disabled.
func (p *Player) SetAutoCropBlackBars(enabled bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed || p.autoCropEnabled == enabled {
		return
	}
	p.autoCropEnabled = enabled
	p.clearCropDetectStateLocked()
	p.applyVideoFilterLocked()
}

// PollCropDetect samples mpv vf-metadata/scena_cropdetect and applies stabilized video-crop values.
func (p *Player) PollCropDetect() (*CropRect, bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed || p.ctx == 0 || !p.autoCropEnabled || p.mediaURI == "" {
		return nil, false
	}
	codedW := p.getInt64Locked("video-params/w")
	codedH := p.getInt64Locked("video-params/h")
	if codedW <= 0 || codedH <= 0 {
		codedW = p.getInt64Locked("width")
		codedH = p.getInt64Locked("height")
	}
	if codedW <= 0 || codedH <= 0 {
		return nil, false
	}
	raw := p.getStringLocked("vf-metadata/" + CropDetectFilterLabel)
	rect, ok := ParseCropDetectMetadataJSON(raw)
	if !ok {
		return nil, false
	}
	if p.cropFilter == nil {
		p.cropFilter = NewCropDetectStabilityFilter()
	}
	next, changed := p.cropFilter.Push(rect, int(codedW), int(codedH))
	if !changed {
		return nil, false
	}
	// Apply crop via a labeled downstream lavfi filter instead of mutating video-crop directly,
	// avoiding the vo=libmpv reconfig stall observed under vaapi-copy/videotoolbox-copy + cropdetect.
	p.applyCropFilterLocked(next)
	p.triggerUpdateCallbackLocked()
	if next == nil {
		return nil, true
	}
	cp := *next
	return &cp, true
}

// VideoDisplayDims reads video-out-params/dw and video-out-params/dh (post-rotation/PAR/crop),
// falling back to video-params/dw/dh or coded width/height with rotation metadata.
func (p *Player) VideoDisplayDims() VideoDisplayDims {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed || p.ctx == 0 {
		return VideoDisplayDims{}
	}
	codedW := p.getInt64Locked("video-params/w")
	codedH := p.getInt64Locked("video-params/h")
	if codedW <= 0 || codedH <= 0 {
		codedW = p.getInt64Locked("width")
		codedH = p.getInt64Locked("height")
	}
	applied := p.cropFilter.Applied()
	outDW := p.getDoubleLocked("video-out-params/dw")
	outDH := p.getDoubleLocked("video-out-params/dh")
	if outDW > 0 && outDH > 0 {
		return VideoDisplayDims{
			DW:           outDW,
			DH:           outDH,
			CodedW:       codedW,
			CodedH:       codedH,
			RotateDeg:    0,
			HasOutParams: true,
			AppliedCrop:  applied,
		}
	}
	rot := int((p.getInt64Locked("video-params/rotate")+p.getInt64Locked("video-rotate"))%360+360) % 360
	paramDW := p.getDoubleLocked("video-params/dw")
	paramDH := p.getDoubleLocked("video-params/dh")
	if paramDW > 0 && paramDH > 0 {
		return VideoDisplayDims{
			DW:          paramDW,
			DH:          paramDH,
			CodedW:      codedW,
			CodedH:      codedH,
			RotateDeg:   rot,
			AppliedCrop: applied,
		}
	}
	if codedW > 0 && codedH > 0 {
		return VideoDisplayDims{
			DW:          float64(codedW),
			DH:          float64(codedH),
			CodedW:      codedW,
			CodedH:      codedH,
			RotateDeg:   rot,
			AppliedCrop: applied,
		}
	}
	return VideoDisplayDims{}
}

package mpv

import (
	"fmt"
	"math"
	"strings"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
)

// EQBandsHz lists the 10 ISO octave-band center frequencies for Scena's visual EQ.
var EQBandsHz = [10]int{31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000}

// EQBandLabels lists compact human-readable labels aligned with EQBandsHz.
var EQBandLabels = [10]string{"31", "62", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"}

// EQPresetBands returns the 10-band gain curve in dB (clamped to [-12, +12]) for a named preset.
func EQPresetBands(preset string) [10]float64 {
	if k := coreabi.Shared(); k != nil {
		var resp struct {
			SelectedBands []float64 `json:"selectedBands"`
		}
		if err := k.Dispatch("dsp.presets", map[string]any{"preset": preset}, &resp); err == nil && len(resp.SelectedBands) == 10 {
			var out [10]float64
			copy(out[:], resp.SelectedBands)
			return out
		}
	}
	switch preset {
	case "dialogue":
		return [10]float64{-2, -2, -1, 1, 3, 4.5, 4, 2, 0, -1}
	case "cinema":
		return [10]float64{3.5, 3, 1.5, 0, -0.5, 1, 2, 2.5, 3, 2}
	case "music":
		return [10]float64{3, 2.5, 1, 0, -1, 0, 1.5, 2.5, 3, 2}
	case "bassBoost":
		return [10]float64{6, 5.5, 4, 2, 0, 0, 0, 0, 0, 0}
	case "trebleLift":
		return [10]float64{0, 0, 0, 0, 0, 1, 2.5, 4, 5.5, 6}
	case "lateNight":
		return [10]float64{-8, -6, -3, 0, 2, 3.5, 2.5, 0, -1, -2}
	case "voiceClarity":
		return [10]float64{-4, -3, -1, 1, 3, 5, 4, 2, 0, -1}
	default:
		return [10]float64{}
	}
}

// ClampEQGain clamps a single band gain in dB to [-12, +12].
func ClampEQGain(db float64) float64 {
	if math.IsNaN(db) || math.IsInf(db, 0) {
		return 0
	}
	if db < -12 {
		return -12
	}
	if db > 12 {
		return 12
	}
	return db
}

// BuildLavfiEQFilter compiles 10-band gains, optional gain/boost (%), and late-night compression into an mpv af string.
// boostPct == 0 is treated as unset (unity 100%); values in (0, 99.5) attenuate and >100.5 boost (clamped to 200%).
func BuildLavfiEQFilter(bands [10]float64, boostPct float64, lateNight bool) string {
	if k := coreabi.Shared(); k != nil {
		payload := map[string]any{
			"bands":               bands[:],
			"enabled":             true,
			"mode":                "single_graph",
			"lateNightCompressor": lateNight,
		}
		if boostPct > 0 {
			payload["boostPct"] = boostPct
		}
		var resp struct {
			Filter string `json:"filter"`
		}
		if err := k.Dispatch("dsp.build_lavfi", payload, &resp); err == nil {
			return resp.Filter
		}
	}
	var parts []string
	for i, raw := range bands {
		g := ClampEQGain(raw)
		if math.Abs(g) >= 0.05 {
			parts = append(parts, fmt.Sprintf("equalizer=f=%d:t=q:w=1.414:g=%.1f", EQBandsHz[i], g))
		}
	}
	if boostPct > 0 && (boostPct < 99.5 || boostPct > 100.5) {
		if boostPct > 200 {
			boostPct = 200
		}
		vol := boostPct / 100.0
		parts = append(parts, fmt.Sprintf("volume=%.2f", vol))
	}
	if lateNight {
		parts = append(parts, "acompressor=threshold=-20dB:ratio=4:attack=5:release=100")
	}
	if len(parts) == 0 {
		return ""
	}
	return "lavfi=[" + strings.Join(parts, ",") + "]"
}

// BuildVideoFlipFilter compiles H/V flips into an mpv vf string.
func BuildVideoFlipFilter(hflip, vflip bool) string {
	var parts []string
	if hflip {
		parts = append(parts, "hflip")
	}
	if vflip {
		parts = append(parts, "vflip")
	}
	return strings.Join(parts, ",")
}

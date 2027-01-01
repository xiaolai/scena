package mpv

import (
	"fmt"
	"math"
)

// SetSecondarySubtitleTrack sets mpv's secondary-sid property (0 or negative disables it).
func (p *Player) SetSecondarySubtitleTrack(id int64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.closed {
		if id <= 0 {
			p.setStringLocked("secondary-sid", "no")
		} else {
			p.setInt64Locked("secondary-sid", id)
		}
	}
}

// SecondarySubtitleTrack returns the active secondary-sid track ID (0 when disabled).
func (p *Player) SecondarySubtitleTrack() int64 {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return 0
	}
	return p.getInt64Locked("secondary-sid")
}

// SetSubtitleDelay sets mpv's sub-delay property (seconds) for embedded subtitle sync.
func (p *Player) SetSubtitleDelay(sec float64) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if !p.closed && p.ctx != 0 {
		p.setDoubleLocked("sub-delay", sec)
	}
}

// SubtitleDelay returns mpv's active sub-delay property in seconds.
func (p *Player) SubtitleDelay() float64 {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed || p.ctx == 0 {
		return 0
	}
	return p.getDoubleLocked("sub-delay")
}

// SubtitleStyleSpec holds normalized embedded subtitle styling parameters mapped to libmpv properties.
type SubtitleStyleSpec struct {
	Font      string
	FontSize  float64
	Color     string
	BackColor string
	Border    float64
	Pos       float64
	MarginY   int64
}

// BuildEmbeddedSubtitleStyle converts Scena subtitle preferences into mpv property values
// using floating-point r/g/b/a color notation.
func BuildEmbeddedSubtitleStyle(fontFamily string, fontScale float64, colorName, backdrop string, posPercent float64, marginPx int) SubtitleStyleSpec {
	font := "sans-serif"
	switch fontFamily {
	case "Serif":
		font = "serif"
	case "Monospace":
		font = "monospace"
	case "Noto Sans CJK SC":
		font = "Noto Sans CJK SC"
	case "Sans", "":
		font = "sans-serif"
	default:
		font = fontFamily
	}

	if fontScale <= 0 || math.IsNaN(fontScale) || math.IsInf(fontScale, 0) {
		fontScale = 1.0
	}
	fontScale = math.Max(0.7, math.Min(1.8, fontScale))
	fontSize := math.Round(55.0 * fontScale)

	col := "1.000/1.000/1.000/1.000"
	switch colorName {
	case "yellow":
		col = "0.961/0.820/0.259/1.000"
	case "cyan":
		col = "0.220/0.741/0.973/1.000"
	case "amber":
		col = "0.984/0.749/0.141/1.000"
	}

	backColor := "0.000/0.000/0.000/0.700"
	border := 2.0
	switch backdrop {
	case "none":
		backColor = "0.000/0.000/0.000/0.000"
		border = 0.0
	case "soft":
		backColor = "0.000/0.000/0.000/0.450"
		border = 1.5
	case "outline":
		backColor = "0.000/0.000/0.000/0.000"
		border = 3.0
	}

	pos := 100.0 - math.Max(0.0, math.Min(40.0, posPercent))
	marginY := int64(marginPx)
	if marginY <= 0 {
		marginY = 18
	}
	if marginY > 120 {
		marginY = 120
	}
	return SubtitleStyleSpec{
		Font:      font,
		FontSize:  fontSize,
		Color:     col,
		BackColor: backColor,
		Border:    border,
		Pos:       pos,
		MarginY:   marginY,
	}
}

// ApplyEmbeddedSubtitleStyle applies font, size, color, backdrop, and position settings to libmpv.
func (p *Player) ApplyEmbeddedSubtitleStyle(fontFamily string, fontScale float64, colorName, backdrop string, posPercent float64, marginPx int) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed || p.ctx == 0 {
		return
	}
	spec := BuildEmbeddedSubtitleStyle(fontFamily, fontScale, colorName, backdrop, posPercent, marginPx)
	p.setStringLocked("sub-font", spec.Font)
	p.setDoubleLocked("sub-font-size", spec.FontSize)
	p.setStringLocked("sub-color", spec.Color)
	p.setStringLocked("sub-back-color", spec.BackColor)
	p.setDoubleLocked("sub-border-size", spec.Border)
	p.setDoubleLocked("sub-pos", spec.Pos)
	p.setInt64Locked("sub-margin-y", spec.MarginY)
}

// ProbeAudioDevices opens a lightweight headless libmpv core briefly to enumerate system audio output devices.
func ProbeAudioDevices() ([]AudioDevice, error) {
	p, err := NewCore(64, 64)
	if err != nil {
		return nil, fmt.Errorf("libmpv unavailable: %w", err)
	}
	defer p.Close()
	return p.AudioDevices(), nil
}

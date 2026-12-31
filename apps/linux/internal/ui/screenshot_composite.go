package ui

import (
	"image"
	"image/color"
	"image/draw"
	"image/png"
	"math"
	"os"
	"strings"

	"github.com/xiaolai/scena/apps/linux/internal/models"
)

// CompositeSubtitlesOnPNG overlays active primary and secondary external subtitle lines onto a PNG
// screenshot using pure Go image/png + image/draw with zero CGO dependencies.
func CompositeSubtitlesOnPNG(pngPath, primaryText, secondaryText string, snap models.Preferences) error {
	pText := strings.TrimSpace(primaryText)
	sText := strings.TrimSpace(secondaryText)
	if pText == "" && sText == "" {
		return nil
	}
	f, err := os.Open(pngPath)
	if err != nil {
		return err
	}
	src, err := png.Decode(f)
	_ = f.Close()
	if err != nil {
		return err
	}
	b := src.Bounds()
	canvas := image.NewNRGBA(b)
	draw.Draw(canvas, b, src, b.Min, draw.Src)

	w := b.Dx()
	h := b.Dy()
	scalePref := snap.SubtitleFontScale
	if scalePref <= 0 {
		scalePref = 1.0
	}
	// Scale readable 5x7 glyphs relative to frame height so 720p/1080p/4K screenshots stay crisp.
	glyphScale := int(math.Round(float64(h) / 260.0 * scalePref))
	if glyphScale < 2 {
		glyphScale = 2
	}
	if glyphScale > 10 {
		glyphScale = 10
	}
	fg := subtitleNRGBAColor(snap.SubtitleColor)
	bg := subtitleBackdropColor(snap.SubtitleBackdrop)

	margin := snap.SubtitleMarginPx
	if margin <= 0 {
		margin = 18
	}
	bottomPad := int(math.Round(float64(h)*math.Max(0, math.Min(40, snap.SubtitlePosPercent))/100.0)) + margin*glyphScale/2
	if bottomPad < 16 {
		bottomPad = 16
	}
	if bottomPad > h/2 {
		bottomPad = h / 2
	}

	var primaryTopY int
	if pText != "" {
		_, boxTop := drawSubtitleBlock(canvas, w, h, pText, h-bottomPad, true, glyphScale, fg, bg, snap.SubtitleBackdrop == "outline")
		primaryTopY = boxTop
	} else {
		primaryTopY = h - bottomPad
	}
	if sText != "" {
		if snap.SecondarySubtitleTopAnchored {
			topY := int(math.Max(20, float64(h)*0.06))
			drawSubtitleBlock(canvas, w, h, sText, topY, false, max(2, glyphScale-1), fg, bg, snap.SubtitleBackdrop == "outline")
		} else {
			drawSubtitleBlock(canvas, w, h, sText, primaryTopY-10, true, max(2, glyphScale-1), fg, bg, snap.SubtitleBackdrop == "outline")
		}
	}

	tmp := pngPath + ".sub.tmp"
	out, err := os.OpenFile(tmp, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	if err := png.Encode(out, canvas); err != nil {
		_ = out.Close()
		_ = os.Remove(tmp)
		return err
	}
	if err := out.Close(); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return os.Rename(tmp, pngPath)
}

func subtitleNRGBAColor(name string) color.NRGBA {
	switch name {
	case "yellow":
		return color.NRGBA{R: 245, G: 209, B: 66, A: 255}
	case "cyan":
		return color.NRGBA{R: 56, G: 189, B: 248, A: 255}
	case "amber":
		return color.NRGBA{R: 251, G: 191, B: 36, A: 255}
	default:
		return color.NRGBA{R: 255, G: 255, B: 255, A: 255}
	}
}

func subtitleBackdropColor(style string) color.NRGBA {
	switch style {
	case "none", "outline":
		return color.NRGBA{}
	case "soft":
		return color.NRGBA{R: 12, G: 14, B: 18, A: 130}
	default: // pill
		return color.NRGBA{R: 10, G: 12, B: 16, A: 195}
	}
}

func drawSubtitleBlock(dst *image.NRGBA, frameW, frameH int, text string, anchorY int, anchorBottom bool, scale int, fg, bg color.NRGBA, outline bool) (boxBottom, boxTop int) {
	lines := strings.Split(text, "\n")
	charW := 6 * scale
	lineH := 9 * scale
	padX := 4 * scale
	padY := 2 * scale

	maxLineW := 0
	for _, ln := range lines {
		lw := len([]rune(ln)) * charW
		if lw > maxLineW {
			maxLineW = lw
		}
	}
	if maxLineW == 0 {
		return anchorY, anchorY
	}
	totalH := len(lines)*lineH + padY*2
	totalW := maxLineW + padX*2
	if totalW > frameW-16 {
		totalW = frameW - 16
	}
	boxX := (frameW - totalW) / 2
	if anchorBottom {
		boxBottom = anchorY
		boxTop = anchorY - totalH
	} else {
		boxTop = anchorY
		boxBottom = anchorY + totalH
	}
	if boxTop < 4 {
		boxTop = 4
		boxBottom = boxTop + totalH
	}
	if boxBottom > frameH-4 {
		boxBottom = frameH - 4
		boxTop = boxBottom - totalH
	}

	if bg.A > 0 {
		draw.Draw(dst, image.Rect(boxX, boxTop, boxX+totalW, boxBottom), &image.Uniform{C: bg}, image.Point{}, draw.Over)
	}
	shadowCol := color.NRGBA{R: 0, G: 0, B: 0, A: 210}
	for li, ln := range lines {
		runes := []rune(ln)
		lw := len(runes) * charW
		startX := (frameW - lw) / 2
		startY := boxTop + padY + li*lineH
		for ri, r := range runes {
			gx := startX + ri*charW
			if gx+5*scale >= frameW-4 {
				break
			}
			glyph := lookupGlyph5x7(r)
			if outline {
				drawGlyph(dst, gx-1, startY, scale, glyph, shadowCol)
				drawGlyph(dst, gx+1, startY, scale, glyph, shadowCol)
				drawGlyph(dst, gx, startY-1, scale, glyph, shadowCol)
				drawGlyph(dst, gx, startY+1, scale, glyph, shadowCol)
			} else {
				drawGlyph(dst, gx+1, startY+1, scale, glyph, color.NRGBA{R: 0, G: 0, B: 0, A: 140})
			}
			drawGlyph(dst, gx, startY, scale, glyph, fg)
		}
	}
	return boxBottom, boxTop
}

func drawGlyph(dst *image.NRGBA, x0, y0, scale int, rows [7]uint8, col color.NRGBA) {
	b := dst.Bounds()
	for ry := 0; ry < 7; ry++ {
		bits := rows[ry]
		for rx := 0; rx < 5; rx++ {
			if (bits & (1 << uint(4-rx))) == 0 {
				continue
			}
			r := image.Rect(x0+rx*scale, y0+ry*scale, x0+(rx+1)*scale, y0+(ry+1)*scale).Intersect(b)
			if !r.Empty() {
				draw.Draw(dst, r, &image.Uniform{C: col}, image.Point{}, draw.Over)
			}
		}
	}
}

func lookupGlyph5x7(r rune) [7]uint8 {
	if r >= 'a' && r <= 'z' {
		r -= 'a' - 'A'
	}
	if g, ok := font5x7[r]; ok {
		return g
	}
	if r == ' ' || r == '\t' {
		return [7]uint8{}
	}
	// Clean compact box fallback for non-ASCII / unsupported glyphs.
	return [7]uint8{0x1F, 0x11, 0x11, 0x11, 0x11, 0x11, 0x1F}
}

var font5x7 = map[rune][7]uint8{
	'A': {0x0E, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11},
	'B': {0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E},
	'C': {0x0E, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0E},
	'D': {0x1C, 0x12, 0x11, 0x11, 0x11, 0x12, 0x1C},
	'E': {0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x1F},
	'F': {0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x10},
	'G': {0x0E, 0x11, 0x10, 0x17, 0x11, 0x11, 0x0F},
	'H': {0x11, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11},
	'I': {0x0E, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E},
	'J': {0x07, 0x02, 0x02, 0x02, 0x12, 0x12, 0x0C},
	'K': {0x11, 0x12, 0x14, 0x18, 0x14, 0x12, 0x11},
	'L': {0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1F},
	'M': {0x11, 0x1B, 0x15, 0x15, 0x11, 0x11, 0x11},
	'N': {0x11, 0x19, 0x15, 0x13, 0x11, 0x11, 0x11},
	'O': {0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E},
	'P': {0x1E, 0x11, 0x11, 0x1E, 0x10, 0x10, 0x10},
	'Q': {0x0E, 0x11, 0x11, 0x11, 0x15, 0x12, 0x0D},
	'R': {0x1E, 0x11, 0x11, 0x1E, 0x14, 0x12, 0x11},
	'S': {0x0F, 0x10, 0x10, 0x0E, 0x01, 0x01, 0x1E},
	'T': {0x1F, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04},
	'U': {0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E},
	'V': {0x11, 0x11, 0x11, 0x11, 0x11, 0x0A, 0x04},
	'W': {0x11, 0x11, 0x11, 0x15, 0x15, 0x1B, 0x11},
	'X': {0x11, 0x11, 0x0A, 0x04, 0x0A, 0x11, 0x11},
	'Y': {0x11, 0x11, 0x0A, 0x04, 0x04, 0x04, 0x04},
	'Z': {0x1F, 0x01, 0x02, 0x04, 0x08, 0x10, 0x1F},
	'0': {0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E},
	'1': {0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E},
	'2': {0x0E, 0x11, 0x01, 0x06, 0x08, 0x10, 0x1F},
	'3': {0x1E, 0x01, 0x01, 0x0E, 0x01, 0x01, 0x1E},
	'4': {0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02},
	'5': {0x1F, 0x10, 0x1E, 0x01, 0x01, 0x11, 0x0E},
	'6': {0x0E, 0x10, 0x10, 0x1E, 0x11, 0x11, 0x0E},
	'7': {0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08},
	'8': {0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E},
	'9': {0x0E, 0x11, 0x11, 0x0F, 0x01, 0x01, 0x0E},
	'.': {0x00, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x0C},
	',': {0x00, 0x00, 0x00, 0x00, 0x04, 0x04, 0x08},
	'!': {0x04, 0x04, 0x04, 0x04, 0x04, 0x00, 0x04},
	'?': {0x0E, 0x11, 0x01, 0x06, 0x04, 0x00, 0x04},
	':': {0x00, 0x0C, 0x0C, 0x00, 0x0C, 0x0C, 0x00},
	'-': {0x00, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00},
	'\'': {0x04, 0x04, 0x08, 0x00, 0x00, 0x00, 0x00},
	'"': {0x0A, 0x0A, 0x00, 0x00, 0x00, 0x00, 0x00},
	'(': {0x02, 0x04, 0x08, 0x08, 0x08, 0x04, 0x02},
	')': {0x08, 0x04, 0x02, 0x02, 0x02, 0x04, 0x08},
	'/': {0x01, 0x02, 0x02, 0x04, 0x08, 0x08, 0x10},
}

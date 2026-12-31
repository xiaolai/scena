package ui

import (
	"image"
	"image/color"
	"image/png"
	"os"
	"path/filepath"
	"testing"

	"github.com/xiaolai/scena/apps/linux/internal/models"
)

func TestCompositeSubtitlesOnPNGDrawsPixels(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "frame.png")
	img := image.NewNRGBA(image.Rect(0, 0, 640, 360))
	for y := 0; y < 360; y++ {
		for x := 0; x < 640; x++ {
			img.SetNRGBA(x, y, color.NRGBA{R: 20, G: 30, B: 40, A: 255})
		}
	}
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := png.Encode(f, img); err != nil {
		t.Fatal(err)
	}
	_ = f.Close()

	snap := models.Preferences{
		SubtitleColor:                "yellow",
		SubtitleBackdrop:             "pill",
		SubtitleFontScale:            1.0,
		SubtitleMarginPx:             18,
		SecondarySubtitleTopAnchored: true,
	}
	if err := CompositeSubtitlesOnPNG(path, "HELLO WORLD", "TOP LINE", snap); err != nil {
		t.Fatalf("CompositeSubtitlesOnPNG failed: %v", err)
	}
	in, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer in.Close()
	out, err := png.Decode(in)
	if err != nil {
		t.Fatal(err)
	}
	changedTop, changedBot := 0, 0
	for y := 0; y < 360; y++ {
		for x := 0; x < 640; x++ {
			r, g, b, _ := out.At(x, y).RGBA()
			if uint8(r>>8) != 20 || uint8(g>>8) != 30 || uint8(b>>8) != 40 {
				if y < 120 {
					changedTop++
				} else if y > 220 {
					changedBot++
				}
			}
		}
	}
	if changedTop == 0 || changedBot == 0 {
		t.Fatalf("expected both top and bottom subtitle regions drawn, top=%d bot=%d", changedTop, changedBot)
	}
}

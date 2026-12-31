package mpv

import (
	"strings"
	"testing"
)

func TestBuildLavfiEQFilter(t *testing.T) {
	if got := BuildLavfiEQFilter([10]float64{}, 100, false); got != "" {
		t.Fatalf("expected empty filter for flat 100%%, got %q", got)
	}
	if got := BuildLavfiEQFilter([10]float64{}, 0, false); got != "" {
		t.Fatalf("expected empty filter for unset 0%%, got %q", got)
	}
	if got := BuildLavfiEQFilter([10]float64{}, 50, false); got != "lavfi=[volume=0.50]" {
		t.Fatalf("expected attenuation filter for 50%%, got %q", got)
	}
	bands := EQPresetBands("dialogue")
	got := BuildLavfiEQFilter(bands, 125, true)
	if !strings.HasPrefix(got, "lavfi=[") || !strings.HasSuffix(got, "]") {
		t.Fatalf("invalid lavfi wrapper: %q", got)
	}
	if !strings.Contains(got, "equalizer=f=1000:t=q:w=1.414:g=4.5") {
		t.Fatalf("missing 1kHz dialogue lift: %q", got)
	}
	if !strings.Contains(got, "volume=1.25") {
		t.Fatalf("missing audio boost: %q", got)
	}
	if !strings.Contains(got, "acompressor=") {
		t.Fatalf("missing late-night compressor: %q", got)
	}
	// Verify clamping outside [-12, +12].
	over := BuildLavfiEQFilter([10]float64{99, -99}, 500, false)
	if !strings.Contains(over, "g=12.0") || !strings.Contains(over, "g=-12.0") || !strings.Contains(over, "volume=2.00") {
		t.Fatalf("expected clamped EQ & boost, got %q", over)
	}
}

func TestBuildVideoFlipFilter(t *testing.T) {
	if got := BuildVideoFlipFilter(false, false); got != "" {
		t.Fatalf("expected empty, got %q", got)
	}
	if got := BuildVideoFlipFilter(true, false); got != "hflip" {
		t.Fatalf("expected hflip, got %q", got)
	}
	if got := BuildVideoFlipFilter(true, true); got != "hflip,vflip" {
		t.Fatalf("expected hflip,vflip, got %q", got)
	}
}

func TestEOFEdgeTrackerTransitionsAndReset(t *testing.T) {
	var tr eofEdgeTracker
	// During LoadAt before file-loaded arrives, stale eof-reached=true must be ignored.
	tr.reset(true)
	if tr.onEOFReachedFlag(true) {
		t.Fatal("stale eof-reached=true before file-loaded must not fire EOF")
	}
	// file-loaded clears awaiting state; natural keep-open EOF fires exactly once.
	tr.onFileLoaded()
	if !tr.onEOFReachedFlag(true) {
		t.Fatal("expected rising edge eof-reached=true to fire EOF")
	}
	if tr.onEOFReachedFlag(true) {
		t.Fatal("repeated eof-reached=true must not re-fire EOF")
	}
	if tr.onEndFileEOF() {
		t.Fatal("END_FILE(EOF) after eof-reached edge must not double-fire")
	}
	// Seeking back flips eof-reached=false, re-arming edge detection for next EOF.
	if tr.onEOFReachedFlag(false) {
		t.Fatal("falling edge eof-reached=false must not fire EOF")
	}
	if !tr.onEOFReachedFlag(true) {
		t.Fatal("expected second rising edge after seek-back to fire EOF")
	}
	// Stop resets cleanly; END_FILE(EOF) fires once without later eof-reached double-fire.
	tr.reset(false)
	if !tr.onEndFileEOF() {
		t.Fatal("expected END_FILE(EOF) to fire once after reset")
	}
	if tr.onEOFReachedFlag(true) {
		t.Fatal("eof-reached=true after END_FILE(EOF) must not double-fire")
	}
}

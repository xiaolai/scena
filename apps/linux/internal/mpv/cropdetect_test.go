package mpv

import (
	"testing"
)

func TestParseCropDetectLineAndMetadata(t *testing.T) {
	line := "[Parsed_cropdetect_0 @ 0x55a1] x1:0 x2:1919 y1:138 y2:941 w:1920 h:804 x:0 y:138 pts:12000 t:1.200000 crop=1920:804:0:138"
	got, ok := ParseCropDetectLine(line)
	if !ok {
		t.Fatal("expected cropdetect line to parse")
	}
	want := CropRect{X: 0, Y: 138, W: 1920, H: 804}
	if got != want {
		t.Fatalf("got %+v, want %+v", got, want)
	}
	if got.MPVCropString() != "1920x804+0+138" {
		t.Fatalf("unexpected mpv crop string: %q", got.MPVCropString())
	}
	if got.LavfiCropFilterSpec() != "@scena_apply_crop:lavfi=[crop=1920:804:0:138]" {
		t.Fatalf("unexpected lavfi crop filter spec: %q", got.LavfiCropFilterSpec())
	}
	if _, ok := ParseCropDetectLine("frame=12 fps=24 crop=0:800:0:0"); ok {
		t.Fatal("expected zero width crop line rejected")
	}
	if _, ok := ParseCropDetectLine("no crop marker here"); ok {
		t.Fatal("expected missing crop marker rejected")
	}

	rawJSON := `{"lavfi.cropdetect.w":"1920","lavfi.cropdetect.h":"804","lavfi.cropdetect.x":"0","lavfi.cropdetect.y":"138"}`
	meta, ok := ParseCropDetectMetadataJSON(rawJSON)
	if !ok || meta != want {
		t.Fatalf("ParseCropDetectMetadataJSON = (%+v, %v), want (%+v, true)", meta, ok, want)
	}
	numJSON := `{"lavfi.cropdetect.w":1920,"lavfi.cropdetect.h":804,"lavfi.cropdetect.x":0,"lavfi.cropdetect.y":138}`
	metaNum, ok := ParseCropDetectMetadataJSON(numJSON)
	if !ok || metaNum != want {
		t.Fatalf("numeric ParseCropDetectMetadataJSON = (%+v, %v), want (%+v, true)", metaNum, ok, want)
	}
	if _, ok := ParseCropDetectMetadataJSON("{broken"); ok {
		t.Fatal("expected invalid JSON rejected")
	}
}

func TestCropDetectStabilityFilterAgreementToleranceAndArea(t *testing.T) {
	f := NewCropDetectStabilityFilter()
	base := CropRect{X: 0, Y: 138, W: 1920, H: 804}

	// First 4 frames within 2px tolerance must not trigger yet.
	jitter := []CropRect{
		{X: 0, Y: 138, W: 1920, H: 804},
		{X: 0, Y: 140, W: 1920, H: 802},
		{X: 1, Y: 139, W: 1918, H: 804},
		{X: 0, Y: 138, W: 1920, H: 804},
	}
	for i, sample := range jitter {
		if c, changed := f.Push(sample, 1920, 1080); changed || c != nil {
			t.Fatalf("frame %d triggered prematurely: (%+v, %v)", i+1, c, changed)
		}
	}
	// 5th agreeing frame applies crop.
	c, changed := f.Push(base, 1920, 1080)
	if !changed || c == nil || *c != base {
		t.Fatalf("frame 5 expected crop %+v, got (%+v, %v)", base, c, changed)
	}
	// Repeated matching frame must not re-fire.
	if c2, changed2 := f.Push(CropRect{X: 0, Y: 139, W: 1920, H: 802}, 1920, 1080); changed2 || c2 != nil {
		t.Fatalf("matching frame re-fired: (%+v, %v)", c2, changed2)
	}

	// Drift beyond 2px resets streak until 5 new frames agree.
	alt := CropRect{X: 0, Y: 120, W: 1920, H: 840}
	for i := 0; i < 4; i++ {
		if c3, changed3 := f.Push(alt, 1920, 1080); changed3 || c3 != nil {
			t.Fatalf("alt frame %d triggered prematurely: (%+v, %v)", i+1, c3, changed3)
		}
	}
	if c3, changed3 := f.Push(alt, 1920, 1080); !changed3 || c3 == nil || *c3 != alt {
		t.Fatalf("alt frame 5 expected %+v, got (%+v, %v)", alt, c3, changed3)
	}

	// Active area < 40% must be rejected even across 10 consecutive frames.
	tiny := CropRect{X: 500, Y: 400, W: 800, H: 400} // 320k / 2.07M ~= 15.4%
	for i := 0; i < 10; i++ {
		if c4, changed4 := f.Push(tiny, 1920, 1080); changed4 || c4 != nil {
			t.Fatalf("sub-40%% crop must be rejected, got (%+v, %v)", c4, changed4)
		}
	}
	// Full-frame agreement clears applied crop after 5 consecutive frames.
	full := CropRect{X: 0, Y: 0, W: 1920, H: 1080}
	for i := 0; i < 4; i++ {
		if _, changed5 := f.Push(full, 1920, 1080); changed5 {
			t.Fatalf("full-frame clear triggered prematurely at frame %d", i+1)
		}
	}
	c5, changed5 := f.Push(full, 1920, 1080)
	if !changed5 || c5 != nil || f.Applied() != nil {
		t.Fatalf("expected full-frame clear (nil, true), got (%+v, %v), applied=%+v", c5, changed5, f.Applied())
	}
}

func TestBuildVideoFilterChainPreservesFlipAndCropDetect(t *testing.T) {
	if got := BuildVideoFilterChain("", false); got != "" {
		t.Fatalf("got %q, want empty", got)
	}
	if got := BuildVideoFilterChain("hflip", false); got != "hflip" {
		t.Fatalf("got %q, want hflip", got)
	}
	if got := BuildVideoFilterChain("", true); got != CropDetectLabeledFilter {
		t.Fatalf("got %q, want %q", got, CropDetectLabeledFilter)
	}
	want := "hflip,vflip," + CropDetectLabeledFilter
	if got := BuildVideoFilterChain("hflip,vflip", true); got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
	crop := &CropRect{X: 0, Y: 92, W: 1280, H: 536}
	wantWithCrop := "hflip," + CropDetectLabeledFilter + "," + crop.LavfiCropFilterSpec()
	if got := BuildVideoFilterChainWithCrop("hflip", true, crop); got != wantWithCrop {
		t.Fatalf("got %q, want %q", got, wantWithCrop)
	}
	if got := BuildVideoFilterChainWithCrop("hflip", false, crop); got != "hflip" {
		t.Fatalf("autoCrop=false must drop applied crop, got %q", got)
	}
}

func TestEffectiveLinuxHWDecAndReparentVOErrorGuard(t *testing.T) {
	if got := EffectiveLinuxHWDec(false); got != defaultLinuxHWDec {
		t.Fatalf("autoCrop=false got %q, want %q", got, defaultLinuxHWDec)
	}
	if got := EffectiveLinuxHWDec(true); got != cropDetectLinuxHWDec {
		t.Fatalf("autoCrop=true got %q, want %q", got, cropDetectLinuxHWDec)
	}
	if !shouldSuppressReparentVOError(true, true, -15, "video output initialization failed") {
		t.Fatal("expected VO init error suppressed during reparent window")
	}
	if shouldSuppressReparentVOError(true, true, -1, "volume device disconnected") {
		t.Fatal("must not suppress unrelated error containing substring 'vo'")
	}
	if shouldSuppressReparentVOError(false, true, -15, "video output initialization failed") {
		t.Fatal("must not suppress VO init error when not reparenting")
	}
	if shouldSuppressReparentVOError(true, false, -15, "video output initialization failed") {
		t.Fatal("must not suppress VO init error after reparent window expires")
	}
	if shouldSuppressReparentVOError(true, true, -2, "file not found") {
		t.Fatal("must not suppress non-VO errors during reparent window")
	}
}

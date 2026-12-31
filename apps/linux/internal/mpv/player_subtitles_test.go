package mpv

import "testing"

func TestBuildEmbeddedSubtitleStyle(t *testing.T) {
	spec := BuildEmbeddedSubtitleStyle("Noto Sans CJK SC", 2.5, "yellow", "outline", 20, 40)
	if spec.Font != "Noto Sans CJK SC" {
		t.Fatalf("Font = %q", spec.Font)
	}
	if spec.FontSize != 99 {
		t.Fatalf("expected clamped 1.8*55=99, got %v", spec.FontSize)
	}
	if spec.Border != 3.0 {
		t.Fatalf("expected outline border 3.0, got %v", spec.Border)
	}
	if spec.Pos != 80 {
		t.Fatalf("expected sub-pos 80, got %v", spec.Pos)
	}
	if spec.MarginY != 40 {
		t.Fatalf("expected margin 40, got %d", spec.MarginY)
	}

	def := BuildEmbeddedSubtitleStyle("", 0, "white", "none", -5, 0)
	if def.Font != "sans-serif" || def.FontSize != 55 || def.Border != 0 || def.Pos != 100 || def.MarginY != 18 {
		t.Fatalf("unexpected defaults: %+v", def)
	}
}

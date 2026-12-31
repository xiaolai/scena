package ui

import (
	"strings"
	"testing"

	"github.com/xiaolai/scena/apps/linux"
)

func TestSpinaTokensAndResolvedCSS(t *testing.T) {
	if SpaceLG != 20 {
		t.Fatalf("expected reconciled SpaceLG=20, got %d", SpaceLG)
	}
	if WindowDefaultWidth != 1240 || WindowDefaultHeight != 760 {
		t.Fatalf("expected default window 1240x760, got %dx%d", WindowDefaultWidth, WindowDefaultHeight)
	}
	if WindowMinWidth != 420 || WindowMinHeight != 480 {
		t.Fatalf("expected compact min window 420x480, got %dx%d", WindowMinWidth, WindowMinHeight)
	}
	if BreakpointWidthSP != 760 {
		t.Fatalf("expected BreakpointWidthSP=760, got %d", BreakpointWidthSP)
	}
	if got := SpinaSpacePx("none", 99); got != 0 {
		t.Fatalf("expected SpinaSpacePx(none)=0, got %d", got)
	}

	resolved := resolveAppCSS()
	if strings.Contains(resolved, "{{") || strings.Contains(resolved, "}}") {
		t.Fatalf("unresolved Spina placeholder left in resolved app.css")
	}
	if strings.Contains(resolved, ":root") || strings.Contains(resolved, "--") {
		t.Fatalf("GTK4 app.css must not contain :root or -- custom properties")
	}
	if strings.Contains(linux.SpinaTokensCSS, ":root") || strings.Contains(linux.SpinaTokensCSS, "--") {
		t.Fatalf("spina-tokens.generated.css must stay pure @define-color without :root or --")
	}
}

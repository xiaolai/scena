package ui

import (
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"github.com/xiaolai/scena/apps/linux/internal/state"
)

// TestLinuxUIAllStringsLocalized enforces zero unlocalized user-facing English string literals
// in GTK/Adwaita constructors, setters, dialogs, and toast calls across apps/linux/internal/ui/.
func TestLinuxUIAllStringsLocalized(t *testing.T) {
	entries, err := os.ReadDir(".")
	if err != nil {
		t.Fatal(err)
	}
	fset := token.NewFileSet()
	checkedMethods := map[string]bool{
		"NewLabel":                 true,
		"SetLabel":                 true,
		"NewButtonWithLabel":       true,
		"NewCheckButtonWithLabel":  true,
		"NewToggleButtonWithLabel": true,
		"SetTooltipText":           true,
		"SetTitle":                 true,
		"SetSubtitle":              true,
		"SetDescription":           true,
		"SetPlaceholderText":       true,
		"SetHeading":               true,
		"SetBody":                  true,
		"SetText":                  true,
		"SetMarkup":                true,
		"setA11yLabel":             true,
		"ShowToast":                true,
		"ShowOSD":                  true,
		"NewAlertDialog":           true,
		"NewWindowTitle":           true,
		"NewStringList":            true,
		"AddResponse":              true,
		"menu.Append":              true,
	}
	// Genuine technical symbols, proper nouns, unit tokens, and format-only templates.
	allowedLiterals := map[string]bool{
		"Aa":                          true,
		"RSS…":                        true,
		"IMDb":                        true,
		"DRM · ":                      true,
		"A: ":                         true,
		"S: ":                         true,
		"https://":                    true,
		"https://example.com/stream.m3u8": true,
		"0.75x": true, "1.0x": true, "1.25x": true, "1.5x": true, "1.75x": true, "2.0x": true,
		"15m": true, "30m": true, "60m": true,
		"85%": true, "100%": true, "120%": true, "140%": true,
		"1×2": true, "2×2": true, "2×3": true,
		"16:9": true, "4:3": true, "1:1": true,
		"−50ms": true, "+50ms": true, "0ms": true,
		"−0.5s": true, "+0.5s": true, "0.0s": true,
		"−15s": true, "+30s": true,
		"en-US": true, "zh-CN": true, "ja-JP": true, "ko-KR": true, "fr-FR": true, "de-DE": true,
		"US": true, "CN": true, "JP": true, "GB": true, "DE": true, "CA": true, "AU": true,
		"Sans": true, "Serif": true, "Monospace": true, "Noto Sans CJK SC": true,
		" (Ctrl+,)": true, " (Ctrl+I)": true, " (Ctrl+Alt+Shift+H)": true, " (?)": true, " (Alt+←)": true, " (Alt+→)": true,
		"%d": true, "%.1f": true, "%.0f%%": true, "%+.0f": true, "%+.1fs": true, "%+dms": true,
		"%.0fs": true, "%dpx": true, "18px": true,
		"%dm": true, "%s · %s": true, "%s · %s · %s": true, "%s / %s": true, "%s %d%%": true,
		"%s %.1f": true, "%dx%d · %s · %s": true, "%dx%d · %s · %s · %s": true, "%s %+.1fs": true, "%s → %s": true, "@ %s · %s": true,
		"libmpv · opengl · hwdec=vaapi/nvdec":  true,
		"libmpv · sw · hwdec=vaapi/nvdec":      true,
		"libmpv · pending · hwdec=vaapi/nvdec": true,
		"%s: %d": true,
	}

	hasTwoLetters := func(s string) bool {
		run := 0
		for _, r := range s {
			if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') {
				run++
				if run >= 2 {
					return true
				}
			} else {
				run = 0
			}
		}
		return false
	}

	scanned := 0
	for _, e := range entries {
		name := e.Name()
		if e.IsDir() || !strings.HasSuffix(name, ".go") || strings.HasSuffix(name, "_test.go") {
			continue
		}
		scanned++
		file, err := parser.ParseFile(fset, name, nil, 0)
		if err != nil {
			t.Fatalf("parse %s: %v", name, err)
		}
		ast.Inspect(file, func(n ast.Node) bool {
			call, ok := n.(*ast.CallExpr)
			if !ok {
				return true
			}
			callee := ""
			qualified := ""
			switch fn := call.Fun.(type) {
			case *ast.Ident:
				callee = fn.Name
			case *ast.SelectorExpr:
				callee = fn.Sel.Name
				if recv, ok := fn.X.(*ast.Ident); ok {
					qualified = recv.Name + "." + fn.Sel.Name
				}
			}
			checkKey := ""
			if checkedMethods[callee] {
				checkKey = callee
			} else if qualified != "" && checkedMethods[qualified] {
				checkKey = qualified
			}
			if checkKey == "" {
				return true
			}
			for idx, arg := range call.Args {
				if checkKey == "AddResponse" && idx == 0 {
					continue
				}
				if checkKey == "menu.Append" && idx > 0 {
					continue
				}
				ast.Inspect(arg, func(sub ast.Node) bool {
					if sc, ok := sub.(*ast.CallExpr); ok {
						switch fn := sc.Fun.(type) {
						case *ast.Ident:
							if fn.Name == "trFmt" || fn.Name == "formatVotesTooltip" {
								return false
							}
						case *ast.SelectorExpr:
							if fn.Sel.Name == "Tr" {
								return false
							}
						}
					}
					if lit, ok := sub.(*ast.BasicLit); ok && lit.Kind == token.STRING {
						val, err := strconv.Unquote(lit.Value)
						if err != nil || allowedLiterals[val] || !hasTwoLetters(val) {
							return true
						}
						pos := fset.Position(lit.Pos())
						t.Errorf("%s:%d: unlocalized literal %q passed to %s", filepath.Base(pos.Filename), pos.Line, val, checkKey)
					}
					return true
				})
			}
			return true
		})
	}
	if scanned < 15 {
		t.Fatalf("expected >=15 UI files scanned, got %d", scanned)
	}
}

func TestZhCNLocalizationLookup(t *testing.T) {
	t.Setenv("LANGUAGE", "zh_CN:en")
	t.Setenv("LC_ALL", "zh_CN.UTF-8")
	t.Setenv("LANG", "zh_CN.UTF-8")
	state.ResetI18nCache()
	t.Cleanup(state.ResetI18nCache)

	cases := []struct {
		key      string
		fallback string
		want     string
	}{
		{"subtitle.dualEmbeddedWarning", "Two embedded tracks require libmpv", "同时显示两条内嵌字幕需要 libmpv"},
		{"wall.emptyTitle", "Multi-Stream Wall", "多画面展屏"},
		{"podcasts.voiceEQ", "Voice EQ", "人声增强"},
		{"settings.doubanResetCooldown", "Reset Cooldown", "重置冷却"},
		{"shortcuts.groupCinemaPlayback", "Cinema Playback", "影院播放"},
		{"webChannel.findMatchCase", "Match case", "区分大小写"},
		{"ratings.votesFormat", "(%s votes)", "（%s 人评分）"},
		{"transform.flipHShort", "Flip H", "水平翻转"},
		{"inspector.close", "Close Inspector", "关闭检查器"},
		{"nav.inspector", "Inspector", "检查器"},
		{"wall.layout.stageRail", "Stage + Rail", "主舞台 + 边栏"},
	}
	for _, tc := range cases {
		if got := state.Tr(tc.key, tc.fallback); got != tc.want {
			t.Errorf("state.Tr(%q) = %q, want %q", tc.key, got, tc.want)
		}
	}
}

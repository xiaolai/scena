package ui

import (
	_ "embed"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"codeberg.org/puregotk/puregotk/v4/gdk"
	"codeberg.org/puregotk/puregotk/v4/gobject"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"github.com/xiaolai/scena/apps/linux"
	"github.com/xiaolai/scena/apps/linux/generated"
)

//go:embed app.css
var appCSS string

// GNOME spacing rhythm and window bounds sourced directly from Spina generated tokens.
var (
	SpaceXS = int32(generated.SpacePx["xs"])
	SpaceSM = int32(generated.SpacePx["sm"])
	SpaceMD = int32(generated.SpacePx["md"])
	SpaceLG = int32(generated.SpacePx["lg"])
	SpaceXL = int32(generated.SpacePx["xl"])

	WindowDefaultWidth  = int(generated.SpacePx["windowDefaultWidth"])
	WindowDefaultHeight = int(generated.SpacePx["windowDefaultHeight"])
	WindowMinWidth      = int(generated.SpacePx["windowMinWidthCompact"])
	WindowMinHeight     = int(generated.SpacePx["windowMinHeightCompact"])
	BreakpointWidthSP   = int(generated.BreakpointsPx["compact"])
)

// SpinaSpacePx returns a Spina-generated spacing token in pixels, falling back when absent.
func SpinaSpacePx(key string, fallback int32) int32 {
	if v, ok := generated.SpacePx[key]; ok && v >= 0 {
		return int32(v)
	}
	return fallback
}

// SpinaRadiusPx returns a Spina-generated radius token in pixels, falling back when absent.
func SpinaRadiusPx(key string, fallback int32) int32 {
	if v, ok := generated.RadiusPx[key]; ok && v >= 0 {
		return int32(v)
	}
	return fallback
}

// SpinaFontSizePx returns a Spina-generated font-size token in pixels, falling back when absent.
func SpinaFontSizePx(key string, fallback float64) float64 {
	if v, ok := generated.FontSizePx[key]; ok && v > 0 {
		return v
	}
	return fallback
}

// SpinaBreakpointPx returns a Spina-generated breakpoint width in pixels, falling back when absent.
func SpinaBreakpointPx(key string, fallback int32) int32 {
	if v, ok := generated.BreakpointsPx[key]; ok && v > 0 {
		return int32(v)
	}
	return fallback
}

// SpinaOpacity returns a Spina-generated opacity scalar in [0, 1], falling back when absent.
func SpinaOpacity(key string, fallback float64) float64 {
	if v, ok := generated.Opacity[key]; ok && v >= 0 && v <= 1 {
		return v
	}
	return fallback
}

// SpinaMotionMs returns a Spina-generated motion duration in milliseconds, falling back when absent.
func SpinaMotionMs(key string, fallback uint32) uint32 {
	if v, ok := generated.MotionMs[key]; ok && v > 0 {
		return uint32(v)
	}
	return fallback
}

func fmtPx(v float64) string {
	return strconv.FormatFloat(v, 'f', -1, 64) + "px"
}

func fmtMs(v int64) string {
	return strconv.FormatInt(v, 10) + "ms"
}

// resolveAppCSS resolves Spina token placeholders inside embedded app.css without :root/-- vars.
func resolveAppCSS() string {
	replacer := strings.NewReplacer(
		"{{spina:space.none}}", fmtPx(generated.SpacePx["none"]),
		"{{spina:space.strokeThin}}", fmtPx(generated.SpacePx["strokeThin"]),
		"{{spina:space.strokeCurve}}", fmtPx(generated.SpacePx["strokeCurve"]),
		"{{spina:space.badgePadV}}", fmtPx(generated.SpacePx["badgePadV"]),
		"{{spina:space.badgePadH}}", fmtPx(generated.SpacePx["badgePadH"]),
		"{{spina:space.xs}}", fmtPx(generated.SpacePx["xs"]),
		"{{spina:space.rowPadV}}", fmtPx(generated.SpacePx["rowPadV"]),
		"{{spina:space.sm}}", fmtPx(generated.SpacePx["sm"]),
		"{{spina:space.wallGutter}}", fmtPx(generated.SpacePx["wallGutter"]),
		"{{spina:space.md}}", fmtPx(generated.SpacePx["md"]),
		"{{spina:space.subtitlePadH}}", fmtPx(generated.SpacePx["subtitlePadH"]),
		"{{spina:space.base}}", fmtPx(generated.SpacePx["base"]),
		"{{spina:space.osdIconSize}}", fmtPx(generated.SpacePx["osdIconSize"]),
		"{{spina:space.lg}}", fmtPx(generated.SpacePx["lg"]),
		"{{spina:space.xl}}", fmtPx(generated.SpacePx["xl"]),
		"{{spina:space.miniControlSize}}", fmtPx(generated.SpacePx["miniControlSize"]),
		"{{spina:space.controlSm}}", fmtPx(generated.SpacePx["controlSm"]),
		"{{spina:space.controlLg}}", fmtPx(generated.SpacePx["controlLg"]),
		"{{spina:space.webProgressHeight}}", fmtPx(generated.SpacePx["webProgressHeight"]),
		"{{spina:space.wallProgressTrackHeight}}", fmtPx(generated.SpacePx["wallProgressTrackHeight"]),
		"{{spina:space.subtitlePreviewHeight}}", fmtPx(generated.SpacePx["subtitlePreviewHeight"]),
		"{{spina:space.stageMinHeight}}", fmtPx(generated.SpacePx["stageMinHeight"]),
		"{{spina:radius.xs}}", fmtPx(generated.RadiusPx["xs"]),
		"{{spina:radius.sm}}", fmtPx(generated.RadiusPx["sm"]),
		"{{spina:radius.wallBadge}}", fmtPx(generated.RadiusPx["wallBadge"]),
		"{{spina:radius.subtitle}}", fmtPx(generated.RadiusPx["subtitle"]),
		"{{spina:radius.md}}", fmtPx(generated.RadiusPx["md"]),
		"{{spina:radius.wallTile}}", fmtPx(generated.RadiusPx["wallTile"]),
		"{{spina:radius.wallToast}}", fmtPx(generated.RadiusPx["wallToast"]),
		"{{spina:radius.wallHero}}", fmtPx(generated.RadiusPx["wallHero"]),
		"{{spina:radius.lg}}", fmtPx(generated.RadiusPx["lg"]),
		"{{spina:radius.hud}}", fmtPx(generated.RadiusPx["hud"]),
		"{{spina:fontSize.micro}}", fmtPx(generated.FontSizePx["micro"]),
		"{{spina:fontSize.badge}}", fmtPx(generated.FontSizePx["badge"]),
		"{{spina:fontSize.caption}}", fmtPx(generated.FontSizePx["caption"]),
		"{{spina:fontSize.footnote}}", fmtPx(generated.FontSizePx["footnote"]),
		"{{spina:fontSize.body}}", fmtPx(generated.FontSizePx["body"]),
		"{{spina:fontSize.osd}}", fmtPx(generated.FontSizePx["osd"]),
		"{{spina:fontSize.headline}}", fmtPx(generated.FontSizePx["headline"]),
		"{{spina:fontSize.subtitleSecondary}}", fmtPx(generated.FontSizePx["subtitleSecondary"]),
		"{{spina:fontSize.title}}", fmtPx(generated.FontSizePx["title"]),
		"{{spina:fontSize.subtitlePrimary}}", fmtPx(generated.FontSizePx["subtitlePrimary"]),
		"{{spina:fontSize.hero}}", fmtPx(generated.FontSizePx["hero"]),
		"{{spina:motion.fast}}", fmtMs(generated.MotionMs["fast"]),
		"{{spina:motion.base}}", fmtMs(generated.MotionMs["base"]),
		"{{spina:opacity.wallRimIdle}}", strconv.FormatFloat(generated.Opacity["wallRimIdle"], 'f', -1, 64),
		"{{spina:opacity.badgeFill}}", strconv.FormatFloat(generated.Opacity["badgeFill"], 'f', -1, 64),
	)
	return replacer.Replace(appCSS)
}

func loadStylesheets() {
	display := gdk.DisplayGetDefault()
	if display == nil {
		return
	}

	// Load embedded Spina token CSS (@define-color rules only, zero :root/-- variables).
	if linux.SpinaTokensCSS != "" {
		tp := gtk.NewCssProvider()
		tp.LoadFromString(linux.SpinaTokensCSS)
		gtk.StyleContextAddProviderForDisplay(display, tp, uint32(gtk.STYLE_PROVIDER_PRIORITY_APPLICATION))
		tp.Unref()
	}

	ap := gtk.NewCssProvider()
	ap.LoadFromString(resolveAppCSS())
	gtk.StyleContextAddProviderForDisplay(display, ap, uint32(gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)+1)
	ap.Unref()
}

func registerIconSearchPath() {
	display := gdk.DisplayGetDefault()
	if display == nil {
		return
	}
	theme := gtk.IconThemeGetForDisplay(display)
	if theme == nil {
		return
	}
	// Register all 32 embedded monochrome channel brand SVGs as *-symbolic.svg icons.
	registerChannelSymbols(theme)
	// Arch/Omarchy hosts occasionally set an uninstalled icon-theme name (missing index.theme),
	// causing GTK to miss standard Freedesktop symbolic icons. Only fall back to Adwaita when broken.
	if !theme.HasIcon("preferences-system-symbolic") || !theme.HasIcon("applications-multimedia-symbolic") {
		if _, err := os.Stat("/usr/share/icons/Adwaita/index.theme"); err == nil {
			if settings := gtk.SettingsGetDefault(); settings != nil {
				v := gobject.Value{}
				v.Init(gobject.TypeStringVal)
				v.SetString("Adwaita")
				settings.SetProperty("gtk-icon-theme-name", &v)
				v.Unset()
			}
		}
	}
	roots := make([]string, 0, 2)
	if exe, err := os.Executable(); err == nil {
		roots = append(roots, filepath.Dir(exe))
	}
	if wd, err := os.Getwd(); err == nil {
		roots = append(roots, wd)
	}
	for _, start := range roots {
		cur := start
		for i := 0; i < 6; i++ {
			cand := filepath.Join(cur, "apps", "linux", "assets", "icons")
			if st, err := os.Stat(cand); err == nil && st.IsDir() {
				theme.AddSearchPath(cand)
				return
			}
			parent := filepath.Dir(cur)
			if parent == cur {
				break
			}
			cur = parent
		}
	}
}

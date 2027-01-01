package ui

import (
	"fmt"
	"net/url"
	"strings"

	"codeberg.org/puregotk/puregotk/v4/gdk"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"codeberg.org/puregotk/puregotk/v4/pango"
	"github.com/xiaolai/scena/apps/linux/internal/mpv"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

// CinemaAudioStage renders a native GTK4/Libadwaita Now-Playing stage for audio-only media
// (local FLAC/MP3/M4A/Opus tracks and podcast episodes) inside CinemaView's stageStack.
type CinemaAudioStage struct {
	Root        *gtk.Overlay
	backdropPic *gtk.Picture
	artPic      *gtk.Picture
	artIcon     *gtk.Image
	titleLbl    *gtk.Label
	subtitleLbl *gtk.Label
	metaPill    *gtk.Label
	playBtn     *gtk.Button
	statusLbl   *gtk.Label
	covers      *coverCache
	activeArt   string
	lastMetaKey string

	onPlayClick func(gtk.Button)
}

// NewCinemaAudioStage builds the reusable audio-only Now-Playing stage bound to cinema.
func NewCinemaAudioStage(cinema *CinemaView) *CinemaAudioStage {
	s := &CinemaAudioStage{
		covers: newCoverCache(),
	}

	root := gtk.NewOverlay()
	root.AddCssClass("scena-cinema-root")
	root.SetVexpand(true)
	root.SetHexpand(true)

	bg := gtk.NewBox(gtk.OrientationVerticalValue, 0)
	bg.AddCssClass("scena-cinema-root")
	bg.SetHexpand(true)
	bg.SetVexpand(true)
	root.SetChild(&bg.Widget)

	backdrop := gtk.NewPicture()
	backdrop.SetCanShrink(true)
	backdrop.SetContentFit(gtk.ContentFitCoverValue)
	backdrop.SetHexpand(true)
	backdrop.SetVexpand(true)
	backdrop.SetVisible(false)
	s.backdropPic = backdrop
	root.AddOverlay(&backdrop.Widget)

	scrim := gtk.NewBox(gtk.OrientationVerticalValue, 0)
	scrim.AddCssClass("scena-detail-scrim")
	scrim.SetHexpand(true)
	scrim.SetVexpand(true)
	scrim.SetCanTarget(false)
	root.AddOverlay(&scrim.Widget)

	card := gtk.NewBox(gtk.OrientationVerticalValue, SpaceMD)
	card.AddCssClass("scena-audio-stage-card")
	card.SetHalign(gtk.AlignCenterValue)
	card.SetValign(gtk.AlignCenterValue)
	card.SetMarginTop(marginStageTop)
	card.SetMarginBottom(marginStageBottom)
	card.SetMarginStart(SpaceLG)
	card.SetMarginEnd(SpaceLG)

	artFrame := gtk.NewOverlay()
	artFrame.AddCssClass("scena-art-frame")
	artFrame.AddCssClass("scena-audio-stage-art")
	artFrame.SetSizeRequest(sizeAlbumArtLarge, sizeAlbumArtLarge)
	artFrame.SetHalign(gtk.AlignCenterValue)
	artFrame.SetOverflow(gtk.OverflowHiddenValue)

	artBg := gtk.NewBox(gtk.OrientationVerticalValue, 0)
	artBg.AddCssClass("scena-poster-slot")
	artBg.SetSizeRequest(sizeAlbumArtLarge, sizeAlbumArtLarge)
	artFrame.SetChild(&artBg.Widget)

	artIcon := gtk.NewImageFromIconName("audio-x-generic-symbolic")
	artIcon.AddCssClass("scena-plate-icon")
	artIcon.SetPixelSize(68)
	artIcon.SetHalign(gtk.AlignCenterValue)
	artIcon.SetValign(gtk.AlignCenterValue)
	s.artIcon = artIcon
	artFrame.AddOverlay(&artIcon.Widget)

	artPic := gtk.NewPicture()
	artPic.SetCanShrink(true)
	artPic.SetContentFit(gtk.ContentFitCoverValue)
	artPic.SetSizeRequest(sizeAlbumArtLarge, sizeAlbumArtLarge)
	artPic.SetVisible(false)
	s.artPic = artPic
	artFrame.AddOverlay(&artPic.Widget)
	card.Append(&artFrame.Widget)

	titleLbl := gtk.NewLabel(state.Tr("cinema.audioNowPlaying", "Now Playing"))
	titleLbl.AddCssClass("title-2")
	titleLbl.AddCssClass("scena-cinema-title")
	titleLbl.SetJustify(gtk.JustifyCenterValue)
	titleLbl.SetWrap(true)
	titleLbl.SetMaxWidthChars(36)
	titleLbl.SetLines(2)
	titleLbl.SetEllipsize(pango.EllipsizeEndValue)
	s.titleLbl = titleLbl
	card.Append(&titleLbl.Widget)

	subLbl := gtk.NewLabel("")
	subLbl.AddCssClass("scena-cinema-dim")
	subLbl.SetJustify(gtk.JustifyCenterValue)
	subLbl.SetWrap(true)
	subLbl.SetMaxWidthChars(38)
	subLbl.SetEllipsize(pango.EllipsizeEndValue)
	subLbl.SetVisible(false)
	s.subtitleLbl = subLbl
	card.Append(&subLbl.Widget)

	metaPill := gtk.NewLabel("")
	metaPill.AddCssClass("scena-chip-badge")
	metaPill.AddCssClass("numeric")
	metaPill.SetHalign(gtk.AlignCenterValue)
	metaPill.SetVisible(false)
	s.metaPill = metaPill
	card.Append(&metaPill.Widget)

	ctrlRow := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceSM)
	ctrlRow.SetHalign(gtk.AlignCenterValue)
	ctrlRow.SetMarginTop(SpaceXS)

	playBtn := gtk.NewButtonFromIconName("media-playback-pause-symbolic")
	playBtn.AddCssClass("circular")
	playBtn.AddCssClass("suggested-action")
	playBtn.AddCssClass("scena-audio-stage-play")
	playBtn.SetTooltipText(state.Tr("action.play", "Play / Pause"))
	setA11yLabel(playBtn, state.Tr("action.play", "Play / Pause"))
	s.onPlayClick = func(_ gtk.Button) {
		if cinema != nil {
			cinema.TogglePlayPause()
		}
	}
	playBtn.ConnectClicked(&s.onPlayClick)
	s.playBtn = playBtn
	ctrlRow.Append(&playBtn.Widget)

	statusLbl := gtk.NewLabel(state.Tr("status.playing", "Playing"))
	statusLbl.AddCssClass("caption")
	statusLbl.AddCssClass("scena-cinema-dim")
	s.statusLbl = statusLbl
	ctrlRow.Append(&statusLbl.Widget)

	card.Append(&ctrlRow.Widget)
	root.AddOverlay(&card.Widget)
	s.Root = root
	return s
}

// formatAudioMetadataPill formats codec, bitrate, and sample rate into a compact display badge.
func formatAudioMetadataPill(meta mpv.AudioMetadata) string {
	var parts []string
	if codec := strings.ToUpper(strings.TrimSpace(meta.Codec)); codec != "" {
		parts = append(parts, codec)
	}
	if meta.BitrateBps > 0 {
		parts = append(parts, fmt.Sprintf("%d kbps", int(meta.BitrateBps/1000.0+0.5)))
	}
	if meta.SampleRateHz > 0 {
		khz := float64(meta.SampleRateHz) / 1000.0
		if khz == float64(int(khz)) {
			parts = append(parts, fmt.Sprintf("%.0f kHz", khz))
		} else {
			parts = append(parts, fmt.Sprintf("%.1f kHz", khz))
		}
	}
	return strings.Join(parts, " · ")
}

// Update refreshes the audio Now-Playing card title, subtitle, artwork, and play/pause state.
func (s *CinemaAudioStage) Update(app *AppController, title, subtitle, artworkPath string, playing bool) {
	if s == nil {
		return
	}
	if strings.TrimSpace(title) == "" {
		title = state.Tr("cinema.audioNowPlaying", "Now Playing")
	}
	s.titleLbl.SetText(title)

	sub := strings.TrimSpace(subtitle)
	s.subtitleLbl.SetText(sub)
	s.subtitleLbl.SetVisible(sub != "")

	s.SetPlaying(playing)
	s.SetArtwork(app, artworkPath)
}

// SetPlaying synchronizes the centered play/pause control and status label with CinemaView.
func (s *CinemaAudioStage) SetPlaying(playing bool) {
	if s == nil {
		return
	}
	if playing {
		s.playBtn.SetIconName("media-playback-pause-symbolic")
		s.statusLbl.SetText(state.Tr("status.playing", "Playing"))
	} else {
		s.playBtn.SetIconName("media-playback-start-symbolic")
		s.statusLbl.SetText(state.Tr("status.paused", "Paused"))
	}
}

// UpdateMetadata lazily updates the codec/bitrate/sample-rate pill only when values change.
func (s *CinemaAudioStage) UpdateMetadata(meta mpv.AudioMetadata) {
	if s == nil || s.metaPill == nil {
		return
	}
	text := formatAudioMetadataPill(meta)
	if text == s.lastMetaKey {
		return
	}
	s.lastMetaKey = text
	s.metaPill.SetText(text)
	s.metaPill.SetVisible(text != "")
}

// SetArtwork loads local or cached HTTPS album/podcast artwork plus a blurred ambient backdrop.
func (s *CinemaAudioStage) SetArtwork(app *AppController, artworkPath string) {
	if s == nil {
		return
	}
	trimmed := strings.TrimSpace(artworkPath)
	if trimmed == s.activeArt {
		return
	}
	s.activeArt = trimmed
	var empty *gdk.MemoryTexture
	s.artPic.SetPaintable(empty)
	s.artPic.SetVisible(false)
	s.artIcon.SetVisible(true)
	s.backdropPic.SetPaintable(empty)
	s.backdropPic.SetVisible(false)

	if trimmed == "" {
		return
	}
	local := trimmed
	if strings.HasPrefix(strings.ToLower(trimmed), "file://") {
		if u, err := url.Parse(trimmed); err == nil && u.Path != "" {
			local = u.Path
		}
	}
	if mpv.IsRemoteHTTPURI(local) {
		if s.covers == nil {
			return
		}
		targetArt := trimmed
		if cached := s.covers.resolveLocal(trimmed, func(readyPath string) {
			if app != nil {
				app.dispatchUI(func() {
					if s.activeArt == targetArt {
						s.applyLocalArtwork(readyPath)
					}
				})
			}
		}); cached != "" {
			s.applyLocalArtwork(cached)
		}
		return
	}
	s.applyLocalArtwork(local)
}

func (s *CinemaAudioStage) applyLocalArtwork(localPath string) {
	if localPath == "" {
		return
	}
	if blurTex := makeBlurBackdropTexture(localPath, 128, 72); blurTex != nil {
		s.backdropPic.SetPaintable(blurTex)
		blurTex.Unref()
		s.backdropPic.SetVisible(true)
	}
	if tex, err := gdk.NewTextureFromFilename(localPath); err == nil && tex != nil {
		s.artPic.SetPaintable(tex)
		tex.Unref()
		s.artPic.SetVisible(true)
		s.artIcon.SetVisible(false)
	}
}

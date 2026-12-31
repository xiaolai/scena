package ui

import (
	"fmt"
	"slices"
	"sort"
	"strconv"
	"strings"

	"codeberg.org/puregotk/puregotk/v4/adw"
	"codeberg.org/puregotk/puregotk/v4/gdk"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"codeberg.org/puregotk/puregotk/v4/pango"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

func (v *LocalMediaView) appendPosterCard(ge libraryGridEntry, idx int) {
	it := ge.rep
	card := gtk.NewBox(gtk.OrientationVerticalValue, SpinaSpacePx("rowPadV", 6))
	card.AddCssClass("scena-poster-card")
	card.SetValign(gtk.AlignStartValue)
	setA11yLabel(card, it.Title)

	aspectFrame := gtk.NewAspectFrame(0.5, 0.5, 2.0/3.0, false)
	aspectFrame.SetObeyChild(false)
	aspectFrame.SetHexpand(true)
	aspectFrame.SetValign(gtk.AlignStartValue)

	overlay := gtk.NewOverlay()
	overlay.AddCssClass("scena-art-frame")
	overlay.SetOverflow(gtk.OverflowHiddenValue)

	bg := gtk.NewBox(gtk.OrientationVerticalValue, SpinaSpacePx("none", 0))
	switch idx % 3 {
	case 1:
		bg.AddCssClass("scena-poster-slot-alt")
	case 2:
		bg.AddCssClass("scena-poster-slot-warm")
	default:
		bg.AddCssClass("scena-poster-slot")
	}
	bg.SetHexpand(true)
	bg.SetVexpand(true)
	overlay.SetChild(&bg.Widget)

	if it.PosterPath != "" {
		needsBackdrop := false
		if iw, ih, ok := imageDimensions(it.PosterPath); ok && ih > 0 {
			// Square album covers (1:1) and landscape stills both sit inset over blurred atmospheric backdrop.
			needsBackdrop = float64(iw)/float64(ih) > 0.80
		}
		if needsBackdrop {
			if blurTex := makeBlurBackdropTexture(it.PosterPath, 48, 72); blurTex != nil {
				bp := gtk.NewPictureForPaintable(blurTex)
				blurTex.Unref()
				bp.SetCanShrink(true)
				bp.SetHexpand(true)
				bp.SetVexpand(true)
				bp.SetContentFit(gtk.ContentFitCoverValue)
				overlay.AddOverlay(&bp.Widget)
			}
		}
		if tex, err := gdk.NewTextureFromFilename(it.PosterPath); err == nil && tex != nil {
			pic := gtk.NewPictureForPaintable(tex)
			tex.Unref()
			pic.AddCssClass("scena-cover-image")
			pic.SetCanShrink(true)
			pic.SetHexpand(true)
			pic.SetVexpand(true)
			if needsBackdrop {
				pic.SetContentFit(gtk.ContentFitContainValue)
				pic.SetMarginStart(SpinaSpacePx("rowPadV", 6))
				pic.SetMarginEnd(SpinaSpacePx("rowPadV", 6))
			} else {
				pic.SetContentFit(gtk.ContentFitCoverValue)
			}
			overlay.AddOverlay(&pic.Widget)
		}
	} else {
		iconName := "video-x-generic-symbolic"
		if strings.ToLower(it.Kind) == "audio" {
			iconName = "audio-x-generic-symbolic"
		} else if ge.isShow {
			iconName = "video-display-symbolic"
		}
		ic := gtk.NewImageFromIconName(iconName)
		ic.AddCssClass("scena-plate-icon")
		ic.SetPixelSize(SpinaSpacePx("wallTimeBadgeWidth", 42))
		ic.SetOpacity(0.55)
		ic.SetHalign(gtk.AlignCenterValue)
		ic.SetValign(gtk.AlignCenterValue)
		overlay.AddOverlay(&ic.Widget)
	}

	scrim := gtk.NewBox(gtk.OrientationVerticalValue, SpinaSpacePx("none", 0))
	scrim.AddCssClass("scena-art-scrim")
	scrim.SetHexpand(true)
	scrim.SetVexpand(true)
	overlay.AddOverlay(&scrim.Widget)

	// Top-left badge: TV unwatched count pill OR Watched pill.
	if ge.isShow {
		var pillTxt string
		cls := "scena-episode-pill"
		if ge.unwatch == 0 {
			pillTxt = state.Tr("library.allWatched", "All Watched")
			cls = "scena-watched-pill"
		} else {
			pillTxt = fmt.Sprintf(state.Tr("library.unwatchedCountFormat", "%d left"), ge.unwatch)
		}
		epLbl := gtk.NewLabel(pillTxt)
		epLbl.AddCssClass(cls)
		epLbl.AddCssClass("numeric")
		epLbl.SetHalign(gtk.AlignStartValue)
		epLbl.SetValign(gtk.AlignStartValue)
		epLbl.SetMarginTop(SpinaSpacePx("rowPadV", 6))
		epLbl.SetMarginStart(SpinaSpacePx("rowPadV", 6))
		overlay.AddOverlay(&epLbl.Widget)
	} else if v.app.Prefs.IsLocalWatched(it.Path) {
		wLbl := gtk.NewLabel(state.Tr("library.watched", "Watched"))
		wLbl.AddCssClass("scena-watched-pill")
		wLbl.SetHalign(gtk.AlignStartValue)
		wLbl.SetValign(gtk.AlignStartValue)
		wLbl.SetMarginTop(SpinaSpacePx("rowPadV", 6))
		wLbl.SetMarginStart(SpinaSpacePx("rowPadV", 6))
		overlay.AddOverlay(&wLbl.Widget)
	}

	// Top-right IMDb score badge.
	if it.IMDbRating != nil {
		rLbl := gtk.NewLabel(fmt.Sprintf("%.1f", *it.IMDbRating))
		rLbl.AddCssClass("scena-rating-badge")
		rLbl.AddCssClass("numeric")
		rLbl.SetHalign(gtk.AlignEndValue)
		rLbl.SetValign(gtk.AlignStartValue)
		rLbl.SetMarginTop(SpinaSpacePx("rowPadV", 6))
		rLbl.SetMarginEnd(SpinaSpacePx("rowPadV", 6))
		overlay.AddOverlay(&rLbl.Widget)
	}

	// Bottom quality tag / duration badge over scrim.
	bottomRow := gtk.NewBox(gtk.OrientationHorizontalValue, SpinaSpacePx("xs", 4))
	bottomRow.SetHalign(gtk.AlignStartValue)
	bottomRow.SetValign(gtk.AlignEndValue)
	bottomRow.SetMarginBottom(SpinaSpacePx("wallGutter", 10))
	bottomRow.SetMarginStart(SpinaSpacePx("rowPadV", 6))
	if len(it.SourceTags) > 0 {
		qLbl := gtk.NewLabel(it.SourceTags[0])
		qLbl.AddCssClass("scena-quality-pill")
		bottomRow.Append(&qLbl.Widget)
	}
	if it.RuntimeMinutes != nil && *it.RuntimeMinutes > 0 {
		dLbl := gtk.NewLabel(fmt.Sprintf("%dm", *it.RuntimeMinutes))
		dLbl.AddCssClass("scena-quality-pill")
		dLbl.AddCssClass("numeric")
		bottomRow.Append(&dLbl.Widget)
	}
	overlay.AddOverlay(&bottomRow.Widget)

	if !ge.isShow {
		if frac, ok := v.historyFractionFor(it.Path); ok {
			pb := gtk.NewProgressBar()
			pb.AddCssClass("scena-progress-edge")
			pb.SetFraction(frac)
			pb.SetHexpand(true)
			pb.SetHalign(gtk.AlignFillValue)
			pb.SetValign(gtk.AlignEndValue)
			overlay.AddOverlay(&pb.Widget)
		}
	}

	aspectFrame.SetChild(&overlay.Widget)
	card.Append(&aspectFrame.Widget)

	displayTitle := it.Title
	if ge.isShow && ge.showName != "" {
		displayTitle = ge.showName
	}
	title := gtk.NewLabel(displayTitle)
	title.SetXalign(0)
	title.SetEllipsize(pango.EllipsizeEndValue)
	title.AddCssClass("heading")
	card.Append(&title.Widget)

	meta := []string{}
	if it.Year != nil {
		meta = append(meta, strconv.Itoa(*it.Year))
	}
	if ge.isShow {
		meta = append(meta, fmt.Sprintf(state.Tr("library.episodeCountShortFormat", "%d ep"), len(ge.episodes)))
	} else if len(it.SubtitlePaths) > 0 {
		meta = append(meta, fmt.Sprintf(state.Tr("library.subtitleCountShortFormat", "%d sub"), len(it.SubtitlePaths)))
	} else if strings.ToLower(it.Kind) == "audio" {
		meta = append(meta, state.Tr("library.tabAudio", "Audio"))
	} else {
		meta = append(meta, state.Tr("library.tabMovies", "Movie"))
	}
	sub := gtk.NewLabel(strings.Join(meta, " · "))
	sub.SetXalign(0)
	sub.SetEllipsize(pango.EllipsizeEndValue)
	sub.AddCssClass("caption")
	sub.AddCssClass("dim-label")
	card.Append(&sub.Widget)

	v.gridFlow.Insert(&card.Widget, -1)
}

func (v *LocalMediaView) openShowDrillIn(ge libraryGridEntry) {
	eps := slices.Clone(ge.episodes)
	sort.SliceStable(eps, func(i, j int) bool {
		si, sj := 0, 0
		if eps[i].Season != nil {
			si = *eps[i].Season
		}
		if eps[j].Season != nil {
			sj = *eps[j].Season
		}
		if si != sj {
			return si < sj
		}
		ei, ej := 0, 0
		if eps[i].Episode != nil {
			ei = *eps[i].Episode
		}
		if eps[j].Episode != nil {
			ej = *eps[j].Episode
		}
		return ei < ej
	})
	v.activeEpisodes = eps
	v.showTitleLbl.SetText(ge.showName)
	watched := len(eps) - ge.unwatch
	v.showMetaLbl.SetText(fmt.Sprintf(state.Tr("library.seasonWatchedCountFormat", "%d / %d watched"), watched, len(eps)))

	clearListBoxChildren(v.showEpList)
	for _, ep := range eps {
		row := adw.NewActionRow()
		row.SetActivatable(true)
		t := ep.Title
		if ep.Season != nil && ep.Episode != nil {
			t = fmt.Sprintf("S%02dE%02d · %s", *ep.Season, *ep.Episode, ep.Title)
		}
		row.SetTitle(t)
		meta := []string{}
		if ep.Season != nil {
			meta = append(meta, fmt.Sprintf(state.Tr("library.seasonNumberFormat", "Season %d"), *ep.Season))
		}
		if len(ep.SourceTags) > 0 {
			meta = append(meta, strings.Join(ep.SourceTags, " · "))
		}
		if v.app.Prefs.IsLocalWatched(ep.Path) {
			meta = append(meta, state.Tr("library.watched", "Watched"))
		}
		row.SetSubtitle(strings.Join(meta, " · "))
		ic := gtk.NewImageFromIconName("media-playback-start-symbolic")
		if v.app.Prefs.IsLocalWatched(ep.Path) {
			ic = gtk.NewImageFromIconName("object-select-symbolic")
		}
		row.AddSuffix(&ic.Widget)
		v.showEpList.Append(&row.Widget)
	}
	v.statusStack.SetVisibleChildName("show")
}

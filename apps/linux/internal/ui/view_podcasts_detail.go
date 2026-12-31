package ui

import (
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"codeberg.org/puregotk/puregotk/v4/gdk"
	"codeberg.org/puregotk/puregotk/v4/gio"
	"codeberg.org/puregotk/puregotk/v4/glib"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"codeberg.org/puregotk/puregotk/v4/pango"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

func (v *PodcastsView) setupEpisodeActions() {
	grp := gio.NewSimpleActionGroup()
	vt := glib.NewVariantType("i")

	reg := func(name string, cb *func(gio.SimpleAction, uintptr)) {
		act := gio.NewSimpleAction(name, vt)
		act.ConnectActivate(cb)
		grp.AddAction(act)
	}
	v.onEpPlay = func(_ gio.SimpleAction, p uintptr) {
		if ep := v.episodeByFilteredIdx(p); ep != nil {
			v.playEpisode(*ep)
		}
	}
	v.onEpDownload = func(_ gio.SimpleAction, p uintptr) {
		if ep := v.episodeByFilteredIdx(p); ep != nil {
			v.downloadEpisodeOffline(*ep)
		}
	}
	v.onEpDelete = func(_ gio.SimpleAction, p uintptr) {
		if ep := v.episodeByFilteredIdx(p); ep != nil {
			v.deleteEpisodeDownload(*ep)
		}
	}
	v.onEpNotes = func(_ gio.SimpleAction, p uintptr) {
		if ep := v.episodeByFilteredIdx(p); ep != nil {
			if v.expandedNotesID == ep.ID {
				v.expandedNotesID = ""
			} else {
				v.expandedNotesID = ep.ID
			}
			v.rebuildEpisodeRows()
		}
	}
	v.onEpTogglePlayed = func(_ gio.SimpleAction, p uintptr) {
		if ep := v.episodeByFilteredIdx(p); ep != nil {
			v.toggleEpisodePlayed(ep.ID)
		}
	}
	v.onEpCopyLink = func(_ gio.SimpleAction, p uintptr) {
		if ep := v.episodeByFilteredIdx(p); ep != nil && ep.AudioURL != "" {
			v.mw.CopyTextToClipboard(ep.AudioURL)
			v.mw.ShowToast(state.Tr("podcasts.copiedEpisodeLink", "Copied episode link"))
		}
	}
	reg("play", &v.onEpPlay)
	reg("download", &v.onEpDownload)
	reg("delete", &v.onEpDelete)
	reg("notes", &v.onEpNotes)
	reg("toggle-played", &v.onEpTogglePlayed)
	reg("copy-link", &v.onEpCopyLink)
	vt.Free()
	v.Root.InsertActionGroup("ep", grp)
}

func (v *PodcastsView) episodeByFilteredIdx(paramPtr uintptr) *coreabi.PodcastEpisode {
	idx, ok := variantInt32FromPtr(paramPtr)
	if !ok || idx < 0 || idx >= len(v.filteredEpisodes) {
		return nil
	}
	ep := v.filteredEpisodes[idx]
	return &ep
}

func (v *PodcastsView) isEpisodePlayed(epID string) bool {
	return slices.Contains(v.app.Prefs.Snapshot().PlayedPodcastEpisodeIDs, epID)
}

func (v *PodcastsView) toggleEpisodePlayed(epID string) {
	markPlayed := true
	_ = v.app.Prefs.Update(func(p *models.Preferences) {
		if slices.Contains(p.PlayedPodcastEpisodeIDs, epID) {
			markPlayed = false
			p.PlayedPodcastEpisodeIDs = slices.DeleteFunc(p.PlayedPodcastEpisodeIDs, func(id string) bool { return id == epID })
		} else {
			p.PlayedPodcastEpisodeIDs = append(p.PlayedPodcastEpisodeIDs, epID)
		}
	})
	if v.app.Podcasts != nil {
		showID := ""
		if v.activeShow != nil {
			showID = v.activeShow.ID
		}
		_, _ = v.app.Podcasts.UpdateEpisodeProgress(showID, epID, 0, nil, &markPlayed, !markPlayed)
	}
	v.rebuildShowRows()
	v.rebuildEpisodeRows()
	if v.mw != nil {
		v.mw.UpdateSidebarStatus()
	}
}

func (v *PodcastsView) unplayedCountForShow(show coreabi.PodcastShow, played []string) int {
	n := 0
	for _, ep := range show.Episodes {
		if !slices.Contains(played, ep.ID) {
			n++
		}
	}
	return n
}

func (v *PodcastsView) deleteEpisodeDownload(ep coreabi.PodcastEpisode) {
	if local := v.localEpisodePath(ep.ID); local != "" {
		_ = os.Remove(local)
		v.mw.ShowToast(state.Tr("podcasts.deletedOfflinePrefix", "Deleted offline copy of ") + ep.Title)
		v.rebuildEpisodeRows()
	}
}

func (v *PodcastsView) playEpisode(ep coreabi.PodcastEpisode) {
	if v.activeShow == nil {
		return
	}
	playTarget := ep.AudioURL
	if local := v.localEpisodePath(ep.ID); local != "" {
		playTarget = local
	}
	snap := v.app.Prefs.Snapshot()
	if spd, ok := snap.PodcastSpeedByShow[v.activeShow.ID]; ok && spd > 0 {
		v.mw.Cinema.SetSpeed(spd)
	}
	art := ""
	if ep.ArtworkURL != nil && *ep.ArtworkURL != "" {
		art = *ep.ArtworkURL
	} else if v.activeShow.ArtworkURL != nil {
		art = *v.activeShow.ArtworkURL
	}
	resumeSec := snap.PodcastResumeByEpisode[ep.ID]
	v.activeEp = &ep
	v.activeEpShowTitle = v.activeShow.Title
	v.updateMiniPlayer(ep, v.activeShow.Title, art)
	queueTargets := make([]string, 0, len(v.activeShow.Episodes))
	qIdx := 0
	for i, candidate := range v.activeShow.Episodes {
		target := candidate.AudioURL
		if local := v.localEpisodePath(candidate.ID); local != "" {
			target = local
		}
		if candidate.ID == ep.ID {
			qIdx = i
		}
		queueTargets = append(queueTargets, target)
	}
	if len(queueTargets) > 0 {
		v.mw.Cinema.SetQueue(queueTargets, qIdx)
	}
	v.mw.Cinema.OpenMediaWithMeta(playTarget, ep.Title, v.activeShow.Title, "", art, resumeSec)
	v.mw.Cinema.SetActivePodcastEpisode(ep.ID)
	v.mw.UpdateSidebarStatus()
}

func (v *PodcastsView) buildMiniPlayerBar() *gtk.Box {
	bar := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceSM)
	bar.AddCssClass("scena-podcast-miniplayer")
	bar.SetVisible(false)

	pic := gtk.NewImage()
	pic.SetPixelSize(SpinaSpacePx("podcastRowArtworkSize", 40))
	pic.SetValign(gtk.AlignCenterValue)
	pic.AddCssClass("scena-cover-image")
	v.miniArtPic = pic
	bar.Append(&pic.Widget)

	meta := gtk.NewBox(gtk.OrientationVerticalValue, SpinaSpacePx("strokeCurve", 2))
	meta.SetHexpand(true)
	tLbl := gtk.NewLabel("")
	tLbl.AddCssClass("heading")
	tLbl.SetXalign(0)
	tLbl.SetEllipsize(pango.EllipsizeEndValue)
	sLbl := gtk.NewLabel("")
	sLbl.AddCssClass("caption")
	sLbl.AddCssClass("dim-label")
	sLbl.SetXalign(0)
	sLbl.SetEllipsize(pango.EllipsizeEndValue)
	v.miniTitleLbl = tLbl
	v.miniShowLbl = sLbl
	meta.Append(&tLbl.Widget)
	meta.Append(&sLbl.Widget)
	bar.Append(&meta.Widget)

	back15 := gtk.NewButtonWithLabel("−15s")
	back15.AddCssClass("flat")
	v.onMiniBack = func(_ gtk.Button) { v.mw.Cinema.SeekRelative(-15) }
	back15.ConnectClicked(&v.onMiniBack)

	playBtn := gtk.NewButtonFromIconName("media-playback-pause-symbolic")
	playBtn.AddCssClass("suggested-action")
	playBtn.SetTooltipText(state.Tr("action.play", "Play / Pause"))
	setA11yLabel(playBtn, state.Tr("action.play", "Play / Pause"))
	v.miniPlayBtn = playBtn
	v.onMiniPlay = func(_ gtk.Button) {
		v.mw.Cinema.TogglePlayPause()
		if v.mw.Cinema.isPlaying {
			v.miniPlayBtn.SetIconName("media-playback-pause-symbolic")
		} else {
			v.miniPlayBtn.SetIconName("media-playback-start-symbolic")
		}
	}
	playBtn.ConnectClicked(&v.onMiniPlay)

	fwd30 := gtk.NewButtonWithLabel("+30s")
	fwd30.AddCssClass("flat")
	v.onMiniFwd = func(_ gtk.Button) { v.mw.Cinema.SeekRelative(30) }
	fwd30.ConnectClicked(&v.onMiniFwd)

	openBtn := gtk.NewButtonWithLabel(state.Tr("cinema.openInCinema", "Open Cinema"))
	openBtn.AddCssClass("flat")
	v.onMiniCinema = func(_ gtk.Button) { v.mw.Navigate(models.Route{Kind: "cinema"}) }
	openBtn.ConnectClicked(&v.onMiniCinema)

	bar.Append(&back15.Widget)
	bar.Append(&playBtn.Widget)
	bar.Append(&fwd30.Widget)
	bar.Append(&openBtn.Widget)
	v.miniBar = bar
	return bar
}

func (v *PodcastsView) updateMiniPlayer(ep coreabi.PodcastEpisode, showTitle, artURL string) {
	if v.miniBar == nil {
		return
	}
	v.miniTitleLbl.SetText(ep.Title)
	v.miniShowLbl.SetText(showTitle)
	v.miniPlayBtn.SetIconName("media-playback-pause-symbolic")
	v.miniBar.SetVisible(true)
	if artURL != "" && v.miniArtPic != nil {
		applyImageAsync(v.covers, v.app, artURL, v.miniArtPic)
	}
}

func applyImageAsync(cache *coverCache, app *AppController, artURL string, img *gtk.Image) {
	if cache == nil || img == nil || artURL == "" {
		return
	}
	// Retain GTK widget across async fetch so row rebuilds cannot trigger UAF before dispatchUI runs.
	img.Ref()
	local := cache.resolveLocal(artURL, func(fetched string) {
		app.dispatchUI(func() {
			defer img.Unref()
			if img.GetParent() == nil {
				return
			}
			if tex, err := gdk.NewTextureFromFilename(fetched); err == nil && tex != nil {
				img.SetFromPaintable(tex)
				tex.Unref()
				img.SetVisible(true)
			}
		})
	})
	if local != "" {
		defer img.Unref()
		if tex, err := gdk.NewTextureFromFilename(local); err == nil && tex != nil {
			img.SetFromPaintable(tex)
			tex.Unref()
			img.SetVisible(true)
		}
	}
}

func (v *PodcastsView) showEpisodeContextMenu(idx int, x, y int32) {
	if idx < 0 || idx >= len(v.filteredEpisodes) {
		return
	}
	ep := v.filteredEpisodes[idx]
	menu := gio.NewMenu()
	if v.isEpisodePlayed(ep.ID) {
		menu.Append(state.Tr("podcasts.markUnplayed", "Mark as Unplayed"), fmt.Sprintf("ep.toggle-played(%d)", idx))
	} else {
		menu.Append(state.Tr("podcasts.markPlayed", "Mark as Played"), fmt.Sprintf("ep.toggle-played(%d)", idx))
	}
	if v.localEpisodePath(ep.ID) != "" {
		menu.Append(state.Tr("podcasts.deleteDownload", "Delete Download"), fmt.Sprintf("ep.delete(%d)", idx))
	} else {
		menu.Append(state.Tr("podcasts.downloadOffline", "Download Offline"), fmt.Sprintf("ep.download(%d)", idx))
	}
	menu.Append(state.Tr("podcasts.toggleShowNotes", "Toggle Show Notes"), fmt.Sprintf("ep.notes(%d)", idx))
	menu.Append(state.Tr("podcasts.copyEpisodeLink", "Copy Episode Link"), fmt.Sprintf("ep.copy-link(%d)", idx))

	if v.epCtxPop == nil {
		pop := gtk.NewPopoverMenuFromModel(&menu.MenuModel)
		pop.SetHasArrow(false)
		pop.SetParent(&v.episodeList.Widget)
		v.epCtxPop = pop
	} else {
		v.epCtxPop.SetMenuModel(&menu.MenuModel)
	}
	rect := gdk.Rectangle{X: x, Y: y, Width: 1, Height: 1}
	v.epCtxPop.SetPointingTo(&rect)
	v.epCtxPop.Popup()
	menu.Unref()
}

func (v *PodcastsView) rebuildEpisodeRows() {
	clearListBoxChildren(v.episodeList)
	v.filteredEpisodes = nil
	if v.activeShow == nil {
		return
	}
	snap := v.app.Prefs.Snapshot()
	for _, ep := range v.activeShow.Episodes {
		played := slices.Contains(snap.PlayedPodcastEpisodeIDs, ep.ID)
		downloaded := v.localEpisodePath(ep.ID) != ""
		switch v.epFilter {
		case "unplayed":
			if played {
				continue
			}
		case "downloaded":
			if !downloaded {
				continue
			}
		}
		if v.epQuery != "" {
			if !strings.Contains(strings.ToLower(ep.Title), v.epQuery) &&
				!strings.Contains(strings.ToLower(ep.Summary), v.epQuery) {
				continue
			}
		}
		v.filteredEpisodes = append(v.filteredEpisodes, ep)
	}

	if len(v.filteredEpisodes) == 0 {
		row := gtk.NewListBoxRow()
		row.SetSelectable(false)
		lbl := gtk.NewLabel(state.Tr("podcasts.emptyFilterEpisodes", "No episodes match this filter."))
		lbl.AddCssClass("dim-label")
		lbl.SetMarginTop(SpaceLG)
		lbl.SetMarginBottom(SpaceLG)
		row.SetChild(&lbl.Widget)
		v.episodeList.Append(&row.Widget)
		return
	}

	for i, ep := range v.filteredEpisodes {
		v.appendEpisodeRow(i, ep, snap)
	}
}

func (v *PodcastsView) appendEpisodeRow(idx int, ep coreabi.PodcastEpisode, snap models.Preferences) {
	played := slices.Contains(snap.PlayedPodcastEpisodeIDs, ep.ID)
	local := v.localEpisodePath(ep.ID)
	resume := snap.PodcastResumeByEpisode[ep.ID]
	v.dlMu.Lock()
	dlFrac, downloading := v.dlProgress[ep.ID]
	v.dlMu.Unlock()

	row := gtk.NewListBoxRow()
	row.SetActivatable(true)
	outer := gtk.NewBox(gtk.OrientationVerticalValue, SpinaSpacePx("xs", 4))
	outer.SetMarginTop(SpinaSpacePx("sm", 8))
	outer.SetMarginBottom(SpinaSpacePx("sm", 8))
	outer.SetMarginStart(SpinaSpacePx("wallGutter", 10))
	outer.SetMarginEnd(SpinaSpacePx("wallGutter", 10))

	main := gtk.NewBox(gtk.OrientationHorizontalValue, SpaceSM)

	// Unplayed blue dot indicator.
	dot := gtk.NewLabel("●")
	dot.AddCssClass("scena-podcast-dot")
	if played {
		dot.SetOpacity(0.0)
	}
	dot.SetValign(gtk.AlignCenterValue)
	main.Append(&dot.Widget)

	// Async episode artwork.
	artURL := ""
	if ep.ArtworkURL != nil && *ep.ArtworkURL != "" {
		artURL = *ep.ArtworkURL
	} else if v.activeShow != nil && v.activeShow.ArtworkURL != nil {
		artURL = *v.activeShow.ArtworkURL
	}
	if artURL != "" {
		img := gtk.NewImage()
		img.SetPixelSize(SpinaSpacePx("wallTimeBadgeWidth", 42))
		img.SetValign(gtk.AlignCenterValue)
		img.AddCssClass("scena-cover-image")
		img.SetVisible(false)
		main.Append(&img.Widget)
		applyImageAsync(v.covers, v.app, artURL, img)
	}

	textCol := gtk.NewBox(gtk.OrientationVerticalValue, SpinaSpacePx("strokeCurve", 2))
	textCol.SetHexpand(true)
	title := gtk.NewLabel(ep.Title)
	title.SetXalign(0)
	title.SetEllipsize(pango.EllipsizeEndValue)
	title.AddCssClass("heading")
	if played {
		title.AddCssClass("dim-label")
	}
	textCol.Append(&title.Widget)

	var meta []string
	if ep.PubDateISO != nil && *ep.PubDateISO != "" {
		meta = append(meta, strings.Split(*ep.PubDateISO, "T")[0])
	}
	if ep.Duration != nil && *ep.Duration > 0 {
		meta = append(meta, formatClock(*ep.Duration))
	}
	if resume > 5 {
		meta = append(meta, state.Tr("podcasts.resumePrefix", "Resume ")+formatClock(resume))
	}
	if local != "" {
		meta = append(meta, state.Tr("podcasts.downloaded", "Downloaded"))
	}
	sub := gtk.NewLabel(strings.Join(meta, " · "))
	sub.SetXalign(0)
	sub.SetEllipsize(pango.EllipsizeEndValue)
	sub.AddCssClass("caption")
	sub.AddCssClass("dim-label")
	textCol.Append(&sub.Widget)

	if downloading {
		pb := gtk.NewProgressBar()
		pb.SetFraction(dlFrac)
		pb.SetMarginTop(SpinaSpacePx("strokeCurve", 2))
		textCol.Append(&pb.Widget)
	}
	main.Append(&textCol.Widget)

	// Per-episode action buttons routed via ep.* SimpleActionGroup (zero Connect* in loops!).
	actions := gtk.NewBox(gtk.OrientationHorizontalValue, SpinaSpacePx("strokeCurve", 2))
	actions.SetValign(gtk.AlignCenterValue)

	makeBtn := func(icon, tip, act string) *gtk.Button {
		b := gtk.NewButtonFromIconName(icon)
		b.AddCssClass("flat")
		b.SetTooltipText(tip)
		b.SetActionName(act)
		tv := glib.NewVariantInt32(int32(idx))
		b.SetActionTargetValue(tv)
		return b
	}
	actions.Append(&makeBtn("media-playback-start-symbolic", state.Tr("podcasts.playEpisode", "Play episode"), "ep.play").Widget)
	actions.Append(&makeBtn("document-properties-symbolic", state.Tr("podcasts.showNotesAction", "Show notes"), "ep.notes").Widget)
	if local != "" {
		actions.Append(&makeBtn("user-trash-symbolic", state.Tr("podcasts.deleteDownload", "Delete download"), "ep.delete").Widget)
	} else {
		actions.Append(&makeBtn("folder-download-symbolic", state.Tr("podcasts.downloadOffline", "Download offline"), "ep.download").Widget)
	}
	main.Append(&actions.Widget)
	outer.Append(&main.Widget)

	// Inline expandable Show Notes drawer (per episode — NO hardcoded Episodes[0]!).
	rev := gtk.NewRevealer()
	rev.SetTransitionType(gtk.RevealerTransitionTypeSlideDownValue)
	rev.SetRevealChild(v.expandedNotesID == ep.ID)
	notesText := state.Tr("podcasts.noShowNotes", "No show notes provided.")
	if ep.ShowNotes != nil && strings.TrimSpace(*ep.ShowNotes) != "" {
		notesText = *ep.ShowNotes
	} else if strings.TrimSpace(ep.Summary) != "" {
		notesText = ep.Summary
	}
	notesBox := gtk.NewBox(gtk.OrientationVerticalValue, SpinaSpacePx("xs", 4))
	notesBox.AddCssClass("scena-podcast-notes")
	nLbl := gtk.NewLabel(notesText)
	nLbl.SetXalign(0)
	nLbl.SetWrap(true)
	nLbl.AddCssClass("caption")
	notesBox.Append(&nLbl.Widget)
	rev.SetChild(&notesBox.Widget)
	outer.Append(&rev.Widget)

	row.SetChild(&outer.Widget)
	v.episodeList.Append(&row.Widget)
}

func (v *PodcastsView) downloadEpisodeOffline(ep coreabi.PodcastEpisode) {
	if !strings.HasPrefix(strings.ToLower(ep.AudioURL), "https://") {
		v.mw.ShowToast(state.Tr("podcasts.downloadHTTPSOnly", "Offline download requires an https:// audio URL"))
		return
	}
	dest := filepath.Join(v.downloadsDir(), episodeDownloadStem(ep.ID)+episodeAudioExt(ep.AudioURL))
	v.dlMu.Lock()
	v.dlProgress[ep.ID] = 0.01
	v.dlMu.Unlock()
	v.rebuildEpisodeRows()
	v.mw.ShowToast(state.Tr("podcasts.downloadingPrefix", "Downloading ") + ep.Title + "…")

	go func() {
		clearProgress := func(toast string) {
			v.dlMu.Lock()
			delete(v.dlProgress, ep.ID)
			v.dlMu.Unlock()
			v.app.dispatchUI(func() {
				v.mw.ShowToast(toast)
				v.rebuildEpisodeRows()
			})
		}
		client := &http.Client{
			Timeout: 120 * time.Second,
			CheckRedirect: func(req *http.Request, via []*http.Request) error {
				if len(via) >= 10 {
					return fmt.Errorf("too many redirects")
				}
				if !strings.EqualFold(req.URL.Scheme, "https") {
					return fmt.Errorf("blocked non-HTTPS redirect")
				}
				return nil
			},
		}
		resp, err := client.Get(ep.AudioURL)
		if err != nil || resp.StatusCode >= 300 {
			if resp != nil {
				_ = resp.Body.Close()
			}
			clearProgress(state.Tr("podcasts.downloadFailedPrefix", "Download failed: ") + ep.Title)
			return
		}
		defer resp.Body.Close()
		tmp := dest + ".tmp"
		f, err := os.Create(tmp)
		if err != nil {
			clearProgress(state.Tr("podcasts.downloadFailedPrefix", "Download failed: ") + err.Error())
			return
		}
		total := resp.ContentLength
		var written int64
		buf := make([]byte, 32*1024)
		lastPct := -1
		var copyErr error
		for {
			n, rErr := resp.Body.Read(buf)
			if n > 0 {
				if _, wErr := f.Write(buf[:n]); wErr != nil {
					copyErr = wErr
					break
				}
				written += int64(n)
				if written > 250*1024*1024 {
					copyErr = fmt.Errorf("file too large")
					break
				}
				if total > 0 {
					frac := float64(written) / float64(total)
					pct := int(frac * 20)
					if pct != lastPct {
						lastPct = pct
						v.dlMu.Lock()
						v.dlProgress[ep.ID] = frac
						v.dlMu.Unlock()
						v.app.dispatchUI(func() { v.rebuildEpisodeRows() })
					}
				}
			}
			if rErr == io.EOF {
				break
			}
			if rErr != nil {
				copyErr = rErr
				break
			}
		}
		_ = f.Close()
		if copyErr != nil {
			_ = os.Remove(tmp)
			clearProgress(state.Tr("podcasts.downloadFailedPrefix", "Download failed: ") + copyErr.Error())
			return
		}
		if err := os.Rename(tmp, dest); err != nil {
			_ = os.Remove(tmp)
			clearProgress(state.Tr("podcasts.downloadFailedPrefix", "Download failed: ") + err.Error())
			return
		}
		clearProgress(state.Tr("podcasts.downloadedPrefix", "Downloaded: ") + ep.Title)
	}()
}

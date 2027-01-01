package ui

import (
	"context"
	"strings"
	"time"

	"codeberg.org/puregotk/puregotk/v4/adw"
	"codeberg.org/puregotk/puregotk/v4/gdk"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/extplugin"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

func (mw *MainWindow) attachKeyControllers(win *adw.ApplicationWindow) {
	// Window-level keyboard shortcuts: Cinema transport, fullscreen Esc, Ctrl+F search, Ctrl+1..9 nav.
	keyCtrl := gtk.NewEventControllerKey()
	mw.onKeyPressed = func(_ gtk.EventControllerKey, keyval uint32, _ uint32, mods gdk.ModifierType) bool {
		ctrl := (mods & gdk.ControlMaskValue) != 0
		alt := (mods & gdk.AltMaskValue) != 0
		switch resolveWindowFitShortcut(keyval, mods, mw.activeRoute.Kind) {
		case shortcutToggleMiniWin:
			if mw.Cinema != nil {
				mw.Cinema.ToggleMiniPlayer()
				return true
			}
		case shortcutActualSize1x:
			if mw.Cinema != nil {
				mw.fitCinemaWindow(coreabi.SizingPolicyScale1x, true, true)
				return true
			}
		case shortcutDoubleSize2x:
			if mw.Cinema != nil {
				mw.fitCinemaWindow(coreabi.SizingPolicyScale2x, true, true)
				return true
			}
		}
		if alt && !ctrl {
			if keyval == uint32(gdk.KEY_Left) {
				return mw.NavigateBack()
			}
			if keyval == uint32(gdk.KEY_Right) {
				return mw.NavigateForward()
			}
		}
		if ctrl && !alt {
			switch keyval {
			case 'f', 'F':
				if mw.activeRoute.Kind == "recently-enjoyed" && mw.RecentlyEnjoyed != nil {
					mw.RecentlyEnjoyed.FocusSearch()
					return true
				}
				if mw.activeRoute.Kind == "local-media" && mw.LocalMedia != nil {
					mw.LocalMedia.FocusSearch()
					return true
				}
				if mw.activeRoute.Kind == "channel" && mw.WebChannel != nil {
					mw.WebChannel.ShowFindBar()
					return true
				}
			case '/', '?':
				mw.ShowShortcutsDialog()
				return true
			case 'i', 'I':
				if mw.activeRoute.Kind == "cinema" && mw.Cinema != nil {
					mw.Cinema.ToggleInspector()
					return true
				}
			case '+', '=':
				if mw.activeRoute.Kind == "channel" && mw.WebChannel != nil {
					mw.WebChannel.AdjustZoom(0.5)
					return true
				}
			case '-', '_':
				if mw.activeRoute.Kind == "channel" && mw.WebChannel != nil {
					mw.WebChannel.AdjustZoom(-0.5)
					return true
				}
			case '0':
				if mw.activeRoute.Kind == "channel" && mw.WebChannel != nil {
					mw.WebChannel.ResetZoom()
					return true
				}
			case 'z', 'Z':
				if mw.activeRoute.Kind == "videowall" && mw.VideoWall != nil {
					return mw.VideoWall.UndoTrash()
				}
			case '1':
				mw.Navigate(models.Route{Kind: "recently-enjoyed"})
				return true
			case '2':
				mw.Navigate(models.Route{Kind: "cinema"})
				return true
			case '3':
				mw.Navigate(models.Route{Kind: "local-media"})
				return true
			case '4':
				mw.Navigate(models.Route{Kind: "videowall"})
				return true
			case '5':
				mw.Navigate(models.Route{Kind: "podcasts"})
				return true
			case '6', '7', '8', '9':
				idx := int(keyval - '6')
				if mw.App.ChannelsState != nil {
					pins := mw.App.ChannelsState.Snapshot().PinnedIDs
					if idx < len(pins) {
						if ch := mw.App.Catalog.FindByPluginID(pins[idx]); ch != nil {
							mw.Navigate(models.Route{Kind: "channel", ChannelID: ch.Slug})
							return true
						}
					}
				}
			}
		}
		if mw.activeRoute.Kind == "cinema" {
			return mw.Cinema.HandleKey(keyval, mods)
		}
		if mw.activeRoute.Kind == "videowall" {
			return mw.VideoWall.HandleKey(keyval, mods)
		}
		if keyval == '?' {
			mw.ShowShortcutsDialog()
			return true
		}
		if keyval == uint32(gdk.KEY_Escape) {
			if mw.activeRoute.Kind == "channel" && mw.WebChannel != nil && mw.WebChannel.findRev != nil && mw.WebChannel.findRev.GetRevealChild() {
				mw.WebChannel.HideFindBar()
				return true
			}
			if win.IsFullscreen() {
				win.Unfullscreen()
				return true
			}
		}
		return false
	}
	keyCtrl.ConnectKeyPressed(&mw.onKeyPressed)
	win.AddController(&keyCtrl.EventController)

	// Capture-phase Ctrl+Q guard blocks key auto-repeat from counting as a second press.
	quitKeyCtrl := gtk.NewEventControllerKey()
	quitKeyCtrl.SetPropagationPhase(gtk.PhaseCaptureValue)
	mw.onQuitKeyPressed = func(_ gtk.EventControllerKey, keyval uint32, _ uint32, mods gdk.ModifierType) bool {
		if (mods&gdk.ControlMaskValue) == 0 || (keyval != 'q' && keyval != 'Q') {
			return false
		}
		if mw.App == nil {
			return false
		}
		if mw.App.QuitProtection == nil {
			mw.App.QuitProtection = NewQuitProtectionPolicy(QuitProtectionWindow, nil)
		}
		if !mw.App.QuitProtection.BeginQuitKeyPress() {
			return true
		}
		mw.App.handleQuitShortcut()
		return true
	}
	mw.onQuitKeyReleased = func(_ gtk.EventControllerKey, keyval uint32, _ uint32, _ gdk.ModifierType) {
		if mw.App == nil || mw.App.QuitProtection == nil {
			return
		}
		if keyval == 'q' || keyval == 'Q' || keyval == uint32(gdk.KEY_Control_L) || keyval == uint32(gdk.KEY_Control_R) {
			mw.App.QuitProtection.ReleaseQuitKey()
		}
	}
	quitKeyCtrl.ConnectKeyPressed(&mw.onQuitKeyPressed)
	quitKeyCtrl.ConnectKeyReleased(&mw.onQuitKeyReleased)
	win.AddController(&quitKeyCtrl.EventController)

	quitFocusCtrl := gtk.NewEventControllerFocus()
	mw.onQuitFocusLeave = func(_ gtk.EventControllerFocus) {
		if mw.App != nil && mw.App.QuitProtection != nil {
			mw.App.QuitProtection.ReleaseQuitKey()
		}
	}
	quitFocusCtrl.ConnectLeave(&mw.onQuitFocusLeave)
	win.AddController(&quitFocusCtrl.EventController)
}

// ConfirmDestructive reuses a SINGLE AdwAlertDialog instance across the window lifetime (zero purego leak).
func (mw *MainWindow) ConfirmDestructive(heading, body, confirmLabel string, onConfirm func()) {
	if mw.confirmDlg == nil {
		dlg := adw.NewAlertDialog(heading, body)
		dlg.AddResponse("cancel", state.Tr("panel.cancel", "Cancel"))
		dlg.AddResponse("confirm", confirmLabel)
		dlg.SetResponseAppearance("confirm", adw.ResponseDestructiveValue)
		dlg.SetDefaultResponse("cancel")
		dlg.SetCloseResponse("cancel")
		mw.onConfirmResponse = func(_ adw.AlertDialog, resp string) {
			fn := mw.confirmAction
			mw.confirmAction = nil
			if resp == "confirm" && fn != nil {
				fn()
			}
		}
		dlg.ConnectResponse(&mw.onConfirmResponse)
		mw.confirmDlg = dlg
	} else {
		mw.confirmDlg.SetHeading(heading)
		mw.confirmDlg.SetBody(body)
		mw.confirmDlg.SetResponseLabel("confirm", confirmLabel)
	}
	mw.confirmAction = onConfirm
	mw.confirmDlg.Present(&mw.Win.Widget)
}

func (mw *MainWindow) PromptOpenMediaFile() {
	dlg := gtk.NewFileDialog()
	dlg.SetTitle(state.Tr("action.openFile", "Open Media File"))
	cb, token := registerAsyncCallback(func(resPtr uintptr) {
		file, err := dlg.OpenFinish(wrapAsyncResult(resPtr))
		if err != nil || file == nil {
			return
		}
		if path := file.GetPath(); path != "" {
			mw.PlayInCinema(path, "", "", 0)
		}
	})
	dlg.Open(&mw.Win.Window, nil, cb, token)
}

// ResolveAndPlayXiaoyuzhou resolves an HTTPS Xiaoyuzhou (小宇宙) episode page via Rust core and plays audio in Cinema.
func (mw *MainWindow) ResolveAndPlayXiaoyuzhou(rawURL string) {
	if mw == nil || mw.App == nil || mw.App.Podcasts == nil {
		return
	}
	mw.ShowToast(state.Tr("inspector.channelLoading", "Resolving Xiaoyuzhou episode…"))
	go func() {
		meta, err := mw.App.Podcasts.ResolveXiaoyuzhouEpisode(rawURL)
		mw.App.dispatchUI(func() {
			if err != nil {
				mw.ShowToast(state.Tr("podcasts.subscribeFailedPrefix", "Resolve failed: ") + err.Error())
				return
			}
			title := ""
			if meta.Title != nil {
				title = *meta.Title
			}
			art := ""
			if meta.ImageURL != nil {
				art = *meta.ImageURL
			}
			mw.Navigate(models.Route{Kind: "cinema"})
			mw.Cinema.OpenMediaWithArtwork(meta.AudioURL, title, "", art, 0)
		})
	}()
}

// PromptOpenStreamURL opens an HTTPS stream URL dialog resolved via Xiaoyuzhou parser or extplugin.ResolveURL (yt-dlp).
func (mw *MainWindow) PromptOpenStreamURL() {
	if mw.streamURLDlg == nil {
		dlg := adw.NewAlertDialog(state.Tr("action.openURL", "Open Stream URL…"), state.Tr("cinema.openURLHint", "Enter an https:// stream or video page URL:"))
		ent := gtk.NewEntry()
		ent.SetPlaceholderText("https://")
		dlg.SetExtraChild(&ent.Widget)
		dlg.AddResponse("cancel", state.Tr("panel.cancel", "Cancel"))
		dlg.AddResponse("open", state.Tr("action.open", "Open"))
		dlg.SetResponseAppearance("open", adw.ResponseSuggestedValue)
		dlg.SetDefaultResponse("open")
		dlg.SetCloseResponse("cancel")
		mw.streamURLEnt = ent
		mw.onStreamURLResp = func(_ adw.AlertDialog, resp string) {
			if resp != "open" {
				return
			}
			raw := strings.TrimSpace(mw.streamURLEnt.GetText())
			if !strings.HasPrefix(strings.ToLower(raw), "https://") {
				mw.ShowToast(state.Tr("cinema.openURLHTTPSOnly", "Only https:// stream URLs are allowed."))
				return
			}
			if state.IsXiaoyuzhouEpisodeURL(raw) {
				mw.ResolveAndPlayXiaoyuzhou(raw)
				return
			}
			exe := extplugin.LocateYtDlpExecutable()
			if exe == "" || !mw.App.Prefs.IsPluginEnabled(YtDlpPluginID) {
				mw.PlayInCinema(raw, "", "", 0)
				return
			}
			mw.ShowToast(state.Tr("inspector.channelLoading", "Resolving stream…"))
			go func() {
				ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
				defer cancel()
				res, err := extplugin.ResolveURL(ctx, exe, raw, 1080)
				mw.App.dispatchUI(func() {
					if err != nil || res == nil || res.StreamURL == "" {
						mw.PlayInCinema(raw, "", "", 0)
						return
					}
					mw.PlayInCinema(res.StreamURL, res.Title, "", 0)
				})
			}()
		}
		dlg.ConnectResponse(&mw.onStreamURLResp)
		mw.streamURLDlg = dlg
	}
	mw.streamURLEnt.SetText("")
	mw.streamURLDlg.Present(&mw.Win.Widget)
}

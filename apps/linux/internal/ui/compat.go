package ui

import (
	"context"
	"strings"
	"sync"
	"time"
	"unsafe"

	"codeberg.org/puregotk/puregotk/v4/adw"
	"codeberg.org/puregotk/puregotk/v4/gio"
	"codeberg.org/puregotk/puregotk/v4/glib"
	"codeberg.org/puregotk/puregotk/v4/gobject"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"github.com/xiaolai/scena/apps/linux/internal/dbus"
	"github.com/xiaolai/scena/apps/linux/internal/models"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

func (a *AppController) registerWindowActions() {
	openFileAct := gio.NewSimpleAction("open-file", nil)
	a.onActOpen = func(_ gio.SimpleAction, _ uintptr) { a.Window.PromptOpenMediaFile() }
	openFileAct.ConnectActivate(&a.onActOpen)
	a.Window.Win.AddAction(openFileAct)
	a.AdwApp.SetAccelsForAction("win.open-file", []string{"<Primary>o"})

	openURLAct := gio.NewSimpleAction("open-url", nil)
	a.onActOpenURL = func(_ gio.SimpleAction, _ uintptr) { a.Window.PromptOpenStreamURL() }
	openURLAct.ConnectActivate(&a.onActOpenURL)
	a.Window.Win.AddAction(openURLAct)
	a.AdwApp.SetAccelsForAction("win.open-url", []string{"<Primary>u"})

	closeMedAct := gio.NewSimpleAction("close-media", nil)
	a.onActCloseMed = func(_ gio.SimpleAction, _ uintptr) { a.Window.ActiveStageStop() }
	closeMedAct.ConnectActivate(&a.onActCloseMed)
	a.Window.Win.AddAction(closeMedAct)

	hideTrayAct := gio.NewSimpleAction("hide-to-tray", nil)
	a.onActHideToTray = func(_ gio.SimpleAction, _ uintptr) { a.Window.HideToTray() }
	hideTrayAct.ConnectActivate(&a.onActHideToTray)
	a.Window.Win.AddAction(hideTrayAct)
	a.AdwApp.SetAccelsForAction("win.hide-to-tray", []string{"<Primary>w"})
}

func (a *AppController) saveWindowGeometry() {
	if a.isSnapshotMode || a.Window == nil || a.Window.Win == nil || a.Window.Win.IsFullscreen() || a.Window.Win.IsMaximized() {
		return
	}
	w := int(a.Window.Win.GetWidth())
	h := int(a.Window.Win.GetHeight())
	if a.Window.windowFit != nil {
		pw, ph, ok := a.Window.windowFit.PersistableWindowSize(w, h)
		if !ok {
			return
		}
		w, h = pw, ph
	}
	if w >= WindowMinWidth && h >= WindowMinHeight {
		_ = a.Prefs.Update(func(p *models.Preferences) {
			p.WindowWidth = w
			p.WindowHeight = h
		})
	}
}

// hasAdw checks runtime Libadwaita version so 1.6+ constructors never hit nil PuregoSafeRegister traps on 1.5 hosts.
func hasAdw(minor uint) bool {
	major := adw.GetMajorVersion()
	return major > 1 || (major == 1 && adw.GetMinorVersion() >= uint32(minor))
}

func wrapAsyncResult(ptr uintptr) *gio.AsyncResultBase {
	return &gio.AsyncResultBase{Ptr: ptr}
}

// notifySlot holds a GC-reachable callback variable on an owning struct so purego never sees a local stack pointer.
type notifySlot struct {
	cb func(gobject.Object, uintptr)
}

func (s *notifySlot) watchBool(obj *gobject.Object, get func() bool, onChange func(bool)) {
	last := get()
	s.cb = func(_ gobject.Object, _ uintptr) {
		cur := get()
		if cur != last {
			last = cur
			onChange(cur)
		}
	}
	obj.ConnectNotify(&s.cb)
}

func (s *notifySlot) watchUint(obj *gobject.Object, get func() uint32, onChange func(uint32)) {
	last := get()
	s.cb = func(_ gobject.Object, _ uintptr) {
		cur := get()
		if cur != last {
			last = cur
			onChange(cur)
		}
	}
	obj.ConnectNotify(&s.cb)
}

func (s *notifySlot) watchString(obj *gobject.Object, get func() string, onChange func(string)) {
	last := get()
	s.cb = func(_ gobject.Object, _ uintptr) {
		cur := get()
		if cur != last {
			last = cur
			onChange(cur)
		}
	}
	obj.ConnectNotify(&s.cb)
}

func variantInt32FromPtr(paramPtr uintptr) (int, bool) {
	if paramPtr == 0 {
		return 0, false
	}
	v := (*glib.Variant)(unsafe.Pointer(paramPtr)) // nolint:unsafeptr // GIO-owned GVariant* passed for signal callback duration.
	return int(v.GetInt32()), true
}

// asyncCallbackRegistry multiplexes ALL gio.AsyncReadyCallback invocations across the entire app
// through a single permanent purego callback slot (prevents maxCB = 2000 exhaustion and GC-unsafe local &cb).
var (
	asyncMu       sync.Mutex
	asyncNextID   uintptr = 1
	asyncHandlers         = map[uintptr]func(uintptr){}
	asyncSharedCB gio.AsyncReadyCallback
)

func init() {
	asyncSharedCB = func(_ uintptr, resPtr uintptr, userData uintptr) {
		asyncMu.Lock()
		fn := asyncHandlers[userData]
		delete(asyncHandlers, userData)
		asyncMu.Unlock()
		if fn != nil {
			fn(resPtr)
		}
	}
}

// registerAsyncCallback returns the single shared AsyncReadyCallback pointer plus a unique userData token.
func registerAsyncCallback(fn func(resPtr uintptr)) (*gio.AsyncReadyCallback, uintptr) {
	asyncMu.Lock()
	id := asyncNextID
	asyncNextID++
	asyncHandlers[id] = fn
	asyncMu.Unlock()
	return &asyncSharedCB, id
}

// SyncSNIPlayback aggregates active playback across Cinema, Video Wall, and Web Channels so an inactive stage
// or failed tile load never clobbers another stage's playing tray animation, and drives sleep inhibition.
func (a *AppController) SyncSNIPlayback() {
	if a == nil {
		return
	}
	playing := false
	videoPlaying := false
	if a.Window != nil {
		if a.Window.Cinema != nil && a.Window.Cinema.isPlaying {
			playing = true
			if !isAudioOnlyURI(a.Window.Cinema.activeURI) {
				videoPlaying = true
			}
		}
		if a.Window.VideoWall != nil {
			if a.Window.VideoWall.IsActivelyPlaying() {
				playing = true
				videoPlaying = true
			} else if a.Window.VideoWall.hasPlayingSlot() {
				videoPlaying = true
			}
		}
		if a.Window.WebChannel != nil && a.Window.WebChannel.IsMediaActive() {
			playing = true
			videoPlaying = true
		}
	}
	if a.SNI != nil {
		a.SNI.SetSuspendedReason("gtk-animations", !readGTKAnimationsEnabled())
		a.SNI.SetPlaying(playing)
	}
	if a.Inhibitor != nil {
		a.Inhibitor.SetActive(videoPlaying, state.Tr("app.name", "Scena"), state.Tr("status.playing", "Playing"))
	}
}

func readGTKAnimationsEnabled() bool {
	settings := gtk.SettingsGetDefault()
	if settings == nil {
		return true
	}
	var v gobject.Value
	v.Init(gobject.TypeBooleanVal)
	settings.GetProperty("gtk-enable-animations", &v)
	enabled := v.GetBoolean()
	v.Unset()
	return enabled
}

func (a *AppController) startSystemMonitors() {
	if a.SNI == nil || a.isSnapshotMode {
		return
	}
	a.SNI.SetSuspendedReason("gtk-animations", !readGTKAnimationsEnabled())
	if settings := gtk.SettingsGetDefault(); settings != nil {
		a.gtkAnimNotify.watchBool(&settings.Object, readGTKAnimationsEnabled, func(enabled bool) {
			if a.SNI != nil {
				a.SNI.SetSuspendedReason("gtk-animations", !enabled)
			}
		})
	}
	a.PowerMonitor = dbus.StartPowerMonitor(func(reason string, suspended bool) {
		a.dispatchUI(func() {
			if a.SNI != nil {
				a.SNI.SetSuspendedReason(reason, suspended)
			}
		})
	})
}

func (a *AppController) maybeStartAutoUpdateCheck() {
	if a.isSnapshotMode || a.Prefs == nil || a.Window == nil {
		return
	}
	snap := a.Prefs.Snapshot()
	if !ShouldAutoCheckUpdates(snap.AutoCheckUpdates, snap.UpdateCheckLastUnix, time.Now()) {
		return
	}
	a.Window.checkForUpdatesInternal(false, true)
}

func (a *AppController) handleQuitShortcut() {
	if a.QuitProtection == nil {
		a.QuitProtection = NewQuitProtectionPolicy(QuitProtectionWindow, nil)
	}
	if a.QuitProtection.HandleKeyboardQuit() == QuitActionQuitNow {
		a.cancelQuitArm()
		a.AdwApp.Quit()
		return
	}
	// Keep the window visible & focused during the 1.5s arm window so a second Ctrl+Q
	// reaches Scena instead of the app underneath; hide to tray only when the timer expires.
	if a.Window != nil {
		a.Window.ShowToast(state.Tr("quitProtection.toastHint", "Press Ctrl+Q again to quit"))
	}
	a.scheduleQuitArmExpiry()
}

func (a *AppController) cancelQuitArm() {
	a.quitArmDeadline = time.Time{}
	if a.quitArmTimerID != 0 {
		glib.SourceRemove(a.quitArmTimerID)
		a.quitArmTimerID = 0
	}
	if a.QuitProtection != nil {
		a.QuitProtection.Reset()
	}
}

func (a *AppController) onQuitArmExpiryFired() bool {
	a.quitArmTimerID = 0
	now := time.Now()
	if a.quitArmDeadline.IsZero() || now.Before(a.quitArmDeadline) {
		return false
	}
	a.quitArmDeadline = time.Time{}
	if a.QuitProtection != nil {
		a.QuitProtection.Reset()
	}
	if a.Window != nil && a.SNI != nil && a.SNI.IsRegistered() {
		a.Window.HideToTray()
	}
	return false
}

func (a *AppController) scheduleQuitArmExpiry() {
	if a.quitArmTimerID != 0 {
		glib.SourceRemove(a.quitArmTimerID)
		a.quitArmTimerID = 0
	}
	a.quitArmDeadline = time.Now().Add(QuitProtectionWindow)
	// Register ONE stable purego callback slot on AppController (never reassign a new closure capturing gen).
	if a.onQuitArmTimer == nil {
		a.onQuitArmTimer = func(_ uintptr) bool {
			return a.onQuitArmExpiryFired()
		}
	}
	a.quitArmTimerID = glib.TimeoutAdd(uint32(QuitProtectionWindow/time.Millisecond), &a.onQuitArmTimer, 0)
}

func shouldShowUpdateToastInPrefs(preferPrefs, prefsOpen bool) bool {
	return preferPrefs && prefsOpen
}

func (mw *MainWindow) showUpdateToast(t *adw.Toast, preferPrefs bool) {
	if shouldShowUpdateToastInPrefs(preferPrefs, mw.prefsDlg.IsOpen()) {
		mw.prefsDlg.Dialog.AddToast(t)
		return
	}
	mw.ToastOverlay.AddToast(t)
}

// CheckForUpdates checks GitHub Releases asynchronously and shows a localized toast with an optional release link.
func (mw *MainWindow) CheckForUpdates() {
	mw.checkForUpdates(false)
}

func (mw *MainWindow) checkForUpdates(preferPrefs bool) {
	mw.checkForUpdatesInternal(preferPrefs, false)
}

func (mw *MainWindow) checkForUpdatesInternal(preferPrefs, silent bool) {
	if mw == nil || mw.App == nil || mw.App.updateCheckBusy {
		return
	}
	mw.App.updateCheckBusy = true
	if !silent {
		checking := adw.NewToast(state.Tr("updates.checking", "Checking for updates…"))
		checking.SetTimeout(4)
		mw.showUpdateToast(checking, preferPrefs)
	}
	snap := mw.App.Prefs.Snapshot()
	var cached *LatestReleaseInfo
	if strings.TrimSpace(snap.UpdateCheckCachedTag) != "" && IsSafeReleaseURL(snap.UpdateCheckCachedURL) {
		cached = &LatestReleaseInfo{
			TagName: snap.UpdateCheckCachedTag,
			HTMLURL: snap.UpdateCheckCachedURL,
		}
	}
	prevETag := snap.UpdateCheckETag
	go func() {
		info, newETag, notModified, hasUpdate, err := CheckLatestReleaseConditional(context.Background(), AppVersion, LatestReleaseAPIURL, prevETag, cached)
		mw.App.dispatchUI(func() {
			mw.App.updateCheckBusy = false
			if err != nil {
				if !silent {
					t := adw.NewToast(state.Tr("updates.checkFailed", "Could not check for updates"))
					t.SetTimeout(4)
					mw.showUpdateToast(t, preferPrefs)
				}
				return
			}
			nowUnix := time.Now().Unix()
			_ = mw.App.Prefs.Update(func(p *models.Preferences) {
				p.UpdateCheckLastUnix = nowUnix
				if newETag != "" {
					p.UpdateCheckETag = newETag
				}
				if !notModified && strings.TrimSpace(info.TagName) != "" && IsSafeReleaseURL(info.HTMLURL) {
					p.UpdateCheckCachedTag = info.TagName
					p.UpdateCheckCachedURL = info.HTMLURL
				}
			})
			if !hasUpdate {
				mw.App.latestReleaseURL = ""
				if !silent {
					t := adw.NewToast(state.Tr("updates.upToDate", "Scena is up to date"))
					t.SetTimeout(4)
					mw.showUpdateToast(t, preferPrefs)
				}
				return
			}
			mw.App.latestReleaseURL = info.HTMLURL
			tmpl := state.Tr("updates.availableFormat", "Update Available: %@…")
			msg := strings.Replace(tmpl, "%@", info.TagName, 1)
			t := adw.NewToast(msg)
			t.SetTimeout(8)
			t.SetButtonLabel(state.Tr("updates.openReleasePage", "View Release"))
			t.SetActionName("app.open-update-release")
			mw.showUpdateToast(t, preferPrefs)
		})
	}()
}

// OpenLatestReleaseURL launches the previously validated GitHub release page via GtkUriLauncher.
func (mw *MainWindow) OpenLatestReleaseURL() {
	if mw == nil || mw.App == nil {
		return
	}
	target := mw.App.latestReleaseURL
	if !IsSafeReleaseURL(target) {
		return
	}
	launcher := gtk.NewUriLauncher(target)
	cb, token := registerAsyncCallback(func(resPtr uintptr) {
		_, _ = launcher.LaunchFinish(wrapAsyncResult(resPtr))
	})
	launcher.Launch(&mw.Win.Window, nil, cb, token)
}

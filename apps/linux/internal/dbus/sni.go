package dbus

import (
	"bytes"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"log/slog"
	"math"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/godbus/dbus/v5"
	"github.com/godbus/dbus/v5/introspect"
	"github.com/godbus/dbus/v5/prop"
	"github.com/xiaolai/scena/apps/linux/assets"
	"github.com/xiaolai/scena/apps/linux/internal/state"
)

const (
	sniReelFrameCount = 24
	sniReelFrameSize  = 32
	sniAnimInterval   = 80 * time.Millisecond
)

// SNIChannelItem describes a quick-switch channel surfaced inside the tray menu.
type SNIChannelItem struct {
	Slug string
	Name string
}

// SNIRecentItem describes a recently played entry surfaced in the tray Recents submenu.
type SNIRecentItem struct {
	ID           string
	Title        string
	Subtitle     string
	ResumeTarget string
}

// SNICallbacks connects StatusNotifierItem tray actions to the shell window.
type SNICallbacks struct {
	OnActivate    func()
	OnPrev        func()
	OnPlayPause   func()
	OnNext        func()
	OnMute        func()
	OnOpenFile    func()
	OnOpenRecent  func(id string)
	OnPreferences func()
	OnOpenChannel func(slug string)
	OnQuit        func()
}

// SNIService registers a StatusNotifierItem + com.canonical.dbusmenu on the session bus
// and automatically re-registers when org.kde.StatusNotifierWatcher appears or restarts.
type SNIService struct {
	mu            sync.Mutex
	conn          *dbus.Conn
	props         *prop.Properties
	cb            SNICallbacks
	bus           string
	iconName      string
	iconPixmap    []sniPixmap
	statusText    string
	quickChannels []SNIChannelItem
	recents       []SNIRecentItem
	menuRevision  uint32
	sigCh         chan *dbus.Signal
	done          chan struct{}
	closed        bool
	registered    bool
	reelFrames     [][]sniPixmap
	reelLoadTried  bool
	loadedStyle    string
	animStyle      string
	animEnabled    bool
	isPlaying      bool
	suspendReasons map[string]bool
	showingStatic  bool
	animInterval  time.Duration
	animStop      chan struct{}
	animDone      chan struct{}
	animFrame     int
}

type sniObject struct{ s *SNIService }

func (o sniObject) Activate(_, _ int32) *dbus.Error {
	if o.s.cb.OnActivate != nil {
		o.s.cb.OnActivate()
	}
	return nil
}

func (o sniObject) ContextMenu(_, _ int32) *dbus.Error {
	// Respect dbusmenu-capable tray hosts; only bump layout revision without forcing the window open.
	o.s.emitLayoutUpdated()
	return nil
}

func (o sniObject) SecondaryActivate(_, _ int32) *dbus.Error {
	if o.s.cb.OnPlayPause != nil {
		o.s.cb.OnPlayPause()
	}
	return nil
}

func (o sniObject) Scroll(_ int32, _ string) *dbus.Error { return nil }

type sniTooltip struct {
	IconName    string
	IconPixmap  []sniPixmap
	Title       string
	Description string
}

type sniPixmap struct {
	Width  int32
	Height int32
	Pixels []byte
}

type dbusMenu struct{ s *SNIService }

type menuLayout struct {
	ID       int32
	Props    map[string]dbus.Variant
	Children []dbus.Variant
}

const (
	sniMenuIDOpenFile    int32 = 6
	sniMenuIDRecentsMenu int32 = 40
	sniMenuIDRecentsBase int32 = 200
	sniMaxRecents              = 5
)

func buildRecentMenuChildren(recents []SNIRecentItem) []dbus.Variant {
	limit := len(recents)
	if limit > sniMaxRecents {
		limit = sniMaxRecents
	}
	out := make([]dbus.Variant, 0, limit)
	for i := 0; i < limit; i++ {
		label := strings.TrimSpace(recents[i].Title)
		if label == "" {
			label = recents[i].ResumeTarget
		}
		out = append(out, dbus.MakeVariant(menuLayout{
			ID:    sniMenuIDRecentsBase + int32(i),
			Props: map[string]dbus.Variant{"label": dbus.MakeVariant(label)},
		}))
	}
	return out
}

func (m dbusMenu) GetLayout(parentID, _ int32, _ []string) (uint32, menuLayout, *dbus.Error) {
	m.s.mu.Lock()
	rev := m.s.menuRevision
	status := m.s.statusText
	chs := append([]SNIChannelItem(nil), m.s.quickChannels...)
	recents := append([]SNIRecentItem(nil), m.s.recents...)
	m.s.mu.Unlock()
	if rev == 0 {
		rev = 1
	}
	if parentID == sniMenuIDRecentsMenu {
		return rev, menuLayout{
			ID: sniMenuIDRecentsMenu,
			Props: map[string]dbus.Variant{
				"label":            dbus.MakeVariant(state.Tr("tray.recents", "Recently Played")),
				"children-display": dbus.MakeVariant("submenu"),
			},
			Children: buildRecentMenuChildren(recents),
		}, nil
	}
	if parentID != 0 {
		return rev, menuLayout{ID: parentID, Props: map[string]dbus.Variant{}}, nil
	}
	if status == "" {
		status = state.Tr("app.tagline", "Media Theater")
	}
	children := []dbus.Variant{
		dbus.MakeVariant(menuLayout{ID: 10, Props: map[string]dbus.Variant{
			"label":   dbus.MakeVariant(status),
			"enabled": dbus.MakeVariant(false),
		}}),
		dbus.MakeVariant(menuLayout{ID: 11, Props: map[string]dbus.Variant{"type": dbus.MakeVariant("separator")}}),
		dbus.MakeVariant(menuLayout{ID: 20, Props: map[string]dbus.Variant{"label": dbus.MakeVariant(state.Tr("a11y.previousItem", "Previous"))}}),
		dbus.MakeVariant(menuLayout{ID: 2, Props: map[string]dbus.Variant{"label": dbus.MakeVariant(state.Tr("tray.playPause", "Play / Pause"))}}),
		dbus.MakeVariant(menuLayout{ID: 21, Props: map[string]dbus.Variant{"label": dbus.MakeVariant(state.Tr("a11y.nextItem", "Next"))}}),
		dbus.MakeVariant(menuLayout{ID: 22, Props: map[string]dbus.Variant{"label": dbus.MakeVariant(state.Tr("action.mute", "Mute / Unmute"))}}),
		dbus.MakeVariant(menuLayout{ID: 23, Props: map[string]dbus.Variant{"type": dbus.MakeVariant("separator")}}),
		dbus.MakeVariant(menuLayout{ID: sniMenuIDOpenFile, Props: map[string]dbus.Variant{"label": dbus.MakeVariant(state.Tr("tray.openFile", "Open File…"))}}),
	}
	if len(recents) > 0 {
		children = append(children, dbus.MakeVariant(menuLayout{
			ID: sniMenuIDRecentsMenu,
			Props: map[string]dbus.Variant{
				"label":            dbus.MakeVariant(state.Tr("tray.recents", "Recently Played")),
				"children-display": dbus.MakeVariant("submenu"),
			},
			Children: buildRecentMenuChildren(recents),
		}))
	}
	if len(chs) > 0 {
		children = append(children, dbus.MakeVariant(menuLayout{ID: 30, Props: map[string]dbus.Variant{"type": dbus.MakeVariant("separator")}}))
		for i, ch := range chs {
			if i >= 5 {
				break
			}
			children = append(children, dbus.MakeVariant(menuLayout{
				ID:    int32(100 + i),
				Props: map[string]dbus.Variant{"label": dbus.MakeVariant(ch.Name)},
			}))
		}
	}
	children = append(children,
		dbus.MakeVariant(menuLayout{ID: 3, Props: map[string]dbus.Variant{"type": dbus.MakeVariant("separator")}}),
		dbus.MakeVariant(menuLayout{ID: 1, Props: map[string]dbus.Variant{"label": dbus.MakeVariant(state.Tr("tray.showWindow", "Show Scena"))}}),
		dbus.MakeVariant(menuLayout{ID: 5, Props: map[string]dbus.Variant{"label": dbus.MakeVariant(state.Tr("nav.settings", "Preferences…"))}}),
		dbus.MakeVariant(menuLayout{ID: 4, Props: map[string]dbus.Variant{"label": dbus.MakeVariant(state.Tr("tray.quit", "Quit Scena"))}}),
	)
	root := menuLayout{
		ID: 0,
		Props: map[string]dbus.Variant{
			"children-display": dbus.MakeVariant("submenu"),
		},
		Children: children,
	}
	return rev, root, nil
}

func (m dbusMenu) Event(id int32, eventID string, _ dbus.Variant, _ uint32) *dbus.Error {
	if eventID != "clicked" {
		return nil
	}
	if id >= sniMenuIDRecentsBase && id < sniMenuIDRecentsBase+sniMaxRecents {
		m.s.mu.Lock()
		idx := int(id - sniMenuIDRecentsBase)
		var recID string
		if idx >= 0 && idx < len(m.s.recents) {
			recID = m.s.recents[idx].ID
		}
		m.s.mu.Unlock()
		if recID != "" && m.s.cb.OnOpenRecent != nil {
			m.s.cb.OnOpenRecent(recID)
		}
		return nil
	}
	if id >= 100 && id < 105 {
		m.s.mu.Lock()
		idx := int(id - 100)
		var slug string
		if idx >= 0 && idx < len(m.s.quickChannels) {
			slug = m.s.quickChannels[idx].Slug
		}
		m.s.mu.Unlock()
		if slug != "" && m.s.cb.OnOpenChannel != nil {
			m.s.cb.OnOpenChannel(slug)
		}
		return nil
	}
	switch id {
	case 1:
		if m.s.cb.OnActivate != nil {
			m.s.cb.OnActivate()
		}
	case 2:
		if m.s.cb.OnPlayPause != nil {
			m.s.cb.OnPlayPause()
		}
	case sniMenuIDOpenFile:
		if m.s.cb.OnOpenFile != nil {
			m.s.cb.OnOpenFile()
		}
	case 20:
		if m.s.cb.OnPrev != nil {
			m.s.cb.OnPrev()
		}
	case 21:
		if m.s.cb.OnNext != nil {
			m.s.cb.OnNext()
		}
	case 22:
		if m.s.cb.OnMute != nil {
			m.s.cb.OnMute()
		}
	case 5:
		if m.s.cb.OnPreferences != nil {
			m.s.cb.OnPreferences()
		}
	case 4:
		if m.s.cb.OnQuit != nil {
			m.s.cb.OnQuit()
		}
	}
	return nil
}

func (m dbusMenu) AboutToShow(_ int32) (bool, *dbus.Error) { return false, nil }

func decodeSNIPixmap(raw []byte) (sniPixmap, error) {
	img, err := png.Decode(bytes.NewReader(raw))
	if err != nil {
		return sniPixmap{}, err
	}
	bounds := img.Bounds()
	w, h := bounds.Dx(), bounds.Dy()
	if w <= 0 || h <= 0 {
		return sniPixmap{}, fmt.Errorf("invalid icon dimensions: %dx%d", w, h)
	}
	// Freedesktop SNI IconPixmap uses network byte order (big-endian) ARGB32.
	pixels := make([]byte, w*h*4)
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			c := color.NRGBAModel.Convert(img.At(bounds.Min.X+x, bounds.Min.Y+y)).(color.NRGBA)
			off := (y*w + x) * 4
			pixels[off] = c.A
			pixels[off+1] = c.R
			pixels[off+2] = c.G
			pixels[off+3] = c.B
		}
	}
	return sniPixmap{
		Width:  int32(w),
		Height: int32(h),
		Pixels: pixels,
	}, nil
}

func decodeSymbolicWhiteSNIPixmap(raw []byte) (sniPixmap, error) {
	img, err := png.Decode(bytes.NewReader(raw))
	if err != nil {
		return sniPixmap{}, err
	}
	bounds := img.Bounds()
	w, h := bounds.Dx(), bounds.Dy()
	if w <= 0 || h <= 0 {
		return sniPixmap{}, fmt.Errorf("invalid icon dimensions: %dx%d", w, h)
	}
	// Transparent white (#FFFFFF) symbolic mask in big-endian ARGB32 byte order.
	pixels := make([]byte, w*h*4)
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			c := color.NRGBAModel.Convert(img.At(bounds.Min.X+x, bounds.Min.Y+y)).(color.NRGBA)
			if c.A == 0 {
				continue
			}
			off := (y*w + x) * 4
			pixels[off] = c.A
			pixels[off+1] = 255
			pixels[off+2] = 255
			pixels[off+3] = 255
		}
	}
	return sniPixmap{
		Width:  int32(w),
		Height: int32(h),
		Pixels: pixels,
	}, nil
}

func defaultSNIPixmaps() []sniPixmap {
	sources := [][]byte{
		assets.ScenaSymbolic22PNG,
		assets.ScenaSymbolic24PNG,
		assets.ScenaSymbolic32PNG,
	}
	out := make([]sniPixmap, 0, len(sources))
	for _, raw := range sources {
		pm, err := decodeSymbolicWhiteSNIPixmap(raw)
		if err != nil {
			continue
		}
		out = append(out, pm)
	}
	return out
}

func sliceSNIReelFrames(raw []byte) ([][]sniPixmap, error) {
	img, err := png.Decode(bytes.NewReader(raw))
	if err != nil {
		return nil, err
	}
	b := img.Bounds()
	w, h := b.Dx(), b.Dy()
	if h <= 0 || w != h*sniReelFrameCount {
		return nil, fmt.Errorf("unexpected sprite dimensions %dx%d (want %dxH)", w, h, sniReelFrameCount)
	}
	out := make([][]sniPixmap, sniReelFrameCount)
	const sz = sniReelFrameSize
	scale := float64(h) / float64(sz)
	// Clean transparent white (#FFFFFF + per-bar alpha) 4-bar S symbolic pixmaps with no background plate.
	for f := 0; f < sniReelFrameCount; f++ {
		srcX0 := b.Min.X + f*h
		pixels := make([]byte, sz*sz*4)
		for y := 0; y < sz; y++ {
			sy0 := int(math.Floor(float64(y) * scale))
			sy1 := int(math.Ceil(float64(y+1) * scale))
			if sy1 <= sy0 {
				sy1 = sy0 + 1
			}
			if sy1 > h {
				sy1 = h
			}

			for x := 0; x < sz; x++ {
				sx0 := int(math.Floor(float64(x) * scale))
				sx1 := int(math.Ceil(float64(x+1) * scale))
				if sx1 <= sx0 {
					sx1 = sx0 + 1
				}
				if sx1 > h {
					sx1 = h
				}

				var alphaSum float64
				var count float64
				for sy := sy0; sy < sy1; sy++ {
					for sx := sx0; sx < sx1; sx++ {
						c := color.NRGBAModel.Convert(img.At(srcX0+sx, b.Min.Y+sy)).(color.NRGBA)
						alphaSum += float64(c.A) / 255.0
						count++
					}
				}
				if count == 0 {
					continue
				}
				a := uint8(math.Round(math.Min(1, math.Max(0, alphaSum/count)) * 255.0))
				if a == 0 {
					continue
				}
				off := (y*sz + x) * 4
				pixels[off] = a
				pixels[off+1] = 255
				pixels[off+2] = 255
				pixels[off+3] = 255
			}
		}
		out[f] = []sniPixmap{{Width: sz, Height: sz, Pixels: pixels}}
	}
	return out, nil
}

// Keep unused image import satisfied if needed in builds without extra decoders.
var _ image.Image

func sniIconPayload() (string, []sniPixmap) {
	pixmaps := defaultSNIPixmaps()
	if len(pixmaps) > 0 {
		// Leave IconName empty when exporting IconPixmap so tray hosts such as
		// quickshell render the embedded ARGB32 icon rather than falling back to
		// a missing theme name or applying "-symbolic" masking.
		return "", pixmaps
	}
	return "scena", []sniPixmap{}
}

const sniIntrospectXML = `
<node>
  <interface name="org.kde.StatusNotifierItem">
    <method name="Activate"><arg name="x" type="i" direction="in"/><arg name="y" type="i" direction="in"/></method>
    <method name="ContextMenu"><arg name="x" type="i" direction="in"/><arg name="y" type="i" direction="in"/></method>
    <method name="SecondaryActivate"><arg name="x" type="i" direction="in"/><arg name="y" type="i" direction="in"/></method>
    <method name="Scroll"><arg name="delta" type="i" direction="in"/><arg name="orientation" type="s" direction="in"/></method>
    <signal name="NewIcon"/>
    <property name="Category" type="s" access="read"/>
    <property name="Id" type="s" access="read"/>
    <property name="Title" type="s" access="read"/>
    <property name="Status" type="s" access="read"/>
    <property name="IconName" type="s" access="read"/>
    <property name="IconPixmap" type="a(iiay)" access="read"/>
    <property name="Menu" type="o" access="read"/>
    <property name="ItemIsMenu" type="b" access="read"/>
    <property name="ToolTip" type="(sa(iiay)ss)" access="read"/>
  </interface>` + introspect.IntrospectDataString + `</node>`

// StartSNI registers Scena with org.kde.StatusNotifierWatcher and watches NameOwnerChanged.
func StartSNI(cb SNICallbacks) (*SNIService, error) {
	conn, err := dbus.ConnectSessionBus()
	if err != nil {
		return nil, err
	}
	iconName, iconPixmap := sniIconPayload()
	busName := fmt.Sprintf("org.kde.StatusNotifierItem-%d-1", os.Getpid())
	s := &SNIService{
		conn:       conn,
		cb:         cb,
		bus:         busName,
		iconName:      iconName,
		iconPixmap:    iconPixmap,
		showingStatic: len(iconPixmap) > 0,
		sigCh:         make(chan *dbus.Signal, 8),
		done:          make(chan struct{}),
		animStyle:     "build_echo",
		animEnabled:   true,
	}
	path := dbus.ObjectPath("/StatusNotifierItem")
	menuPath := dbus.ObjectPath("/MenuBar")

	if err := conn.Export(sniObject{s: s}, path, "org.kde.StatusNotifierItem"); err != nil {
		_ = conn.Close()
		return nil, err
	}
	if err := conn.Export(introspect.Introspectable(sniIntrospectXML), path, "org.freedesktop.DBus.Introspectable"); err != nil {
		_ = conn.Close()
		return nil, err
	}
	if err := conn.Export(dbusMenu{s: s}, menuPath, "com.canonical.dbusmenu"); err != nil {
		_ = conn.Close()
		return nil, err
	}

	props, err := prop.Export(conn, path, prop.Map{
		"org.kde.StatusNotifierItem": {
			"Category":   {Value: "ApplicationStatus", Writable: false, Emit: prop.EmitTrue},
			"Id":         {Value: "com.scenaplayer.app", Writable: false, Emit: prop.EmitTrue},
			"Title":      {Value: "Scena", Writable: false, Emit: prop.EmitTrue},
			"Status":     {Value: "Active", Writable: false, Emit: prop.EmitTrue},
			"IconName":   {Value: iconName, Writable: false, Emit: prop.EmitTrue},
			"IconPixmap": {Value: iconPixmap, Writable: false, Emit: prop.EmitTrue},
			"Menu":       {Value: menuPath, Writable: false, Emit: prop.EmitTrue},
			"ItemIsMenu": {Value: false, Writable: false, Emit: prop.EmitTrue},
			"ToolTip":    {Value: sniTooltip{IconName: iconName, IconPixmap: iconPixmap, Title: state.Tr("app.name", "Scena"), Description: state.Tr("app.tagline", "Media Theater")}, Writable: false, Emit: prop.EmitTrue},
		},
	})
	if err != nil {
		_ = conn.Close()
		return nil, err
	}
	s.props = props
	if _, err := conn.RequestName(busName, dbus.NameFlagDoNotQueue); err != nil {
		_ = conn.Close()
		return nil, err
	}

	s.registerWithWatcher()
	_ = conn.AddMatchSignal(
		dbus.WithMatchInterface("org.freedesktop.DBus"),
		dbus.WithMatchMember("NameOwnerChanged"),
		dbus.WithMatchArg(0, "org.kde.StatusNotifierWatcher"),
	)
	conn.Signal(s.sigCh)
	go s.watchWatcherLoop()
	return s, nil
}

func (s *SNIService) registerWithWatcher() {
	s.mu.Lock()
	conn := s.conn
	bus := s.bus
	s.mu.Unlock()
	if conn == nil {
		return
	}
	watcher := conn.Object("org.kde.StatusNotifierWatcher", "/StatusNotifierWatcher")
	err := watcher.Call("org.kde.StatusNotifierWatcher.RegisterStatusNotifierItem", 0, bus).Err
	s.mu.Lock()
	if !s.closed {
		s.registered = err == nil
	}
	s.mu.Unlock()
}

// IsRegistered reports whether org.kde.StatusNotifierWatcher accepted this tray item.
func (s *SNIService) IsRegistered() bool {
	if s == nil {
		return false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.registered && !s.closed
}

func (s *SNIService) watchWatcherLoop() {
	for {
		select {
		case <-s.done:
			return
		case sig := <-s.sigCh:
			if sig == nil || len(sig.Body) < 3 {
				continue
			}
			newOwner, ok := sig.Body[2].(string)
			if !ok {
				continue
			}
			if newOwner != "" {
				s.registerWithWatcher()
			} else {
				s.mu.Lock()
				s.registered = false
				s.mu.Unlock()
			}
		}
	}
}

func (s *SNIService) safeSetProp(iface, name string, val any) {
	defer func() {
		if r := recover(); r != nil {
			slog.Warn("dbus property update panic", "service", "sni", "iface", iface, "prop", name, "err", r)
		}
	}()
	s.props.SetMust(iface, name, val)
}

func (s *SNIService) SetQuickChannels(items []SNIChannelItem) {
	if s == nil {
		return
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	if len(items) > 5 {
		items = items[:5]
	}
	s.quickChannels = append([]SNIChannelItem(nil), items...)
	s.menuRevision++
	s.mu.Unlock()
	s.emitLayoutUpdated()
}

// SetRecents updates the tray Recents submenu (capped to 5 entries) and notifies dbusmenu hosts.
func (s *SNIService) SetRecents(items []SNIRecentItem) {
	if s == nil {
		return
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	if len(items) > sniMaxRecents {
		items = items[:sniMaxRecents]
	}
	s.recents = append([]SNIRecentItem(nil), items...)
	s.menuRevision++
	s.mu.Unlock()
	s.emitLayoutUpdated()
}

func (s *SNIService) emitLayoutUpdated() {
	s.mu.Lock()
	conn := s.conn
	rev := s.menuRevision
	closed := s.closed
	s.mu.Unlock()
	if closed || conn == nil {
		return
	}
	_ = conn.Emit(dbus.ObjectPath("/MenuBar"), "com.canonical.dbusmenu.LayoutUpdated", rev, int32(0))
}

// RefreshMenu bumps the dbusmenu layout revision so tray hosts re-query localized labels.
func (s *SNIService) RefreshMenu() {
	if s == nil {
		return
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.menuRevision++
	s.mu.Unlock()
	s.emitLayoutUpdated()
}

func (s *SNIService) SetStatusText(desc string) {
	if s == nil {
		return
	}
	s.mu.Lock()
	if s.closed || s.props == nil {
		s.mu.Unlock()
		return
	}
	s.statusText = desc
	s.menuRevision++
	// Read-only ToolTip rejects Properties.Set with ErrReadOnly; use guarded SetMust.
	s.safeSetProp("org.kde.StatusNotifierItem", "ToolTip", sniTooltip{
		IconName:    s.iconName,
		IconPixmap:  s.iconPixmap,
		Title:       state.Tr("app.name", "Scena"),
		Description: desc,
	})
	s.mu.Unlock()
	s.emitLayoutUpdated()
}

func normalizeSNIAnimStyle(style string, fallbackEnabled bool) string {
	switch strings.ToLower(strings.TrimSpace(style)) {
	case "build_echo":
		return "build_echo"
	case "depth_shimmer":
		return "depth_shimmer"
	case "off":
		return "off"
	default:
		if fallbackEnabled {
			return "build_echo"
		}
		return "off"
	}
}

func spritePNGForStyle(style string) []byte {
	if style == "depth_shimmer" {
		return assets.ScenaTrayShimmerFramesPNG
	}
	return assets.ScenaReelFramesPNG
}

func (s *SNIService) SetAnimationEnabled(enabled bool) {
	if s == nil {
		return
	}
	if enabled {
		s.mu.Lock()
		next := s.animStyle
		s.mu.Unlock()
		if next == "" || next == "off" {
			next = "build_echo"
		}
		s.SetAnimationStyle(next)
		return
	}
	s.SetAnimationStyle("off")
}

// SetAnimationStyle switches the tray animation cycle ("build_echo", "depth_shimmer", or "off")
// safely at runtime, rebuilding and restarting the animation loop if currently playing.
func (s *SNIService) SetAnimationStyle(style string) {
	if s == nil {
		return
	}
	normalized := normalizeSNIAnimStyle(style, true)
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	styleChanged := s.animStyle != normalized
	s.animStyle = normalized
	s.animEnabled = normalized != "off"
	var stop chan struct{}
	var done chan struct{}
	if styleChanged && normalized != "off" && s.loadedStyle != normalized {
		s.reelLoadTried = false
		s.reelFrames = nil
		stop = s.animStop
		done = s.animDone
		s.animStop = nil
		s.animDone = nil
		s.animFrame = 0
	}
	s.mu.Unlock()

	if stop != nil {
		close(stop)
		<-done
	}
	s.reconcileAnimation()
}

// AnimationStyle reports the active tray animation style.
func (s *SNIService) AnimationStyle() string {
	if s == nil {
		return "off"
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return normalizeSNIAnimStyle(s.animStyle, s.animEnabled)
}

func (s *SNIService) SetPlaying(playing bool) {
	if s == nil {
		return
	}
	s.mu.Lock()
	if s.closed || s.isPlaying == playing {
		s.mu.Unlock()
		return
	}
	s.isPlaying = playing
	s.mu.Unlock()
	s.reconcileAnimation()
}

// SetSuspended pauses SNI tray reel animation while fullscreen without clearing logical playback state.
func (s *SNIService) SetSuspended(suspended bool) {
	s.SetSuspendedReason("fullscreen", suspended)
}

// SetSuspendedReason adds or clears a named suspension reason (fullscreen, sleep, lock, reduced-motion,
// gtk-animations) so independent pause sources never clobber one another.
func (s *SNIService) SetSuspendedReason(reason string, suspended bool) {
	if s == nil || reason == "" {
		return
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	if s.suspendReasons == nil {
		s.suspendReasons = map[string]bool{}
	}
	if suspended {
		if s.suspendReasons[reason] {
			s.mu.Unlock()
			return
		}
		s.suspendReasons[reason] = true
	} else {
		if !s.suspendReasons[reason] {
			s.mu.Unlock()
			return
		}
		delete(s.suspendReasons, reason)
	}
	s.mu.Unlock()
	s.reconcileAnimation()
}

// IsSuspended reports whether any suspension reason is currently active.
func (s *SNIService) IsSuspended() bool {
	if s == nil {
		return false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.suspendReasons) > 0
}

func (s *SNIService) IsAnimating() bool {
	if s == nil {
		return false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.animStop != nil
}

func (s *SNIService) applyIconPixmap(pixmaps []sniPixmap) {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.iconPixmap = pixmaps
	props := s.props
	conn := s.conn
	if props != nil {
		s.safeSetProp("org.kde.StatusNotifierItem", "IconPixmap", pixmaps)
	}
	if conn != nil {
		_ = conn.Emit(dbus.ObjectPath("/StatusNotifierItem"), "org.kde.StatusNotifierItem.NewIcon")
	}
	s.mu.Unlock()
}

func (s *SNIService) reconcileAnimation() {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	shouldRun := s.isPlaying && s.animEnabled && len(s.suspendReasons) == 0
	if shouldRun {
		if s.animStop != nil {
			s.mu.Unlock()
			return
		}
		targetStyle := normalizeSNIAnimStyle(s.animStyle, s.animEnabled)
		if !s.reelLoadTried || s.loadedStyle != targetStyle {
			s.reelLoadTried = true
			s.loadedStyle = targetStyle
			s.reelFrames = nil
			if frames, err := sliceSNIReelFrames(spritePNGForStyle(targetStyle)); err == nil {
				s.reelFrames = frames
			}
		}
		if len(s.reelFrames) == 0 {
			s.mu.Unlock()
			return
		}
		stop := make(chan struct{})
		done := make(chan struct{})
		s.animStop = stop
		s.animDone = done
		s.animFrame = 0
		s.showingStatic = false
		frames := s.reelFrames
		s.mu.Unlock()

		s.applyIconPixmap(frames[0])
		go s.runAnimationLoop(stop, done, frames)
		return
	}

	stop := s.animStop
	done := s.animDone
	s.animStop = nil
	s.animDone = nil
	s.animFrame = 0
	if stop == nil && s.showingStatic {
		s.mu.Unlock()
		return
	}
	s.showingStatic = true
	s.mu.Unlock()

	if stop != nil {
		close(stop)
		<-done
	}
	s.applyIconPixmap(defaultSNIPixmaps())
}

func (s *SNIService) runAnimationLoop(stop, done chan struct{}, frames [][]sniPixmap) {
	defer close(done)
	s.mu.Lock()
	interval := s.animInterval
	s.mu.Unlock()
	if interval <= 0 {
		interval = sniAnimInterval
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-stop:
			return
		case <-ticker.C:
			s.mu.Lock()
			if s.closed || s.animStop != stop {
				s.mu.Unlock()
				return
			}
			s.animFrame = (s.animFrame + 1) % len(frames)
			pm := frames[s.animFrame]
			s.mu.Unlock()
			s.applyIconPixmap(pm)
		}
	}
}

func (s *SNIService) Close() {
	if s == nil {
		return
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.closed = true
	s.registered = false
	stop := s.animStop
	done := s.animDone
	s.animStop = nil
	s.animDone = nil
	conn := s.conn
	bus := s.bus
	sigCh := s.sigCh
	s.conn = nil
	s.props = nil
	s.mu.Unlock()

	if stop != nil {
		close(stop)
		<-done
	}
	if conn != nil {
		conn.RemoveSignal(sigCh)
		close(s.done)
		_, _ = conn.ReleaseName(bus)
		_ = conn.Close()
	}
}

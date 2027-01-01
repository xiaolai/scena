package dbus

import (
	"log/slog"
	"sync"

	"github.com/godbus/dbus/v5"
	"github.com/godbus/dbus/v5/introspect"
	"github.com/godbus/dbus/v5/prop"
)

// MPRISCallbacks connects system media keys / GNOME quick settings to the active player.
type MPRISCallbacks struct {
	OnPlayPause     func()
	OnPlay          func()
	OnPause         func()
	OnStop          func()
	OnNext          func()
	OnPrevious      func()
	OnRaise         func()
	OnQuit          func()
	OnSeek          func(offsetUsec int64)
	OnSetPosition   func(posUsec int64)
	OnOpenURI       func(uri string)
	OnSetVolume     func(volume float64)
	OnSetLoopStatus func(status string)
	OnSetShuffle    func(shuffle bool)
	OnSetRate       func(rate float64)
}

// MPRISService exposes org.mpris.MediaPlayer2.scena on the session bus (pure Go, zero cgo).
type MPRISService struct {
	mu     sync.Mutex
	conn   *dbus.Conn
	props  *prop.Properties
	cb     MPRISCallbacks
	bus    string
	closed bool
}

type mprisRoot struct{ s *MPRISService }

func (r mprisRoot) Raise() *dbus.Error {
	if r.s.cb.OnRaise != nil {
		r.s.cb.OnRaise()
	}
	return nil
}

func (r mprisRoot) Quit() *dbus.Error {
	if r.s.cb.OnQuit != nil {
		r.s.cb.OnQuit()
	}
	return nil
}

type mprisPlayer struct{ s *MPRISService }

func (p mprisPlayer) Next() *dbus.Error {
	if p.s.cb.OnNext != nil {
		p.s.cb.OnNext()
	}
	return nil
}

func (p mprisPlayer) Previous() *dbus.Error {
	if p.s.cb.OnPrevious != nil {
		p.s.cb.OnPrevious()
	}
	return nil
}

func (p mprisPlayer) Pause() *dbus.Error {
	if p.s.cb.OnPause != nil {
		p.s.cb.OnPause()
	}
	return nil
}

func (p mprisPlayer) PlayPause() *dbus.Error {
	if p.s.cb.OnPlayPause != nil {
		p.s.cb.OnPlayPause()
	}
	return nil
}

func (p mprisPlayer) Stop() *dbus.Error {
	if p.s.cb.OnStop != nil {
		p.s.cb.OnStop()
	}
	return nil
}

func (p mprisPlayer) Play() *dbus.Error {
	if p.s.cb.OnPlay != nil {
		p.s.cb.OnPlay()
	}
	return nil
}

func (p mprisPlayer) Seek(offset int64) *dbus.Error {
	if p.s.cb.OnSeek != nil {
		p.s.cb.OnSeek(offset)
	}
	return nil
}

func (p mprisPlayer) SetPosition(_ dbus.ObjectPath, pos int64) *dbus.Error {
	if p.s.cb.OnSetPosition != nil {
		p.s.cb.OnSetPosition(pos)
	}
	return nil
}

func (p mprisPlayer) OpenUri(uri string) *dbus.Error {
	if p.s.cb.OnOpenURI != nil {
		p.s.cb.OnOpenURI(uri)
	}
	return nil
}

const mprisIntrospectXML = `
<node>
  <interface name="org.mpris.MediaPlayer2">
    <method name="Raise"/>
    <method name="Quit"/>
    <property name="CanQuit" type="b" access="read"/>
    <property name="CanRaise" type="b" access="read"/>
    <property name="HasTrackList" type="b" access="read"/>
    <property name="Identity" type="s" access="read"/>
    <property name="DesktopEntry" type="s" access="read"/>
    <property name="SupportedUriSchemes" type="as" access="read"/>
    <property name="SupportedMimeTypes" type="as" access="read"/>
  </interface>
  <interface name="org.mpris.MediaPlayer2.Player">
    <method name="Next"/>
    <method name="Previous"/>
    <method name="Pause"/>
    <method name="PlayPause"/>
    <method name="Stop"/>
    <method name="Play"/>
    <method name="Seek"><arg direction="in" name="Offset" type="x"/></method>
    <method name="SetPosition"><arg direction="in" name="TrackId" type="o"/><arg direction="in" name="Position" type="x"/></method>
    <method name="OpenUri"><arg direction="in" name="Uri" type="s"/></method>
    <property name="PlaybackStatus" type="s" access="read"/>
    <property name="LoopStatus" type="s" access="readwrite"/>
    <property name="Shuffle" type="b" access="readwrite"/>
    <property name="Rate" type="d" access="readwrite"/>
    <property name="MinimumRate" type="d" access="read"/>
    <property name="MaximumRate" type="d" access="read"/>
    <property name="Metadata" type="a{sv}" access="read"/>
    <property name="Volume" type="d" access="readwrite"/>
    <property name="Position" type="x" access="read"/>
    <property name="CanGoNext" type="b" access="read"/>
    <property name="CanGoPrevious" type="b" access="read"/>
    <property name="CanPlay" type="b" access="read"/>
    <property name="CanPause" type="b" access="read"/>
    <property name="CanSeek" type="b" access="read"/>
    <property name="CanControl" type="b" access="read"/>
    <signal name="Seeked"><arg name="Position" type="x"/></signal>
  </interface>` + introspect.IntrospectDataString + `</node>`

// StartMPRIS2 registers org.mpris.MediaPlayer2.scena on the session D-Bus (best-effort if bus absent).
func StartMPRIS2(cb MPRISCallbacks) (*MPRISService, error) {
	conn, err := dbus.ConnectSessionBus()
	if err != nil {
		return nil, err
	}
	s := &MPRISService{
		conn: conn,
		cb:   cb,
		bus:  "org.mpris.MediaPlayer2.scena",
	}
	path := dbus.ObjectPath("/org/mpris/MediaPlayer2")
	if err := conn.Export(mprisRoot{s: s}, path, "org.mpris.MediaPlayer2"); err != nil {
		_ = conn.Close()
		return nil, err
	}
	if err := conn.Export(mprisPlayer{s: s}, path, "org.mpris.MediaPlayer2.Player"); err != nil {
		_ = conn.Close()
		return nil, err
	}
	if err := conn.Export(introspect.Introspectable(mprisIntrospectXML), path, "org.freedesktop.DBus.Introspectable"); err != nil {
		_ = conn.Close()
		return nil, err
	}

	propsSpec := prop.Map{
		"org.mpris.MediaPlayer2": {
			"CanQuit":             {Value: true, Writable: false, Emit: prop.EmitTrue},
			"CanRaise":            {Value: true, Writable: false, Emit: prop.EmitTrue},
			"HasTrackList":        {Value: false, Writable: false, Emit: prop.EmitTrue},
			"Identity":            {Value: "Scena", Writable: false, Emit: prop.EmitTrue},
			"DesktopEntry":        {Value: "com.scenaplayer.app", Writable: false, Emit: prop.EmitTrue},
			"SupportedUriSchemes": {Value: []string{"file", "https", "http", "scena"}, Writable: false, Emit: prop.EmitTrue},
			"SupportedMimeTypes":  {Value: []string{"video/mp4", "video/x-matroska", "video/webm", "audio/mpeg", "audio/flac"}, Writable: false, Emit: prop.EmitTrue},
		},
		"org.mpris.MediaPlayer2.Player": {
			"PlaybackStatus": {Value: "Stopped", Writable: false, Emit: prop.EmitTrue},
			"LoopStatus": {
				Value:    "None",
				Writable: true,
				Emit:     prop.EmitTrue,
				Callback: func(c *prop.Change) *dbus.Error {
					if v, ok := c.Value.(string); ok && s.cb.OnSetLoopStatus != nil {
						if v == "None" || v == "Track" || v == "Playlist" {
							s.cb.OnSetLoopStatus(v)
						}
					}
					return nil
				},
			},
			"Shuffle": {
				Value:    false,
				Writable: true,
				Emit:     prop.EmitTrue,
				Callback: func(c *prop.Change) *dbus.Error {
					if v, ok := c.Value.(bool); ok && s.cb.OnSetShuffle != nil {
						s.cb.OnSetShuffle(v)
					}
					return nil
				},
			},
			"Rate": {
				Value:    1.0,
				Writable: true,
				Emit:     prop.EmitTrue,
				Callback: func(c *prop.Change) *dbus.Error {
					if v, ok := c.Value.(float64); ok && s.cb.OnSetRate != nil {
						if v < 0.25 {
							v = 0.25
						}
						if v > 4.0 {
							v = 4.0
						}
						s.cb.OnSetRate(v)
					}
					return nil
				},
			},
			"MinimumRate": {Value: 0.25, Writable: false, Emit: prop.EmitTrue},
			"MaximumRate": {Value: 4.0, Writable: false, Emit: prop.EmitTrue},
			"Metadata":    {Value: map[string]dbus.Variant{"mpris:trackid": dbus.MakeVariant(dbus.ObjectPath("/org/mpris/MediaPlayer2/TrackList/NoTrack"))}, Writable: false, Emit: prop.EmitTrue},
			"Volume": {
				Value:    0.85,
				Writable: true,
				Emit:     prop.EmitTrue,
				Callback: func(c *prop.Change) *dbus.Error {
					if v, ok := c.Value.(float64); ok && s.cb.OnSetVolume != nil {
						if v < 0 {
							v = 0
						}
						if v > 2.0 {
							v = 2.0
						}
						s.cb.OnSetVolume(v)
					}
					return nil
				},
			},
			"Position":      {Value: int64(0), Writable: false, Emit: prop.EmitFalse},
			"CanGoNext":     {Value: cb.OnNext != nil, Writable: false, Emit: prop.EmitTrue},
			"CanGoPrevious": {Value: cb.OnPrevious != nil, Writable: false, Emit: prop.EmitTrue},
			"CanPlay":       {Value: true, Writable: false, Emit: prop.EmitTrue},
			"CanPause":      {Value: true, Writable: false, Emit: prop.EmitTrue},
			"CanSeek":       {Value: true, Writable: false, Emit: prop.EmitTrue},
			"CanControl":    {Value: true, Writable: false, Emit: prop.EmitTrue},
		},
	}
	props, err := prop.Export(conn, path, propsSpec)
	if err != nil {
		_ = conn.Close()
		return nil, err
	}
	s.props = props
	_, err = conn.RequestName(s.bus, dbus.NameFlagDoNotQueue)
	if err != nil {
		_ = conn.Close()
		return nil, err
	}
	return s, nil
}

func (s *MPRISService) safeSetProp(iface, name string, val any) {
	defer func() {
		if r := recover(); r != nil {
			slog.Warn("dbus property update panic", "service", "mpris2", "iface", iface, "prop", name, "err", r)
		}
	}()
	s.props.SetMust(iface, name, val)
}

func (s *MPRISService) UpdateState(status, title, subtitle string, posSec, durSec, volume float64) {
	s.UpdateStateWithArt(status, title, subtitle, "", posSec, durSec, volume)
}

func (s *MPRISService) SetQueueCapabilities(canNext, canPrev bool) {
	if s == nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || s.props == nil {
		return
	}
	s.safeSetProp("org.mpris.MediaPlayer2.Player", "CanGoNext", canNext)
	s.safeSetProp("org.mpris.MediaPlayer2.Player", "CanGoPrevious", canPrev)
}

func (s *MPRISService) SetLoopStatus(status string) {
	if s == nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || s.props == nil {
		return
	}
	if status != "None" && status != "Track" && status != "Playlist" {
		status = "None"
	}
	s.safeSetProp("org.mpris.MediaPlayer2.Player", "LoopStatus", status)
}

func (s *MPRISService) SetShuffle(shuffle bool) {
	if s == nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || s.props == nil {
		return
	}
	s.safeSetProp("org.mpris.MediaPlayer2.Player", "Shuffle", shuffle)
}

func (s *MPRISService) SetRate(rate float64) {
	if s == nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || s.props == nil {
		return
	}
	if rate < 0.25 {
		rate = 0.25
	}
	if rate > 4.0 {
		rate = 4.0
	}
	s.safeSetProp("org.mpris.MediaPlayer2.Player", "Rate", rate)
}

func (s *MPRISService) EmitSeeked(posSec float64) {
	if s == nil {
		return
	}
	s.mu.Lock()
	conn := s.conn
	closed := s.closed
	s.mu.Unlock()
	if closed || conn == nil {
		return
	}
	_ = conn.Emit(dbus.ObjectPath("/org/mpris/MediaPlayer2"), "org.mpris.MediaPlayer2.Player.Seeked", int64(posSec*1_000_000))
}

func (s *MPRISService) UpdateStateWithArt(status, title, subtitle, artURL string, posSec, durSec, volume float64) {
	if s == nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || s.props == nil {
		return
	}
	if status == "" {
		status = "Stopped"
	}
	// Use SetMust under mutex + closed guard + recover so:
	// 1. Read-only properties (PlaybackStatus, Position, Metadata) actually update (Set returns ErrReadOnly).
	// 2. Writable Volume updates do NOT re-fire OnSetVolume callback (avoids Video Wall overwriting Cinema prefs).
	// 3. Disconnected/closed buses never panic.
	s.safeSetProp("org.mpris.MediaPlayer2.Player", "PlaybackStatus", status)
	s.safeSetProp("org.mpris.MediaPlayer2.Player", "Volume", volume)
	s.safeSetProp("org.mpris.MediaPlayer2.Player", "Position", int64(posSec*1_000_000))
	meta := map[string]dbus.Variant{
		"mpris:trackid": dbus.MakeVariant(dbus.ObjectPath("/org/mpris/MediaPlayer2/Track/Active")),
		"xesam:title":   dbus.MakeVariant(title),
		"mpris:length":  dbus.MakeVariant(int64(durSec * 1_000_000)),
	}
	if subtitle != "" {
		meta["xesam:artist"] = dbus.MakeVariant([]string{subtitle})
	}
	if artURL != "" {
		meta["mpris:artUrl"] = dbus.MakeVariant(artURL)
	}
	s.safeSetProp("org.mpris.MediaPlayer2.Player", "Metadata", meta)
}

func (s *MPRISService) Close() {
	if s == nil {
		return
	}
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.closed = true
	conn := s.conn
	bus := s.bus
	s.conn = nil
	s.props = nil
	s.mu.Unlock()
	if conn != nil {
		_, _ = conn.ReleaseName(bus)
		_ = conn.Close()
	}
}

// SleepInhibitor inhibits desktop idle/screensaver during active video playback via
// org.freedesktop.ScreenSaver, falling back to org.freedesktop.portal.Inhibit.
type SleepInhibitor struct {
	mu           sync.Mutex
	conn         *dbus.Conn
	active       bool
	ssCookie     uint32
	portalHandle dbus.ObjectPath
	closed       bool
}

// NewSleepInhibitor connects to the session D-Bus (returning a harmless no-op inhibitor if unavailable).
func NewSleepInhibitor() *SleepInhibitor {
	conn, err := dbus.SessionBusPrivate()
	if err != nil {
		return &SleepInhibitor{}
	}
	if err := conn.Auth(nil); err != nil {
		_ = conn.Close()
		return &SleepInhibitor{}
	}
	if err := conn.Hello(); err != nil {
		_ = conn.Close()
		return &SleepInhibitor{}
	}
	return &SleepInhibitor{conn: conn}
}

// SetActive acquires or releases the idle/sleep inhibition lock idempotently.
func (si *SleepInhibitor) SetActive(active bool, appName, reason string) {
	if si == nil {
		return
	}
	si.mu.Lock()
	defer si.mu.Unlock()
	if si.closed || si.conn == nil || si.active == active {
		return
	}
	if active {
		if appName == "" {
			appName = "Scena"
		}
		if reason == "" {
			reason = "Video playback"
		}
		obj := si.conn.Object("org.freedesktop.ScreenSaver", "/org/freedesktop/ScreenSaver")
		var cookie uint32
		if err := obj.Call("org.freedesktop.ScreenSaver.Inhibit", 0, appName, reason).Store(&cookie); err == nil && cookie != 0 {
			si.ssCookie = cookie
			si.active = true
			return
		}
		// Fallback to XDG Desktop Portal Inhibit (flag 8 = idle, 4 = suspend).
		portal := si.conn.Object("org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop")
		opts := map[string]dbus.Variant{"reason": dbus.MakeVariant(reason)}
		var reqPath dbus.ObjectPath
		if err := portal.Call("org.freedesktop.portal.Inhibit.Inhibit", 0, "", uint32(8|4), opts).Store(&reqPath); err == nil && reqPath != "" {
			si.portalHandle = reqPath
			si.active = true
		}
		return
	}
	si.releaseLocked()
}

func (si *SleepInhibitor) releaseLocked() {
	if si.conn == nil {
		si.active = false
		si.ssCookie = 0
		si.portalHandle = ""
		return
	}
	if si.ssCookie != 0 {
		obj := si.conn.Object("org.freedesktop.ScreenSaver", "/org/freedesktop/ScreenSaver")
		_ = obj.Call("org.freedesktop.ScreenSaver.UnInhibit", 0, si.ssCookie).Err
		si.ssCookie = 0
	}
	if si.portalHandle != "" {
		req := si.conn.Object("org.freedesktop.portal.Desktop", si.portalHandle)
		_ = req.Call("org.freedesktop.portal.Request.Close", 0).Err
		si.portalHandle = ""
	}
	si.active = false
}

// Close releases any active inhibition lock and closes the private D-Bus connection.
func (si *SleepInhibitor) Close() {
	if si == nil {
		return
	}
	si.mu.Lock()
	defer si.mu.Unlock()
	if si.closed {
		return
	}
	si.closed = true
	si.releaseLocked()
	if si.conn != nil {
		_ = si.conn.Close()
		si.conn = nil
	}
}

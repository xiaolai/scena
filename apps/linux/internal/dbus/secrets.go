package dbus

import (
	"errors"
	"fmt"
	"sync"

	"github.com/godbus/dbus/v5"
)

const (
	secretServiceDest = "org.freedesktop.secrets"
	secretServicePath = dbus.ObjectPath("/org/freedesktop/secrets")
	secretServiceIF   = "org.freedesktop.Secret.Service"
	secretCollIF      = "org.freedesktop.Secret.Collection"
	secretItemIF      = "org.freedesktop.Secret.Item"
	secretSessionIF   = "org.freedesktop.Secret.Session"
	secretDefaultPath = dbus.ObjectPath("/org/freedesktop/secrets/aliases/default")
	secretAppAttr     = "com.scenaplayer.app"
)

// secretStruct matches the Freedesktop Secret Service wire struct (oayays).
type secretStruct struct {
	Session     dbus.ObjectPath
	Parameters  []byte
	Value       []byte
	ContentType string
}

// secretItemAttributes returns the lookup attributes scoping Scena keyring entries.
func secretItemAttributes(key string) map[string]string {
	return map[string]string{
		"application": secretAppAttr,
		"key":         key,
	}
}

// FreeDesktopSecrets stores and retrieves secrets via org.freedesktop.secrets (GNOME Keyring / KWallet)
// using pure-Go godbus/dbus with zero CGO. Locked collections fail cleanly so callers fall back to 0600 JSON.
type FreeDesktopSecrets struct {
	mu   sync.Mutex
	conn *dbus.Conn
}

// NewFreeDesktopSecrets connects to the session D-Bus and checks whether org.freedesktop.secrets is reachable.
// Returns (nil, err) when no session bus or Secret Service is present.
func NewFreeDesktopSecrets() (*FreeDesktopSecrets, error) {
	conn, err := dbus.SessionBusPrivate()
	if err != nil {
		return nil, err
	}
	if err := conn.Auth(nil); err != nil {
		_ = conn.Close()
		return nil, err
	}
	if err := conn.Hello(); err != nil {
		_ = conn.Close()
		return nil, err
	}
	fds := &FreeDesktopSecrets{conn: conn}
	if !fds.Available() {
		fds.Close()
		return nil, errors.New("org.freedesktop.secrets unavailable on session bus")
	}
	return fds, nil
}

// Available reports whether org.freedesktop.secrets is currently activatable or owned on the session bus.
func (s *FreeDesktopSecrets) Available() bool {
	if s == nil {
		return false
	}
	s.mu.Lock()
	conn := s.conn
	s.mu.Unlock()
	if conn == nil {
		return false
	}
	var hasOwner bool
	if err := conn.BusObject().Call("org.freedesktop.DBus.NameHasOwner", 0, secretServiceDest).Store(&hasOwner); err == nil && hasOwner {
		return true
	}
	var activatable []string
	if err := conn.BusObject().Call("org.freedesktop.DBus.ListActivatableNames", 0).Store(&activatable); err == nil {
		for _, name := range activatable {
			if name == secretServiceDest {
				return true
			}
		}
	}
	return false
}

func (s *FreeDesktopSecrets) openPlainSession(conn *dbus.Conn) (dbus.ObjectPath, error) {
	svc := conn.Object(secretServiceDest, secretServicePath)
	var out dbus.Variant
	var sessionPath dbus.ObjectPath
	err := svc.Call(secretServiceIF+".OpenSession", 0, "plain", dbus.MakeVariant("")).Store(&out, &sessionPath)
	if err != nil {
		return "", err
	}
	if sessionPath == "" || sessionPath == "/" {
		return "", errors.New("secret service returned empty session path")
	}
	return sessionPath, nil
}

func (s *FreeDesktopSecrets) closeSession(conn *dbus.Conn, sessionPath dbus.ObjectPath) {
	if conn == nil || sessionPath == "" || sessionPath == "/" {
		return
	}
	_ = conn.Object(secretServiceDest, sessionPath).Call(secretSessionIF+".Close", 0).Err
}

func (s *FreeDesktopSecrets) defaultCollection(conn *dbus.Conn) (dbus.ObjectPath, error) {
	svc := conn.Object(secretServiceDest, secretServicePath)
	var col dbus.ObjectPath
	if err := svc.Call(secretServiceIF+".ReadAlias", 0, "default").Store(&col); err == nil && col != "" && col != "/" {
		return col, nil
	}
	return secretDefaultPath, nil
}

// Status reports whether org.freedesktop.secrets is reachable, whether the default collection
// is unlocked (never triggering an interactive unlock prompt), and a human-readable detail message.
func (s *FreeDesktopSecrets) Status() (available bool, unlocked bool, detail string) {
	if s == nil {
		return false, false, "Secret Service unavailable"
	}
	if !s.Available() {
		return false, false, "org.freedesktop.secrets unavailable on session bus"
	}
	s.mu.Lock()
	conn := s.conn
	s.mu.Unlock()
	if conn == nil {
		return false, false, "Secret Service connection closed"
	}
	colPath, err := s.defaultCollection(conn)
	if err != nil {
		return true, false, "Default keyring collection unavailable"
	}
	var lockedVar dbus.Variant
	err = conn.Object(secretServiceDest, colPath).
		Call("org.freedesktop.DBus.Properties.Get", 0, secretCollIF, "Locked").
		Store(&lockedVar)
	if err != nil {
		// Some mock/minimal Secret Service daemons omit the Locked property; treat as available but unverified.
		return true, true, "org.freedesktop.secrets connected"
	}
	if locked, ok := lockedVar.Value().(bool); ok && locked {
		return true, false, "Default keyring collection is locked"
	}
	return true, true, "org.freedesktop.secrets unlocked"
}

// Get fetches a secret string from the default Secret Service collection.
// Returns ("", false, nil) when no matching unlocked item exists.
func (s *FreeDesktopSecrets) Get(key string) (string, bool, error) {
	if s == nil || key == "" {
		return "", false, nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.conn == nil {
		return "", false, errors.New("secret service closed")
	}
	sessionPath, err := s.openPlainSession(s.conn)
	if err != nil {
		return "", false, err
	}
	defer s.closeSession(s.conn, sessionPath)

	svc := s.conn.Object(secretServiceDest, secretServicePath)
	var unlocked, locked []dbus.ObjectPath
	if err := svc.Call(secretServiceIF+".SearchItems", 0, secretItemAttributes(key)).Store(&unlocked, &locked); err != nil {
		return "", false, err
	}
	if len(unlocked) == 0 {
		if len(locked) > 0 {
			return "", false, errors.New("secret item is locked")
		}
		return "", false, nil
	}
	item := s.conn.Object(secretServiceDest, unlocked[0])
	var sec secretStruct
	if err := item.Call(secretItemIF+".GetSecret", 0, sessionPath).Store(&sec); err != nil {
		return "", false, err
	}
	return string(sec.Value), true, nil
}

// Set creates or replaces a secret item inside the default Secret Service collection.
func (s *FreeDesktopSecrets) Set(key, value string) error {
	if s == nil || key == "" {
		return errors.New("secret service unavailable")
	}
	if value == "" {
		return s.Delete(key)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.conn == nil {
		return errors.New("secret service closed")
	}
	sessionPath, err := s.openPlainSession(s.conn)
	if err != nil {
		return err
	}
	defer s.closeSession(s.conn, sessionPath)

	colPath, err := s.defaultCollection(s.conn)
	if err != nil {
		return err
	}
	props := map[string]dbus.Variant{
		secretItemIF + ".Label":      dbus.MakeVariant(fmt.Sprintf("Scena (%s)", key)),
		secretItemIF + ".Attributes": dbus.MakeVariant(secretItemAttributes(key)),
	}
	sec := secretStruct{
		Session:     sessionPath,
		Parameters:  []byte{},
		Value:       []byte(value),
		ContentType: "text/plain; charset=utf8",
	}
	col := s.conn.Object(secretServiceDest, colPath)
	var itemPath, promptPath dbus.ObjectPath
	if err := col.Call(secretCollIF+".CreateItem", 0, props, sec, true).Store(&itemPath, &promptPath); err != nil {
		return err
	}
	if promptPath != "" && promptPath != "/" {
		return errors.New("secret service keyring is locked (interactive prompt required)")
	}
	if itemPath == "" || itemPath == "/" {
		return errors.New("secret service did not create item")
	}
	return nil
}

// Delete removes any unlocked Secret Service items matching key.
func (s *FreeDesktopSecrets) Delete(key string) error {
	if s == nil || key == "" {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.conn == nil {
		return errors.New("secret service closed")
	}
	svc := s.conn.Object(secretServiceDest, secretServicePath)
	var unlocked, locked []dbus.ObjectPath
	if err := svc.Call(secretServiceIF+".SearchItems", 0, secretItemAttributes(key)).Store(&unlocked, &locked); err != nil {
		return err
	}
	for _, itemPath := range unlocked {
		var prompt dbus.ObjectPath
		if err := s.conn.Object(secretServiceDest, itemPath).Call(secretItemIF+".Delete", 0).Store(&prompt); err != nil {
			return err
		}
		if prompt != "" && prompt != "/" {
			return errors.New("secret service delete requires interactive prompt")
		}
	}
	if len(locked) > 0 {
		return errors.New("secret item is locked")
	}
	return nil
}

// Close closes the private session D-Bus connection.
func (s *FreeDesktopSecrets) Close() {
	if s == nil {
		return
	}
	s.mu.Lock()
	conn := s.conn
	s.conn = nil
	s.mu.Unlock()
	if conn != nil {
		_ = conn.Close()
	}
}

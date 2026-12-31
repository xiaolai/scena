package state

import (
	"strings"
	"sync"

	"github.com/xiaolai/scena/apps/linux/internal/models"
)

const (
	SecretKeyTMDBAPIKey  = "tmdb_api_key"
	SecretKeyDoubanToken = "douban_token"
)

// SecretBackend abstracts OS keyring storage (e.g. org.freedesktop.secrets) without importing dbus.
type SecretBackend interface {
	Available() bool
	Get(key string) (value string, found bool, err error)
	Set(key, value string) error
	Delete(key string) error
}

// SecretStatusReporter is optionally implemented by backends that can report lock state.
type SecretStatusReporter interface {
	Status() (available bool, unlocked bool, detail string)
}

// SecretStore coordinates OS keyring storage with transparent 0600 preferences.json fallback.
type SecretStore struct {
	mu      sync.RWMutex
	backend SecretBackend
	prefs   *PreferencesStore
}

// NewSecretStore creates a store backed by optional OS Secret Service and PreferencesStore fallback.
func NewSecretStore(prefs *PreferencesStore, backend SecretBackend) *SecretStore {
	return &SecretStore{
		prefs:   prefs,
		backend: backend,
	}
}

// SetBackend replaces the active Secret Service backend (nil forces 0600 preferences.json fallback).
func (s *SecretStore) SetBackend(backend SecretBackend) {
	if s == nil {
		return
	}
	s.mu.Lock()
	s.backend = backend
	s.mu.Unlock()
}

// UsingKeyring reports whether an OS Secret Service backend is currently available.
func (s *SecretStore) UsingKeyring() bool {
	if s == nil {
		return false
	}
	s.mu.RLock()
	b := s.backend
	s.mu.RUnlock()
	return b != nil && b.Available()
}

// Status reports (available, unlocked, detail) for honest keyring diagnostics and UI banners.
func (s *SecretStore) Status() (available bool, unlocked bool, detail string) {
	if s == nil {
		return false, false, "Secret store not initialized"
	}
	s.mu.RLock()
	b := s.backend
	s.mu.RUnlock()
	if b == nil {
		return false, false, "org.freedesktop.secrets unavailable — using 0600 preferences.json fallback"
	}
	if sr, ok := b.(SecretStatusReporter); ok {
		return sr.Status()
	}
	if b.Available() {
		return true, true, "Keyring available"
	}
	return false, false, "org.freedesktop.secrets unavailable — using 0600 preferences.json fallback"
}

// Get retrieves a secret from Secret Service first, falling back to preferences.json.
func (s *SecretStore) Get(key string) string {
	if s == nil {
		return ""
	}
	s.mu.RLock()
	b := s.backend
	p := s.prefs
	s.mu.RUnlock()

	if b != nil && b.Available() {
		if val, found, err := b.Get(key); err == nil && found && strings.TrimSpace(val) != "" {
			return strings.TrimSpace(val)
		}
	}
	if p == nil {
		return ""
	}
	snap := p.Snapshot()
	switch key {
	case SecretKeyTMDBAPIKey:
		return strings.TrimSpace(snap.TMDBAPIKey)
	case SecretKeyDoubanToken:
		return strings.TrimSpace(snap.DoubanToken)
	default:
		return ""
	}
}

// Set persists a secret in Secret Service (clearing plaintext from preferences.json on success),
// or transparently falls back to 0600 preferences.json when Secret Service is unavailable or locked.
func (s *SecretStore) Set(key, value string) (storedInKeyring bool, err error) {
	if s == nil {
		return false, nil
	}
	trimmed := strings.TrimSpace(value)
	s.mu.RLock()
	b := s.backend
	p := s.prefs
	s.mu.RUnlock()

	if b != nil && b.Available() {
		var bErr error
		if trimmed == "" {
			bErr = b.Delete(key)
		} else {
			bErr = b.Set(key, trimmed)
		}
		if bErr == nil {
			if p != nil {
				_ = p.Update(func(pr *models.Preferences) {
					setPrefSecretField(pr, key, "")
				})
			}
			return true, nil
		}
	}
	if p != nil {
		err = p.Update(func(pr *models.Preferences) {
			setPrefSecretField(pr, key, trimmed)
		})
	}
	return false, err
}

// MigrateFromPreferences opportunistically moves existing plaintext API secrets from preferences.json
// into the OS keyring and wipes the plaintext fields only after keyring write succeeds.
func (s *SecretStore) MigrateFromPreferences() int {
	if s == nil || !s.UsingKeyring() {
		return 0
	}
	s.mu.RLock()
	p := s.prefs
	s.mu.RUnlock()
	if p == nil {
		return 0
	}
	snap := p.Snapshot()
	migrated := 0
	if val := strings.TrimSpace(snap.TMDBAPIKey); val != "" {
		if inKeyring, err := s.Set(SecretKeyTMDBAPIKey, val); err == nil && inKeyring {
			migrated++
		}
	}
	if val := strings.TrimSpace(snap.DoubanToken); val != "" {
		if inKeyring, err := s.Set(SecretKeyDoubanToken, val); err == nil && inKeyring {
			migrated++
		}
	}
	return migrated
}

func setPrefSecretField(pr *models.Preferences, key, value string) {
	switch key {
	case SecretKeyTMDBAPIKey:
		pr.TMDBAPIKey = value
	case SecretKeyDoubanToken:
		pr.DoubanToken = value
	}
}

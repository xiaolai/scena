package cefclient

import (
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"strings"

	"github.com/xiaolai/scena/apps/linux/internal/models"
)

// CandidateDir pairs a directory path with its human-readable discovery source.
type CandidateDir struct {
	Dir    string
	Source string
}

// DiscoverWidevineCDM inspects runtime user-installed CDM locations only.
// ZERO Widevine binaries are ever downloaded, staged, or bundled by Scena.
func DiscoverWidevineCDM(configuredPath string, scenaDataDir string) models.WidevineStatus {
	return DiscoverWidevineCDMInDirs(candidatePaths(configuredPath, scenaDataDir))
}

// DiscoverWidevineCDMInDirs checks an explicit list of directories (test-injectable).
func DiscoverWidevineCDMInDirs(candidates []CandidateDir) models.WidevineStatus {
	for _, c := range candidates {
		if st, ok := validateCDMDir(c.Dir, c.Source); ok {
			return st
		}
	}
	return models.WidevineStatus{
		Found:     false,
		Security:  "Software L3 (not configured)",
		ErrorText: "Widevine CDM not found in user profile or installed browsers.",
	}
}

func candidatePaths(configuredPath, scenaDataDir string) []CandidateDir {
	home, _ := os.UserHomeDir()
	return candidatePathsForHome(home, configuredPath, scenaDataDir, os.ReadDir)
}

func candidatePathsForHome(home, configuredPath, scenaDataDir string, readDir func(string) ([]os.DirEntry, error)) []CandidateDir {
	out := make([]CandidateDir, 0, 24)
	add := func(p, src string) {
		p = strings.TrimSpace(p)
		if p == "" {
			return
		}
		if strings.HasSuffix(p, ".so") {
			p = filepath.Dir(p)
		}
		out = append(out, CandidateDir{Dir: p, Source: src})
	}

	// 1. User-configured path from Preferences.
	add(configuredPath, "User configured")

	// 2. User-managed Scena runtime directory.
	if scenaDataDir != "" {
		add(filepath.Join(scenaDataDir, "widevine"), "Scena user directory")
	}

	// 3. System-wide Chrome/Chromium/Brave/Vivaldi/Edge Widevine installs.
	systemDirs := []CandidateDir{
		{Dir: "/opt/google/chrome/WidevineCdm", Source: "Google Chrome"},
		{Dir: "/opt/brave.com/brave/WidevineCdm", Source: "Brave"},
		{Dir: "/opt/vivaldi/WidevineCdm", Source: "Vivaldi"},
		{Dir: "/opt/microsoft/msedge/WidevineCdm", Source: "Microsoft Edge"},
		{Dir: "/usr/lib/chromium/WidevineCdm", Source: "Chromium"},
		{Dir: "/usr/lib/chromium-browser/WidevineCdm", Source: "Chromium"},
	}
	out = append(out, systemDirs...)

	if home == "" {
		return out
	}

	// 4. User browser component updater directories (including Flatpak & Snap).
	browserConfigs := []CandidateDir{
		{Dir: filepath.Join(home, ".config/google-chrome/WidevineCdm"), Source: "Google Chrome profile"},
		{Dir: filepath.Join(home, ".config/chromium/WidevineCdm"), Source: "Chromium profile"},
		{Dir: filepath.Join(home, ".config/BraveSoftware/Brave-Browser/WidevineCdm"), Source: "Brave profile"},
		{Dir: filepath.Join(home, ".config/vivaldi/WidevineCdm"), Source: "Vivaldi profile"},
		{Dir: filepath.Join(home, ".config/microsoft-edge/WidevineCdm"), Source: "Microsoft Edge profile"},
		{Dir: filepath.Join(home, ".var/app/com.google.Chrome/config/google-chrome/WidevineCdm"), Source: "Google Chrome (Flatpak)"},
		{Dir: filepath.Join(home, ".var/app/com.microsoft.Edge/config/microsoft-edge/WidevineCdm"), Source: "Microsoft Edge (Flatpak)"},
		{Dir: filepath.Join(home, "snap/chromium/common/chromium/WidevineCdm"), Source: "Chromium (Snap)"},
	}
	for _, bc := range browserConfigs {
		out = append(out, bc)
		if readDir != nil {
			if entries, err := readDir(bc.Dir); err == nil {
				for _, e := range entries {
					if e.IsDir() {
						out = append(out, CandidateDir{Dir: filepath.Join(bc.Dir, e.Name()), Source: bc.Source})
					}
				}
			}
		}
	}

	// 5. Firefox GMP Widevine profile directories (native, Flatpak, Snap).
	firefoxRoots := []CandidateDir{
		{Dir: filepath.Join(home, ".mozilla/firefox"), Source: "Firefox GMP"},
		{Dir: filepath.Join(home, ".var/app/org.mozilla.firefox/.mozilla/firefox"), Source: "Firefox GMP (Flatpak)"},
		{Dir: filepath.Join(home, "snap/firefox/common/.mozilla/firefox"), Source: "Firefox GMP (Snap)"},
	}
	for _, root := range firefoxRoots {
		if readDir == nil {
			continue
		}
		if profs, err := readDir(root.Dir); err == nil {
			for _, p := range profs {
				if !p.IsDir() {
					continue
				}
				wvDir := filepath.Join(root.Dir, p.Name(), "gmp-widevinecdm")
				if vers, err := readDir(wvDir); err == nil {
					for _, v := range vers {
						if v.IsDir() {
							out = append(out, CandidateDir{Dir: filepath.Join(wvDir, v.Name()), Source: root.Source})
						}
					}
				}
			}
		}
	}
	return out
}

func platformSpecificSubdir() string {
	switch runtime.GOARCH {
	case "arm64":
		return filepath.Join("_platform_specific", "linux_arm64")
	default:
		return filepath.Join("_platform_specific", "linux_x64")
	}
}

func validateCDMDir(dir, source string) (models.WidevineStatus, bool) {
	soCandidates := []string{
		filepath.Join(dir, "libwidevinecdm.so"),
		filepath.Join(dir, platformSpecificSubdir(), "libwidevinecdm.so"),
	}
	var foundSO string
	for _, p := range soCandidates {
		if st, err := os.Stat(p); err == nil && !st.IsDir() && st.Size() > 0 {
			foundSO = p
			break
		}
	}
	if foundSO == "" {
		return models.WidevineStatus{}, false
	}

	version := ""
	manifestPath := filepath.Join(dir, "manifest.json")
	if raw, err := os.ReadFile(manifestPath); err == nil {
		var m struct {
			Version string `json:"version"`
		}
		if json.Unmarshal(raw, &m) == nil {
			version = m.Version
		}
	}

	return models.WidevineStatus{
		Found:    true,
		Path:     dir,
		Source:   source,
		Version:  version,
		Security: "Software L3",
	}, true
}

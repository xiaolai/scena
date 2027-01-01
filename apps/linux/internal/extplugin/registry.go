package extplugin

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
)

var reSafePluginDirName = regexp.MustCompile(`[^a-zA-Z0-9._-]+`)

type managedProc struct {
	cmd       *exec.Cmd
	stdin     io.WriteCloser
	stdout    io.ReadCloser
	startedAt time.Time
	done      chan struct{}
	exitErr   error
}

// Manager handles discovery, atomic registry persistence, import/remove, and process lifecycle
// for generic external-stdio plugins conforming to plugin.json.
type Manager struct {
	mu           sync.Mutex
	kernel       *coreabi.Kernel
	pluginsDir   string
	registryPath string
	registry     coreabi.PluginRegistryDoc
	corruptError string
	paused       bool
	procs        map[string]*managedProc
	lastErrors   map[string]string
}

// NewManager creates a plugin manager backed by Rust plugins.* ops (with safe Go fallback if kernel is nil).
func NewManager(kernel *coreabi.Kernel, configDir, dataDir string) *Manager {
	if kernel == nil {
		kernel = coreabi.Shared()
	}
	m := &Manager{
		kernel:       kernel,
		pluginsDir:   filepath.Join(dataDir, "plugins"),
		registryPath: filepath.Join(configDir, "plugins-registry.json"),
		registry: coreabi.PluginRegistryDoc{
			SchemaVersion: 1,
			DisabledIDs:   []string{},
			EnabledIDs:    []string{},
			Paths:         map[string]string{},
		},
		procs:      map[string]*managedProc{},
		lastErrors: map[string]string{},
	}
	m.Load()
	return m
}

func (m *Manager) PluginsDir() string   { return m.pluginsDir }
func (m *Manager) RegistryPath() string { return m.registryPath }

func (m *Manager) CorruptError() string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.corruptError
}

func (m *Manager) Load() {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.kernel != nil {
		if res, err := m.kernel.LoadPluginRegistry(m.registryPath); err == nil {
			if res.Corrupt {
				m.paused = true
				if res.Error != nil {
					m.corruptError = *res.Error
				} else {
					m.corruptError = "plugin registry corrupt; writes paused"
				}
				return
			}
			m.registry = normalizeRegistryDoc(res.Registry)
			m.paused = false
			m.corruptError = ""
			return
		}
	}
	raw, err := os.ReadFile(m.registryPath)
	if err != nil {
		if !os.IsNotExist(err) {
			m.paused = true
			m.corruptError = fmt.Sprintf("Failed reading plugin registry: %v", err)
		}
		return
	}
	var doc coreabi.PluginRegistryDoc
	if err := json.Unmarshal(raw, &doc); err != nil {
		bak := m.registryPath + ".corrupt.bak"
		_ = os.WriteFile(bak, raw, 0o600)
		m.paused = true
		m.corruptError = fmt.Sprintf("Plugin registry corrupt (backed up to %s)", filepath.Base(bak))
		return
	}
	m.registry = normalizeRegistryDoc(doc)
	m.paused = false
	m.corruptError = ""
}

func (m *Manager) saveLocked(next coreabi.PluginRegistryDoc) error {
	if m.paused {
		return fmt.Errorf("plugin registry writes paused: %s", m.corruptError)
	}
	next = normalizeRegistryDoc(next)
	if m.kernel != nil {
		saved, err := m.kernel.SavePluginRegistry(m.registryPath, next)
		if err != nil {
			return err
		}
		m.registry = normalizeRegistryDoc(saved)
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(m.registryPath), 0o700); err != nil {
		return err
	}
	data, err := json.MarshalIndent(next, "", "  ")
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(m.registryPath), ".plugins-reg-*.tmp")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
		return err
	}
	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
		return err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	if err := os.Rename(tmpName, m.registryPath); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	m.registry = next
	return nil
}

func normalizeRegistryDoc(doc coreabi.PluginRegistryDoc) coreabi.PluginRegistryDoc {
	if doc.SchemaVersion <= 0 {
		doc.SchemaVersion = 1
	}
	if doc.DisabledIDs == nil {
		doc.DisabledIDs = []string{}
	}
	if doc.EnabledIDs == nil {
		doc.EnabledIDs = []string{}
	}
	if doc.Paths == nil {
		doc.Paths = map[string]string{}
	}
	return doc
}

func (m *Manager) Registry() coreabi.PluginRegistryDoc {
	m.mu.Lock()
	defer m.mu.Unlock()
	cp := m.registry
	cp.DisabledIDs = slices.Clone(m.registry.DisabledIDs)
	cp.EnabledIDs = slices.Clone(m.registry.EnabledIDs)
	cp.Paths = make(map[string]string, len(m.registry.Paths))
	for k, v := range m.registry.Paths {
		cp.Paths[k] = v
	}
	return cp
}

// Discover scans the user plugins directory (and optional extra roots such as repo plugins/)
// via Rust plugins.discover_stdio, applying persisted registry enable/disable state.
func (m *Manager) Discover(extraRoots ...string) ([]coreabi.DiscoveredPlugin, []coreabi.PluginDiscoveryError) {
	m.mu.Lock()
	reg := m.registry
	pluginsDir := m.pluginsDir
	kernel := m.kernel
	m.mu.Unlock()

	roots := []string{pluginsDir}
	for _, r := range extraRoots {
		r = strings.TrimSpace(r)
		if r != "" && !slices.Contains(roots, r) {
			roots = append(roots, r)
		}
	}
	if ytExe := LocateYtDlpExecutable(); ytExe != "" {
		// Include repo plugins/ parent when located.
		parent := filepath.Dir(filepath.Dir(filepath.Dir(ytExe)))
		if parent != "" && !slices.Contains(roots, parent) {
			roots = append(roots, parent)
		}
	}

	seen := map[string]bool{}
	var plugins []coreabi.DiscoveredPlugin
	var errs []coreabi.PluginDiscoveryError

	for _, root := range roots {
		res := discoverDir(kernel, root, reg.DisabledIDs)
		for _, p := range res.Plugins {
			if seen[p.ID] {
				continue
			}
			seen[p.ID] = true
			plugins = append(plugins, p)
		}
		errs = append(errs, res.Errors...)
	}
	sort.Slice(plugins, func(i, j int) bool { return plugins[i].ID < plugins[j].ID })
	return plugins, errs
}

func discoverDir(k *coreabi.Kernel, dir string, disabledIDs []string) coreabi.DiscoverPluginsResult {
	if k != nil {
		if res, err := k.DiscoverStdioPlugins(dir, nil, disabledIDs); err == nil {
			return res
		}
	}
	// Pure-Go fallback when libscena_core.so is not loaded (e.g., standalone tests on non-Linux hosts).
	var out coreabi.DiscoverPluginsResult
	entries, err := os.ReadDir(dir)
	if err != nil {
		return out
	}
	disabled := map[string]bool{}
	for _, id := range disabledIDs {
		disabled[strings.ToLower(strings.TrimSpace(id))] = true
	}
	for _, e := range entries {
		if !e.IsDir() || strings.HasPrefix(e.Name(), ".") {
			continue
		}
		pdir := filepath.Join(dir, e.Name())
		mp := filepath.Join(pdir, "plugin.json")
		raw, err := os.ReadFile(mp)
		if err != nil {
			continue
		}
		var doc struct {
			ID             string   `json:"id"`
			Name           string   `json:"name"`
			Version        string   `json:"version"`
			Summary        string   `json:"summary"`
			Kind           string   `json:"kind"`
			Capabilities   []string `json:"capabilities"`
			Permissions    []string `json:"permissions"`
			Author         string   `json:"author"`
			ExecutablePath string   `json:"executablePath"`
		}
		if err := json.Unmarshal(raw, &doc); err != nil {
			out.Errors = append(out.Errors, coreabi.PluginDiscoveryError{Path: mp, Code: "invalidJson", Message: err.Error()})
			continue
		}
		if strings.TrimSpace(doc.ID) == "" || strings.TrimSpace(doc.Name) == "" {
			out.Errors = append(out.Errors, coreabi.PluginDiscoveryError{Path: mp, Code: "missingField", Message: "id and name are required"})
			continue
		}
		var execPtr, resExecPtr *string
		if ep := strings.TrimSpace(doc.ExecutablePath); ep != "" {
			if filepath.IsAbs(ep) || strings.Contains(ep, "..") {
				pid := doc.ID
				out.Errors = append(out.Errors, coreabi.PluginDiscoveryError{Path: mp, PluginID: &pid, Code: "executableOutsidePluginDir", Message: "executablePath escapes plugin directory"})
				continue
			}
			execPtr = &ep
			joined := filepath.Join(pdir, ep)
			resExecPtr = &joined
		}
		author := doc.Author
		if author == "" {
			author = "Scena"
		}
		out.Plugins = append(out.Plugins, coreabi.DiscoveredPlugin{
			ID:                     doc.ID,
			Name:                   doc.Name,
			Version:                doc.Version,
			Summary:                doc.Summary,
			Kind:                   doc.Kind,
			Capabilities:           doc.Capabilities,
			Permissions:            doc.Permissions,
			Author:                 author,
			ExecutablePath:         execPtr,
			ResolvedExecutablePath: resExecPtr,
			ManifestPath:           mp,
			PluginDir:              pdir,
			Enabled:                !disabled[strings.ToLower(doc.ID)],
		})
	}
	return out
}

// Import validates a plugin directory (or plugin.json path), copies it safely into PluginsDir,
// and records it in plugins-registry.json.
func (m *Manager) Import(sourcePath string) (coreabi.DiscoveredPlugin, error) {
	clean := filepath.Clean(strings.TrimSpace(sourcePath))
	if clean == "" {
		return coreabi.DiscoveredPlugin{}, errors.New("plugin path is empty")
	}
	st, err := os.Stat(clean)
	if err != nil {
		return coreabi.DiscoveredPlugin{}, err
	}
	srcDir := clean
	if !st.IsDir() {
		if filepath.Base(clean) != "plugin.json" {
			return coreabi.DiscoveredPlugin{}, errors.New("select a plugin directory or plugin.json file")
		}
		srcDir = filepath.Dir(clean)
	}
	manifestPath := filepath.Join(srcDir, "plugin.json")
	if _, err := os.Stat(manifestPath); err != nil {
		return coreabi.DiscoveredPlugin{}, errors.New("missing plugin.json in plugin directory")
	}

	// Stage into a temporary parent dir to validate with Rust plugins.discover_stdio.
	stageParent, err := os.MkdirTemp("", "scena-plugin-stage-*")
	if err != nil {
		return coreabi.DiscoveredPlugin{}, err
	}
	defer os.RemoveAll(stageParent)
	stageDir := filepath.Join(stageParent, "candidate")
	if err := copyPluginDirSafe(srcDir, stageDir); err != nil {
		return coreabi.DiscoveredPlugin{}, err
	}

	m.mu.Lock()
	kernel := m.kernel
	pluginsDir := m.pluginsDir
	m.mu.Unlock()

	res := discoverDir(kernel, stageParent, nil)
	if len(res.Errors) > 0 {
		return coreabi.DiscoveredPlugin{}, fmt.Errorf("invalid plugin: %s (%s)", res.Errors[0].Message, res.Errors[0].Code)
	}
	if len(res.Plugins) == 0 {
		return coreabi.DiscoveredPlugin{}, errors.New("no valid plugin.json discovered")
	}
	desc := res.Plugins[0]
	safeName := reSafePluginDirName.ReplaceAllString(desc.ID, "-")
	destDir := filepath.Join(pluginsDir, safeName)
	if err := os.MkdirAll(pluginsDir, 0o700); err != nil {
		return coreabi.DiscoveredPlugin{}, err
	}
	_ = m.Stop(desc.ID)
	_ = os.RemoveAll(destDir)
	if err := copyPluginDirSafe(srcDir, destDir); err != nil {
		return coreabi.DiscoveredPlugin{}, err
	}

	m.mu.Lock()
	next := m.registry
	next.DisabledIDs = slices.DeleteFunc(slices.Clone(m.registry.DisabledIDs), func(s string) bool { return strings.EqualFold(s, desc.ID) })
	next.EnabledIDs = slices.Clone(m.registry.EnabledIDs)
	if !slices.ContainsFunc(next.EnabledIDs, func(s string) bool { return strings.EqualFold(s, desc.ID) }) {
		next.EnabledIDs = append(next.EnabledIDs, desc.ID)
	}
	next.Paths = make(map[string]string, len(m.registry.Paths)+1)
	for k, v := range m.registry.Paths {
		next.Paths[k] = v
	}
	next.Paths[desc.ID] = destDir
	err = m.saveLocked(next)
	m.mu.Unlock()
	if err != nil {
		return coreabi.DiscoveredPlugin{}, err
	}
	desc.PluginDir = destDir
	desc.ManifestPath = filepath.Join(destDir, "plugin.json")
	if desc.ExecutablePath != nil && *desc.ExecutablePath != "" {
		resExec := filepath.Join(destDir, *desc.ExecutablePath)
		desc.ResolvedExecutablePath = &resExec
	}
	desc.Enabled = true
	return desc, nil
}

// Remove stops a plugin if running, removes its managed directory inside PluginsDir, and updates registry.
func (m *Manager) Remove(pluginID string) error {
	id := strings.TrimSpace(pluginID)
	if id == "" {
		return errors.New("plugin id is required")
	}
	_ = m.Stop(id)

	m.mu.Lock()
	targetDir := m.registry.Paths[id]
	pluginsDir := filepath.Clean(m.pluginsDir)
	next := m.registry
	next.DisabledIDs = slices.DeleteFunc(slices.Clone(m.registry.DisabledIDs), func(s string) bool { return strings.EqualFold(s, id) })
	next.EnabledIDs = slices.DeleteFunc(slices.Clone(m.registry.EnabledIDs), func(s string) bool { return strings.EqualFold(s, id) })
	next.Paths = make(map[string]string, len(m.registry.Paths))
	for k, v := range m.registry.Paths {
		if !strings.EqualFold(k, id) {
			next.Paths[k] = v
		}
	}
	err := m.saveLocked(next)
	m.mu.Unlock()
	if err != nil {
		return err
	}
	if targetDir == "" {
		targetDir = filepath.Join(pluginsDir, reSafePluginDirName.ReplaceAllString(id, "-"))
	}
	cleanTarget := filepath.Clean(targetDir)
	if strings.HasPrefix(cleanTarget, pluginsDir+string(filepath.Separator)) {
		_ = os.RemoveAll(cleanTarget)
	}
	return nil
}

// SetEnabled persists enable/disable state for pluginID in plugins-registry.json.
func (m *Manager) SetEnabled(pluginID string, enabled bool) error {
	id := strings.TrimSpace(pluginID)
	if id == "" {
		return errors.New("plugin id is required")
	}
	if !enabled {
		_ = m.Stop(id)
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	next := m.registry
	next.DisabledIDs = slices.DeleteFunc(slices.Clone(m.registry.DisabledIDs), func(s string) bool { return strings.EqualFold(s, id) })
	next.EnabledIDs = slices.DeleteFunc(slices.Clone(m.registry.EnabledIDs), func(s string) bool { return strings.EqualFold(s, id) })
	if enabled {
		next.EnabledIDs = append(next.EnabledIDs, id)
	} else {
		next.DisabledIDs = append(next.DisabledIDs, id)
	}
	next.Paths = make(map[string]string, len(m.registry.Paths))
	for k, v := range m.registry.Paths {
		next.Paths[k] = v
	}
	return m.saveLocked(next)
}

// IsEnabled reports whether pluginID is enabled according to plugins-registry.json.
func (m *Manager) IsEnabled(pluginID string) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return !slices.ContainsFunc(m.registry.DisabledIDs, func(s string) bool { return strings.EqualFold(s, pluginID) })
}

// Start launches an external-stdio plugin executable and tracks its lifecycle.
func (m *Manager) Start(plugin coreabi.DiscoveredPlugin) error {
	if plugin.ResolvedExecutablePath == nil || strings.TrimSpace(*plugin.ResolvedExecutablePath) == "" {
		return fmt.Errorf("plugin %s has no executablePath", plugin.ID)
	}
	exe := *plugin.ResolvedExecutablePath
	if st, err := os.Stat(exe); err != nil || st.IsDir() {
		return fmt.Errorf("plugin executable not found: %s", exe)
	}
	_ = m.Stop(plugin.ID)

	cmd := exec.Command(exe)
	cmd.Dir = plugin.PluginDir
	cmd.Env = sanitizedPluginEnv()
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Stderr = newCappedBuffer(MaxStderrBytes)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		_ = stdin.Close()
		return err
	}
	if err := cmd.Start(); err != nil {
		_ = stdin.Close()
		_ = stdout.Close()
		m.mu.Lock()
		m.lastErrors[plugin.ID] = err.Error()
		m.mu.Unlock()
		return err
	}
	mp := &managedProc{
		cmd:       cmd,
		stdin:     stdin,
		stdout:    stdout,
		startedAt: time.Now(),
		done:      make(chan struct{}),
	}
	m.mu.Lock()
	m.procs[plugin.ID] = mp
	delete(m.lastErrors, plugin.ID)
	m.mu.Unlock()
	go func(id string, proc *managedProc) {
		proc.exitErr = proc.cmd.Wait()
		_ = proc.stdin.Close()
		_ = proc.stdout.Close()
		close(proc.done)
		if proc.exitErr != nil {
			m.mu.Lock()
			if m.procs[id] == proc {
				m.lastErrors[id] = proc.exitErr.Error()
			}
			m.mu.Unlock()
		}
	}(plugin.ID, mp)
	return nil
}

// Stop terminates a running managed plugin process cleanly.
func (m *Manager) Stop(pluginID string) error {
	m.mu.Lock()
	mp := m.procs[pluginID]
	delete(m.procs, pluginID)
	m.mu.Unlock()
	if mp == nil {
		return nil
	}
	_ = mp.stdin.Close()
	if mp.cmd.Process != nil {
		killProcessGroup(mp.cmd, syscall.SIGTERM)
	}
	select {
	case <-mp.done:
	case <-time.After(1500 * time.Millisecond):
		if mp.cmd.Process != nil {
			killProcessGroup(mp.cmd, syscall.SIGKILL)
		}
		<-mp.done
	}
	return nil
}

// Restart stops and starts an external-stdio plugin.
func (m *Manager) Restart(plugin coreabi.DiscoveredPlugin) error {
	_ = m.Stop(plugin.ID)
	return m.Start(plugin)
}

// IsRunning reports whether pluginID currently has a live managed child process.
func (m *Manager) IsRunning(pluginID string) bool {
	m.mu.Lock()
	mp := m.procs[pluginID]
	m.mu.Unlock()
	if mp == nil {
		return false
	}
	select {
	case <-mp.done:
		return false
	default:
		return true
	}
}

// LastError returns the most recent runtime start/exit error for pluginID.
func (m *Manager) LastError(pluginID string) string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.lastErrors[pluginID]
}

// StopAll terminates all running managed plugins (called on app shutdown).
func (m *Manager) StopAll() {
	m.mu.Lock()
	ids := make([]string, 0, len(m.procs))
	for id := range m.procs {
		ids = append(ids, id)
	}
	m.mu.Unlock()
	for _, id := range ids {
		_ = m.Stop(id)
	}
}

func copyPluginDirSafe(srcDir, dstDir string) error {
	realRoot, err := filepath.EvalSymlinks(srcDir)
	if err != nil {
		return err
	}
	return filepath.WalkDir(srcDir, func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(srcDir, path)
		if err != nil {
			return err
		}
		if d.Type()&os.ModeSymlink != 0 {
			return fmt.Errorf("symlinks not allowed inside imported plugin (%s)", rel)
		}
		resolved, err := filepath.EvalSymlinks(path)
		if err != nil {
			return err
		}
		if resolved != realRoot && !strings.HasPrefix(resolved, realRoot+string(filepath.Separator)) {
			return fmt.Errorf("path escapes plugin directory (%s)", rel)
		}
		target := filepath.Join(dstDir, rel)
		if d.IsDir() {
			return os.MkdirAll(target, 0o755)
		}
		info, err := d.Info()
		if err != nil {
			return err
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		mode := info.Mode().Perm()
		if mode == 0 {
			mode = 0o644
		}
		return os.WriteFile(target, data, mode)
	})
}

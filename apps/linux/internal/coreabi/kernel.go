package coreabi

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"unsafe"

	"codeberg.org/puregotk/purego"
	"github.com/xiaolai/scena/apps/linux/generated"
)

const ExpectedABIVersion uint32 = generated.SpinaKernelABIVersion

// SpinaBuf matches the C ABI struct SpinaBuf { uint8_t *ptr; size_t len; size_t cap; }.
type SpinaBuf struct {
	Ptr uintptr
	Len uintptr
	Cap uintptr
}

// KernelError represents an error returned in a Rust core JSON envelope.
type KernelError struct {
	Code    string
	Message string
	Status  int32
}

func (e *KernelError) Error() string {
	if e.Status != 0 {
		return fmt.Sprintf("core[%s rc=%d]: %s", e.Code, e.Status, e.Message)
	}
	return fmt.Sprintf("core[%s]: %s", e.Code, e.Message)
}

type apiFuncs struct {
	abiVersion   func() uint32
	open         func(cfgPtr *byte, cfgLen uintptr, outHandle *uintptr, outBuf *SpinaBuf) int32
	dispatch     func(handle uintptr, cmdPtr *byte, cmdLen uintptr, outBuf *SpinaBuf) int32
	snapshot     func(handle uintptr, outBuf *SpinaBuf) int32
	pollEffects  func(handle uintptr, maxItems uint32, outBuf *SpinaBuf) int32
	close        func(handle uintptr)
	bufFreeParts func(ptr uintptr, len uintptr, cap uintptr)
	bufFreeSym   uintptr
}

// Kernel wraps the flat C ABI symbols exported by libscena_core.so via purego (CGO_ENABLED=0).
type Kernel struct {
	mu           sync.RWMutex
	libHandle    uintptr
	resolvedPath string
	fn           apiFuncs
	handle       uintptr
	abiVersion   uint32
	closed       bool
}

// ResolveLibraryPath searches executable-adjacent bundle paths and standard system directories
// for libscena_core.so. SCENA_CORE_SO and CWD parent walks are gated to dev builds and go test.
func ResolveLibraryPath() string {
	allowDev := devOverridesAllowed()
	if allowDev {
		if env := os.Getenv("SCENA_CORE_SO"); env != "" {
			if st, err := os.Stat(env); err == nil && !st.IsDir() {
				return env
			}
		}
	}

	candidates := make([]string, 0, 12)
	if exe, err := os.Executable(); err == nil {
		dir := filepath.Dir(exe)
		candidates = append(candidates,
			filepath.Join(dir, "libscena_core.so"),
			filepath.Join(dir, "..", "lib", "libscena_core.so"),
			filepath.Join(dir, "..", "lib", "scena", "libscena_core.so"),
		)
	}
	if allowDev {
		if wd, err := os.Getwd(); err == nil {
			cur := wd
			for i := 0; i < 6; i++ {
				candidates = append(candidates,
					filepath.Join(cur, "core", "target", "release", "libscena_core.so"),
					filepath.Join(cur, "core", "target", "debug", "libscena_core.so"),
					filepath.Join(cur, "apps", "linux", "build", "libscena_core.so"),
				)
				parent := filepath.Dir(cur)
				if parent == cur {
					break
				}
				cur = parent
			}
		}
	}
	candidates = append(candidates,
		"/usr/local/lib/libscena_core.so",
		"/usr/lib/libscena_core.so",
	)
	for _, c := range candidates {
		if st, err := os.Stat(c); err == nil && !st.IsDir() {
			return c
		}
	}
	return ""
}

var (
	sharedMu     sync.Mutex
	sharedKernel *Kernel
	sharedTried  bool
)

// SetShared registers an already-opened process-wide Rust kernel handle.
func SetShared(k *Kernel) {
	sharedMu.Lock()
	defer sharedMu.Unlock()
	sharedKernel = k
	sharedTried = k != nil
}

// Shared returns the lazily initialized process-wide Rust kernel handle (or nil if unavailable).
func Shared() *Kernel {
	sharedMu.Lock()
	defer sharedMu.Unlock()
	if sharedKernel != nil {
		return sharedKernel
	}
	if sharedTried {
		return nil
	}
	sharedTried = true
	if k, err := Open("", `{"platform":"linux"}`); err == nil {
		sharedKernel = k
	}
	return sharedKernel
}

// Open loads libscena_core.so and opens a Rust SpinaKernelHandle.
func Open(libPath string, configJSON string) (*Kernel, error) {
	if libPath == "" {
		libPath = ResolveLibraryPath()
	}
	if libPath == "" {
		return nil, errors.New("libscena_core.so not found (set SCENA_CORE_SO or run scripts/build-linux.sh)")
	}

	lib, err := purego.Dlopen(libPath, purego.RTLD_NOW|purego.RTLD_LOCAL)
	if err != nil {
		return nil, fmt.Errorf("dlopen %s: %w", libPath, err)
	}

	k := &Kernel{
		libHandle:    lib,
		resolvedPath: libPath,
	}

	// Verify every symbol exists via Dlsym before RegisterLibFunc so missing symbols fail cleanly instead of panicking.
	requiredSyms := generated.SpinaKernelSymbols
	syms := make(map[string]uintptr, len(requiredSyms))
	for _, name := range requiredSyms {
		sym, dErr := purego.Dlsym(lib, name)
		if dErr != nil || sym == 0 {
			return nil, fmt.Errorf("missing required symbol %s in %s: %w", name, libPath, dErr)
		}
		syms[name] = sym
	}
	purego.RegisterFunc(&k.fn.abiVersion, syms["spina_kernel_abi_version"])
	purego.RegisterFunc(&k.fn.open, syms["spina_kernel_open"])
	purego.RegisterFunc(&k.fn.dispatch, syms["spina_kernel_dispatch"])
	purego.RegisterFunc(&k.fn.snapshot, syms["spina_kernel_snapshot"])
	purego.RegisterFunc(&k.fn.pollEffects, syms["spina_kernel_poll_effects"])
	purego.RegisterFunc(&k.fn.close, syms["spina_kernel_close"])
	k.fn.bufFreeSym = syms["spina_buf_free"]
	if partsSym, pErr := purego.Dlsym(lib, "spina_buf_free_parts"); pErr == nil && partsSym != 0 {
		purego.RegisterFunc(&k.fn.bufFreeParts, partsSym)
	}

	abi := k.fn.abiVersion()
	if !generated.VerifyABIVersion(abi) {
		return nil, fmt.Errorf("ABI mismatch: expected %d, got %d", ExpectedABIVersion, abi)
	}
	k.abiVersion = abi

	cfgBytes := []byte(configJSON)
	var cfgPtr *byte
	if len(cfgBytes) > 0 {
		cfgPtr = &cfgBytes[0]
	}

	var handle uintptr
	var outBuf SpinaBuf
	rc := k.fn.open(cfgPtr, uintptr(len(cfgBytes)), &handle, &outBuf)
	runtime.KeepAlive(cfgBytes)
	raw := k.copyAndFree(outBuf)
	if rc != 0 || handle == 0 {
		if handle != 0 {
			k.fn.close(handle)
		}
		return nil, parseEnvelopeError(raw, rc, "spina_kernel_open")
	}
	k.handle = handle
	return k, nil
}

func (k *Kernel) copyAndFree(buf SpinaBuf) []byte {
	if buf.Ptr == 0 {
		return nil
	}
	defer func() {
		if k.fn.bufFreeParts != nil {
			k.fn.bufFreeParts(buf.Ptr, buf.Len, buf.Cap)
			return
		}
		freeSpinaBuf(k.fn.bufFreeSym, buf)
	}()
	if buf.Len == 0 {
		return nil
	}
	// nolint:unsafeptr // C ABI buffer allocated by Rust and copied immediately before spina_buf_free_parts.
	src := unsafe.Slice((*byte)(unsafe.Pointer(buf.Ptr)), int(buf.Len))
	out := make([]byte, len(src))
	copy(out, src)
	return out
}

// HasBufFreeParts reports whether the flat-scalar spina_buf_free_parts ABI symbol was resolved.
func (k *Kernel) HasBufFreeParts() bool {
	return k != nil && k.fn.bufFreeParts != nil
}

func (k *Kernel) ABIVersion() uint32 {
	return k.abiVersion
}

func (k *Kernel) ResolvedPath() string {
	return k.resolvedPath
}

// Snapshot invokes spina_kernel_snapshot.
func (k *Kernel) Snapshot() (KernelSnapshot, error) {
	k.mu.RLock()
	defer k.mu.RUnlock()
	if k.closed || k.handle == 0 {
		return KernelSnapshot{}, errors.New("kernel closed")
	}
	var outBuf SpinaBuf
	rc := k.fn.snapshot(k.handle, &outBuf)
	raw := k.copyAndFree(outBuf)
	if rc != 0 {
		return KernelSnapshot{}, parseEnvelopeError(raw, rc, "spina_kernel_snapshot")
	}
	var snap KernelSnapshot
	if err := decodeEnvelopeData(raw, &snap); err != nil {
		return KernelSnapshot{}, err
	}
	return snap, nil
}

// PollEffects invokes spina_kernel_poll_effects.
func (k *Kernel) PollEffects(maxItems uint32) ([]json.RawMessage, error) {
	k.mu.RLock()
	defer k.mu.RUnlock()
	if k.closed || k.handle == 0 {
		return nil, errors.New("kernel closed")
	}
	var outBuf SpinaBuf
	rc := k.fn.pollEffects(k.handle, maxItems, &outBuf)
	raw := k.copyAndFree(outBuf)
	if rc != 0 {
		return nil, parseEnvelopeError(raw, rc, "spina_kernel_poll_effects")
	}
	var resp struct {
		Effects []json.RawMessage `json:"effects"`
	}
	if err := decodeEnvelopeData(raw, &resp); err != nil {
		return nil, err
	}
	return resp.Effects, nil
}

// Dispatch invokes spina_kernel_dispatch and unmarshals the envelope's data payload into out (if non-nil).
func (k *Kernel) Dispatch(op string, payload any, out any) error {
	if payload == nil {
		payload = map[string]any{}
	}
	cmd, err := json.Marshal(struct {
		Op      string `json:"op"`
		Payload any    `json:"payload"`
	}{
		Op:      op,
		Payload: payload,
	})
	if err != nil {
		return err
	}

	k.mu.RLock()
	defer k.mu.RUnlock()
	if k.closed || k.handle == 0 {
		return errors.New("kernel closed")
	}

	var cmdPtr *byte
	if len(cmd) > 0 {
		cmdPtr = &cmd[0]
	}
	var outBuf SpinaBuf
	rc := k.fn.dispatch(k.handle, cmdPtr, uintptr(len(cmd)), &outBuf)
	runtime.KeepAlive(cmd)
	raw := k.copyAndFree(outBuf)
	if rc != 0 {
		return parseEnvelopeError(raw, rc, op)
	}
	if out == nil {
		var ignore json.RawMessage
		return decodeEnvelopeData(raw, &ignore)
	}
	return decodeEnvelopeData(raw, out)
}

// Close releases the Rust handle via spina_kernel_close.
func (k *Kernel) Close() {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.closed {
		return
	}
	k.closed = true
	if k.handle != 0 {
		k.fn.close(k.handle)
		k.handle = 0
	}
}

func decodeEnvelopeData(raw []byte, out any) error {
	var env struct {
		OK      bool            `json:"ok"`
		Code    string          `json:"code"`
		Message string          `json:"message"`
		Data    json.RawMessage `json:"data"`
	}
	if err := json.Unmarshal(raw, &env); err != nil {
		return fmt.Errorf("invalid kernel JSON envelope: %w", err)
	}
	if !env.OK {
		return &KernelError{Code: env.Code, Message: env.Message}
	}
	if out == nil || len(env.Data) == 0 {
		return nil
	}
	return json.Unmarshal(env.Data, out)
}

func parseEnvelopeError(raw []byte, rc int32, op string) error {
	var env struct {
		Code    string `json:"code"`
		Message string `json:"message"`
	}
	if err := json.Unmarshal(raw, &env); err == nil && env.Code != "" {
		return &KernelError{Code: env.Code, Message: fmt.Sprintf("%s: %s", op, env.Message), Status: rc}
	}
	return &KernelError{Code: "kernelError", Message: fmt.Sprintf("%s failed: %s", op, string(raw)), Status: rc}
}

// Typed domain wrappers.

func (k *Kernel) ValidateManifestJSON(manifestJSON []byte) (WebChannelDescriptor, error) {
	var payload json.RawMessage = manifestJSON
	var resp struct {
		Descriptor WebChannelDescriptor `json:"descriptor"`
	}
	if err := k.Dispatch("webchannel.validate_manifest", payload, &resp); err != nil {
		return WebChannelDescriptor{}, err
	}
	return resp.Descriptor, nil
}

func (k *Kernel) ValidateDescriptor(desc WebChannelDescriptor) (WebChannelDescriptor, error) {
	var resp struct {
		Descriptor WebChannelDescriptor `json:"descriptor"`
	}
	if err := k.Dispatch("webchannel.validate_manifest", desc, &resp); err != nil {
		return WebChannelDescriptor{}, err
	}
	return resp.Descriptor, nil
}

func (k *Kernel) DeterministicUUID(channelID string) (string, error) {
	var resp struct {
		UUID string `json:"uuid"`
	}
	if err := k.Dispatch("webchannel.deterministic_uuid", map[string]string{"channelID": channelID}, &resp); err != nil {
		return "", err
	}
	return resp.UUID, nil
}

func (k *Kernel) DecideNavigation(url string, desc WebChannelDescriptor, activeRegionID string, extraHosts []string) (NavigationDecisionResult, error) {
	if extraHosts == nil {
		extraHosts = []string{}
	}
	var regionPtr *string
	if activeRegionID != "" {
		regionPtr = &activeRegionID
	}
	var resp NavigationDecisionResult
	err := k.Dispatch("webchannel.decide_navigation", map[string]any{
		"url":                  url,
		"descriptor":           desc,
		"activeRegionID":       regionPtr,
		"isMainFrame":          true,
		"allowCommonAuthHosts": true,
		"extraAllowedHosts":    extraHosts,
	}, &resp)
	return resp, err
}

func (k *Kernel) ParseWatchURL(url, pageTitle, ogImageURL string, desc WebChannelDescriptor, subtitle, strategy string) (*ParsedWatchItem, error) {
	var resp struct {
		Item *ParsedWatchItem `json:"item"`
	}
	var ogPtr, subPtr, stratPtr *string
	if ogImageURL != "" {
		ogPtr = &ogImageURL
	}
	if subtitle != "" {
		subPtr = &subtitle
	}
	if strategy != "" {
		stratPtr = &strategy
	}
	err := k.Dispatch("webchannel.parse_watch_url", map[string]any{
		"url":             url,
		"pageTitle":       pageTitle,
		"ogImageURL":      ogPtr,
		"descriptor":      desc,
		"subtitle":        subPtr,
		"artworkStrategy": stratPtr,
	}, &resp)
	return resp.Item, err
}

func (k *Kernel) ResolveCover(desc *WebChannelDescriptor, url, policy, selectedRegionID string) (ResolvedCoverResult, error) {
	if policy == "" {
		policy = "none"
	}
	var regionPtr *string
	if selectedRegionID != "" {
		regionPtr = &selectedRegionID
	}
	var resp ResolvedCoverResult
	err := k.Dispatch("webchannel.resolve_cover", map[string]any{
		"descriptor":       desc,
		"url":              url,
		"policy":           policy,
		"selectedRegionID": regionPtr,
		"templates":        []WebChannelCoverURLTemplate{},
	}, &resp)
	return resp, err
}

func (k *Kernel) ParseSubtitle(text, format string) ([]SubtitleCue, error) {
	return k.ParseSubtitleBytes([]byte(text), format)
}

func (k *Kernel) ParseSubtitleBytes(raw []byte, format string) ([]SubtitleCue, error) {
	var resp struct {
		Cues []SubtitleCue `json:"cues"`
	}
	err := k.Dispatch("subtitle.parse", map[string]string{
		"dataBase64": base64.StdEncoding.EncodeToString(raw),
		"format":     format,
	}, &resp)
	return resp.Cues, err
}

func (k *Kernel) ParseMediaFilename(path string) (ParsedMediaFilename, error) {
	var resp ParsedMediaFilename
	err := k.Dispatch("media.parse_filename", map[string]any{
		"path": path,
	}, &resp)
	return resp, err
}

func (k *Kernel) ParseNFO(xml string) (NFOMetadata, error) {
	return k.ParseNFOBytes([]byte(xml))
}

func (k *Kernel) ParseNFOBytes(raw []byte) (NFOMetadata, error) {
	var resp NFOMetadata
	err := k.Dispatch("media.parse_nfo", map[string]string{
		"dataBase64": base64.StdEncoding.EncodeToString(raw),
	}, &resp)
	return resp, err
}

func (k *Kernel) ParsePodcastFeed(xml, feedURL string, allowLocal bool) (PodcastShow, error) {
	return k.ParsePodcastFeedBytes([]byte(xml), feedURL, allowLocal)
}

func (k *Kernel) ParsePodcastFeedBytes(raw []byte, feedURL string, allowLocal bool) (PodcastShow, error) {
	var resp PodcastShow
	err := k.Dispatch("podcast.parse_feed", map[string]any{
		"dataBase64":         base64.StdEncoding.EncodeToString(raw),
		"feedURL":            feedURL,
		"allowLocalFileURLs": allowLocal,
	}, &resp)
	return resp, err
}

func (k *Kernel) ParseOPML(xml string) ([]OPMLSubscription, error) {
	return k.ParseOPMLBytes([]byte(xml))
}

func (k *Kernel) ParseOPMLBytes(raw []byte) ([]OPMLSubscription, error) {
	var resp struct {
		Subscriptions []OPMLSubscription `json:"subscriptions"`
	}
	err := k.Dispatch("podcast.parse_opml", map[string]string{
		"dataBase64": base64.StdEncoding.EncodeToString(raw),
	}, &resp)
	return resp.Subscriptions, err
}

// MaxXiaoyuzhouHTMLBytes matches Rust core's 1 MB HTML payload cap for Xiaoyuzhou episode parsing.
const MaxXiaoyuzhouHTMLBytes = 1_048_576

// ParseXiaoyuzhouHTML delegates Xiaoyuzhou episode metadata extraction to Rust op podcast.parse_xiaoyuzhou_html.
func (k *Kernel) ParseXiaoyuzhouHTML(html string) (XiaoyuzhouMeta, error) {
	if len(html) > MaxXiaoyuzhouHTMLBytes {
		return XiaoyuzhouMeta{}, fmt.Errorf("Xiaoyuzhou page exceeds %d byte limit (%d bytes)", MaxXiaoyuzhouHTMLBytes, len(html))
	}
	var resp XiaoyuzhouMeta
	err := k.Dispatch("podcast.parse_xiaoyuzhou_html", map[string]any{
		"html": html,
	}, &resp)
	return resp, err
}

func (k *Kernel) LoadWatchHistory(filePath string, maxEntries int) (WatchHistoryLoadResult, error) {
	if maxEntries <= 0 {
		maxEntries = 200
	}
	var resp WatchHistoryLoadResult
	err := k.Dispatch("watch_history.load", map[string]any{
		"filePath":   filePath,
		"maxEntries": maxEntries,
	}, &resp)
	return resp, err
}

func (k *Kernel) SaveWatchHistoryAtomic(filePath string, doc WatchHistoryDocument) error {
	var resp struct {
		Saved bool `json:"saved"`
	}
	return k.Dispatch("watch_history.save_atomic", map[string]any{
		"filePath": filePath,
		"document": doc,
	}, &resp)
}

func (k *Kernel) CanonicalEntryID(kind, path, url, pluginID, contentID string) (string, error) {
	var resp CanonicalEntryIDResult
	err := k.Dispatch("watch_history.canonical_entry_id", map[string]any{
		"kind":      kind,
		"path":      emptyToNil(path),
		"url":       emptyToNil(url),
		"pluginId":  emptyToNil(pluginID),
		"contentId": emptyToNil(contentID),
	}, &resp)
	return resp.EntryID, err
}

func (k *Kernel) IsPathHidden(path string, hiddenFolders []string) (IsPathHiddenResult, error) {
	if hiddenFolders == nil {
		hiddenFolders = []string{}
	}
	var resp IsPathHiddenResult
	err := k.Dispatch("watch_history.is_path_hidden", map[string]any{
		"path":          path,
		"hiddenFolders": hiddenFolders,
	}, &resp)
	return resp, err
}

func (k *Kernel) GetIMDbStatus(dbPath string) (IMDbStatusResult, error) {
	var resp IMDbStatusResult
	err := k.Dispatch("ratings_imdb.status", map[string]string{"dbPath": dbPath}, &resp)
	return resp, err
}

func (k *Kernel) LookupIMDbRating(dbPath, tconst string) (IMDbLookupResult, error) {
	var resp IMDbLookupResult
	err := k.Dispatch("ratings_imdb.lookup", map[string]string{
		"dbPath": dbPath,
		"tconst": tconst,
	}, &resp)
	return resp, err
}

func (k *Kernel) ImportIMDbGzip(gzPath, outputPath string, minRows int) (IMDbImportResult, error) {
	payload := map[string]any{
		"gzPath":     gzPath,
		"outputPath": outputPath,
	}
	if minRows > 0 {
		payload["minRows"] = minRows
	}
	var resp IMDbImportResult
	err := k.Dispatch("ratings_imdb.import_gzip", payload, &resp)
	return resp, err
}

func (k *Kernel) UpdateIMDbLastChecked(dbPath, timestamp string) (string, error) {
	payload := map[string]any{
		"dbPath":    dbPath,
		"timestamp": emptyToNil(timestamp),
	}
	var resp struct {
		Updated       bool   `json:"updated"`
		LastCheckedAt string `json:"lastCheckedAt"`
	}
	err := k.Dispatch("ratings_imdb.update_last_checked", payload, &resp)
	return resp.LastCheckedAt, err
}

func (k *Kernel) CloseIMDb(dbPath string) error {
	return k.Dispatch("ratings_imdb.close", map[string]any{"dbPath": dbPath}, nil)
}

// Watch history provenance & cover merge ops.

func (k *Kernel) ProvenanceRank(provenance, artworkPathOrURL string, isIncoming bool) (int, error) {
	var resp struct {
		Rank int `json:"rank"`
	}
	err := k.Dispatch("watch_history.provenance_rank", map[string]any{
		"provenance":       emptyToNil(provenance),
		"artworkPathOrURL": emptyToNil(artworkPathOrURL),
		"isIncoming":       isIncoming,
	}, &resp)
	return resp.Rank, err
}

func (k *Kernel) MergeCover(existingArt, existingProv, existingAsp, incomingArt, incomingProv, incomingAsp string) (MergeCoverResult, error) {
	var resp MergeCoverResult
	err := k.Dispatch("watch_history.merge_cover", map[string]any{
		"existingArtwork":    emptyToNil(existingArt),
		"existingProvenance": emptyToNil(existingProv),
		"existingAspect":     emptyToNil(existingAsp),
		"incomingArtwork":    emptyToNil(incomingArt),
		"incomingProvenance": emptyToNil(incomingProv),
		"incomingAspect":     emptyToNil(incomingAsp),
	}, &resp)
	return resp, err
}

// Shared channels-state.json ops (5 ops).

func (k *Kernel) LoadChannelsState(filePath, legacyPath string, knownIDs []string, autoMigrate bool) (ChannelsStateLoadResult, error) {
	var resp ChannelsStateLoadResult
	err := k.Dispatch("channels_state.load", map[string]any{
		"filePath":               filePath,
		"legacyPluginsStatePath": emptyToNil(legacyPath),
		"knownChannelIds":        knownIDs,
		"autoMigrate":            autoMigrate,
	}, &resp)
	return resp, err
}

func (k *Kernel) SaveChannelsStateAtomic(filePath string, state ChannelsState, allowReplaceCorrupt bool) error {
	var resp struct {
		Saved bool `json:"saved"`
	}
	return k.Dispatch("channels_state.save_atomic", map[string]any{
		"filePath":            filePath,
		"state":               state,
		"allowReplaceCorrupt": allowReplaceCorrupt,
	}, &resp)
}

func (k *Kernel) MergeChannelsStateDelta(state ChannelsState, delta ChannelsStateDelta) (ChannelsState, bool, error) {
	var resp struct {
		State   ChannelsState `json:"state"`
		Changed bool          `json:"changed"`
	}
	err := k.Dispatch("channels_state.merge_delta", map[string]any{
		"state": state,
		"delta": delta,
	}, &resp)
	return resp.State, resp.Changed, err
}

func (k *Kernel) ValidateChannelDescriptorForState(desc WebChannelDescriptor, existingIDs, existingStoreIDs, reservedPluginIDs []string) (WebChannelDescriptor, error) {
	if existingIDs == nil {
		existingIDs = []string{}
	}
	if existingStoreIDs == nil {
		existingStoreIDs = []string{}
	}
	if reservedPluginIDs == nil {
		reservedPluginIDs = []string{}
	}
	var resp struct {
		Valid      bool                 `json:"valid"`
		Descriptor WebChannelDescriptor `json:"descriptor"`
	}
	err := k.Dispatch("channels_state.validate_descriptor", map[string]any{
		"descriptor":        desc,
		"existingIds":       existingIDs,
		"existingStoreIds":  existingStoreIDs,
		"reservedPluginIds": reservedPluginIDs,
	}, &resp)
	return resp.Descriptor, err
}

func (k *Kernel) EffectiveChannelEnabled(state ChannelsState, channelID string, isSecretRevealed bool, knownIDs []string) (EffectiveChannelResult, error) {
	var resp EffectiveChannelResult
	err := k.Dispatch("channels_state.effective_enabled", map[string]any{
		"state":            state,
		"channelId":        channelID,
		"isSecretRevealed": isSecretRevealed,
		"knownChannelIds":  knownIDs,
	}, &resp)
	return resp, err
}

// Ratings cache SQLite ops (ratings_cache.*).

func (k *Kernel) OpenRatingsCache(dbPath string) (RatingsCacheOpenResult, error) {
	var resp RatingsCacheOpenResult
	err := k.Dispatch("ratings_cache.open", map[string]any{"dbPath": dbPath}, &resp)
	return resp, err
}

func (k *Kernel) CloseRatingsCache(handleID string) error {
	return k.Dispatch("ratings_cache.close", map[string]any{"handleId": handleID}, nil)
}

func (k *Kernel) GetRatingsIDMap(handleID, normKey string) (*RatingsIDMapEntry, error) {
	var resp struct {
		Entry *RatingsIDMapEntry `json:"entry"`
	}
	err := k.Dispatch("ratings_cache.get_id_map", map[string]any{
		"handleId": handleID,
		"normKey":  normKey,
	}, &resp)
	return resp.Entry, err
}

func (k *Kernel) PutRatingsIDMap(handleID string, entry RatingsIDMapEntry) error {
	return k.Dispatch("ratings_cache.put_id_map", map[string]any{
		"handleId":       handleID,
		"normKey":        entry.NormKey,
		"imdbId":         entry.IMDbID,
		"tmdbId":         entry.TMDBID,
		"source":         entry.Source,
		"confidence":     entry.Confidence,
		"fetchedAtEpoch": entry.FetchedAtEpoch,
		"expiresAtEpoch": entry.ExpiresAtEpoch,
		"posterUrl":      entry.PosterURL,
	}, nil)
}

func (k *Kernel) GetRatingsTMDB(handleID, cacheKey string) (*string, error) {
	var resp struct {
		PayloadJSON *string `json:"payloadJson"`
	}
	err := k.Dispatch("ratings_cache.get_tmdb", map[string]any{
		"handleId": handleID,
		"cacheKey": cacheKey,
	}, &resp)
	return resp.PayloadJSON, err
}

func (k *Kernel) PutRatingsTMDB(handleID, cacheKey, payloadJSON string, fetchedAt, expiresAt int64) error {
	return k.Dispatch("ratings_cache.put_tmdb", map[string]any{
		"handleId":       handleID,
		"cacheKey":       cacheKey,
		"payloadJson":    payloadJSON,
		"fetchedAtEpoch": fetchedAt,
		"expiresAtEpoch": expiresAt,
	}, nil)
}

func (k *Kernel) GetRatingsDouban(handleID, normKey string) (*RatingsDoubanEntry, error) {
	var resp struct {
		Entry *RatingsDoubanEntry `json:"entry"`
	}
	err := k.Dispatch("ratings_cache.get_douban", map[string]any{
		"handleId": handleID,
		"normKey":  normKey,
	}, &resp)
	return resp.Entry, err
}

func (k *Kernel) PutRatingsDouban(handleID string, entry RatingsDoubanEntry) error {
	return k.Dispatch("ratings_cache.put_douban", map[string]any{
		"handleId":       handleID,
		"normKey":        entry.NormKey,
		"doubanId":       entry.DoubanID,
		"title":          entry.Title,
		"rating":         entry.Rating,
		"votes":          entry.Votes,
		"source":         entry.Source,
		"status":         entry.Status,
		"fetchedAtEpoch": entry.FetchedAtEpoch,
		"expiresAtEpoch": entry.ExpiresAtEpoch,
	}, nil)
}

func (k *Kernel) GetRatingsPin(handleID, subjectKey string) (*RatingsPin, error) {
	var resp struct {
		Pin *RatingsPin `json:"pin"`
	}
	err := k.Dispatch("ratings_cache.get_pin", map[string]any{
		"handleId":   handleID,
		"subjectKey": subjectKey,
	}, &resp)
	return resp.Pin, err
}

func (k *Kernel) PutRatingsPin(handleID string, pin RatingsPin) error {
	return k.Dispatch("ratings_cache.put_pin", map[string]any{
		"handleId":      handleID,
		"subjectKey":    pin.SubjectKey,
		"imdbId":        pin.IMDbID,
		"tmdbId":        pin.TMDBID,
		"tmdbType":      pin.TMDBType,
		"doubanId":      pin.DoubanID,
		"doubanScore":   pin.DoubanScore,
		"doubanVotes":   pin.DoubanVotes,
		"lockedAtEpoch": pin.LockedAtEpoch,
	}, nil)
}

func (k *Kernel) DeleteRatingsPin(handleID, subjectKey string) error {
	return k.Dispatch("ratings_cache.delete_pin", map[string]any{
		"handleId":   handleID,
		"subjectKey": subjectKey,
	}, nil)
}

func (k *Kernel) ListRatingsPins(handleID string) ([]RatingsPin, error) {
	var resp struct {
		Pins []RatingsPin `json:"pins"`
	}
	err := k.Dispatch("ratings_cache.list_pins", map[string]any{"handleId": handleID}, &resp)
	return resp.Pins, err
}

func (k *Kernel) ClearExpiredRatingsCache(handleID string) (RatingsClearExpiredResult, error) {
	var resp RatingsClearExpiredResult
	err := k.Dispatch("ratings_cache.clear_expired", map[string]any{"handleId": handleID}, &resp)
	return resp, err
}

func (k *Kernel) ClearRatingsCachePreservingPins(handleID string) error {
	return k.Dispatch("ratings_cache.clear_caches_preserving_pins", map[string]any{"handleId": handleID}, nil)
}

func (k *Kernel) BackupCorruptRatingsCache(dbPath, backupBase string) ([]string, error) {
	var resp struct {
		CopiedPaths []string `json:"copiedPaths"`
	}
	err := k.Dispatch("ratings_cache.backup_corrupt_files", map[string]any{
		"dbPath":     dbPath,
		"backupBase": backupBase,
	}, &resp)
	return resp.CopiedPaths, err
}

func emptyToNil(s string) *string {
	if s == "" {
		return nil
	}
	return &s
}

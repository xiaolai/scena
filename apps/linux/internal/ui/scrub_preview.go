package ui

import (
	"container/list"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sync"
	"time"

	"codeberg.org/puregotk/puregotk/v4/gdk"
	"codeberg.org/puregotk/puregotk/v4/gtk"
	"github.com/xiaolai/scena/apps/linux/internal/mpv"
)

const (
	scrubThumbMaxEntries = 48
	scrubBucketSeconds   = 2
	scrubThrottleMin     = 120 * time.Millisecond
	scrubExtractTimeout  = 3 * time.Second
)

type scrubCacheKey struct {
	mediaPath string
	bucketSec int
}

type scrubCacheEntry struct {
	key      scrubCacheKey
	filePath string
}

// scrubThumbCache maintains a bounded LRU disk cache of extracted JPEG keyframe thumbnails.
type scrubThumbCache struct {
	mu      sync.Mutex
	dir     string
	maxSize int
	ll      *list.List
	entries map[scrubCacheKey]*list.Element
}

func newScrubThumbCache(dir string, maxSize int) *scrubThumbCache {
	if maxSize <= 0 {
		maxSize = scrubThumbMaxEntries
	}
	return &scrubThumbCache{
		dir:     dir,
		maxSize: maxSize,
		ll:      list.New(),
		entries: map[scrubCacheKey]*list.Element{},
	}
}

func quantizeScrubBucket(sec float64) int {
	if sec < 0 {
		sec = 0
	}
	return (int(sec) / scrubBucketSeconds) * scrubBucketSeconds
}

func (c *scrubThumbCache) Get(mediaPath string, bucketSec int) (string, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	key := scrubCacheKey{mediaPath: mediaPath, bucketSec: bucketSec}
	elem, ok := c.entries[key]
	if !ok {
		return "", false
	}
	ent := elem.Value.(*scrubCacheEntry)
	if st, err := os.Stat(ent.filePath); err != nil || st.Size() == 0 {
		c.ll.Remove(elem)
		delete(c.entries, key)
		return "", false
	}
	c.ll.MoveToFront(elem)
	return ent.filePath, true
}

func (c *scrubThumbCache) Put(mediaPath string, bucketSec int, filePath string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	key := scrubCacheKey{mediaPath: mediaPath, bucketSec: bucketSec}
	if elem, ok := c.entries[key]; ok {
		ent := elem.Value.(*scrubCacheEntry)
		if ent.filePath != filePath {
			_ = os.Remove(ent.filePath)
		}
		ent.filePath = filePath
		c.ll.MoveToFront(elem)
		return
	}
	ent := &scrubCacheEntry{key: key, filePath: filePath}
	c.entries[key] = c.ll.PushFront(ent)
	for c.ll.Len() > c.maxSize {
		back := c.ll.Back()
		if back == nil {
			break
		}
		old := back.Value.(*scrubCacheEntry)
		c.ll.Remove(back)
		delete(c.entries, old.key)
		_ = os.Remove(old.filePath)
	}
}

func (c *scrubThumbCache) FilePathFor(mediaPath string, bucketSec int) string {
	sum := sha256.Sum256([]byte(fmt.Sprintf("%s|%d", mediaPath, bucketSec)))
	return filepath.Join(c.dir, hex.EncodeToString(sum[:12])+".jpg")
}

func (c *scrubThumbCache) Len() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.ll.Len()
}

func (c *scrubThumbCache) Close() {
	c.mu.Lock()
	dir := c.dir
	c.ll.Init()
	c.entries = map[scrubCacheKey]*list.Element{}
	c.mu.Unlock()
	if dir != "" {
		_ = os.RemoveAll(dir)
	}
}

func shouldExtractScrubThumb(uriOrPath, ffmpegBin string) (localPath string, ok bool) {
	if ffmpegBin == "" || uriOrPath == "" || isAudioOnlyURI(uriOrPath) || mpv.IsRemoteHTTPURI(uriOrPath) {
		return "", false
	}
	local, isLocal := canonicalLocalPath(uriOrPath)
	if !isLocal || local == "" {
		return "", false
	}
	return local, true
}

func scrubFFmpegArgs(localPath string, sec float64, outPath string) []string {
	return []string{
		"-nostdin",
		"-loglevel", "error",
		"-protocol_whitelist", "file",
		"-ss", fmt.Sprintf("%.2f", sec),
		"-i", localPath,
		"-frames:v", "1",
		"-vf", "scale=160:-1",
		"-q:v", "5",
		"-y", outPath,
	}
}

func extractScrubFrameFFmpeg(ctx context.Context, ffmpegBin, localPath string, sec float64, outPath string) error {
	runCtx, cancel := context.WithTimeout(ctx, scrubExtractTimeout)
	defer cancel()
	cmd := exec.CommandContext(runCtx, ffmpegBin, scrubFFmpegArgs(localPath, sec, outPath)...)
	if err := cmd.Run(); err != nil {
		_ = os.Remove(outPath)
		return err
	}
	st, err := os.Stat(outPath)
	if err != nil || st.Size() == 0 {
		_ = os.Remove(outPath)
		return os.ErrNotExist
	}
	return nil
}

// ScrubPreview manages a throttled hover popover over Cinema's seek bar with optional ffmpeg keyframe thumbnails.
type ScrubPreview struct {
	cinema       *CinemaView
	popover      *gtk.Popover
	pic          *gtk.Picture
	timeLbl      *gtk.Label
	cache        *scrubThumbCache
	ffmpegBin    string
	mu           sync.Mutex
	activeCancel context.CancelFunc
	lastHoverAt  time.Time
	activeSeq    uint64
	activeKey    scrubCacheKey

	onMotion func(gtk.EventControllerMotion, float64, float64)
	onLeave  func(gtk.EventControllerMotion)
}

func NewScrubPreview(cinema *CinemaView, seek *gtk.Scale) *ScrubPreview {
	dir, _ := os.MkdirTemp("", "scena-scrub-*")
	ffmpegBin, _ := exec.LookPath("ffmpeg")
	sp := &ScrubPreview{
		cinema:    cinema,
		cache:     newScrubThumbCache(dir, scrubThumbMaxEntries),
		ffmpegBin: ffmpegBin,
	}

	pop := gtk.NewPopover()
	pop.SetAutohide(false)
	pop.SetCanTarget(false)
	pop.SetHasArrow(true)
	pop.SetPosition(gtk.PosTopValue)
	pop.SetParent(&seek.Widget)
	pop.AddCssClass("scena-hud-glass")

	box := gtk.NewBox(gtk.OrientationVerticalValue, SpaceXS)
	box.SetMarginTop(SpaceXS)
	box.SetMarginBottom(SpaceXS)
	box.SetMarginStart(SpaceXS)
	box.SetMarginEnd(SpaceXS)

	pic := gtk.NewPicture()
	pic.SetCanShrink(true)
	pic.SetContentFit(gtk.ContentFitContainValue)
	pic.SetSizeRequest(SpinaSpacePx("scrubPreviewWidth", 160), SpinaSpacePx("scrubPreviewHeight", 90))
	pic.SetVisible(false)
	sp.pic = pic

	lbl := gtk.NewLabel("00:00")
	lbl.AddCssClass("caption")
	lbl.AddCssClass("numeric")
	lbl.SetHalign(gtk.AlignCenterValue)
	sp.timeLbl = lbl

	box.Append(&pic.Widget)
	box.Append(&lbl.Widget)
	pop.SetChild(&box.Widget)
	sp.popover = pop

	motion := gtk.NewEventControllerMotion()
	sp.onMotion = func(_ gtk.EventControllerMotion, x, _ float64) {
		sp.handleHover(seek, x)
	}
	sp.onLeave = func(_ gtk.EventControllerMotion) {
		sp.Hide()
	}
	motion.ConnectMotion(&sp.onMotion)
	motion.ConnectLeave(&sp.onLeave)
	seek.AddController(&motion.EventController)
	return sp
}

func (sp *ScrubPreview) handleHover(seek *gtk.Scale, x float64) {
	if sp == nil || sp.cinema == nil || sp.cinema.player == nil || sp.cinema.activeURI == "" {
		return
	}
	w := float64(seek.GetWidth())
	if w <= 1 {
		return
	}
	snap := sp.cinema.player.Snapshot()
	if !snap.Loaded || snap.Duration <= 0 {
		sp.Hide()
		return
	}
	frac := x / w
	if frac < 0 {
		frac = 0
	} else if frac > 1 {
		frac = 1
	}
	sec := frac * snap.Duration
	sp.timeLbl.SetText(formatClock(sec))
	rect := gdk.Rectangle{X: int32(x), Y: 0, Width: 1, Height: 1}
	sp.popover.SetPointingTo(&rect)
	if !sp.popover.GetVisible() {
		sp.popover.Popup()
	}

	localPath, canThumb := shouldExtractScrubThumb(sp.cinema.activeURI, sp.ffmpegBin)
	if !canThumb {
		sp.pic.SetVisible(false)
		return
	}
	bucket := quantizeScrubBucket(sec)
	if cached, ok := sp.cache.Get(localPath, bucket); ok {
		sp.applyThumb(cached)
		return
	}

	now := time.Now()
	sp.mu.Lock()
	key := scrubCacheKey{mediaPath: localPath, bucketSec: bucket}
	if key == sp.activeKey {
		sp.mu.Unlock()
		return
	}
	if now.Sub(sp.lastHoverAt) < scrubThrottleMin {
		sp.mu.Unlock()
		return
	}
	sp.lastHoverAt = now
	if sp.activeCancel != nil {
		sp.activeCancel()
	}
	ctx, cancel := context.WithCancel(context.Background())
	sp.activeCancel = cancel
	sp.activeSeq++
	seq := sp.activeSeq
	sp.activeKey = key
	sp.mu.Unlock()

	outPath := sp.cache.FilePathFor(localPath, bucket)
	ffmpegBin := sp.ffmpegBin
	go func() {
		err := extractScrubFrameFFmpeg(ctx, ffmpegBin, localPath, float64(bucket), outPath)
		if ctx.Err() != nil || err != nil {
			sp.mu.Lock()
			if sp.activeSeq == seq {
				sp.activeKey = scrubCacheKey{}
			}
			sp.mu.Unlock()
			return
		}
		sp.cache.Put(localPath, bucket, outPath)
		if sp.cinema != nil && sp.cinema.app != nil {
			sp.cinema.app.dispatchUI(func() {
				sp.mu.Lock()
				stale := sp.activeSeq != seq
				if !stale {
					sp.activeKey = scrubCacheKey{}
				}
				sp.mu.Unlock()
				if !stale && sp.popover.GetVisible() {
					sp.applyThumb(outPath)
				}
			})
		}
	}()
}

func (sp *ScrubPreview) applyThumb(path string) {
	if sp == nil || sp.pic == nil {
		return
	}
	if tex, err := gdk.NewTextureFromFilename(path); err == nil && tex != nil {
		sp.pic.SetPaintable(tex)
		tex.Unref()
		sp.pic.SetVisible(true)
	} else {
		sp.pic.SetVisible(false)
	}
}

func (sp *ScrubPreview) Hide() {
	if sp == nil {
		return
	}
	sp.mu.Lock()
	if sp.activeCancel != nil {
		sp.activeCancel()
		sp.activeCancel = nil
	}
	sp.activeSeq++
	sp.activeKey = scrubCacheKey{}
	sp.mu.Unlock()
	if sp.popover != nil && sp.popover.GetVisible() {
		sp.popover.Popdown()
	}
	if sp.pic != nil {
		sp.pic.SetVisible(false)
	}
}

func (sp *ScrubPreview) Close() {
	if sp == nil {
		return
	}
	sp.Hide()
	if sp.cache != nil {
		sp.cache.Close()
		sp.cache = nil
	}
}

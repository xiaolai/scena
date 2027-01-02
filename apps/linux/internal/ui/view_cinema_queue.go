package ui

import (
	"math"
	"math/rand"
)

func nextQueueIndex(length, curIdx int, loopStatus string, shuffle bool, pick func(int) int) int {
	if length <= 0 {
		return -1
	}
	if shuffle && length > 1 {
		n := 0
		if pick != nil {
			n = pick(length - 1)
			if n < 0 {
				n = -n
			}
			n %= length - 1
		}
		if n >= curIdx {
			n++
		}
		return n
	}
	if curIdx+1 < length {
		return curIdx + 1
	}
	if loopStatus == "Playlist" {
		return 0
	}
	return -1
}

func (v *CinemaView) SetQueue(paths []string, idx int) {
	v.queue = append([]string(nil), paths...)
	v.queueIdx = idx
	v.updateQueueNavState()
}

func (v *CinemaView) queueCapabilities() (canNext, canPrev bool) {
	if v == nil {
		return false, false
	}
	canPrev = len(v.queue) > 0 && (v.queueIdx > 0 || v.loopStatus == "Playlist")
	canNext = len(v.queue) > 0 && (v.queueIdx+1 < len(v.queue) || v.loopStatus == "Playlist" || (v.shuffle && len(v.queue) > 1))
	return canNext, canPrev
}

func (v *CinemaView) updateQueueNavState() {
	canNext, canPrev := v.queueCapabilities()
	if v.prevBtn != nil {
		v.prevBtn.SetSensitive(canPrev)
	}
	if v.nextBtn != nil {
		v.nextBtn.SetSensitive(canNext)
	}
	if v.app != nil && v.app.MPRIS != nil {
		v.app.MPRIS.SetQueueCapabilities(canNext, canPrev)
	}
}

func (v *CinemaView) NextTrackInQueue() {
	if len(v.queue) == 0 {
		return
	}
	next := nextQueueIndex(len(v.queue), v.queueIdx, v.loopStatus, v.shuffle, rand.Intn)
	if next < 0 {
		return
	}
	v.queueIdx = next
	v.updateQueueNavState()
	v.OpenMedia(v.queue[v.queueIdx], "", "", 0)
}

func (v *CinemaView) PrevTrackInQueue() {
	if len(v.queue) == 0 {
		return
	}
	if v.queueIdx > 0 {
		v.queueIdx--
	} else if v.loopStatus == "Playlist" {
		v.queueIdx = len(v.queue) - 1
	} else {
		return
	}
	v.updateQueueNavState()
	v.OpenMedia(v.queue[v.queueIdx], "", "", 0)
}

func (v *CinemaView) SetVolumePercent(pct float64) {
	pct = math.Max(0, math.Min(200, pct))
	if v.player != nil {
		v.player.SetVolume(pct)
	}
	if v.volScale != nil {
		v.volScale.SetValue(pct)
	}
}

func (v *CinemaView) SeekAbsolute(sec float64) {
	if v.player != nil {
		v.player.SeekAbsolute(sec)
		if v.app.MPRIS != nil {
			v.app.MPRIS.EmitSeeked(sec)
		}
	}
}

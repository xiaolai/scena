package ui

import (
	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/dbus"
	"github.com/xiaolai/scena/apps/linux/internal/models"
)

func (a *AppController) startDBusServices() {
	if mpris, err := dbus.StartMPRIS2(dbus.MPRISCallbacks{
		OnPlayPause: func() {
			a.dispatchUI(func() {
				if a.Window != nil {
					a.Window.ActiveStagePlayPause()
				}
			})
		},
		OnPlay: func() {
			a.dispatchUI(func() {
				if a.Window != nil {
					a.Window.ActiveStageSetPaused(false)
				}
			})
		},
		OnPause: func() {
			a.dispatchUI(func() {
				if a.Window != nil {
					a.Window.ActiveStageSetPaused(true)
				}
			})
		},
		OnStop: func() {
			a.dispatchUI(func() {
				if a.Window != nil {
					a.Window.ActiveStageStop()
				}
			})
		},
		OnNext: func() {
			a.dispatchUI(func() {
				if a.Window == nil {
					return
				}
				owner, _ := a.Window.resolvedTransportOwner()
				switch owner {
				case coreabi.NowPlayingOwnerWall:
					if a.Window.VideoWall != nil {
						a.Window.VideoWall.PromoteNextToStage()
					}
				case coreabi.NowPlayingOwnerCinema:
					if a.Window.Cinema != nil {
						a.Window.Cinema.NextTrackInQueue()
					}
				}
			})
		},
		OnPrevious: func() {
			a.dispatchUI(func() {
				if a.Window == nil {
					return
				}
				owner, _ := a.Window.resolvedTransportOwner()
				if owner == coreabi.NowPlayingOwnerCinema && a.Window.Cinema != nil {
					a.Window.Cinema.PrevTrackInQueue()
				}
			})
		},
		OnRaise: func() {
			a.dispatchUI(func() {
				if a.Window != nil {
					a.Window.PresentMain()
				}
			})
		},
		OnQuit: func() {
			a.dispatchUI(func() {
				if a.Window != nil {
					a.Window.forceQuitting = true
				}
				a.AdwApp.Quit()
			})
		},
		OnSeek: func(offsetUsec int64) {
			a.dispatchUI(func() {
				if a.Window == nil || a.Window.Cinema == nil {
					return
				}
				if owner, _ := a.Window.resolvedTransportOwner(); owner == coreabi.NowPlayingOwnerCinema {
					a.Window.Cinema.SeekRelative(float64(offsetUsec) / 1_000_000.0)
				}
			})
		},
		OnSetPosition: func(posUsec int64) {
			a.dispatchUI(func() {
				if a.Window == nil || a.Window.Cinema == nil {
					return
				}
				if owner, _ := a.Window.resolvedTransportOwner(); owner == coreabi.NowPlayingOwnerCinema {
					a.Window.Cinema.SeekAbsolute(float64(posUsec) / 1_000_000.0)
				}
			})
		},
		OnOpenURI: func(uri string) {
			a.dispatchUI(func() {
				a.handleOpenTarget(uri)
			})
		},
		OnSetVolume: func(vol float64) {
			a.dispatchUI(func() {
				if a.Window != nil {
					a.Window.Cinema.SetVolumePercent(vol * 100.0)
				}
			})
		},
		OnSetLoopStatus: func(status string) {
			a.dispatchUI(func() {
				if a.Window != nil {
					a.Window.Cinema.SetLoopStatus(status)
				}
			})
		},
		OnSetShuffle: func(shuffle bool) {
			a.dispatchUI(func() {
				if a.Window != nil {
					a.Window.Cinema.SetShuffle(shuffle)
				}
			})
		},
		OnSetRate: func(rate float64) {
			a.dispatchUI(func() {
				if a.Window != nil {
					a.Window.Cinema.SetSpeed(rate)
				}
			})
		},
	}); err == nil {
		a.MPRIS = mpris
	}

	if sni, err := dbus.StartSNI(dbus.SNICallbacks{
		OnActivate: func() {
			a.dispatchUI(func() {
				if a.Window != nil {
					a.Window.PresentMain()
				}
			})
		},
		OnPrev: func() {
			a.dispatchUI(func() {
				if a.Window == nil || a.Window.Cinema == nil {
					return
				}
				if owner, _ := a.Window.resolvedTransportOwner(); owner == coreabi.NowPlayingOwnerCinema {
					a.Window.Cinema.PrevTrackInQueue()
				}
			})
		},
		OnPlayPause: func() {
			a.dispatchUI(func() {
				if a.Window != nil {
					a.Window.ActiveStagePlayPause()
				}
			})
		},
		OnNext: func() {
			a.dispatchUI(func() {
				if a.Window == nil {
					return
				}
				owner, _ := a.Window.resolvedTransportOwner()
				switch owner {
				case coreabi.NowPlayingOwnerWall:
					if a.Window.VideoWall != nil {
						a.Window.VideoWall.PromoteNextToStage()
					}
				case coreabi.NowPlayingOwnerCinema:
					if a.Window.Cinema != nil {
						a.Window.Cinema.NextTrackInQueue()
					}
				}
			})
		},
		OnMute: func() {
			a.dispatchUI(func() {
				if a.Window == nil {
					return
				}
				owner, chID := a.Window.resolvedTransportOwner()
				switch owner {
				case coreabi.NowPlayingOwnerWall:
					if a.Window.VideoWall != nil {
						a.Window.VideoWall.MuteAll()
					}
				case coreabi.NowPlayingOwnerWebChannel:
					if chID != "" {
						a.Window.toggleWebChannelMuteByID(chID)
					}
				default:
					if a.Window.Cinema != nil {
						a.Window.Cinema.ToggleMute()
					}
				}
			})
		},
		OnOpenFile: func() {
			a.dispatchUI(func() {
				if a.Window != nil {
					a.Window.PresentMain()
					a.Window.PromptOpenMediaFile()
				}
			})
		},
		OnOpenRecent: func(id string) {
			a.dispatchUI(func() {
				a.openRecentByID(id)
			})
		},
		OnPreferences: func() {
			a.dispatchUI(func() {
				if a.Window != nil {
					a.Window.PresentMain()
					a.Window.OpenPreferences()
				}
			})
		},
		OnOpenChannel: func(slug string) {
			a.dispatchUI(func() {
				if a.Window != nil {
					a.Window.PresentMain()
					a.Window.Navigate(models.Route{Kind: "channel", ChannelID: slug})
				}
			})
		},
		OnQuit: func() {
			a.dispatchUI(func() {
				if a.Window != nil {
					a.Window.forceQuitting = true
				}
				a.AdwApp.Quit()
			})
		},
	}); err == nil {
		a.SNI = sni
		sni.SetAnimationStyle(a.Prefs.TrayAnimationStyle())
		if a.Catalog != nil {
			var quick []dbus.SNIChannelItem
			for _, ch := range a.Catalog.Channels {
				if a.IsChannelVisible(ch.PluginID()) && !a.IsChannelSecret(ch.PluginID()) {
					quick = append(quick, dbus.SNIChannelItem{Slug: ch.Slug, Name: ch.Name()})
					if len(quick) >= 5 {
						break
					}
				}
			}
			sni.SetQuickChannels(quick)
		}
		a.SyncSNIRecents()
	}
	if !a.isSnapshotMode {
		a.Inhibitor = dbus.NewSleepInhibitor()
		a.startSystemMonitors()
	}
}

// SyncSNIRecents pushes up to 5 latest watch history items into the tray Recents submenu.
func (a *AppController) SyncSNIRecents() {
	if a == nil || a.SNI == nil || a.History == nil {
		return
	}
	entries := a.History.Entries()
	limit := len(entries)
	if limit > 5 {
		limit = 5
	}
	items := make([]dbus.SNIRecentItem, 0, limit)
	for i := 0; i < limit; i++ {
		e := entries[i]
		sub := ""
		if e.Subtitle != nil {
			sub = *e.Subtitle
		}
		items = append(items, dbus.SNIRecentItem{
			ID:           e.ID,
			Title:        e.Title,
			Subtitle:     sub,
			ResumeTarget: e.ResumeTarget,
		})
	}
	a.SNI.SetRecents(items)
}

func (a *AppController) openRecentByID(id string) {
	if a == nil || a.Window == nil || a.History == nil || id == "" {
		return
	}
	a.Window.PresentMain()
	for _, e := range a.History.Entries() {
		if e.ID != id {
			continue
		}
		if e.SourceKind == "webChannel" {
			a.Window.OpenChannelAtURL(e.SourcePluginID, e.ResumeTarget)
			return
		}
		pos := 0.0
		if e.PositionSeconds != nil {
			pos = *e.PositionSeconds
		}
		a.Window.PlayInCinema(e.ResumeTarget, e.Title, "", pos)
		return
	}
}

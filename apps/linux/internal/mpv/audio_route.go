package mpv

import (
	"strings"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
)

// ClassifyAudioTransport infers the hardware transport bucket for a Linux PipeWire/Pulse/ALSA audio device.
func ClassifyAudioTransport(name, description string) coreabi.AudioTransport {
	s := strings.ToLower(strings.TrimSpace(name + " " + description))
	switch {
	case s == "":
		return coreabi.AudioTransportUnknown
	case strings.Contains(s, "bluez"),
		strings.Contains(s, "bluetooth"),
		strings.Contains(s, "a2dp"),
		strings.Contains(s, "airpods"),
		strings.Contains(s, "hfp"):
		return coreabi.AudioTransportBluetooth
	case strings.Contains(s, "airplay"),
		strings.Contains(s, "raop"):
		return coreabi.AudioTransportAirPlay
	case strings.Contains(s, "hdmi"),
		strings.Contains(s, "displayport"),
		strings.Contains(s, "display audio"),
		strings.Contains(s, "-dp-"):
		return coreabi.AudioTransportDisplay
	case strings.Contains(s, "usb"):
		return coreabi.AudioTransportUSB
	case strings.Contains(s, "null"),
		strings.Contains(s, "virtual"),
		strings.Contains(s, "dummy"),
		strings.Contains(s, "loopback"),
		strings.Contains(s, "easyeffects"):
		return coreabi.AudioTransportVirtual
	case strings.Contains(s, "builtin"),
		strings.Contains(s, "built-in"),
		strings.Contains(s, "internal"),
		strings.Contains(s, "analog-stereo"),
		strings.Contains(s, "speaker"),
		strings.Contains(s, "pci-"),
		strings.Contains(s, "pch"),
		strings.Contains(s, "alc"):
		return coreabi.AudioTransportBuiltIn
	default:
		return coreabi.AudioTransportUnknown
	}
}

func isGenericDefaultAudioDevice(d AudioDevice) bool {
	name := strings.ToLower(strings.TrimSpace(d.Name))
	if name == "" || name == "auto" {
		return true
	}
	switch name {
	case "pipewire", "pulse", "alsa", "jack", "oss", "sndio", "coreaudio", "wasapi", "default":
		return true
	}
	desc := strings.ToLower(strings.TrimSpace(d.Description))
	return desc == "default" || strings.HasPrefix(desc, "default (")
}

func nonAutoAudioDevices(devs []AudioDevice) []AudioDevice {
	out := make([]AudioDevice, 0, len(devs))
	for _, d := range devs {
		name := strings.TrimSpace(d.Name)
		if name == "" || name == "auto" {
			continue
		}
		out = append(out, AudioDevice{Name: name, Description: d.Description})
	}
	return out
}

func physicalAudioDevices(devs []AudioDevice) []AudioDevice {
	out := make([]AudioDevice, 0, len(devs))
	for _, d := range devs {
		if isGenericDefaultAudioDevice(d) {
			continue
		}
		out = append(out, AudioDevice{Name: strings.TrimSpace(d.Name), Description: d.Description})
	}
	return out
}

func containsAudioDevice(devs []AudioDevice, name string) bool {
	for _, d := range devs {
		if d.Name == name {
			return true
		}
	}
	return false
}

func findAudioDeviceDesc(devs []AudioDevice, name string) string {
	for _, d := range devs {
		if d.Name == name {
			return d.Description
		}
	}
	return ""
}

func strPtrOrNil(s string) *string {
	t := strings.TrimSpace(s)
	if t == "" {
		return nil
	}
	return &t
}

func boolPtrVal(b bool) *bool {
	v := b
	return &v
}

func externalTransportPriority(t coreabi.AudioTransport) int {
	switch t {
	case coreabi.AudioTransportBluetooth:
		return 3
	case coreabi.AudioTransportAirPlay, coreabi.AudioTransportUSB, coreabi.AudioTransportDisplay:
		return 2
	default:
		return 0
	}
}

// evaluateAudioRouteChange detects PipeWire/Pulse/libmpv sink removals and default-output switches
// and delegates all auto-pause, override-clearing, ao-reload, and WebAudio resync decisions to Rust
// audio_session.evaluate_route_change.
func evaluateAudioRouteChange(
	k *coreabi.Kernel,
	selectedDevice string,
	prevResolved string,
	prevNonAuto []AudioDevice,
	currentAudioDevice string,
	available []AudioDevice,
	isLoaded, isPaused bool,
) (lostDevice, newDevice string, resp *coreabi.AudioRouteChangeResponse, req *coreabi.AudioRouteChangeRequest, nextResolved string, nextNonAuto []AudioDevice) {
	return evaluateAudioRouteChangeMode(k, selectedDevice, prevResolved, prevNonAuto, currentAudioDevice, available, isLoaded && !isPaused, true)
}

func evaluateAudioRouteChangeMode(
	k *coreabi.Kernel,
	selectedDevice string,
	prevResolved string,
	prevNonAuto []AudioDevice,
	currentAudioDevice string,
	available []AudioDevice,
	isPlaying, usingLibmpv bool,
) (lostDevice, newDevice string, resp *coreabi.AudioRouteChangeResponse, req *coreabi.AudioRouteChangeRequest, nextResolved string, nextNonAuto []AudioDevice) {
	if len(available) == 0 {
		return "", "", nil, nil, prevResolved, prevNonAuto
	}
	currNonAuto := nonAutoAudioDevices(available)
	currPhysical := physicalAudioDevices(currNonAuto)
	rawActive := strings.TrimSpace(currentAudioDevice)
	activeSinkUnknown := rawActive == "" || rawActive == "auto" || isGenericDefaultAudioDevice(AudioDevice{Name: rawActive})
	currResolved := rawActive
	if activeSinkUnknown {
		currResolved = ""
		if len(currPhysical) > 0 {
			currResolved = currPhysical[0].Name
		}
	}

	sel := strings.TrimSpace(selectedDevice)
	isExplicit := usingLibmpv && sel != "" && sel != "auto"

	buildAndEval := func(r coreabi.AudioRouteChangeRequest) (*coreabi.AudioRouteChangeResponse, *coreabi.AudioRouteChangeRequest) {
		if k == nil {
			return nil, &r
		}
		out, err := k.EvaluateAudioRouteChange(r)
		if err != nil {
			return nil, &r
		}
		return &out, &r
	}

	if isExplicit {
		if !containsAudioDevice(available, sel) {
			prevT := ClassifyAudioTransport(sel, findAudioDeviceDesc(prevNonAuto, sel))
			newT := ClassifyAudioTransport(currResolved, findAudioDeviceDesc(currNonAuto, currResolved))
			r := coreabi.AudioRouteChangeRequest{
				PrevDeviceUID:              strPtrOrNil(sel),
				PrevTransport:              prevT,
				NewDeviceUID:               strPtrOrNil(currResolved),
				NewTransport:               newT,
				SelectedDeviceUID:          strPtrOrNil(sel),
				SelectedDeviceStillPresent: boolPtrVal(false),
				AffectedDeviceUID:          strPtrOrNil(sel),
				EventKind:                  coreabi.AudioRouteEventDeviceRemoved,
				IsAnyMediaPlaying:          isPlaying,
				UsingLibmpv:                usingLibmpv,
			}
			evalResp, evalReq := buildAndEval(r)
			return sel, currResolved, evalResp, evalReq, currResolved, currNonAuto
		}
		return "", currResolved, nil, nil, currResolved, currNonAuto
	}

	// Real libmpv reports audio-device="auto" (and PipeWire inserts a persistent "pipewire" default entry
	// ahead of physical sinks). Track physical sinks directly so a removed BT/USB/Display sink is never
	// misclassified as unrelated_device_removed behind the persistent default entry.
	if activeSinkUnknown {
		prevPhysical := physicalAudioDevices(prevNonAuto)
		if len(prevPhysical) == 0 {
			return "", currResolved, nil, nil, currResolved, currPhysical
		}
		var removed *AudioDevice
		bestPrio := -1
		for i := range prevPhysical {
			old := &prevPhysical[i]
			if containsAudioDevice(currPhysical, old.Name) {
				continue
			}
			prio := externalTransportPriority(ClassifyAudioTransport(old.Name, old.Description))
			if removed == nil || prio > bestPrio {
				removed = old
				bestPrio = prio
			}
		}
		if removed == nil {
			return "", currResolved, nil, nil, currResolved, currPhysical
		}
		removedT := ClassifyAudioTransport(removed.Name, removed.Description)
		newT := ClassifyAudioTransport(currResolved, findAudioDeviceDesc(currPhysical, currResolved))
		currMaxExtPrio := 0
		for i := range currPhysical {
			if p := externalTransportPriority(ClassifyAudioTransport(currPhysical[i].Name, currPhysical[i].Description)); p > currMaxExtPrio {
				currMaxExtPrio = p
			}
		}
		if bestPrio > 0 && bestPrio > currMaxExtPrio && currResolved != "" {
			r := coreabi.AudioRouteChangeRequest{
				PrevDeviceUID:     strPtrOrNil(removed.Name),
				PrevTransport:     removedT,
				NewDeviceUID:      strPtrOrNil(currResolved),
				NewTransport:      newT,
				EventKind:         coreabi.AudioRouteEventDefaultChanged,
				IsAnyMediaPlaying: isPlaying,
				UsingLibmpv:       usingLibmpv,
			}
			evalResp, evalReq := buildAndEval(r)
			return removed.Name, currResolved, evalResp, evalReq, currResolved, currPhysical
		}
		if bestPrio > 0 && currResolved == "" {
			r := coreabi.AudioRouteChangeRequest{
				PrevDeviceUID:     strPtrOrNil(removed.Name),
				PrevTransport:     removedT,
				NewDeviceUID:      nil,
				NewTransport:      coreabi.AudioTransportUnknown,
				AffectedDeviceUID: strPtrOrNil(removed.Name),
				EventKind:         coreabi.AudioRouteEventDeviceRemoved,
				IsAnyMediaPlaying: isPlaying,
				UsingLibmpv:       usingLibmpv,
			}
			evalResp, evalReq := buildAndEval(r)
			return removed.Name, "", evalResp, evalReq, "", currPhysical
		}
		r := coreabi.AudioRouteChangeRequest{
			PrevDeviceUID:     strPtrOrNil(currResolved),
			PrevTransport:     newT,
			NewDeviceUID:      strPtrOrNil(currResolved),
			NewTransport:      newT,
			AffectedDeviceUID: strPtrOrNil(removed.Name),
			EventKind:         coreabi.AudioRouteEventDeviceRemoved,
			IsAnyMediaPlaying: isPlaying,
			UsingLibmpv:       usingLibmpv,
		}
		evalResp, evalReq := buildAndEval(r)
		return "", currResolved, evalResp, evalReq, currResolved, currPhysical
	}

	if prevResolved == "" {
		return "", currResolved, nil, nil, currResolved, currNonAuto
	}

	prevLost := !containsAudioDevice(currNonAuto, prevResolved)
	prevT := ClassifyAudioTransport(prevResolved, findAudioDeviceDesc(prevNonAuto, prevResolved))
	newT := ClassifyAudioTransport(currResolved, findAudioDeviceDesc(currNonAuto, currResolved))
	removedOther := ""
	for _, old := range prevNonAuto {
		if old.Name != prevResolved && !containsAudioDevice(currNonAuto, old.Name) {
			removedOther = old.Name
			break
		}
	}

	if prevLost {
		isSwitchPause := currResolved != "" && currResolved != prevResolved &&
			((prevT == coreabi.AudioTransportBluetooth && newT != coreabi.AudioTransportBluetooth) ||
				((prevT == coreabi.AudioTransportUSB || prevT == coreabi.AudioTransportDisplay || prevT == coreabi.AudioTransportAirPlay) && newT == coreabi.AudioTransportBuiltIn))
		evKind := coreabi.AudioRouteEventDeviceRemoved
		var affected *string
		if isSwitchPause {
			evKind = coreabi.AudioRouteEventDefaultChanged
		} else {
			affected = strPtrOrNil(prevResolved)
		}
		r := coreabi.AudioRouteChangeRequest{
			PrevDeviceUID:     strPtrOrNil(prevResolved),
			PrevTransport:     prevT,
			NewDeviceUID:      strPtrOrNil(currResolved),
			NewTransport:      newT,
			AffectedDeviceUID: affected,
			EventKind:         evKind,
			IsAnyMediaPlaying: isPlaying,
			UsingLibmpv:       usingLibmpv,
		}
		evalResp, evalReq := buildAndEval(r)
		return prevResolved, currResolved, evalResp, evalReq, currResolved, currNonAuto
	}

	if currResolved != "" && currResolved != prevResolved {
		r := coreabi.AudioRouteChangeRequest{
			PrevDeviceUID:     strPtrOrNil(prevResolved),
			PrevTransport:     prevT,
			NewDeviceUID:      strPtrOrNil(currResolved),
			NewTransport:      newT,
			EventKind:         coreabi.AudioRouteEventDefaultChanged,
			IsAnyMediaPlaying: isPlaying,
			UsingLibmpv:       usingLibmpv,
		}
		evalResp, evalReq := buildAndEval(r)
		return prevResolved, currResolved, evalResp, evalReq, currResolved, currNonAuto
	}

	if removedOther != "" {
		r := coreabi.AudioRouteChangeRequest{
			PrevDeviceUID:     strPtrOrNil(prevResolved),
			PrevTransport:     prevT,
			NewDeviceUID:      strPtrOrNil(currResolved),
			NewTransport:      newT,
			AffectedDeviceUID: strPtrOrNil(removedOther),
			EventKind:         coreabi.AudioRouteEventDeviceRemoved,
			IsAnyMediaPlaying: isPlaying,
			UsingLibmpv:       usingLibmpv,
		}
		evalResp, evalReq := buildAndEval(r)
		return "", currResolved, evalResp, evalReq, currResolved, currNonAuto
	}

	return "", currResolved, nil, nil, currResolved, currNonAuto
}

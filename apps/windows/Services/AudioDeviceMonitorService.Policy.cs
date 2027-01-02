namespace Scena.Windows.Services;

public sealed partial class AudioDeviceMonitorService
{
    private const string WasapiCapturePrefix = "{0.0.1.00000000}.";

    /// <summary>
    /// Maps WASAPI endpoint metadata (<c>PKEY_Device_EnumeratorName</c>, <c>PKEY_AudioEndpoint_FormFactor</c>,
    /// interface/friendly names, and description) to canonical <see cref="AudioSessionTransports"/> values.
    /// </summary>
    public static string ClassifyEndpointTransport(
        string? enumeratorName,
        uint? formFactor,
        string? interfaceName,
        string? friendlyName,
        string? deviceDesc)
    {
        string enumUpper = (enumeratorName ?? string.Empty).Trim().ToUpperInvariant();
        string combined = $"{interfaceName} {friendlyName} {deviceDesc}".ToLowerInvariant();

        if (enumUpper.Contains("BTH", StringComparison.Ordinal)
            || combined.Contains("bluetooth", StringComparison.Ordinal)
            || combined.Contains("airpods", StringComparison.Ordinal)
            || combined.Contains("hands-free", StringComparison.Ordinal)
            || combined.Contains("a2dp", StringComparison.Ordinal))
        {
            return AudioSessionTransports.Bluetooth;
        }

        if (formFactor == FormFactorRemoteNetworkDevice
            || enumUpper is "ROOT" or "RDP" or "TERMINPUT"
            || combined.Contains("vb-cable", StringComparison.Ordinal)
            || combined.Contains("cable input", StringComparison.Ordinal)
            || combined.Contains("voicemeeter", StringComparison.Ordinal)
            || combined.Contains("virtual", StringComparison.Ordinal)
            || combined.Contains("blackhole", StringComparison.Ordinal)
            || combined.Contains("steam streaming", StringComparison.Ordinal)
            || combined.Contains("nvidia broadcast", StringComparison.Ordinal)
            || combined.Contains("steelseries sonar", StringComparison.Ordinal)
            || combined.Contains("remote audio", StringComparison.Ordinal))
        {
            return AudioSessionTransports.Virtual;
        }

        if (formFactor == FormFactorDigitalAudioDisplayDevice
            || enumUpper.Contains("DISPLAY", StringComparison.Ordinal)
            || combined.Contains("hdmi", StringComparison.Ordinal)
            || combined.Contains("displayport", StringComparison.Ordinal)
            || combined.Contains("display audio", StringComparison.Ordinal)
            || combined.Contains("studio display", StringComparison.Ordinal)
            || combined.Contains("pro display", StringComparison.Ordinal)
            || combined.Contains("nvidia high definition", StringComparison.Ordinal)
            || combined.Contains("amd high definition", StringComparison.Ordinal)
            || combined.Contains("intel(r) display audio", StringComparison.Ordinal))
        {
            return AudioSessionTransports.Display;
        }

        if (enumUpper.StartsWith("USB", StringComparison.Ordinal)
            || combined.Contains("usb audio", StringComparison.Ordinal)
            || combined.Contains("usb dac", StringComparison.Ordinal)
            || combined.Contains("usb headset", StringComparison.Ordinal)
            || combined.Contains("usb speaker", StringComparison.Ordinal)
            || combined.Contains(" usb ", StringComparison.Ordinal)
            || combined.StartsWith("usb ", StringComparison.Ordinal)
            || combined.EndsWith(" usb", StringComparison.Ordinal)
            || combined.Contains("focusrite", StringComparison.Ordinal)
            || combined.Contains("scarlett", StringComparison.Ordinal)
            || combined.Contains("sound blaster", StringComparison.Ordinal))
        {
            return AudioSessionTransports.Usb;
        }

        if (enumUpper is "HDAUDIO" or "INTELAUDIO" or "ACPI" or "SDCA"
            || combined.Contains("realtek", StringComparison.Ordinal)
            || combined.Contains("built-in", StringComparison.Ordinal)
            || combined.Contains("internal speaker", StringComparison.Ordinal)
            || combined.Contains("high definition audio", StringComparison.Ordinal)
            || combined.Contains("qualcomm(r) aqstic", StringComparison.Ordinal)
            || formFactor is 1 or 2 or 3 or 5 or 6)
        {
            return AudioSessionTransports.BuiltIn;
        }

        return AudioSessionTransports.Unknown;
    }

    /// <summary>
    /// Evaluates a hardware route change through Rust core <c>audio_session.evaluate_route_change</c>.
    /// Non-route events (device added, state becoming active) return a deterministic noop.
    /// Fails closed to noop if the Rust kernel is unavailable (no duplicate local policy table).
    /// </summary>
    public static EvaluateRouteChangeResponse EvaluateRouteChange(
        AudioDeviceChangeEvent ev,
        bool isAnyMediaPlaying,
        string? selectedDeviceUid = null,
        bool activeWebChannelPlaying = false,
        bool usingLibmpv = false,
        AudioSessionCoreClient? client = null,
        bool? selectedDeviceStillPresent = null)
    {
        string? eventKind = ev.Kind switch
        {
            AudioDeviceChangeKind.DefaultChanged => AudioSessionRouteEventKinds.DefaultChanged,
            AudioDeviceChangeKind.Removed => AudioSessionRouteEventKinds.DeviceRemoved,
            AudioDeviceChangeKind.StateChanged when ev.NewState is DeviceStateDisabled or DeviceStateNotPresent or DeviceStateUnplugged
                => AudioSessionRouteEventKinds.DeviceRemoved,
            AudioDeviceChangeKind.ServiceRestarted => AudioSessionRouteEventKinds.ServiceRestarted,
            _ => null,
        };

        if (eventKind is null)
        {
            string reason = ev.Kind == AudioDeviceChangeKind.Added ? "device_added" : "device_state_active";
            return new EvaluateRouteChangeResponse(
                ShouldAutoPause: false,
                Reason: reason,
                Commands: [new AudioRouteChangeCommandDto("noop")]);
        }

        // Losing the last render endpoint leaves DeviceId empty; auto-pause even for non-Bluetooth outputs (#58).
        if (ev.Kind == AudioDeviceChangeKind.DefaultChanged && string.IsNullOrWhiteSpace(ev.DeviceId))
        {
            string? explicitUid = CanonicalizeDeviceId(selectedDeviceUid);
            bool hasExplicit = !string.IsNullOrWhiteSpace(explicitUid)
                && !string.Equals(explicitUid, "auto", StringComparison.OrdinalIgnoreCase);
            if (hasExplicit && selectedDeviceStillPresent == true && !activeWebChannelPlaying)
            {
                return new EvaluateRouteChangeResponse(
                    ShouldAutoPause: false,
                    Reason: "default_device_changed_ignored_explicit_output",
                    Commands: [new AudioRouteChangeCommandDto("noop")]);
            }
            var cmds = new List<AudioRouteChangeCommandDto>();
            if (isAnyMediaPlaying) cmds.Add(new AudioRouteChangeCommandDto("autoPauseAll"));
            if (hasExplicit && selectedDeviceStillPresent == false) cmds.Add(new AudioRouteChangeCommandDto("clearStaleDeviceOverride"));
            if (cmds.Count == 0) cmds.Add(new AudioRouteChangeCommandDto("noop"));
            return new EvaluateRouteChangeResponse(
                ShouldAutoPause: isAnyMediaPlaying,
                Reason: "default_device_lost",
                Commands: cmds);
        }

        bool isDefaultChanged = eventKind == AudioSessionRouteEventKinds.DefaultChanged;
        var request = new EvaluateRouteChangeRequest(
            EventKind: eventKind,
            PrevDeviceUid: CanonicalizeDeviceId(ev.PreviousDeviceId),
            PrevTransport: NormalizeTransport(ev.PreviousTransport),
            NewDeviceUid: isDefaultChanged ? CanonicalizeDeviceId(ev.DeviceId) : null,
            NewTransport: isDefaultChanged ? NormalizeTransport(ev.NewTransport) : AudioSessionTransports.Unknown,
            SelectedDeviceUid: CanonicalizeDeviceId(selectedDeviceUid),
            SelectedDeviceStillPresent: isDefaultChanged ? selectedDeviceStillPresent : null,
            AffectedDeviceUid: !isDefaultChanged ? CanonicalizeDeviceId(ev.DeviceId) : null,
            IsAnyMediaPlaying: isAnyMediaPlaying,
            ActiveWebChannelPlaying: activeWebChannelPlaying,
            UsingLibmpv: usingLibmpv);

        if (client is null)
        {
            if (!CoreKernelService.Shared.IsAvailable)
            {
                return new EvaluateRouteChangeResponse(
                    ShouldAutoPause: false,
                    Reason: "kernel_unavailable",
                    Commands: [new AudioRouteChangeCommandDto("noop")]);
            }
            client = new AudioSessionCoreClient(CoreKernelService.Shared);
        }

        return client.EvaluateRouteChange(request);
    }

    /// <summary>
    /// Executes declarative route-change commands returned by <see cref="EvaluateRouteChange"/>.
    /// </summary>
    public static void ExecuteRouteCommands(
        EvaluateRouteChangeResponse response,
        RouteChangeActionHandlers handlers)
    {
        foreach (var cmd in response.Commands)
        {
            switch (cmd.Type)
            {
                case "autoPauseAll":
                    handlers.AutoPauseAll?.Invoke();
                    break;
                case "reloadMpvAo":
                    handlers.ReloadMpvAo?.Invoke();
                    break;
                case "resyncWebAudio":
                    handlers.ResyncWebAudio?.Invoke();
                    break;
                case "clearStaleDeviceOverride":
                    handlers.ClearStaleDeviceOverride?.Invoke();
                    break;
                case "reregisterListeners":
                    handlers.ReregisterListeners?.Invoke();
                    break;
                case "noop":
                default:
                    break;
            }
        }
    }

    /// <summary>
    /// Thin convenience wrapper over <see cref="EvaluateRouteChange"/> returning whether playback should auto-pause.
    /// </summary>
    public static bool ShouldAutoPauseOnDeviceChange(
        AudioDeviceChangeEvent ev,
        bool isPlaying,
        string? activeDeviceId = null,
        AudioSessionCoreClient? client = null) =>
        EvaluateRouteChange(
            ev,
            isAnyMediaPlaying: isPlaying,
            selectedDeviceUid: activeDeviceId,
            client: client).ShouldAutoPause;

    private static bool IsRemovalEvent(AudioDeviceChangeEvent ev) =>
        ev.Kind == AudioDeviceChangeKind.Removed
        || (ev.Kind == AudioDeviceChangeKind.StateChanged
            && ev.NewState is DeviceStateDisabled or DeviceStateNotPresent or DeviceStateUnplugged);

    private static bool IsRenderEndpointId(string? deviceId) =>
        !string.IsNullOrWhiteSpace(deviceId)
        && !deviceId.Trim().StartsWith(WasapiCapturePrefix, StringComparison.OrdinalIgnoreCase);

    private static bool IsRenderRemovalEvent(AudioDeviceChangeEvent ev) =>
        IsRemovalEvent(ev) && IsRenderEndpointId(ev.DeviceId);

    private static bool IsActiveDisconnectEvent(AudioDeviceChangeEvent ev)
    {
        if (ev.Kind == AudioDeviceChangeKind.ServiceRestarted)
        {
            return true;
        }
        if (ev.Kind == AudioDeviceChangeKind.DefaultChanged)
        {
            if (string.IsNullOrWhiteSpace(ev.DeviceId))
            {
                return true;
            }
            string prev = NormalizeTransport(ev.PreviousTransport);
            string next = NormalizeTransport(ev.NewTransport);
            return (prev == AudioSessionTransports.Bluetooth && next != AudioSessionTransports.Bluetooth)
                || (prev is AudioSessionTransports.Usb or AudioSessionTransports.Display && next == AudioSessionTransports.BuiltIn);
        }
        if (!IsRemovalEvent(ev) || !IsRenderEndpointId(ev.DeviceId) || string.IsNullOrWhiteSpace(ev.PreviousDeviceId))
        {
            return false;
        }
        return DeviceIdsMatch(ev.DeviceId, ev.PreviousDeviceId);
    }

    private static bool IsMeaningfulDefaultChange(AudioDeviceChangeEvent ev)
    {
        if (ev.Kind != AudioDeviceChangeKind.DefaultChanged) return false;
        if (string.IsNullOrWhiteSpace(ev.DeviceId)) return true;
        if (!DeviceIdsMatch(ev.PreviousDeviceId, ev.DeviceId)) return true;
        return NormalizeTransport(ev.PreviousTransport) != NormalizeTransport(ev.NewTransport);
    }

    private static AudioDeviceChangeEvent SelectPendingEvent(
        AudioDeviceChangeEvent? pending,
        AudioDeviceChangeEvent incoming)
    {
        if (pending is null) return incoming;
        if (pending.Kind == AudioDeviceChangeKind.ServiceRestarted) return pending;
        if (incoming.Kind == AudioDeviceChangeKind.ServiceRestarted) return incoming;
        if (pending.Kind == AudioDeviceChangeKind.DefaultChanged
            && incoming.Kind == AudioDeviceChangeKind.DefaultChanged)
        {
            return incoming with
            {
                PreviousDeviceId = pending.PreviousDeviceId,
                PreviousTransport = pending.PreviousTransport,
            };
        }

        bool pendingIsActive = IsActiveDisconnectEvent(pending);
        bool incomingIsActive = IsActiveDisconnectEvent(incoming);
        bool pendingIsRemoval = IsRemovalEvent(pending);
        bool pendingIsRenderRemoval = IsRenderRemovalEvent(pending);
        bool pendingIsMeaningfulDefault = IsMeaningfulDefaultChange(pending);
        bool incomingIsMeaningfulDefault = IsMeaningfulDefaultChange(incoming);
        // Preserve origin and do not discard DefaultChanged recovery after an active removal (#60).
        if (pendingIsActive && pendingIsRemoval && incomingIsMeaningfulDefault)
        {
            return incoming with
            {
                PreviousDeviceId = pending.PreviousDeviceId,
                PreviousTransport = pending.PreviousTransport,
            };
        }
        if (incomingIsMeaningfulDefault && (!pendingIsActive || incomingIsActive))
        {
            return incoming;
        }
        // Keep a pending render removal over non-active capture or unrelated events (#57).
        if (pendingIsRenderRemoval && !incomingIsActive)
        {
            return pending;
        }
        if ((pendingIsActive || pendingIsMeaningfulDefault) && !incomingIsActive)
        {
            return pending;
        }
        return incoming;
    }
}

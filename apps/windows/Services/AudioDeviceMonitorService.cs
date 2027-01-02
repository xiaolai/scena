using System.Runtime.InteropServices;

namespace Scena.Windows.Services;

public enum AudioDeviceChangeKind
{
    Added,
    Removed,
    DefaultChanged,
    StateChanged,
    ServiceRestarted,
}

public sealed record AudioDeviceChangeEvent(
    AudioDeviceChangeKind Kind,
    string DeviceId,
    DateTimeOffset TimestampUtc,
    uint NewState = 0,
    string? PreviousDeviceId = null,
    string? PreviousTransport = null,
    string? NewTransport = null);

public sealed record RouteChangeActionHandlers(
    Action? AutoPauseAll = null,
    Action? ReloadMpvAo = null,
    Action? ResyncWebAudio = null,
    Action? ClearStaleDeviceOverride = null,
    Action? ReregisterListeners = null);

/// <summary>
/// CoreAudio <c>IMMNotificationClient</c> hot-plug monitor watching audio endpoint additions,
/// removals, state transitions, default render device changes, and audio-service restarts.
/// Debounces rapid Bluetooth/USB transitions so downstream consumers refresh once.
/// Delegates all route-change policy decisions to Rust core <c>audio_session.evaluate_route_change</c>.
/// Degrades cleanly with <see cref="IsMonitoring"/> == false outside Windows or when COM is unavailable.
/// </summary>
public sealed class AudioDeviceMonitorService : IDisposable
{
    private const uint ClsCtxAll = 0x17;
    private const int EDataFlowRender = 0;
    private const int ERoleConsole = 0;
    private const int ERoleMultimedia = 1;
    private const int StgmRead = 0;

    private const uint DeviceStateActive = 0x1;
    private const uint DeviceStateDisabled = 0x2;
    private const uint DeviceStateNotPresent = 0x4;
    private const uint DeviceStateUnplugged = 0x8;

    private const uint FormFactorDigitalAudioDisplayDevice = 9;
    private const uint FormFactorRemoteNetworkDevice = 0;

    private const int HrAudclntServiceNotRunning = unchecked((int)0x88890010);
    private const int HrRpcServerUnavailable = unchecked((int)0x800706BA);
    private const int HrRpcCallFailed = unchecked((int)0x800706BE);
    private const int HrRpcServerDied = unchecked((int)0x80010108);

    private static readonly Guid ClsidMMDeviceEnumerator = new("BCDE0395-E52F-467C-8E3D-C4579291692E");
    private static readonly Guid IidIMMDeviceEnumerator = new("A95664D2-9614-4F35-A746-DE8DB63617E6");

    private static PropertyKey PkeyAudioEndpointFormFactor = new()
    {
        fmtid = new Guid("1DA5D803-D492-4EDD-8C23-E0C0FFEE7F0E"),
        pid = 0,
    };
    private static PropertyKey PkeyDeviceDeviceDesc = new()
    {
        fmtid = new Guid("A45C254E-DF1C-4EFD-8020-67D146A850E0"),
        pid = 2,
    };
    private static PropertyKey PkeyDeviceFriendlyName = new()
    {
        fmtid = new Guid("A45C254E-DF1C-4EFD-8020-67D146A850E0"),
        pid = 14,
    };
    private static PropertyKey PkeyDeviceEnumeratorName = new()
    {
        fmtid = new Guid("A45C254E-DF1C-4EFD-8020-67D146A850E0"),
        pid = 24,
    };
    private static PropertyKey PkeyDeviceInterfaceFriendlyName = new()
    {
        fmtid = new Guid("026E516E-B814-414B-83CD-856D6FEF4822"),
        pid = 2,
    };

    private readonly object _lock = new();
    private readonly int _debounceMs;
    private readonly Dictionary<string, string> _deviceTransports = new(StringComparer.OrdinalIgnoreCase);
    private IMMDeviceEnumerator? _enumerator;
    private NotificationClient? _client;
    private Timer? _debounceTimer;
    private AudioDeviceChangeEvent? _pendingEvent;
    private string? _lastDefaultDeviceId;
    private string _lastDefaultTransport = AudioSessionTransports.Unknown;
    private bool _disposed;

    public bool IsMonitoring { get; private set; }
    public string? LastDefaultDeviceId { get { lock (_lock) { return _lastDefaultDeviceId; } } }
    public string LastDefaultTransport { get { lock (_lock) { return _lastDefaultTransport; } } }
    public event EventHandler<AudioDeviceChangeEvent>? DeviceChanged;

    public AudioDeviceMonitorService(int debounceMs = 250)
    {
        _debounceMs = Math.Max(0, debounceMs);
    }

    public bool Start()
    {
        if (_disposed || IsMonitoring)
        {
            return IsMonitoring;
        }
        if (!OperatingSystem.IsWindows())
        {
            return false;
        }

        try
        {
            int hr = CoCreateInstance(
                ClsidMMDeviceEnumerator,
                IntPtr.Zero,
                ClsCtxAll,
                IidIMMDeviceEnumerator,
                out object? obj);
            if (hr != 0 || obj is not IMMDeviceEnumerator enumerator)
            {
                return false;
            }
            var client = new NotificationClient(this);
            int regHr = enumerator.RegisterEndpointNotificationCallback(client);
            if (regHr != 0)
            {
                Marshal.ReleaseComObject(enumerator);
                return false;
            }
            _enumerator = enumerator;
            _client = client;
            IsMonitoring = true;
            CacheCurrentDefaultEndpoint(enumerator);
            return true;
        }
        catch (Exception ex)
        {
            System.Diagnostics.Debug.WriteLine($"AudioDeviceMonitorService failed to start: {ex.Message}");
            CleanupCom();
            return false;
        }
    }

    public bool Reregister()
    {
        if (_disposed || !OperatingSystem.IsWindows())
        {
            return false;
        }
        CleanupCom();
        return Start();
    }

    public void SeedDefaultDevice(string? deviceId, string? transport)
    {
        string normalizedTransport = NormalizeTransport(transport);
        lock (_lock)
        {
            _lastDefaultDeviceId = string.IsNullOrWhiteSpace(deviceId) ? null : deviceId.Trim();
            _lastDefaultTransport = normalizedTransport;
            if (!string.IsNullOrWhiteSpace(_lastDefaultDeviceId))
            {
                _deviceTransports[_lastDefaultDeviceId] = normalizedTransport;
            }
        }
    }

    public void RegisterDeviceTransport(string deviceId, string? transport)
    {
        if (string.IsNullOrWhiteSpace(deviceId))
        {
            return;
        }
        lock (_lock)
        {
            _deviceTransports[deviceId.Trim()] = NormalizeTransport(transport);
        }
    }

    private static string NormalizeTransport(string? transport) => transport?.Trim() switch
    {
        AudioSessionTransports.Bluetooth => AudioSessionTransports.Bluetooth,
        AudioSessionTransports.Usb => AudioSessionTransports.Usb,
        AudioSessionTransports.Display => AudioSessionTransports.Display,
        AudioSessionTransports.BuiltIn => AudioSessionTransports.BuiltIn,
        AudioSessionTransports.Virtual => AudioSessionTransports.Virtual,
        _ => AudioSessionTransports.Unknown,
    };

    private static bool IsAudioServiceRestartHResult(int hr) =>
        hr is HrAudclntServiceNotRunning or HrRpcServerUnavailable or HrRpcCallFailed or HrRpcServerDied;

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
        AudioSessionCoreClient? client = null)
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

        bool isDefaultChanged = eventKind == AudioSessionRouteEventKinds.DefaultChanged;
        var request = new EvaluateRouteChangeRequest(
            EventKind: eventKind,
            PrevDeviceUid: string.IsNullOrWhiteSpace(ev.PreviousDeviceId) ? null : ev.PreviousDeviceId,
            PrevTransport: NormalizeTransport(ev.PreviousTransport),
            NewDeviceUid: isDefaultChanged && !string.IsNullOrWhiteSpace(ev.DeviceId) ? ev.DeviceId : null,
            NewTransport: isDefaultChanged ? NormalizeTransport(ev.NewTransport) : AudioSessionTransports.Unknown,
            SelectedDeviceUid: string.IsNullOrWhiteSpace(selectedDeviceUid) ? null : selectedDeviceUid,
            AffectedDeviceUid: !isDefaultChanged && !string.IsNullOrWhiteSpace(ev.DeviceId) ? ev.DeviceId : null,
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
        bool isRemoval = ev.Kind == AudioDeviceChangeKind.Removed
            || (ev.Kind == AudioDeviceChangeKind.StateChanged
                && ev.NewState is DeviceStateDisabled or DeviceStateNotPresent or DeviceStateUnplugged);
        if (!isRemoval)
        {
            return false;
        }
        if (string.IsNullOrWhiteSpace(ev.DeviceId) || string.IsNullOrWhiteSpace(ev.PreviousDeviceId))
        {
            return false;
        }
        return string.Equals(ev.DeviceId, ev.PreviousDeviceId, StringComparison.OrdinalIgnoreCase);
    }

    private string ResolveEndpointTransport(string? deviceId)
    {
        if (string.IsNullOrWhiteSpace(deviceId))
        {
            return AudioSessionTransports.Unknown;
        }
        string trimmed = deviceId.Trim();
        if (OperatingSystem.IsWindows())
        {
            var enumerator = _enumerator;
            if (enumerator is not null)
            {
                string queried = QueryDeviceTransport(enumerator, trimmed, out int hr);
                if (IsAudioServiceRestartHResult(hr))
                {
                    ReportChange(AudioDeviceChangeKind.ServiceRestarted, null);
                }
                if (queried != AudioSessionTransports.Unknown)
                {
                    lock (_lock)
                    {
                        _deviceTransports[trimmed] = queried;
                    }
                    return queried;
                }
            }
        }
        lock (_lock)
        {
            return _deviceTransports.TryGetValue(trimmed, out string? cached)
                ? cached
                : AudioSessionTransports.Unknown;
        }
    }

    private void CacheCurrentDefaultEndpoint(IMMDeviceEnumerator enumerator)
    {
        if (!OperatingSystem.IsWindows())
        {
            return;
        }
        IntPtr epPtr = IntPtr.Zero;
        try
        {
            int hr = enumerator.GetDefaultAudioEndpoint(EDataFlowRender, ERoleMultimedia, out epPtr);
            if (hr != 0 || epPtr == IntPtr.Zero)
            {
                hr = enumerator.GetDefaultAudioEndpoint(EDataFlowRender, ERoleConsole, out epPtr);
            }
            if (hr != 0 || epPtr == IntPtr.Zero)
            {
                return;
            }
            if (Marshal.GetObjectForIUnknown(epPtr) is IMMDevice device)
            {
                try
                {
                    if (device.GetId(out string id) == 0 && !string.IsNullOrWhiteSpace(id))
                    {
                        string transport = ReadDeviceTransport(device);
                        SeedDefaultDevice(id, transport);
                    }
                }
                finally
                {
                    Marshal.ReleaseComObject(device);
                }
            }
        }
        catch
        {
            // Keep monitoring active even if endpoint metadata query fails on a virtualized host.
        }
        finally
        {
            if (epPtr != IntPtr.Zero)
            {
                Marshal.Release(epPtr);
            }
        }
    }

    [System.Runtime.Versioning.SupportedOSPlatform("windows")]
    private static string QueryDeviceTransport(IMMDeviceEnumerator enumerator, string deviceId, out int hr)
    {
        hr = 0;
        IntPtr epPtr = IntPtr.Zero;
        try
        {
            hr = enumerator.GetDevice(deviceId, out epPtr);
            if (hr != 0 || epPtr == IntPtr.Zero)
            {
                return AudioSessionTransports.Unknown;
            }
            if (Marshal.GetObjectForIUnknown(epPtr) is IMMDevice device)
            {
                try
                {
                    return ReadDeviceTransport(device);
                }
                finally
                {
                    Marshal.ReleaseComObject(device);
                }
            }
        }
        catch
        {
            return AudioSessionTransports.Unknown;
        }
        finally
        {
            if (epPtr != IntPtr.Zero)
            {
                Marshal.Release(epPtr);
            }
        }
        return AudioSessionTransports.Unknown;
    }

    [System.Runtime.Versioning.SupportedOSPlatform("windows")]
    private static string ReadDeviceTransport(IMMDevice device)
    {
        IPropertyStore? store = null;
        try
        {
            if (device.OpenPropertyStore(StgmRead, out store) != 0 || store is null)
            {
                return AudioSessionTransports.Unknown;
            }
            uint? formFactor = ReadUInt32Property(store, ref PkeyAudioEndpointFormFactor);
            string? enumName = ReadStringProperty(store, ref PkeyDeviceEnumeratorName);
            string? ifaceName = ReadStringProperty(store, ref PkeyDeviceInterfaceFriendlyName);
            string? friendlyName = ReadStringProperty(store, ref PkeyDeviceFriendlyName);
            string? deviceDesc = ReadStringProperty(store, ref PkeyDeviceDeviceDesc);
            return ClassifyEndpointTransport(enumName, formFactor, ifaceName, friendlyName, deviceDesc);
        }
        catch
        {
            return AudioSessionTransports.Unknown;
        }
        finally
        {
            if (store is not null)
            {
                try { Marshal.ReleaseComObject(store); } catch { }
            }
        }
    }

    private static uint? ReadUInt32Property(IPropertyStore store, ref PropertyKey key)
    {
        PropVariant pv = default;
        try
        {
            if (store.GetValue(ref key, out pv) != 0)
            {
                return null;
            }
            return pv.vt switch
            {
                19 => pv.uintVal, // VT_UI4
                3 => unchecked((uint)pv.intVal), // VT_I4
                _ => null,
            };
        }
        catch
        {
            return null;
        }
        finally
        {
            try { _ = PropVariantClear(ref pv); } catch { }
        }
    }

    private static string? ReadStringProperty(IPropertyStore store, ref PropertyKey key)
    {
        PropVariant pv = default;
        try
        {
            if (store.GetValue(ref key, out pv) != 0 || pv.vt != 31 || pv.ptr == IntPtr.Zero) // VT_LPWSTR
            {
                return null;
            }
            return Marshal.PtrToStringUni(pv.ptr);
        }
        catch
        {
            return null;
        }
        finally
        {
            try { _ = PropVariantClear(ref pv); } catch { }
        }
    }

    /// <summary>
    /// Enqueues an audio endpoint change event (used by the CoreAudio COM callback and xUnit tests).
    /// </summary>
    public void ReportChange(AudioDeviceChangeKind kind, string? deviceId, uint newState = 0)
    {
        if (_disposed)
        {
            return;
        }

        string id = deviceId ?? string.Empty;
        string? newTransport = null;
        if (kind is AudioDeviceChangeKind.Added or AudioDeviceChangeKind.DefaultChanged
            || (kind == AudioDeviceChangeKind.StateChanged && newState == DeviceStateActive))
        {
            newTransport = ResolveEndpointTransport(id);
        }
        else if (kind == AudioDeviceChangeKind.Removed)
        {
            // Keep cached transport for the event before pruning it so EvaluateRouteChange knows what vanished.
            lock (_lock)
            {
                _deviceTransports.TryGetValue(id.Trim(), out newTransport);
            }
        }

        AudioDeviceChangeEvent ev;
        lock (_lock)
        {
            if (_disposed) return;
            string? prevId = _lastDefaultDeviceId;
            string prevTransport = _lastDefaultTransport;

            if (kind == AudioDeviceChangeKind.DefaultChanged)
            {
                string resolvedNew = NormalizeTransport(newTransport);
                ev = new AudioDeviceChangeEvent(
                    kind,
                    id,
                    DateTimeOffset.UtcNow,
                    newState,
                    PreviousDeviceId: prevId,
                    PreviousTransport: prevTransport,
                    NewTransport: resolvedNew);
                _lastDefaultDeviceId = string.IsNullOrWhiteSpace(id) ? null : id.Trim();
                _lastDefaultTransport = resolvedNew;
            }
            else if (kind == AudioDeviceChangeKind.ServiceRestarted)
            {
                ev = new AudioDeviceChangeEvent(
                    kind,
                    id,
                    DateTimeOffset.UtcNow,
                    newState,
                    PreviousDeviceId: prevId,
                    PreviousTransport: prevTransport,
                    NewTransport: null);
            }
            else
            {
                ev = new AudioDeviceChangeEvent(
                    kind,
                    id,
                    DateTimeOffset.UtcNow,
                    newState,
                    PreviousDeviceId: prevId,
                    PreviousTransport: prevTransport,
                    NewTransport: newTransport);
                if (kind == AudioDeviceChangeKind.Removed && !string.IsNullOrWhiteSpace(id))
                {
                    _deviceTransports.Remove(id.Trim());
                }
            }

            if (_debounceMs == 0)
            {
                // Fire outside lock below.
            }
            else
            {
                // Preserve real active-device disconnects unless superseded by an equally meaningful disconnect
                // (e.g., DefaultChanged bt->speaker which also emits reloadMpvAo + resyncWebAudio) or ServiceRestarted.
                bool pendingIsActive = _pendingEvent is not null && IsActiveDisconnectEvent(_pendingEvent);
                bool evIsActive = IsActiveDisconnectEvent(ev);
                bool evIsDefaultDisconnect = evIsActive && ev.Kind == AudioDeviceChangeKind.DefaultChanged;
                bool evIsServiceRestart = ev.Kind == AudioDeviceChangeKind.ServiceRestarted;
                if (_pendingEvent is null || !pendingIsActive || evIsServiceRestart || evIsDefaultDisconnect || evIsActive)
                {
                    _pendingEvent = ev;
                }
                if (_debounceTimer is null)
                {
                    _debounceTimer = new Timer(FlushPending, null, _debounceMs, Timeout.Infinite);
                }
                else
                {
                    _debounceTimer.Change(_debounceMs, Timeout.Infinite);
                }
                return;
            }
        }

        DeviceChanged?.Invoke(this, ev);
    }

    private void FlushPending(object? state)
    {
        AudioDeviceChangeEvent? ev;
        lock (_lock)
        {
            ev = _pendingEvent;
            _pendingEvent = null;
        }
        if (ev is not null && !_disposed)
        {
            DeviceChanged?.Invoke(this, ev);
        }
    }

    public static string FormatOsdMessage(AudioDeviceChangeEvent ev) => ev.Kind switch
    {
        AudioDeviceChangeKind.Added => LocalizedStrings.Get("audio_deviceAddedToast", "Audio device connected"),
        AudioDeviceChangeKind.Removed => LocalizedStrings.Get("audio_deviceRemovedToast", "Audio device disconnected"),
        AudioDeviceChangeKind.DefaultChanged => LocalizedStrings.Get("audio_deviceDefaultChangedToast", "Audio output changed"),
        AudioDeviceChangeKind.ServiceRestarted => LocalizedStrings.Get("audio_serviceRestartedToast", "Audio service restarted"),
        _ => LocalizedStrings.Get("audio_deviceUpdatedToast", "Audio devices updated"),
    };

    private void CleanupCom()
    {
        if (!OperatingSystem.IsWindows())
        {
            return;
        }
        var enumerator = _enumerator;
        var client = _client;
        _enumerator = null;
        _client = null;
        IsMonitoring = false;
        if (enumerator is not null)
        {
            if (client is not null)
            {
                try { enumerator.UnregisterEndpointNotificationCallback(client); } catch { }
            }
            try { Marshal.ReleaseComObject(enumerator); } catch { }
        }
    }

    public void Dispose()
    {
        lock (_lock)
        {
            if (_disposed) return;
            _disposed = true;
            _pendingEvent = null;
            _debounceTimer?.Dispose();
            _debounceTimer = null;
        }
        if (OperatingSystem.IsWindows())
        {
            CleanupCom();
        }
    }

    [DllImport("ole32.dll")]
    private static extern int CoCreateInstance(
        [MarshalAs(UnmanagedType.LPStruct)] Guid rclsid,
        IntPtr pUnkOuter,
        uint dwClsContext,
        [MarshalAs(UnmanagedType.LPStruct)] Guid riid,
        [MarshalAs(UnmanagedType.IUnknown)] out object? ppv);

    [DllImport("ole32.dll")]
    private static extern int PropVariantClear(ref PropVariant pvar);

    [StructLayout(LayoutKind.Sequential)]
    private struct PropertyKey
    {
        public Guid fmtid;
        public uint pid;
    }

    [StructLayout(LayoutKind.Explicit, Size = 24)]
    private struct PropVariant
    {
        [FieldOffset(0)] public ushort vt;
        [FieldOffset(8)] public int intVal;
        [FieldOffset(8)] public uint uintVal;
        [FieldOffset(8)] public IntPtr ptr;
    }

    [ComImport]
    [Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IPropertyStore
    {
        [PreserveSig]
        int GetCount(out uint cProps);

        [PreserveSig]
        int GetAt(uint iProp, out PropertyKey pkey);

        [PreserveSig]
        int GetValue(ref PropertyKey key, out PropVariant pv);

        [PreserveSig]
        int SetValue(ref PropertyKey key, ref PropVariant propvar);

        [PreserveSig]
        int Commit();
    }

    [ComImport]
    [Guid("D666063F-1587-4E43-81F1-B948E807363F")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDevice
    {
        [PreserveSig]
        int Activate(ref Guid iid, uint dwClsCtx, IntPtr pActivationParams, out IntPtr ppInterface);

        [PreserveSig]
        int OpenPropertyStore(int stgmAccess, out IPropertyStore ppProperties);

        [PreserveSig]
        int GetId([MarshalAs(UnmanagedType.LPWStr)] out string ppstrId);

        [PreserveSig]
        int GetState(out uint pdwState);
    }

    [ComImport]
    [Guid("7991EEC9-7E89-4D85-8390-6C703CEC60C0")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMNotificationClient
    {
        [PreserveSig]
        int OnDeviceStateChanged([MarshalAs(UnmanagedType.LPWStr)] string pwstrDeviceId, uint dwNewState);

        [PreserveSig]
        int OnDeviceAdded([MarshalAs(UnmanagedType.LPWStr)] string pwstrDeviceId);

        [PreserveSig]
        int OnDeviceRemoved([MarshalAs(UnmanagedType.LPWStr)] string pwstrDeviceId);

        [PreserveSig]
        int OnDefaultDeviceChanged(int flow, int role, [MarshalAs(UnmanagedType.LPWStr)] string? pwstrDefaultDeviceId);

        [PreserveSig]
        int OnPropertyValueChanged([MarshalAs(UnmanagedType.LPWStr)] string pwstrDeviceId, PropertyKey key);
    }

    [ComImport]
    [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDeviceEnumerator
    {
        [PreserveSig]
        int EnumAudioEndpoints(int dataFlow, uint dwStateMask, out IntPtr ppDevices);

        [PreserveSig]
        int GetDefaultAudioEndpoint(int dataFlow, int role, out IntPtr ppEndpoint);

        [PreserveSig]
        int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string pwstrId, out IntPtr ppDevice);

        [PreserveSig]
        int RegisterEndpointNotificationCallback(IMMNotificationClient pClient);

        [PreserveSig]
        int UnregisterEndpointNotificationCallback(IMMNotificationClient pClient);
    }

    [ComVisible(true)]
    [ClassInterface(ClassInterfaceType.None)]
    private sealed class NotificationClient(AudioDeviceMonitorService owner) : IMMNotificationClient
    {
        public int OnDeviceStateChanged(string pwstrDeviceId, uint dwNewState)
        {
            owner.ReportChange(AudioDeviceChangeKind.StateChanged, pwstrDeviceId, dwNewState);
            return 0;
        }

        public int OnDeviceAdded(string pwstrDeviceId)
        {
            owner.ReportChange(AudioDeviceChangeKind.Added, pwstrDeviceId);
            return 0;
        }

        public int OnDeviceRemoved(string pwstrDeviceId)
        {
            owner.ReportChange(AudioDeviceChangeKind.Removed, pwstrDeviceId);
            return 0;
        }

        public int OnDefaultDeviceChanged(int flow, int role, string? pwstrDefaultDeviceId)
        {
            if (flow == EDataFlowRender && role is ERoleConsole or ERoleMultimedia)
            {
                owner.ReportChange(AudioDeviceChangeKind.DefaultChanged, pwstrDefaultDeviceId);
            }
            return 0;
        }

        public int OnPropertyValueChanged(string pwstrDeviceId, PropertyKey key) => 0;
    }
}

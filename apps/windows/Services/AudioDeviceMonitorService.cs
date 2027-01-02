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
public sealed partial class AudioDeviceMonitorService : IDisposable
{
    private const uint ClsCtxAll = 0x17;
    private const int EDataFlowRender = 0;
    private const int ERoleConsole = 0;
    private const int ERoleMultimedia = 1;
    private const int StgmRead = 0;
    private const string WasapiRenderPrefix = "{0.0.0.00000000}.";

    private const uint DeviceStateActive = 0x1;
    private const uint DeviceStateDisabled = 0x2;
    private const uint DeviceStateNotPresent = 0x4;
    private const uint DeviceStateUnplugged = 0x8;

    private const uint FormFactorDigitalAudioDisplayDevice = 9;
    private const uint FormFactorRemoteNetworkDevice = 0;

    private const int HrElementNotFound = unchecked((int)0x80070490);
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
    private readonly Queue<(AudioDeviceChangeKind Kind, string? DeviceId, uint NewState)> _rawCallbackQueue = new();
    private bool _rawCallbackDrainActive;
    private long _defaultDeviceGeneration;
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
            long seedGen;
            lock (_lock)
            {
                seedGen = _defaultDeviceGeneration;
            }
            var initialDefault = ReadCurrentDefaultEndpoint(enumerator);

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
            if (initialDefault is { } def)
            {
                SeedDefaultDeviceIfGenerationMatches(def.Id, def.Transport, seedGen);
            }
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
            _defaultDeviceGeneration++;
            ApplyDefaultSeedLocked(deviceId, normalizedTransport);
        }
    }

    private void SeedDefaultDeviceIfGenerationMatches(string deviceId, string transport, long expectedGeneration)
    {
        string normalizedTransport = NormalizeTransport(transport);
        lock (_lock)
        {
            if (_defaultDeviceGeneration != expectedGeneration) return;
            ApplyDefaultSeedLocked(deviceId, normalizedTransport);
        }
    }

    private void ApplyDefaultSeedLocked(string? deviceId, string normalizedTransport)
    {
        _lastDefaultDeviceId = string.IsNullOrWhiteSpace(deviceId) ? null : deviceId.Trim();
        _lastDefaultTransport = normalizedTransport;
        if (!string.IsNullOrWhiteSpace(_lastDefaultDeviceId))
        {
            _deviceTransports[TransportCacheKey(_lastDefaultDeviceId)] = normalizedTransport;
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
            _deviceTransports[TransportCacheKey(deviceId)] = NormalizeTransport(transport);
        }
    }

    private static string TransportCacheKey(string deviceId) =>
        CanonicalizeDeviceId(deviceId) ?? deviceId.Trim();

    /// <summary>
    /// Canonicalizes mpv WASAPI device names (<c>wasapi/{GUID}</c>) and CoreAudio render endpoint IDs
    /// (<c>{0.0.0.00000000}.{GUID}</c>) to lowercase <c>{GUID}</c> so route matching and Rust checks agree.
    /// </summary>
    public static string? CanonicalizeDeviceId(string? deviceId)
    {
        if (string.IsNullOrWhiteSpace(deviceId)) return null;
        string trimmed = deviceId.Trim();
        if (string.Equals(trimmed, "auto", StringComparison.OrdinalIgnoreCase)) return "auto";
        return TryExtractWasapiGuid(trimmed, out Guid guid)
            ? guid.ToString("B").ToLowerInvariant()
            : trimmed;
    }

    public static bool DeviceIdsMatch(string? left, string? right)
    {
        string? a = CanonicalizeDeviceId(left);
        string? b = CanonicalizeDeviceId(right);
        return a is not null && b is not null && string.Equals(a, b, StringComparison.OrdinalIgnoreCase);
    }

    private static string ToWasapiRenderEndpointId(string deviceId)
    {
        string trimmed = deviceId.Trim();
        if (trimmed.StartsWith(WasapiRenderPrefix, StringComparison.OrdinalIgnoreCase)) return trimmed;
        return TryExtractWasapiGuid(trimmed, out Guid guid)
            ? $"{WasapiRenderPrefix}{guid.ToString("B").ToLowerInvariant()}"
            : trimmed;
    }

    private static bool TryExtractWasapiGuid(string value, out Guid guid)
    {
        guid = Guid.Empty;
        if (value.StartsWith("wasapi/", StringComparison.OrdinalIgnoreCase))
        {
            return Guid.TryParse(value["wasapi/".Length..], out guid);
        }
        if (value.StartsWith(WasapiRenderPrefix, StringComparison.OrdinalIgnoreCase))
        {
            return Guid.TryParse(value[WasapiRenderPrefix.Length..], out guid);
        }
        return Guid.TryParse(value, out guid);
    }

    public bool? IsEndpointPresent(string? deviceId)
    {
        if (!OperatingSystem.IsWindows() || string.IsNullOrWhiteSpace(deviceId)) return null;
        string trimmed = deviceId.Trim();
        if (string.Equals(trimmed, "auto", StringComparison.OrdinalIgnoreCase)) return null;
        var enumerator = _enumerator;
        if (enumerator is null) return null;

        IntPtr epPtr = IntPtr.Zero;
        try
        {
            int hr = enumerator.GetDevice(ToWasapiRenderEndpointId(trimmed), out epPtr);
            if (IsAudioServiceRestartHResult(hr)) return null;
            if (hr == HrElementNotFound) return false;
            if (hr != 0 || epPtr == IntPtr.Zero) return null;
            if (Marshal.GetObjectForIUnknown(epPtr) is IMMDevice device)
            {
                try
                {
                    return device.GetState(out uint state) == 0 ? state == DeviceStateActive : null;
                }
                finally
                {
                    Marshal.ReleaseComObject(device);
                }
            }
            return null;
        }
        catch
        {
            return null;
        }
        finally
        {
            if (epPtr != IntPtr.Zero) Marshal.Release(epPtr);
        }
    }

    private static string NormalizeTransport(string? transport) => transport?.Trim() switch
    {
        AudioSessionTransports.Bluetooth => AudioSessionTransports.Bluetooth,
        AudioSessionTransports.Usb => AudioSessionTransports.Usb,
        AudioSessionTransports.Display => AudioSessionTransports.Display,
        AudioSessionTransports.AirPlay => AudioSessionTransports.AirPlay,
        AudioSessionTransports.BuiltIn => AudioSessionTransports.BuiltIn,
        AudioSessionTransports.Virtual => AudioSessionTransports.Virtual,
        _ => AudioSessionTransports.Unknown,
    };

    private static bool IsAudioServiceRestartHResult(int hr) =>
        hr is HrAudclntServiceNotRunning or HrRpcServerUnavailable or HrRpcCallFailed or HrRpcServerDied;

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
                        _deviceTransports[TransportCacheKey(trimmed)] = queried;
                    }
                    return queried;
                }
            }
        }
        lock (_lock)
        {
            return _deviceTransports.TryGetValue(TransportCacheKey(trimmed), out string? cached)
                ? cached
                : AudioSessionTransports.Unknown;
        }
    }

    private static (string Id, string Transport)? ReadCurrentDefaultEndpoint(IMMDeviceEnumerator enumerator)
    {
        if (!OperatingSystem.IsWindows())
        {
            return null;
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
                return null;
            }
            if (Marshal.GetObjectForIUnknown(epPtr) is IMMDevice device)
            {
                try
                {
                    if (device.GetId(out string id) == 0 && !string.IsNullOrWhiteSpace(id))
                    {
                        return (id, ReadDeviceTransport(device));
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
        return null;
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
    /// Enqueues a raw CoreAudio callback without performing COM calls or releasing endpoint references
    /// on the WASAPI notification thread (#55).
    /// </summary>
    internal void EnqueueFromCallback(AudioDeviceChangeKind kind, string? deviceId, uint newState = 0)
    {
        bool scheduleDrain = false;
        lock (_lock)
        {
            if (_disposed) return;
            if (kind == AudioDeviceChangeKind.DefaultChanged)
            {
                _defaultDeviceGeneration++;
            }
            _rawCallbackQueue.Enqueue((kind, deviceId, newState));
            if (!_rawCallbackDrainActive)
            {
                _rawCallbackDrainActive = true;
                scheduleDrain = true;
            }
        }
        if (scheduleDrain)
        {
            ThreadPool.QueueUserWorkItem(_ => DrainRawCallbackQueue());
        }
    }

    private void DrainRawCallbackQueue()
    {
        while (true)
        {
            (AudioDeviceChangeKind Kind, string? DeviceId, uint NewState) item;
            lock (_lock)
            {
                if (_disposed || _rawCallbackQueue.Count == 0)
                {
                    _rawCallbackDrainActive = false;
                    return;
                }
                item = _rawCallbackQueue.Dequeue();
            }
            try
            {
                ReportChange(item.Kind, item.DeviceId, item.NewState);
            }
            catch (Exception ex)
            {
                System.Diagnostics.Debug.WriteLine($"AudioDeviceMonitorService callback drain failed: {ex.Message}");
            }
        }
    }

    /// <summary>
    /// Enqueues an audio endpoint change event (used by background callback drain and xUnit tests).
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
                if (!string.IsNullOrWhiteSpace(id))
                {
                    _deviceTransports.TryGetValue(TransportCacheKey(id), out newTransport);
                }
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
                _defaultDeviceGeneration++;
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
                    _deviceTransports.Remove(TransportCacheKey(id));
                }
            }

            if (_debounceMs == 0)
            {
                // Fire outside lock below.
            }
            else
            {
                _pendingEvent = SelectPendingEvent(_pendingEvent, ev);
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
            _rawCallbackQueue.Clear();
            _rawCallbackDrainActive = false;
            _debounceTimer?.Dispose();
            _debounceTimer = null;
        }
        if (OperatingSystem.IsWindows())
        {
            CleanupCom();
        }
    }
}

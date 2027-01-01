using System.Globalization;
using System.Runtime.InteropServices;
using System.Text.Json;
using Scena.Windows.Models;

namespace Scena.Windows.Services;

/// <summary>
/// Real libmpv-2.dll media player engine supporting native Direct3D 11 GPU Video output
/// (<c>MPV_RENDER_API_TYPE_D3D11</c> + <c>gpu-next</c>/<c>gpu</c> into WinUI 3 <c>SwapChainPanel</c>,
/// with automatic <c>sw-dynamic</c> fallback) and lightweight AudioOnly output for Podcasts.
/// </summary>
public sealed unsafe partial class MpvPlayerService : IDisposable
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
    };

    private const ulong ObsPause = 1;
    private const ulong ObsTimePos = 2;
    private const ulong ObsDuration = 3;
    private const ulong ObsHwdec = 4;
    private const ulong ObsWidth = 5;
    private const ulong ObsHeight = 6;
    private const ulong ObsTitle = 7;
    private const ulong ObsPausedForCache = 8;
    private const ulong ObsCacheBufferingState = 9;
    private const ulong ObsCacheSpeed = 10;
    private const ulong ObsDisplayWidth = 11;
    private const ulong ObsDisplayHeight = 12;

    private readonly object _handleLock = new();
    private readonly object _deadlineLock = new();
    private readonly object _stateLock = new();
    private readonly object _frameLock = new();
    private readonly MpvRenderMode _mode;
    private readonly AutoResetEvent _renderSignal = new(false);
    private readonly MpvNative.MpvRenderUpdateFn _renderUpdateCallback;

    private IntPtr _mpv;
    private IntPtr _renderCtx;
    private D3D11GpuRenderer? _gpuRenderer;
    private string? _activeMpvRenderer;
    private long _swFrameCount;
    private int _forceGpuRedraw;
    private bool _reportedDeviceLost;
    private Thread? _eventThread;
    private Thread? _renderThread;
    private volatile bool _stopping;
    private volatile bool _deferredTerminate;
    private int _activeWorkers;
    private int _nativeFreed;
    private int _signalDisposed;
    private bool _disposed;

    private byte* _alignedSurface;
    private nuint _alignedCapacity;
    private byte[] _frameWriteBuffer = [];
    private byte[] _frameReadyBuffer = [];
    private int _targetWidth = 1280;
    private int _targetHeight = 720;
    private int _latestFrameWidth;
    private int _latestFrameHeight;
    private int _latestFrameStride;
    private bool _hasPendingFrame;
    private bool _suppressEofAutoNext;
    private bool _isPrivateSession;
    private bool _hasObservedBufferState;
    private bool _startupWaitReleased;
    private int _hasRenderedFrameForLoad;
    private int _videoRestoreAttempts;
    private bool _isRestoringVideoOutput;
    private long _loadGeneration;
    private CancellationTokenSource? _startupDeadlineCts;
    private string _activeAudioDevice = "auto";
    private readonly CropDetectStabilityFilter _cropFilter = new();
    private volatile bool _autoCropEnabled;
    private int _rawVideoWidth;
    private int _rawVideoHeight;
    private int _outDisplayWidth;
    private int _outDisplayHeight;
    private int _lastEmittedDisplayWidth;
    private int _lastEmittedDisplayHeight;
    private double _lastCropSampleTimePos = -1;
    private bool _videoFlipH;
    private bool _videoFlipV;
    private CropRectPx? _activeCropRect;

    public const double MinSpeed = 0.25;
    public const double MaxSpeed = 4.0;
    public const long MinAudioDelayMs = -5000;
    public const long MaxAudioDelayMs = 5000;
    public const double MinAudioDelaySeconds = -5.0;
    public const double MaxAudioDelaySeconds = 5.0;

    public static double ClampSpeed(double speed) =>
        double.IsFinite(speed) ? Math.Clamp(speed, MinSpeed, MaxSpeed) : 1.0;

    public static long ClampAudioDelayMs(long delayMs) =>
        Math.Clamp(delayMs, MinAudioDelayMs, MaxAudioDelayMs);

    public static double ClampAudioDelayMs(double delayMs) =>
        double.IsFinite(delayMs) ? Math.Clamp(delayMs, MinAudioDelayMs, MaxAudioDelayMs) : 0.0;

    public string ActiveAudioDevice => _activeAudioDevice;

    private MpvStateSnapshot _state = new();

    public BandwidthMemoryStore BandwidthMemory { get; } = new(BandwidthMemoryStore.GetDefaultFilePath());
    public bool IsPrivateSession
    {
        get => _isPrivateSession;
        set => _isPrivateSession = value;
    }

    public const int MinRenderWidth = 160;
    public const int MinRenderHeight = 90;
    public const int MaxRenderWidth = 3840;
    public const int MaxRenderHeight = 2160;

    public bool IsAvailable { get; private set; }
    public string? UnavailableReason { get; private set; }
    public ulong ApiVersion { get; private set; }
    public string? ResolvedLibraryPath => MpvNative.ResolvedLibraryPath;
    public MpvRenderMode Mode => _mode;
    public string ActiveRenderBackend { get; private set; } = "none";
    public string? RenderFallbackReason { get; private set; }
    public bool IsGpuRenderActive => _gpuRenderer is not null && !_disposed;
    public string? RenderAdapterName => _gpuRenderer?.AdapterName;
    public string? RenderFeatureLevel => _gpuRenderer is not null ? D3D11GpuRenderer.FormatFeatureLevel(_gpuRenderer.FeatureLevel) : null;
    public string? RenderMpvRenderer => _activeMpvRenderer;
    public long RenderedFrameCount => _gpuRenderer?.RenderedFrameCount ?? Interlocked.Read(ref _swFrameCount);
    public int SwapChainWidth => _gpuRenderer?.SwapChainWidth ?? 0;
    public int SwapChainHeight => _gpuRenderer?.SwapChainHeight ?? 0;
    public float SwapChainScale => _gpuRenderer?.SwapChainScale ?? 1.0f;
    public bool IsHdrSwapChain => _gpuRenderer?.IsHdrSwapChain ?? false;
    public bool HdrOutputSupported => _gpuRenderer?.OutputSupportsHdr10 ?? false;
    public uint SwapChainFormat => _gpuRenderer?.SwapChainFormat ?? 0;
    public string SwapChainFormatName => _gpuRenderer?.SwapChainFormatName ?? "none";
    public int RenderTargetWidth => Volatile.Read(ref _targetWidth);
    public int RenderTargetHeight => Volatile.Read(ref _targetHeight);

    public MpvStateSnapshot State
    {
        get
        {
            lock (_stateLock)
            {
                return _state;
            }
        }
    }

    public event EventHandler<MpvStateSnapshot>? StateChanged;
    public event EventHandler? FrameAvailable;
    public event EventHandler? RenderTelemetryChanged;
    public event EventHandler? TracksChanged;
    public event EventHandler<string>? FileLoaded;
    public event EventHandler<string>? EndOfFileReached;
    public event EventHandler<string>? PlaybackError;
    public event EventHandler<VideoDisplaySizeEventArgs>? VideoDisplaySizeChanged;
    public event EventHandler<CropRectPx?>? AutoCropRectChanged;

    public bool IsAutoCropBlackBarsEnabled => _autoCropEnabled;
    public CropRectPx? ActiveCropRect => _activeCropRect;

    public MpvPlayerService(MpvRenderMode mode = MpvRenderMode.Video, int initialWidth = 1280, int initialHeight = 720)
    {
        _mode = mode;
        _targetWidth = ClampEven(initialWidth, MinRenderWidth, MaxRenderWidth);
        _targetHeight = ClampEven(initialHeight, MinRenderHeight, MaxRenderHeight);
        _renderUpdateCallback = OnRenderUpdate;

        if (!MpvNative.TryProbeAvailability(out ulong apiVersion, out string? probeError))
        {
            IsAvailable = false;
            UnavailableReason = probeError;
            return;
        }
        ApiVersion = apiVersion;

        try
        {
            InitializeCore();
            IsAvailable = true;
        }
        catch (Exception ex)
        {
            IsAvailable = false;
            UnavailableReason = $"Failed to initialize libmpv-2.dll: {ex.Message}";
            ShutdownNative();
        }
    }

    private static int ClampEven(int value, int min, int max)
    {
        int clamped = Math.Clamp(value, min, max);
        return clamped - (clamped % 2);
    }

    private void InitializeCore()
    {
        _mpv = MpvNative.mpv_create();
        if (_mpv == IntPtr.Zero)
        {
            throw new InvalidOperationException("mpv_create() returned null.");
        }

        // Core options set before mpv_initialize
        MpvNative.SetOptionString(_mpv, "terminal", "no");
        MpvNative.SetOptionString(_mpv, "msg-level", "all=warn");
        MpvNative.SetOptionString(_mpv, "idle", "yes");
        MpvNative.SetOptionString(_mpv, "keep-open", "no");
        MpvNative.SetOptionString(_mpv, "audio-client-name", "Scena");
        MpvNative.SetOptionString(_mpv, "input-default-bindings", "no");
        MpvNative.SetOptionString(_mpv, "input-vo-keyboard", "no");
        MpvNative.SetOptionString(_mpv, "osd-level", "0");
        MpvNative.SetOptionString(_mpv, "sub-auto", "no"); // Subtitles parsed via Rust spina_kernel.dll overlay
        MpvNative.SetOptionString(_mpv, "volume-max", "200");
        MpvNative.SetOptionString(_mpv, "video-timing-offset", "0");

        if (_mode == MpvRenderMode.AudioOnly)
        {
            MpvNative.SetOptionString(_mpv, "vid", "no");
            MpvNative.SetOptionString(_mpv, "vo", "null");
            MpvNative.SetOptionString(_mpv, "audio-display", "no");
        }
        else
        {
            // d3d11va decodes directly on the shared ID3D11Device (zero-copy) when D3D11 render API is active,
            // and automatically falls back to software decode when the adapter lacks hardware decoding.
            bool forceSw = D3D11GpuRenderer.IsForceSoftwareRenderRequested();
            MpvNative.SetOptionString(_mpv, "vo", "libmpv");
            MpvNative.SetOptionString(_mpv, "hwdec", forceSw ? "d3d11va-copy" : "d3d11va");
            MpvNative.SetOptionString(_mpv, "hwdec-codecs", "all");
            MpvNative.SetOptionString(_mpv, "video-sync", "audio");
            MpvNative.SetOptionString(_mpv, "sub-visibility", "no");
            MpvNative.SetOptionString(_mpv, "tone-mapping", "bt.2446a");
            MpvNative.SetOptionString(_mpv, "icc-profile-auto", "yes");
            MpvNative.SetOptionString(_mpv, "target-colorspace-hint", "yes");
            MpvNative.SetOptionString(_mpv, "hdr-compute-peak", "yes");
        }

        int initRc = MpvNative.mpv_initialize(_mpv);
        if (initRc < 0)
        {
            throw new InvalidOperationException($"mpv_initialize failed: {MpvNative.GetErrorString(initRc)}");
        }

        MpvNative.ObserveProperty(_mpv, ObsPause, "pause", MpvNative.MpvFormatFlag);
        MpvNative.ObserveProperty(_mpv, ObsTimePos, "time-pos", MpvNative.MpvFormatDouble);
        MpvNative.ObserveProperty(_mpv, ObsDuration, "duration", MpvNative.MpvFormatDouble);
        MpvNative.ObserveProperty(_mpv, ObsHwdec, "hwdec-current", MpvNative.MpvFormatString);
        MpvNative.ObserveProperty(_mpv, ObsWidth, "width", MpvNative.MpvFormatInt64);
        MpvNative.ObserveProperty(_mpv, ObsHeight, "height", MpvNative.MpvFormatInt64);
        MpvNative.ObserveProperty(_mpv, ObsDisplayWidth, "video-out-params/dw", MpvNative.MpvFormatInt64);
        MpvNative.ObserveProperty(_mpv, ObsDisplayHeight, "video-out-params/dh", MpvNative.MpvFormatInt64);
        MpvNative.ObserveProperty(_mpv, ObsTitle, "media-title", MpvNative.MpvFormatString);
        MpvNative.ObserveProperty(_mpv, ObsPausedForCache, "paused-for-cache", MpvNative.MpvFormatFlag);
        MpvNative.ObserveProperty(_mpv, ObsCacheBufferingState, "cache-buffering-state", MpvNative.MpvFormatInt64);
        MpvNative.ObserveProperty(_mpv, ObsCacheSpeed, "cache-speed", MpvNative.MpvFormatInt64);

        if (_mode == MpvRenderMode.AudioOnly)
        {
            ActiveRenderBackend = "audio-only";
            RenderFallbackReason = null;
        }
        else
        {
            if (!TryInitializeD3D11RenderContext())
            {
                // Keep playback functional on headless hosts or when SCENA_FORCE_SW_RENDER=1 is set.
                MpvNative.SetPropertyString(_mpv, "hwdec", "d3d11va-copy");
                ActiveRenderBackend = D3D11GpuRenderer.BackendSwDynamic;
                _activeMpvRenderer = "sw";
                InitializeSwRenderContext();
            }

            MpvNative.mpv_render_context_set_update_callback(_renderCtx, _renderUpdateCallback, IntPtr.Zero);
            RenderTelemetryChanged?.Invoke(this, EventArgs.Empty);

            _renderThread = new Thread(RenderLoop)
            {
                IsBackground = true,
                Name = _gpuRenderer is not null ? "Scena.MpvD3D11Render" : "Scena.MpvSwRender",
            };
            Interlocked.Increment(ref _activeWorkers);
            _renderThread.Start();
        }

        _eventThread = new Thread(EventLoop)
        {
            IsBackground = true,
            Name = "Scena.MpvEvents",
        };
        Interlocked.Increment(ref _activeWorkers);
        _eventThread.Start();
    }

    private bool TryInitializeD3D11RenderContext()
    {
        if (D3D11GpuRenderer.IsForceSoftwareRenderRequested())
        {
            RenderFallbackReason = D3D11GpuRenderer.ResolveBackendDecision(forceSoftware: true, d3d11Available: false).FallbackReason;
            return false;
        }

        var gpu = D3D11GpuRenderer.TryCreate(out string? d3dError);
        if (gpu is null)
        {
            RenderFallbackReason = d3dError ?? "Direct3D 11 device creation failed; using dynamic-size software render.";
            return false;
        }

        IntPtr apiTypePtr = Marshal.StringToCoTaskMemUTF8(MpvNative.MpvRenderApiTypeD3D11);
        MpvNative.MpvD3D11InitParams initParams = new() { Device = gpu.DeviceHandle };
        MpvNative.MpvRenderParam* createParams = stackalloc MpvNative.MpvRenderParam[4];
        createParams[0] = new MpvNative.MpvRenderParam
        {
            Type = MpvNative.MpvRenderParamApiType,
            Data = apiTypePtr,
        };
        createParams[1] = new MpvNative.MpvRenderParam
        {
            Type = MpvNative.MpvRenderParamD3D11InitParams,
            Data = (IntPtr)(&initParams),
        };
        createParams[3] = new MpvNative.MpvRenderParam
        {
            Type = MpvNative.MpvRenderParamInvalid,
            Data = IntPtr.Zero,
        };
        string? lastError = null;
        try
        {
            string[] candidates = [MpvNative.MpvRenderRendererGpuNext, MpvNative.MpvRenderRendererGpu];
            foreach (string rendererName in candidates)
            {
                IntPtr rendererPtr = Marshal.StringToCoTaskMemUTF8(rendererName);
                try
                {
                    createParams[2] = new MpvNative.MpvRenderParam
                    {
                        Type = MpvNative.MpvRenderParamRenderer,
                        Data = rendererPtr,
                    };

                    int rc = MpvNative.mpv_render_context_create(out IntPtr rctx, _mpv, (IntPtr)createParams);
                    if (rc >= 0 && rctx != IntPtr.Zero)
                    {
                        _renderCtx = rctx;
                        _gpuRenderer = gpu;
                        _activeMpvRenderer = rendererName;
                        var decision = D3D11GpuRenderer.ResolveBackendDecision(forceSoftware: false, d3d11Available: true, rendererName);
                        ActiveRenderBackend = decision.BackendId;
                        RenderFallbackReason = null;
                        return true;
                    }
                    lastError = $"mpv_render_context_create(d3d11, {rendererName}) failed: {MpvNative.GetErrorString(rc)}";
                }
                finally
                {
                    Marshal.FreeCoTaskMem(rendererPtr);
                }
            }
        }
        finally
        {
            Marshal.FreeCoTaskMem(apiTypePtr);
        }

        gpu.Dispose();
        RenderFallbackReason = lastError ?? "libmpv-2.dll does not support MPV_RENDER_API_TYPE_D3D11; using dynamic-size software render.";
        return false;
    }

    private void InitializeSwRenderContext()
    {
        IntPtr apiTypePtr = Marshal.StringToCoTaskMemUTF8(MpvNative.MpvRenderApiTypeSw);
        try
        {
            MpvNative.MpvRenderParam* createParams = stackalloc MpvNative.MpvRenderParam[2];
            createParams[0] = new MpvNative.MpvRenderParam
            {
                Type = MpvNative.MpvRenderParamApiType,
                Data = apiTypePtr,
            };
            createParams[1] = new MpvNative.MpvRenderParam
            {
                Type = MpvNative.MpvRenderParamInvalid,
                Data = IntPtr.Zero,
            };

            int rc = MpvNative.mpv_render_context_create(out _renderCtx, _mpv, (IntPtr)createParams);
            if (rc < 0 || _renderCtx == IntPtr.Zero)
            {
                throw new InvalidOperationException($"mpv_render_context_create(sw) failed: {MpvNative.GetErrorString(rc)}");
            }
        }
        finally
        {
            Marshal.FreeCoTaskMem(apiTypePtr);
        }
    }

    private void OnWorkerExited()
    {
        if (Interlocked.Decrement(ref _activeWorkers) == 0 && _deferredTerminate)
        {
            FreeNativeHandlesAndSignal();
        }
    }

    private void FreeNativeHandlesAndSignal()
    {
        if (Interlocked.Exchange(ref _nativeFreed, 1) != 0)
        {
            return;
        }
        lock (_handleLock)
        {
            if (_renderCtx != IntPtr.Zero)
            {
                MpvNative.mpv_render_context_free(_renderCtx);
                _renderCtx = IntPtr.Zero;
            }
            if (_mpv != IntPtr.Zero)
            {
                MpvNative.mpv_terminate_destroy(_mpv);
                _mpv = IntPtr.Zero;
            }
            // Per render_d3d11.h, release the D3D11 device strictly after mpv_render_context_free & mpv_terminate_destroy.
            _gpuRenderer?.Dispose();
            _gpuRenderer = null;
        }
        if (Interlocked.Exchange(ref _signalDisposed, 1) == 0)
        {
            _renderSignal.Dispose();
        }
    }

    private void ShutdownNative()
    {
        _stopping = true;
        Interlocked.Increment(ref _loadGeneration);
        CancelStartupDeadline();
        BandwidthMemory.Flush();
        SafeSetRenderSignal();

        // Stop playback immediately before waiting on worker threads.
        lock (_handleLock)
        {
            if (_mpv != IntPtr.Zero)
            {
                try
                {
                    _suppressEofAutoNext = true;
                    MpvNative.Command(_mpv, "stop");
                }
                catch { }
                try
                {
                    MpvNative.mpv_wakeup(_mpv);
                }
                catch { }
            }
        }

        bool renderExited = _renderThread is null || _renderThread.Join(TimeSpan.FromSeconds(2));
        bool eventExited = _eventThread is null || _eventThread.Join(TimeSpan.FromSeconds(2));
        if (renderExited)
        {
            _renderThread = null;
        }
        if (eventExited)
        {
            _eventThread = null;
        }

        if (renderExited && eventExited && Volatile.Read(ref _activeWorkers) == 0)
        {
            FreeNativeHandlesAndSignal();
            return;
        }

        // Defer native free onto the last exiting worker so handles are never leaked or freed while in use.
        _deferredTerminate = true;
        if (Volatile.Read(ref _activeWorkers) == 0)
        {
            FreeNativeHandlesAndSignal();
        }
        else
        {
            System.Diagnostics.Debug.WriteLine(
                $"MpvPlayerService teardown deferred native free until workers exit (renderExited={renderExited}, eventExited={eventExited}).");
        }
    }

    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }
        _disposed = true;
        ShutdownNative();
    }
}

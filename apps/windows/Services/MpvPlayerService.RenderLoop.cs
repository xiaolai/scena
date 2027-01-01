using System.Globalization;
using System.Runtime.InteropServices;
using System.Text.Json;
using Scena.Windows.Models;

namespace Scena.Windows.Services;

public sealed unsafe partial class MpvPlayerService
{
    public bool AttachSwapChainPanel(IntPtr swapChainPanelNativePtr, double logicalWidth, double logicalHeight, double rasterizationScale)
    {
        var gpu = _gpuRenderer;
        if (gpu is null || _disposed)
        {
            return false;
        }
        bool ok = gpu.AttachSwapChainPanel(swapChainPanelNativePtr, logicalWidth, logicalHeight, rasterizationScale);
        if (ok)
        {
            // Force a repaint so paused videos immediately draw onto the freshly attached/recreated swapchain.
            Interlocked.Exchange(ref _forceGpuRedraw, 1);
            SafeSetRenderSignal();
            RenderTelemetryChanged?.Invoke(this, EventArgs.Empty);
        }
        return ok;
    }

    public void DetachSwapChainPanel(IntPtr swapChainPanelNativePtr)
    {
        _gpuRenderer?.DetachSwapChainPanel(swapChainPanelNativePtr);
    }

    public void SetSwapChainSize(double logicalWidth, double logicalHeight, double rasterizationScale)
    {
        var gpu = _gpuRenderer;
        if (gpu is not null)
        {
            int prevW = gpu.SwapChainWidth;
            int prevH = gpu.SwapChainHeight;
            float prevScale = gpu.SwapChainScale;
            if (gpu.Resize(logicalWidth, logicalHeight, rasterizationScale))
            {
                if (gpu.HasPendingResize || gpu.SwapChainWidth != prevW || gpu.SwapChainHeight != prevH || Math.Abs(gpu.SwapChainScale - prevScale) > 0.001f)
                {
                    Interlocked.Exchange(ref _forceGpuRedraw, 1);
                    SafeSetRenderSignal();
                }
            }
        }
        else
        {
            double safeScale = double.IsFinite(rasterizationScale) && rasterizationScale > 0 ? rasterizationScale : 1.0;
            SetRenderSize((int)Math.Round(logicalWidth * safeScale), (int)Math.Round(logicalHeight * safeScale));
        }
    }

    private void SafeSetRenderSignal()
    {
        if (Volatile.Read(ref _signalDisposed) != 0)
        {
            return;
        }
        try
        {
            _renderSignal.Set();
        }
        catch (ObjectDisposedException)
        {
            // Ignore race if teardown disposed the wait handle concurrently.
        }
    }

    private void OnRenderUpdate(IntPtr cbCtx)
    {
        if (!_stopping)
        {
            SafeSetRenderSignal();
        }
    }

    public void SetRenderSize(int width, int height)
    {
        if (_mode != MpvRenderMode.Video)
        {
            return;
        }
        int w = ClampEven(width, MinRenderWidth, MaxRenderWidth);
        int h = ClampEven(height, MinRenderHeight, MaxRenderHeight);
        if (w == Volatile.Read(ref _targetWidth) && h == Volatile.Read(ref _targetHeight))
        {
            return;
        }
        Volatile.Write(ref _targetWidth, w);
        Volatile.Write(ref _targetHeight, h);
        SafeSetRenderSignal();
    }

    /// <summary>
    /// Copies the latest decoded BGRA frame into a caller-owned buffer under lock so the render loop
    /// can never mutate pixels concurrently with UI upload (zero tearing across frames).
    /// </summary>
    public bool TryCopyLatestFrame(ref byte[] destination, out int width, out int height, out int stride)
    {
        lock (_frameLock)
        {
            if (!_hasPendingFrame || _latestFrameWidth <= 0 || _latestFrameHeight <= 0)
            {
                width = 0;
                height = 0;
                stride = 0;
                return false;
            }
            width = _latestFrameWidth;
            height = _latestFrameHeight;
            stride = _latestFrameStride;
            int required = stride * height;
            if (destination.Length != required)
            {
                destination = new byte[required];
            }
            Buffer.BlockCopy(_frameReadyBuffer, 0, destination, 0, required);
            _hasPendingFrame = false;
            return true;
        }
    }

    private void RenderLoop()
    {
        var gpu = _gpuRenderer;
        if (gpu is not null)
        {
            RunD3D11RenderLoop(gpu);
            return;
        }
        RunSoftwareRenderLoop();
    }

    private void RunD3D11RenderLoop(D3D11GpuRenderer gpu)
    {
        int skipFlag = 1;
        IntPtr skipParamsPtr = Marshal.AllocHGlobal(Marshal.SizeOf<MpvNative.MpvRenderParam>() * 2);
        IntPtr fboPtr = Marshal.AllocHGlobal(Marshal.SizeOf<MpvNative.MpvD3D11Fbo>());
        IntPtr renderParamsPtr = Marshal.AllocHGlobal(Marshal.SizeOf<MpvNative.MpvRenderParam>() * 2);
        IntPtr skipFlagPtr = Marshal.AllocHGlobal(sizeof(int));

        try
        {
            Marshal.WriteInt32(skipFlagPtr, skipFlag);
            MpvNative.MpvRenderParam* skipParams = (MpvNative.MpvRenderParam*)skipParamsPtr;
            skipParams[0] = new MpvNative.MpvRenderParam
            {
                Type = MpvNative.MpvRenderParamSkipRendering,
                Data = skipFlagPtr,
            };
            skipParams[1] = new MpvNative.MpvRenderParam
            {
                Type = MpvNative.MpvRenderParamInvalid,
                Data = IntPtr.Zero,
            };

            MpvNative.MpvRenderParam* renderParams = (MpvNative.MpvRenderParam*)renderParamsPtr;
            renderParams[0] = new MpvNative.MpvRenderParam
            {
                Type = MpvNative.MpvRenderParamD3D11Fbo,
                Data = fboPtr,
            };
            renderParams[1] = new MpvNative.MpvRenderParam
            {
                Type = MpvNative.MpvRenderParamInvalid,
                Data = IntPtr.Zero,
            };

            while (!_stopping)
            {
                _renderSignal.WaitOne(100);
                if (_stopping)
                {
                    break;
                }

                IntPtr renderCtx = _renderCtx;
                if (renderCtx == IntPtr.Zero)
                {
                    continue;
                }

                ulong flags = MpvNative.mpv_render_context_update(renderCtx);
                bool attached = gpu.IsSwapChainAttached;
                if (!attached)
                {
                    if (D3D11GpuRenderer.ShouldSkipUnattachedFrame(flags, attached))
                    {
                        _ = MpvNative.mpv_render_context_render(renderCtx, skipParamsPtr);
                    }
                    continue;
                }

                bool forceRedraw = Interlocked.Exchange(ref _forceGpuRedraw, 0) != 0;
                if (!D3D11GpuRenderer.ShouldRenderGpuFrame(flags, forceRedraw, attached))
                {
                    continue;
                }

                bool ok = gpu.RenderFrame(backBufferTex =>
                {
                    Marshal.WriteIntPtr(fboPtr, backBufferTex);
                    return MpvNative.mpv_render_context_render(renderCtx, renderParamsPtr);
                }, out _, out int presentHr);

                if (!ok && forceRedraw && !gpu.IsDeviceLost)
                {
                    // Re-arm redraw if a transient resize/attach race prevented presenting the forced repaint.
                    Interlocked.Exchange(ref _forceGpuRedraw, 1);
                }

                bool hasNewFrame = (flags & MpvNative.MpvRenderUpdateFrame) != 0;
                if (ok)
                {
                    bool firstFrameForLoad = false;
                    if (hasNewFrame && State.IsLoaded && Interlocked.Exchange(ref _hasRenderedFrameForLoad, 1) == 0)
                    {
                        firstFrameForLoad = true;
                        if (!State.IsBuffering)
                        {
                            CancelStartupDeadline();
                        }
                    }
                    long count = gpu.RenderedFrameCount;
                    if (firstFrameForLoad || count == 1 || count % 30 == 0)
                    {
                        RenderTelemetryChanged?.Invoke(this, EventArgs.Empty);
                    }
                }
                else if (gpu.IsDeviceLost && !_reportedDeviceLost)
                {
                    _reportedDeviceLost = true;
                    PlaybackError?.Invoke(this, $"Direct3D 11 device lost (HRESULT 0x{presentHr:X8}). Reopen playback to recover.");
                    break;
                }
            }
        }
        finally
        {
            Marshal.FreeHGlobal(skipFlagPtr);
            Marshal.FreeHGlobal(renderParamsPtr);
            Marshal.FreeHGlobal(fboPtr);
            Marshal.FreeHGlobal(skipParamsPtr);
            OnWorkerExited();
        }
    }

    private void RunSoftwareRenderLoop()
    {
        IntPtr fmtPtr = Marshal.StringToCoTaskMemUTF8("bgr0");
        int* sizeArr = stackalloc int[2];
        MpvNative.MpvRenderParam* renderParams = stackalloc MpvNative.MpvRenderParam[5];
        try
        {
            while (!_stopping)
            {
                _renderSignal.WaitOne(100);
                if (_stopping)
                {
                    break;
                }

                IntPtr renderCtx = _renderCtx;
                if (renderCtx == IntPtr.Zero)
                {
                    continue;
                }

                ulong flags = MpvNative.mpv_render_context_update(renderCtx);
                if ((flags & MpvNative.MpvRenderUpdateFrame) == 0)
                {
                    continue;
                }

                int w = Volatile.Read(ref _targetWidth);
                int h = Volatile.Read(ref _targetHeight);
                if (w <= 0 || h <= 0)
                {
                    continue;
                }

                // 64-byte aligned stride for fast SIMD scaling inside libmpv.
                int stride = (w * 4 + 63) & ~63;
                nuint neededBytes = (nuint)(stride * h);
                if (_alignedSurface == null || _alignedCapacity < neededBytes)
                {
                    if (_alignedSurface != null)
                    {
                        NativeMemory.AlignedFree(_alignedSurface);
                    }
                    _alignedSurface = (byte*)NativeMemory.AlignedAlloc(neededBytes, 64);
                    _alignedCapacity = neededBytes;
                }

                sizeArr[0] = w;
                sizeArr[1] = h;
                nuint strideVal = (nuint)stride;

                renderParams[0] = new MpvNative.MpvRenderParam { Type = MpvNative.MpvRenderParamSwSize, Data = (IntPtr)sizeArr };
                renderParams[1] = new MpvNative.MpvRenderParam { Type = MpvNative.MpvRenderParamSwFormat, Data = fmtPtr };
                renderParams[2] = new MpvNative.MpvRenderParam { Type = MpvNative.MpvRenderParamSwStride, Data = (IntPtr)(&strideVal) };
                renderParams[3] = new MpvNative.MpvRenderParam { Type = MpvNative.MpvRenderParamSwPointer, Data = (IntPtr)_alignedSurface };
                renderParams[4] = new MpvNative.MpvRenderParam { Type = MpvNative.MpvRenderParamInvalid, Data = IntPtr.Zero };

                int rc = MpvNative.mpv_render_context_render(renderCtx, (IntPtr)renderParams);
                if (rc < 0)
                {
                    continue;
                }

                int compactStride = w * 4;
                int totalCompact = compactStride * h;
                if (_frameWriteBuffer.Length != totalCompact)
                {
                    _frameWriteBuffer = new byte[totalCompact];
                }
                fixed (byte* dstBase = _frameWriteBuffer)
                {
                    for (int y = 0; y < h; y++)
                    {
                        byte* srcRow = _alignedSurface + (y * stride);
                        byte* dstRow = dstBase + (y * compactStride);
                        Buffer.MemoryCopy(srcRow, dstRow, compactStride, compactStride);
                        // Stamp opaque alpha=0xFF because bgr0 leaves byte 3 uninitialized.
                        for (int x = 3; x < compactStride; x += 4)
                        {
                            dstRow[x] = 0xFF;
                        }
                    }
                }
                lock (_frameLock)
                {
                    (_frameReadyBuffer, _frameWriteBuffer) = (_frameWriteBuffer, _frameReadyBuffer);
                    _latestFrameWidth = w;
                    _latestFrameHeight = h;
                    _latestFrameStride = compactStride;
                    _hasPendingFrame = true;
                }

                bool firstFrameForLoad = false;
                if (State.IsLoaded && Interlocked.Exchange(ref _hasRenderedFrameForLoad, 1) == 0)
                {
                    firstFrameForLoad = true;
                    if (!State.IsBuffering)
                    {
                        CancelStartupDeadline();
                    }
                }
                long swCount = Interlocked.Increment(ref _swFrameCount);
                if (firstFrameForLoad || swCount == 1 || swCount % 30 == 0)
                {
                    RenderTelemetryChanged?.Invoke(this, EventArgs.Empty);
                }
                FrameAvailable?.Invoke(this, EventArgs.Empty);
            }
        }
        finally
        {
            Marshal.FreeCoTaskMem(fmtPtr);
            if (_alignedSurface != null)
            {
                NativeMemory.AlignedFree(_alignedSurface);
                _alignedSurface = null;
                _alignedCapacity = 0;
            }
            OnWorkerExited();
        }
    }

    private void EventLoop()
    {
        try
        {
            while (!_stopping)
            {
                IntPtr mpv = _mpv;
                if (mpv == IntPtr.Zero)
                {
                    break;
                }

                IntPtr evPtr = MpvNative.mpv_wait_event(mpv, 0.25);
                if (evPtr == IntPtr.Zero)
                {
                    continue;
                }

                var ev = Marshal.PtrToStructure<MpvNative.MpvEvent>(evPtr);
                switch (ev.EventId)
                {
                    case MpvNative.MpvEventNone:
                        continue;
                    case MpvNative.MpvEventShutdown:
                        return;
                    case MpvNative.MpvEventFileLoaded:
                        RefreshTrackCodecs(mpv);
                        TracksChanged?.Invoke(this, EventArgs.Empty);
                        FileLoaded?.Invoke(this, State.CurrentSource ?? string.Empty);
                        break;
                    case MpvNative.MpvEventVideoReconfig:
                        RefreshTrackCodecs(mpv);
                        break;
                    case MpvNative.MpvEventEndFile:
                        if (ev.Data != IntPtr.Zero)
                        {
                            var end = Marshal.PtrToStructure<MpvNative.MpvEventEndFileData>(ev.Data);
                            bool resetForEnd = end.Reason == MpvNative.MpvEndFileReasonError
                                || (end.Reason == MpvNative.MpvEndFileReasonEof && !_suppressEofAutoNext);
                            if (resetForEnd)
                            {
                                lock (_handleLock)
                                {
                                    _rawVideoWidth = 0;
                                    _rawVideoHeight = 0;
                                    _outDisplayWidth = 0;
                                    _outDisplayHeight = 0;
                                    _lastEmittedDisplayWidth = 0;
                                    _lastEmittedDisplayHeight = 0;
                                    _lastCropSampleTimePos = -1;
                                    ResetAutoCropLocked(includeCropDetect: false);
                                }
                            }
                            if (end.Reason == MpvNative.MpvEndFileReasonError)
                            {
                                string errMsg = MpvNative.GetErrorString(end.Error);
                                CancelStartupDeadline();
                                _hasObservedBufferState = false;
                                BandwidthMemory.Flush();
                                UpdateState(s => CloneWith(s, isLoaded: false, isPlaying: false, isPaused: true, position: 0, isBuffering: false, bufferPercent: 0, cacheSpeedBps: 0));
                                PlaybackError?.Invoke(this, $"Playback error: {errMsg}");
                            }
                            else if (end.Reason == MpvNative.MpvEndFileReasonEof && !_suppressEofAutoNext)
                            {
                                string finishedSrc = State.CurrentSource ?? string.Empty;
                                CancelStartupDeadline();
                                _hasObservedBufferState = false;
                                BandwidthMemory.Flush();
                                UpdateState(s => CloneWith(s, isLoaded: false, isPlaying: false, isPaused: true, position: 0, isBuffering: false, bufferPercent: 0, cacheSpeedBps: 0));
                                EndOfFileReached?.Invoke(this, finishedSrc);
                            }
                        }
                        break;
                    case MpvNative.MpvEventPropertyChange:
                        HandlePropertyChange(ev);
                        break;
                }
            }
        }
        finally
        {
            OnWorkerExited();
        }
    }

    private void RefreshTrackCodecs(IntPtr mpv)
    {
        string? vcodec = MpvNative.GetPropertyString(mpv, "video-codec");
        string? acodec = MpvNative.GetPropertyString(mpv, "audio-codec-name");
        string? hwdec = MpvNative.GetPropertyString(mpv, "hwdec-current");
        UpdateState(s => CloneWith(
            s,
            videoCodec: vcodec ?? s.VideoCodec,
            audioCodec: acodec ?? s.AudioCodec,
            hwdec: string.IsNullOrWhiteSpace(hwdec) ? "sw" : hwdec));
        int dw = 0;
        int dh = 0;
        lock (_handleLock)
        {
            if (_mpv != IntPtr.Zero && !_disposed)
            {
                TryReadDisplayDimensionsLocked(_mpv, out dw, out dh);
            }
        }
        if (dw > 0 && dh > 0)
        {
            ApplyDisplayDimensions(dw, dh);
        }
    }

    private static void TryReadDisplayDimensionsLocked(IntPtr mpv, out int dw, out int dh)
    {
        dw = 0;
        dh = 0;
        if (MpvNative.TryGetPropertyInt64(mpv, "video-out-params/dw", out long rawDw) && rawDw > 0)
        {
            dw = (int)rawDw;
        }
        if (MpvNative.TryGetPropertyInt64(mpv, "video-out-params/dh", out long rawDh) && rawDh > 0)
        {
            dh = (int)rawDh;
        }
    }

    private void ApplyDisplayDimensions(int dw, int dh)
    {
        if (dw <= 0 || dh <= 0)
        {
            return;
        }
        _outDisplayWidth = dw;
        _outDisplayHeight = dh;
        UpdateState(s => s.VideoWidth == dw && s.VideoHeight == dh
            ? s
            : CloneWith(s, videoWidth: dw, videoHeight: dh));
        if (dw != _lastEmittedDisplayWidth || dh != _lastEmittedDisplayHeight)
        {
            _lastEmittedDisplayWidth = dw;
            _lastEmittedDisplayHeight = dh;
            VideoDisplaySizeChanged?.Invoke(this, new VideoDisplaySizeEventArgs(dw, dh));
        }
    }

    private void TrySampleAutoCrop(double timePos)
    {
        if (!_autoCropEnabled || _mode != MpvRenderMode.Video || _disposed || !State.IsPlaying)
        {
            return;
        }
        if (_lastCropSampleTimePos >= 0 && Math.Abs(timePos - _lastCropSampleTimePos) < 0.04)
        {
            return;
        }
        _lastCropSampleTimePos = timePos;

        CropRectPx? changedCrop = null;
        bool shouldEmit = false;
        lock (_handleLock)
        {
            if (_mpv == IntPtr.Zero || _disposed || !_autoCropEnabled)
            {
                return;
            }
            string? metaJson = MpvNative.GetPropertyString(_mpv, $"vf-metadata/{CropDetectStabilityFilter.FilterLabel}");
            if (!CropDetectStabilityFilter.TryParseCropDetectMetadata(metaJson, out var candidate))
            {
                return;
            }
            int fw = _rawVideoWidth;
            int fh = _rawVideoHeight;
            if ((fw <= 0 || fh <= 0)
                && MpvNative.TryGetPropertyInt64(_mpv, "width", out long w)
                && MpvNative.TryGetPropertyInt64(_mpv, "height", out long h)
                && w > 0 && h > 0)
            {
                fw = (int)w;
                fh = (int)h;
                _rawVideoWidth = fw;
                _rawVideoHeight = fh;
            }
            if (!_cropFilter.Feed(candidate, fw, fh, out var stableCrop))
            {
                return;
            }
            string cropExpr = CropDetectStabilityFilter.FormatMpvVideoCrop(stableCrop, fw, fh);
            _ = MpvNative.SetPropertyString(_mpv, "video-crop", cropExpr);
            changedCrop = string.IsNullOrEmpty(cropExpr) ? null : stableCrop;
            _activeCropRect = changedCrop;
            shouldEmit = true;
        }
        if (shouldEmit)
        {
            AutoCropRectChanged?.Invoke(this, changedCrop);
        }
    }

    private void HandlePropertyChange(MpvNative.MpvEvent ev)
    {
        if (ev.Data == IntPtr.Zero)
        {
            return;
        }
        var prop = Marshal.PtrToStructure<MpvNative.MpvEventProperty>(ev.Data);
        if (prop.Data == IntPtr.Zero || prop.Format == MpvNative.MpvFormatNone)
        {
            return;
        }

        switch (ev.ReplyUserdata)
        {
            case ObsPause when prop.Format == MpvNative.MpvFormatFlag:
                bool paused = Marshal.ReadInt32(prop.Data) != 0;
                bool wasPaused = State.IsPaused;
                UpdateState(s => CloneWith(s, isPaused: paused, isPlaying: s.IsLoaded && !paused));
                if (wasPaused && !paused)
                {
                    RestoreVideoTrackIfNeeded(forceRedrawOnResume: true);
                }
                break;
            case ObsTimePos when prop.Format == MpvNative.MpvFormatDouble:
                double pos = *(double*)prop.Data;
                if (double.IsFinite(pos))
                {
                    UpdateState(s => CloneWith(s, position: Math.Max(0, pos)));
                    TrySampleAutoCrop(pos);
                }
                break;
            case ObsDuration when prop.Format == MpvNative.MpvFormatDouble:
                double dur = *(double*)prop.Data;
                if (double.IsFinite(dur))
                {
                    UpdateState(s => CloneWith(s, duration: Math.Max(0, dur)));
                }
                break;
            case ObsWidth when prop.Format == MpvNative.MpvFormatInt64:
                int width = (int)Math.Max(0, *(long*)prop.Data);
                _rawVideoWidth = width;
                if (_outDisplayWidth <= 0)
                {
                    UpdateState(s => CloneWith(s, videoWidth: width));
                }
                break;
            case ObsHeight when prop.Format == MpvNative.MpvFormatInt64:
                int height = (int)Math.Max(0, *(long*)prop.Data);
                _rawVideoHeight = height;
                if (_outDisplayHeight <= 0)
                {
                    UpdateState(s => CloneWith(s, videoHeight: height));
                }
                break;
            case ObsDisplayWidth when prop.Format == MpvNative.MpvFormatInt64:
            case ObsDisplayHeight when prop.Format == MpvNative.MpvFormatInt64:
                int dispW = 0;
                int dispH = 0;
                lock (_handleLock)
                {
                    if (_mpv != IntPtr.Zero && !_disposed)
                    {
                        TryReadDisplayDimensionsLocked(_mpv, out dispW, out dispH);
                    }
                }
                if (dispW > 0 && dispH > 0)
                {
                    ApplyDisplayDimensions(dispW, dispH);
                }
                break;
            case ObsHwdec when prop.Format == MpvNative.MpvFormatString:
                IntPtr strPtr = Marshal.ReadIntPtr(prop.Data);
                string hw = strPtr != IntPtr.Zero ? (Marshal.PtrToStringUTF8(strPtr) ?? "sw") : "sw";
                UpdateState(s => CloneWith(s, hwdec: string.IsNullOrWhiteSpace(hw) || hw == "no" ? "sw" : hw));
                break;
            case ObsTitle when prop.Format == MpvNative.MpvFormatString:
                IntPtr tPtr = Marshal.ReadIntPtr(prop.Data);
                string title = tPtr != IntPtr.Zero ? (Marshal.PtrToStringUTF8(tPtr) ?? string.Empty) : string.Empty;
                if (!string.IsNullOrWhiteSpace(title))
                {
                    UpdateState(s => CloneWith(s, title: title));
                }
                break;
            case ObsPausedForCache when prop.Format == MpvNative.MpvFormatFlag:
                if (StreamStartupPolicy.IsRemoteHttpUri(State.CurrentSource))
                {
                    bool buffering = Marshal.ReadInt32(prop.Data) != 0;
                    if (!buffering && Volatile.Read(ref _hasRenderedFrameForLoad) != 0)
                    {
                        CancelStartupDeadline();
                    }
                    UpdateState(s => CloneWith(s, isBuffering: buffering, bufferPercent: buffering ? s.BufferPercent : 0));
                }
                break;
            case ObsCacheBufferingState when prop.Format == MpvNative.MpvFormatInt64:
                if (StreamStartupPolicy.IsRemoteHttpUri(State.CurrentSource))
                {
                    _hasObservedBufferState = true;
                    int pct = (int)Math.Clamp(*(long*)prop.Data, 0, 100);
                    UpdateState(s => CloneWith(s, bufferPercent: pct));
                }
                break;
            case ObsCacheSpeed when prop.Format == MpvNative.MpvFormatInt64:
                if (StreamStartupPolicy.IsRemoteHttpUri(State.CurrentSource))
                {
                    double bytesPerSec = *(long*)prop.Data;
                    double bps = bytesPerSec * 8.0;
                    var snap = State;
                    if (StreamStartupPolicy.ShouldRecordCacheSpeedSample(snap.IsBuffering, _hasObservedBufferState, snap.BufferPercent, bps))
                    {
                        string? host = StreamStartupPolicy.ExtractHost(snap.CurrentSource);
                        BandwidthMemory.RecordSample(host, bps, isPrivate: _isPrivateSession);
                        UpdateState(s => CloneWith(s, cacheSpeedBps: bps));
                    }
                }
                break;
        }
    }

    private void UpdateState(Func<MpvStateSnapshot, MpvStateSnapshot> transform)
    {
        MpvStateSnapshot next;
        lock (_stateLock)
        {
            next = transform(_state);
            _state = next;
        }
        StateChanged?.Invoke(this, next);
    }

    private static MpvStateSnapshot CloneWith(
        MpvStateSnapshot s,
        bool? isLoaded = null,
        bool? isPlaying = null,
        bool? isPaused = null,
        double? position = null,
        double? duration = null,
        double? volume = null,
        double? speed = null,
        bool? isMuted = null,
        bool? isLooping = null,
        int? videoWidth = null,
        int? videoHeight = null,
        string? hwdec = null,
        string? videoCodec = null,
        string? audioCodec = null,
        string? title = null,
        string? source = null,
        bool? isBuffering = null,
        int? bufferPercent = null,
        double? cacheSpeedBps = null) => new()
        {
            IsLoaded = isLoaded ?? s.IsLoaded,
            IsPlaying = isPlaying ?? s.IsPlaying,
            IsPaused = isPaused ?? s.IsPaused,
            PositionSeconds = position ?? s.PositionSeconds,
            DurationSeconds = duration ?? s.DurationSeconds,
            VolumePercent = volume ?? s.VolumePercent,
            Speed = speed ?? s.Speed,
            IsMuted = isMuted ?? s.IsMuted,
            IsLooping = isLooping ?? s.IsLooping,
            VideoWidth = videoWidth ?? s.VideoWidth,
            VideoHeight = videoHeight ?? s.VideoHeight,
            HwdecCurrent = hwdec ?? s.HwdecCurrent,
            VideoCodec = videoCodec ?? s.VideoCodec,
            AudioCodec = audioCodec ?? s.AudioCodec,
            MediaTitle = title ?? s.MediaTitle,
            CurrentSource = source ?? s.CurrentSource,
            IsBuffering = isBuffering ?? s.IsBuffering,
            BufferPercent = bufferPercent ?? s.BufferPercent,
            CacheSpeedBps = cacheSpeedBps ?? s.CacheSpeedBps,
        };
}

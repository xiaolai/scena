using System.Runtime.InteropServices;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Scena.Windows.Services;
using Scena.Windows.Views;
using Windows.Graphics;
using WinRT.Interop;

namespace Scena.Windows;

public sealed partial class MainWindow
{
    private const uint WmSizing = 0x0214;
    private const uint WmEnterSizeMove = 0x0231;
    private const uint WmExitSizeMove = 0x0232;
    private static readonly UIntPtr WindowFitSubclassId = new(0x5343_4E41); // "SCNA"

    private delegate IntPtr SubclassProcDelegate(
        IntPtr hWnd,
        uint uMsg,
        UIntPtr wParam,
        IntPtr lParam,
        UIntPtr uIdSubclass,
        UIntPtr dwRefData);

    [StructLayout(LayoutKind.Sequential)]
    private struct Win32Rect
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Win32Point
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct WindowPlacement
    {
        public uint Length;
        public uint Flags;
        public uint ShowCmd;
        public Win32Point PtMinPosition;
        public Win32Point PtMaxPosition;
        public Win32Rect RcNormalPosition;
    }

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetWindowRect(IntPtr hWnd, out Win32Rect lpRect);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetClientRect(IntPtr hWnd, out Win32Rect lpRect);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetWindowPlacement(IntPtr hWnd, ref WindowPlacement lpwndpl);

    [DllImport("comctl32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetWindowSubclass(
        IntPtr hWnd,
        SubclassProcDelegate pfnSubclass,
        UIntPtr uIdSubclass,
        UIntPtr dwRefData);

    [DllImport("comctl32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool RemoveWindowSubclass(
        IntPtr hWnd,
        SubclassProcDelegate pfnSubclass,
        UIntPtr uIdSubclass);

    [DllImport("comctl32.dll")]
    private static extern IntPtr DefSubclassProc(
        IntPtr hWnd,
        uint uMsg,
        UIntPtr wParam,
        IntPtr lParam);

    private readonly WindowGeometryTracker _windowGeometryTracker = new();
    private SubclassProcDelegate? _windowFitSubclassProc;
    private IntPtr _windowFitHwnd;
    private bool _windowFitSubclassInstalled;
    private bool _isApplyingProgrammaticResize;
    private WindowFitRect? _expectedProgrammaticRect;
    private long _programmaticIgnoreUntilTicks;
    private WindowFitRect? _resizeAnchorRect;
    private double? _lastFittedRatio;
    private double? _preferredStageArea;
    private double _lastAppliedLeftChromePx;
    private double _lastAppliedRightChromePx;
    private bool _wasOnCinemaRoute;
    private bool _windowFitEventsSubscribed;

    private void InitializeWindowFit(IntPtr hwnd)
    {
        _windowFitHwnd = hwnd;
        _services.CinemaPlayer.SetAutoCropBlackBars(_services.Preferences.Current.AutoCropBlackBars);

        if (!_windowFitEventsSubscribed)
        {
            _services.CinemaPlayer.VideoDisplaySizeChanged += OnCinemaVideoDisplaySizeChanged;
            _services.CinemaPlayer.AutoCropRectChanged += OnCinemaAutoCropRectChanged;
            _services.CinemaPlayer.StateChanged += OnCinemaPlayerStateChangedForWindowFit;
            _services.PreferencesChanged += OnWindowFitPreferencesChanged;
            NavView.PaneOpened += OnNavPaneStateChanged;
            NavView.PaneClosed += OnNavPaneStateChanged;
            NavView.DisplayModeChanged += OnNavDisplayModeChanged;
            _windowFitEventsSubscribed = true;
        }

        if (OperatingSystem.IsWindows() && hwnd != IntPtr.Zero && !_windowFitSubclassInstalled)
        {
            try
            {
                _windowFitSubclassProc = WindowFitSubclassProc;
                _windowFitSubclassInstalled = SetWindowSubclass(
                    hwnd,
                    _windowFitSubclassProc,
                    WindowFitSubclassId,
                    UIntPtr.Zero);
            }
            catch (Exception ex) when (ex is DllNotFoundException or EntryPointNotFoundException)
            {
                _windowFitSubclassInstalled = false;
            }
        }

        if (TryGetCurrentWindowRect(out var rect))
        {
            _windowGeometryTracker.RecordUserBrowseRect(rect);
        }
        SyncTrackedChromeWidths();
        UpdateWindowMinimumSize();
    }

    private void TeardownWindowFit()
    {
        if (_windowFitEventsSubscribed)
        {
            _services.CinemaPlayer.VideoDisplaySizeChanged -= OnCinemaVideoDisplaySizeChanged;
            _services.CinemaPlayer.AutoCropRectChanged -= OnCinemaAutoCropRectChanged;
            _services.CinemaPlayer.StateChanged -= OnCinemaPlayerStateChangedForWindowFit;
            _services.PreferencesChanged -= OnWindowFitPreferencesChanged;
            NavView.PaneOpened -= OnNavPaneStateChanged;
            NavView.PaneClosed -= OnNavPaneStateChanged;
            NavView.DisplayModeChanged -= OnNavDisplayModeChanged;
            _windowFitEventsSubscribed = false;
        }

        if (_windowFitSubclassInstalled && _windowFitHwnd != IntPtr.Zero && _windowFitSubclassProc is not null)
        {
            try
            {
                _ = RemoveWindowSubclass(_windowFitHwnd, _windowFitSubclassProc, WindowFitSubclassId);
            }
            catch
            {
                // Ignore teardown race during window destruction.
            }
            _windowFitSubclassInstalled = false;
            _windowFitSubclassProc = null;
        }
    }

    private void HandleWindowFitAppWindowChanged(AppWindowChangedEventArgs args)
    {
        if (_isClosed)
        {
            return;
        }
        if (args.DidPresenterChange)
        {
            UpdateWindowMinimumSize();
            return;
        }
        if (!args.DidSizeChange && !args.DidPositionChange)
        {
            return;
        }
        if (_isApplyingProgrammaticResize)
        {
            return;
        }
        if (!TryGetCurrentWindowRect(out var currentRect))
        {
            return;
        }
        if (_expectedProgrammaticRect is { } expected
            && Environment.TickCount64 <= _programmaticIgnoreUntilTicks
            && WindowFitGeometryHelper.RectsApproximatelyEqual(currentRect, expected, 4.0))
        {
            return;
        }
        if (AppWindow.Presenter is not OverlappedPresenter op || op.State != OverlappedPresenterState.Restored)
        {
            return;
        }
        if (IsWindowAeroSnapped())
        {
            return;
        }

        if (_windowGeometryTracker.IsVideoFitActive)
        {
            _windowGeometryTracker.UpdateVideoFittedRect(currentRect);
            UpdatePreferredStageAreaFromRect(currentRect);
        }
        else if (!IsActiveCinemaStage())
        {
            _windowGeometryTracker.RecordUserBrowseRect(currentRect);
        }
    }

    private void HandleWindowFitRouteChanged(bool isCinema)
    {
        if (_isClosed)
        {
            return;
        }
        bool wasCinema = _wasOnCinemaRoute;
        _wasOnCinemaRoute = isCinema;
        SyncTrackedChromeWidths();
        UpdateWindowMinimumSize();

        if (isCinema)
        {
            if (_services.CinemaPlayer.State.VideoWidth > 0 && _services.CinemaPlayer.State.VideoHeight > 0)
            {
                TryFitWindowToVideo(WindowFitSizingPolicy.PreserveArea, force: false, showOsd: false);
            }
            return;
        }

        if (wasCinema)
        {
            _lastFittedRatio = null;
            if (_services.Preferences.Current.RestoreWindowOnLeaveVideo
                && _windowGeometryTracker.TryConsumeRestoreRect(out var browseRect))
            {
                if (AppWindow.Presenter is OverlappedPresenter op && op.State == OverlappedPresenterState.Restored)
                {
                    var workArea = GetCurrentWorkAreaRect();
                    var clamped = WindowFitGeometryHelper.ClampRectToWorkArea(browseRect, workArea);
                    ApplyProgrammaticWindowRect(clamped);
                }
            }
            else
            {
                _windowGeometryTracker.ClearVideoFitWithoutRestore();
            }
        }
    }

    private void OnCinemaVideoDisplaySizeChanged(object? sender, VideoDisplaySizeEventArgs e)
    {
        if (_isClosed || e.Width <= 0 || e.Height <= 0)
        {
            return;
        }
        DispatcherQueue.TryEnqueue(() =>
        {
            if (_isClosed || !IsActiveCinemaStage())
            {
                return;
            }
            TryFitWindowToVideo(WindowFitSizingPolicy.PreserveArea, force: false, showOsd: false);
        });
    }

    private void OnCinemaPlayerStateChangedForWindowFit(object? sender, Scena.Windows.Models.MpvStateSnapshot snapshot)
    {
        if (_isClosed)
        {
            return;
        }
        bool isAudioOnly = snapshot.IsLoaded
            && snapshot.VideoWidth <= 0
            && snapshot.VideoHeight <= 0
            && string.IsNullOrWhiteSpace(snapshot.VideoCodec);
        if (!isAudioOnly)
        {
            return;
        }
        DispatcherQueue.TryEnqueue(() =>
        {
            if (_isClosed || !IsActiveCinemaStage() || !_windowGeometryTracker.IsVideoFitActive)
            {
                return;
            }
            RestoreBrowseRectFromVideoFit();
        });
    }

    private void RestoreBrowseRectFromVideoFit()
    {
        _lastFittedRatio = null;
        UpdateWindowMinimumSize();
        if (_services.Preferences.Current.RestoreWindowOnLeaveVideo
            && _windowGeometryTracker.TryConsumeRestoreRect(out var browseRect))
        {
            if (AppWindow.Presenter is OverlappedPresenter op && op.State == OverlappedPresenterState.Restored)
            {
                var workArea = GetCurrentWorkAreaRect();
                var clamped = WindowFitGeometryHelper.ClampRectToWorkArea(browseRect, workArea);
                ApplyProgrammaticWindowRect(clamped);
            }
        }
        else
        {
            _windowGeometryTracker.ClearVideoFitWithoutRestore();
        }
    }

    private void OnCinemaAutoCropRectChanged(object? sender, CropRectPx? crop)
    {
        if (_isClosed)
        {
            return;
        }
        DispatcherQueue.TryEnqueue(() =>
        {
            if (_isClosed || !IsActiveCinemaStage())
            {
                return;
            }
            // Wait for mpv's video-out-params/dw,dh to reflect the new video-crop, or refit if already updated.
            TryFitWindowToVideo(WindowFitSizingPolicy.PreserveArea, force: false, showOsd: false);
        });
    }

    private void OnWindowFitPreferencesChanged(object? sender, EventArgs e)
    {
        if (_isClosed)
        {
            return;
        }
        DispatcherQueue.TryEnqueue(() =>
        {
            if (_isClosed)
            {
                return;
            }
            UpdateWindowMinimumSize();
            if (IsActiveCinemaStage())
            {
                TryFitWindowToVideo(WindowFitSizingPolicy.PreserveArea, force: false, showOsd: false);
            }
        });
    }

    private void OnNavPaneStateChanged(NavigationView sender, object args) =>
        HandleChromeColumnToggled();

    private void OnNavDisplayModeChanged(NavigationView sender, NavigationViewDisplayModeChangedEventArgs args) =>
        HandleChromeColumnToggled();

    internal void NotifyCinemaInspectorChanged(bool isVisible)
    {
        if (_isClosed)
        {
            return;
        }
        HandleChromeColumnToggled(explicitInspectorVisible: isVisible);
    }

    internal void OnCinemaVideoAspectChanged()
    {
        if (_isClosed || !IsActiveCinemaStage())
        {
            return;
        }
        string aspect = GetActiveCinemaAspectOverride();
        if (string.Equals(aspect, "fill", StringComparison.OrdinalIgnoreCase))
        {
            return;
        }
        _lastFittedRatio = null;
        TryFitWindowToVideo(WindowFitSizingPolicy.PreserveArea, force: false, showOsd: false);
    }

    internal void ToggleAutoCropBlackBarsFromShortcut()
    {
        bool next = !_services.Preferences.Current.AutoCropBlackBars;
        if (!_services.Preferences.Update(p => p.AutoCropBlackBars = next))
        {
            return;
        }
        _services.CinemaPlayer.SetAutoCropBlackBars(next);
        _services.NotifyPreferencesChanged();
        if (ContentFrame.Content is CinemaStagePage cinema)
        {
            cinema.ShowWindowFitOsd(next
                ? LocalizedStrings.Get("osd_autoCropOn", "Auto-Crop On")
                : LocalizedStrings.Get("osd_autoCropOff", "Auto-Crop Off"));
        }
    }

    internal bool TryFitWindowToVideo(
        WindowFitSizingPolicy policy = WindowFitSizingPolicy.PreserveArea,
        bool force = false,
        bool showOsd = false)
    {
        if (_isClosed || !_services.Kernel.IsAvailable)
        {
            return false;
        }
        if (ContentFrame.Content is not CinemaStagePage cinema || IsWebStageVisible)
        {
            return false;
        }
        string mode = WindowAspectFitModes.Normalize(_services.Preferences.Current.WindowAspectFitMode);
        if (!force && string.Equals(mode, WindowAspectFitModes.Off, StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }
        string rawAspect = cinema.ViewModel.VideoAspect?.Trim() ?? string.Empty;
        bool isFill = string.Equals(rawAspect, "fill", StringComparison.OrdinalIgnoreCase);
        if (!force && isFill)
        {
            return false;
        }
        string? aspectOverride = (force && isFill) || string.IsNullOrEmpty(rawAspect) || string.Equals(rawAspect, "auto", StringComparison.OrdinalIgnoreCase)
            ? null
            : rawAspect;
        if (AppWindow.Presenter is not OverlappedPresenter op || op.State != OverlappedPresenterState.Restored)
        {
            return false;
        }
        if (IsWindowAeroSnapped())
        {
            return false;
        }

        var snap = _services.CinemaPlayer.State;
        if (snap.VideoWidth <= 0 || snap.VideoHeight <= 0)
        {
            return false;
        }
        if (!TryGetCurrentWindowRect(out var currentRect))
        {
            return false;
        }

        var chromeInsets = MeasureChromeInsetsPx(cinema.ViewModel.IsInspectorVisible);
        var borderInsets = MeasureOsBorderInsetsPx();
        var workArea = GetCurrentWorkAreaRect();
        var minStageSize = ComputeMinStageSizePx(isCinema: true);

        _preferredStageArea ??= Math.Max(
            1.0,
            (currentRect.Width - chromeInsets.Left - chromeInsets.Right - borderInsets.Width)
            * (currentRect.Height - chromeInsets.Top - chromeInsets.Bottom - borderInsets.Height));

        var req = new FitVideoAspectRequest(
            VideoDw: snap.VideoWidth,
            VideoDh: snap.VideoHeight,
            RotationDeg: 0,
            AspectOverride: aspectOverride,
            CropRect: null,
            CurrentWindowRect: currentRect,
            ChromeInsets: chromeInsets,
            OsBorderInsets: borderInsets,
            WorkAreaRect: workArea,
            MinStageSize: minStageSize,
            MaxStageSize: null,
            MaxFillFraction: 0.88,
            SizingPolicy: policy.ToWireString(),
            PreferredStageArea: policy == WindowFitSizingPolicy.PreserveArea ? _preferredStageArea : null,
            LastFittedRatio: _lastFittedRatio,
            Epsilon: 0.01,
            Force: force);

        FitVideoAspectResponse resp;
        try
        {
            resp = _services.Kernel.FitVideoAspect(req);
        }
        catch
        {
            return false;
        }

        _lastFittedRatio = resp.EffectiveRatio;
        _lastAppliedLeftChromePx = chromeInsets.Left;
        _lastAppliedRightChromePx = chromeInsets.Right;

        if (!resp.ShouldResize)
        {
            return false;
        }

        _windowGeometryTracker.EnterVideoFit(currentRect, resp.TargetWindowRect);
        if (policy != WindowFitSizingPolicy.PreserveArea)
        {
            _preferredStageArea = resp.TargetStageSize.Width * resp.TargetStageSize.Height;
        }
        ApplyProgrammaticWindowRect(resp.TargetWindowRect);
        if (showOsd)
        {
            cinema.ShowWindowFitOsd(LocalizedStrings.Get("osd_windowFitted", "Window Fitted"));
        }
        return true;
    }

    private void HandleChromeColumnToggled(bool? explicitInspectorVisible = null)
    {
        if (_isClosed)
        {
            return;
        }
        UpdateWindowMinimumSize();
        if (_isApplyingProgrammaticResize)
        {
            SyncTrackedChromeWidths();
            return;
        }

        bool isCinema = IsActiveCinemaStage();
        double prevLeft = _lastAppliedLeftChromePx;
        double prevRight = _lastAppliedRightChromePx;
        var nextChrome = MeasureChromeInsetsPx(explicitInspectorVisible);
        _lastAppliedLeftChromePx = nextChrome.Left;
        _lastAppliedRightChromePx = nextChrome.Right;

        double deltaW = (nextChrome.Left - prevLeft) + (nextChrome.Right - prevRight);
        if (!isCinema || Math.Abs(deltaW) < 1.0)
        {
            return;
        }
        string mode = WindowAspectFitModes.Normalize(_services.Preferences.Current.WindowAspectFitMode);
        if (string.Equals(mode, WindowAspectFitModes.Off, StringComparison.OrdinalIgnoreCase))
        {
            return;
        }
        var snap = _services.CinemaPlayer.State;
        if (snap.VideoWidth <= 0 || snap.VideoHeight <= 0)
        {
            return;
        }
        if (AppWindow.Presenter is not OverlappedPresenter op || op.State != OverlappedPresenterState.Restored)
        {
            return;
        }
        if (IsWindowAeroSnapped() || !TryGetCurrentWindowRect(out var currentRect))
        {
            return;
        }

        var border = MeasureOsBorderInsetsPx();
        var minStage = ComputeMinStageSizePx(isCinema: true);
        double minWinW = minStage.Width + nextChrome.Left + nextChrome.Right + border.Width;
        var workArea = GetCurrentWorkAreaRect();
        var adjusted = WindowFitGeometryHelper.AdjustWidthForChromeToggle(currentRect, deltaW, minWinW, workArea);
        if (_windowGeometryTracker.IsVideoFitActive)
        {
            _windowGeometryTracker.UpdateVideoFittedRect(adjusted);
        }
        ApplyProgrammaticWindowRect(adjusted);
    }

    private IntPtr WindowFitSubclassProc(
        IntPtr hWnd,
        uint uMsg,
        UIntPtr wParam,
        IntPtr lParam,
        UIntPtr uIdSubclass,
        UIntPtr dwRefData)
    {
        if (uMsg == WmEnterSizeMove)
        {
            if (TryGetCurrentWindowRect(out var anchor))
            {
                _resizeAnchorRect = anchor;
            }
        }
        else if (uMsg == WmExitSizeMove)
        {
            _resizeAnchorRect = null;
        }
        else if (uMsg == WmSizing && lParam != IntPtr.Zero && ShouldLockResizeAspect(out double ratio, out bool inspectorVisible))
        {
            try
            {
                var proposed = Marshal.PtrToStructure<Win32Rect>(lParam);
                var proposedRect = new WindowFitRect(
                    proposed.Left,
                    proposed.Top,
                    Math.Max(1.0, proposed.Right - proposed.Left),
                    Math.Max(1.0, proposed.Bottom - proposed.Top));
                var req = new ConstrainResizeRequest(
                    ProposedWindowRect: proposedRect,
                    DraggedEdge: WindowFitGeometryHelper.MapWin32SizingEdge((int)wParam.ToUInt64()).ToWireString(),
                    EffectiveRatio: ratio,
                    ChromeInsets: MeasureChromeInsetsPx(inspectorVisible),
                    OsBorderInsets: MeasureOsBorderInsetsPx(),
                    WorkAreaRect: GetCurrentWorkAreaRect(),
                    MinStageSize: ComputeMinStageSizePx(isCinema: true),
                    MaxStageSize: null,
                    AnchorWindowRect: _resizeAnchorRect ?? proposedRect);
                var resp = _services.Kernel.ConstrainResize(req);
                var outRect = new Win32Rect
                {
                    Left = (int)Math.Round(resp.ConstrainedWindowRect.X),
                    Top = (int)Math.Round(resp.ConstrainedWindowRect.Y),
                    Right = (int)Math.Round(resp.ConstrainedWindowRect.X + resp.ConstrainedWindowRect.Width),
                    Bottom = (int)Math.Round(resp.ConstrainedWindowRect.Y + resp.ConstrainedWindowRect.Height),
                };
                Marshal.StructureToPtr(outRect, lParam, fDeleteOld: false);
                return new IntPtr(1);
            }
            catch
            {
                // Fall through to default sizing on unexpected kernel/UI race.
            }
        }

        return DefSubclassProc(hWnd, uMsg, wParam, lParam);
    }

    private bool ShouldLockResizeAspect(out double effectiveRatio, out bool inspectorVisible)
    {
        effectiveRatio = 0;
        inspectorVisible = false;
        if (_isClosed || _isApplyingProgrammaticResize || !_services.Kernel.IsAvailable)
        {
            return false;
        }
        if (ContentFrame.Content is not CinemaStagePage cinema || IsWebStageVisible)
        {
            return false;
        }
        string mode = WindowAspectFitModes.Normalize(_services.Preferences.Current.WindowAspectFitMode);
        if (!string.Equals(mode, WindowAspectFitModes.FitAndLock, StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }
        if (string.Equals(cinema.ViewModel.VideoAspect, "fill", StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }
        if (AppWindow.Presenter is not OverlappedPresenter op || op.State != OverlappedPresenterState.Restored)
        {
            return false;
        }
        var snap = _services.CinemaPlayer.State;
        if (_lastFittedRatio is > 0 && double.IsFinite(_lastFittedRatio.Value))
        {
            effectiveRatio = _lastFittedRatio.Value;
        }
        else if (snap.VideoWidth > 0 && snap.VideoHeight > 0)
        {
            effectiveRatio = (double)snap.VideoWidth / snap.VideoHeight;
        }
        else
        {
            return false;
        }
        inspectorVisible = cinema.ViewModel.IsInspectorVisible;
        return true;
    }

    private void UpdateWindowMinimumSize()
    {
        if (_isClosed || AppWindow.Presenter is not OverlappedPresenter op)
        {
            return;
        }
        bool useCompactMin = IsActiveCinemaStage() && !NavView.IsPaneOpen;
        var minStage = ComputeMinStageSizePx(isCinema: useCompactMin);
        var border = MeasureOsBorderInsetsPx();
        var chrome = MeasureChromeInsetsPx();
        int minW = (int)Math.Round(minStage.Width + border.Width + (useCompactMin ? chrome.Left + chrome.Right : 0));
        int minH = (int)Math.Round(minStage.Height + border.Height + (useCompactMin ? chrome.Top + chrome.Bottom : 0));
        op.PreferredMinimumWidth = Math.Max(1, minW);
        op.PreferredMinimumHeight = Math.Max(1, minH);
    }

    private WindowFitSize ComputeMinStageSizePx(bool isCinema)
    {
        double scale = GetWindowDpiScale();
        bool useCinemaMin = isCinema && !NavView.IsPaneOpen;
        double minW = useCinemaMin
            ? SpinaResources.Double("ScenaSpaceCinemaStageMinWidth", 380)
            : SpinaResources.Double("ScenaSpaceWindowMinWidth", 880);
        double minH = useCinemaMin
            ? SpinaResources.Double("ScenaSpaceCinemaStageMinHeight", 240)
            : SpinaResources.Double("ScenaSpaceWindowMinHeight", 560);
        return new WindowFitSize(Math.Round(minW * scale), Math.Round(minH * scale));
    }

    private WindowFitInsets MeasureChromeInsetsPx(bool? explicitInspectorVisible = null)
    {
        double scale = GetWindowDpiScale();
        double topDip = AppTitleBar.Visibility == Visibility.Visible
            ? (AppTitleBar.ActualHeight > 0 ? AppTitleBar.ActualHeight : SpinaResources.Double("ScenaSpaceToolbarHeight", 44))
            : 0;
        if (StartupInfoBar.Visibility == Visibility.Visible && StartupInfoBar.IsOpen && StartupInfoBar.ActualHeight > 0)
        {
            topDip += StartupInfoBar.ActualHeight;
        }

        double leftDip = 0;
        if (NavView.IsPaneVisible)
        {
            if (NavView.IsPaneOpen && NavView.DisplayMode == NavigationViewDisplayMode.Expanded)
            {
                leftDip = NavView.OpenPaneLength;
            }
            else if (NavView.DisplayMode == NavigationViewDisplayMode.Compact)
            {
                leftDip = NavView.CompactPaneLength;
            }
        }

        bool inspectorOpen = explicitInspectorVisible
            ?? (ContentFrame.Content is CinemaStagePage cinema && cinema.ViewModel.IsInspectorVisible);
        double rightDip = inspectorOpen && IsActiveCinemaStage()
            ? SpinaResources.Double("ScenaSpaceInspectorWidth", 288)
            : 0;

        return new WindowFitInsets(
            Math.Max(0.0, Math.Round(leftDip * scale)),
            Math.Max(0.0, Math.Round(rightDip * scale)),
            Math.Max(0.0, Math.Round(topDip * scale)),
            0.0);
    }

    private WindowFitSize MeasureOsBorderInsetsPx()
    {
        IntPtr hwnd = _windowFitHwnd != IntPtr.Zero ? _windowFitHwnd : WindowNative.GetWindowHandle(this);
        if (hwnd == IntPtr.Zero || !GetWindowRect(hwnd, out var wr) || !GetClientRect(hwnd, out var cr))
        {
            return new WindowFitSize(0, 0);
        }
        return WindowFitGeometryHelper.ComputeOsBorderInsets(
            wr.Right - wr.Left,
            wr.Bottom - wr.Top,
            cr.Right - cr.Left,
            cr.Bottom - cr.Top);
    }

    private bool TryGetCurrentWindowRect(out WindowFitRect rect)
    {
        var pos = AppWindow.Position;
        var size = AppWindow.Size;
        if (size.Width > 0 && size.Height > 0)
        {
            rect = new WindowFitRect(pos.X, pos.Y, size.Width, size.Height);
            return true;
        }
        rect = new WindowFitRect(0, 0, 0, 0);
        return false;
    }

    private WindowFitRect GetCurrentWorkAreaRect()
    {
        try
        {
            var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Nearest);
            var w = area.WorkArea;
            return new WindowFitRect(w.X, w.Y, w.Width, w.Height);
        }
        catch
        {
            return new WindowFitRect(0, 0, 1920, 1080);
        }
    }

    private bool IsWindowAeroSnapped()
    {
        IntPtr hwnd = _windowFitHwnd != IntPtr.Zero ? _windowFitHwnd : WindowNative.GetWindowHandle(this);
        if (hwnd == IntPtr.Zero || !GetWindowRect(hwnd, out var wr))
        {
            return false;
        }
        var placement = new WindowPlacement { Length = (uint)Marshal.SizeOf<WindowPlacement>() };
        if (!GetWindowPlacement(hwnd, ref placement))
        {
            return false;
        }
        try
        {
            var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Nearest);
            var work = area.WorkArea;
            var outer = area.OuterBounds;
            var offsetX = work.X - outer.X;
            var offsetY = work.Y - outer.Y;
            var winRect = new WindowFitRect(wr.Left, wr.Top, wr.Right - wr.Left, wr.Bottom - wr.Top);
            var normRect = new WindowFitRect(
                placement.RcNormalPosition.Left + offsetX,
                placement.RcNormalPosition.Top + offsetY,
                placement.RcNormalPosition.Right - placement.RcNormalPosition.Left,
                placement.RcNormalPosition.Bottom - placement.RcNormalPosition.Top);
            return WindowFitGeometryHelper.LooksAeroSnapped(
                winRect,
                normRect,
                new WindowFitRect(work.X, work.Y, work.Width, work.Height));
        }
        catch
        {
            return false;
        }
    }

    private void ApplyProgrammaticWindowRect(WindowFitRect rect)
    {
        var target = new RectInt32(
            (int)Math.Round(rect.X),
            (int)Math.Round(rect.Y),
            Math.Max(1, (int)Math.Round(rect.Width)),
            Math.Max(1, (int)Math.Round(rect.Height)));
        _isApplyingProgrammaticResize = true;
        _expectedProgrammaticRect = rect;
        _programmaticIgnoreUntilTicks = Environment.TickCount64 + 150;
        try
        {
            AppWindow.MoveAndResize(target);
        }
        finally
        {
            _isApplyingProgrammaticResize = false;
        }
    }

    private void UpdatePreferredStageAreaFromRect(WindowFitRect currentRect)
    {
        var chrome = MeasureChromeInsetsPx();
        var border = MeasureOsBorderInsetsPx();
        double stageW = currentRect.Width - chrome.Left - chrome.Right - border.Width;
        double stageH = currentRect.Height - chrome.Top - chrome.Bottom - border.Height;
        if (stageW > 1 && stageH > 1)
        {
            _preferredStageArea = stageW * stageH;
        }
    }

    private void SyncTrackedChromeWidths()
    {
        var chrome = MeasureChromeInsetsPx();
        _lastAppliedLeftChromePx = chrome.Left;
        _lastAppliedRightChromePx = chrome.Right;
    }

    private bool IsActiveCinemaStage() =>
        !IsWebStageVisible && ContentFrame.Content is CinemaStagePage;

    private string GetActiveCinemaAspectOverride() =>
        ContentFrame.Content is CinemaStagePage cinema ? cinema.ViewModel.VideoAspect : "auto";

    private double GetWindowDpiScale()
    {
        IntPtr hwnd = _windowFitHwnd != IntPtr.Zero ? _windowFitHwnd : WindowNative.GetWindowHandle(this);
        double scale = hwnd != IntPtr.Zero ? GetDpiForWindow(hwnd) / 96.0 : 1.0;
        return double.IsFinite(scale) && scale > 0 ? scale : 1.0;
    }
}

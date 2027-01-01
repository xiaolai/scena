using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media.Imaging;
using Scena.Windows.Models;
using Scena.Windows.Services;
using Windows.Graphics;
using WinRT.Interop;

namespace Scena.Windows.Views;

public sealed partial class MiniPlayerWindow : Window
{
    private const double MaxMiniDipWidth = 960.0;
    private const double MaxMiniDipHeight = 540.0;

    private readonly AppServices _services;
    private readonly Action _onExpandRequested;
    private readonly DispatcherQueue _dispatcher;
    private WriteableBitmap? _videoBitmap;
    private byte[] _uiFrameBuffer = [];
    private int _frameDispatchPending;
    private bool _gpuSurfaceAttached;
    private bool _eventsSubscribed;
    private bool _isClosed;
    private bool _isAlwaysOnTop;
    private bool _isAudioOnlyCollapsed;
    private double? _lastFittedVideoRatio;
    private double _lastVideoStageDipHeight;

    [StructLayout(LayoutKind.Sequential)]
    private struct Win32Rect
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [DllImport("User32.dll")]
    private static extern uint GetDpiForWindow(IntPtr hwnd);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetWindowRect(IntPtr hWnd, out Win32Rect lpRect);

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetClientRect(IntPtr hWnd, out Win32Rect lpRect);

    public MiniPlayerWindow(AppServices services, string activeTheme, Action onExpandRequested)
    {
        _services = services;
        _onExpandRequested = onExpandRequested;
        _dispatcher = DispatcherQueue.GetForCurrentThread();
        _isAlwaysOnTop = services.Preferences.Current.MiniPlayerAlwaysOnTop;

        InitializeComponent();
        ApplyLocalizedLabels();

        ExtendsContentIntoTitleBar = true;
        SetTitleBar(DragTitleBar);

        ConfigureWindowChrome();
        ApplyTheme(activeTheme);
        SubscribeEvents();
        SyncState(services.CinemaPlayer.State);

        Closed += (_, _) => OnWindowClosed();
    }

    private void ApplyLocalizedLabels()
    {
        string miniTitle = LocalizedStrings.Get("nav_miniPlayer", "Mini-Player");
        Title = miniTitle;

        string playPauseLabel = LocalizedStrings.Get("tray_playPause", "Play / Pause");
        ToolTipService.SetToolTip(MiniPlayPauseButton, $"{playPauseLabel} (Space)");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(MiniPlayPauseButton, playPauseLabel);

        string muteLabel = LocalizedStrings.Get("shortcuts_muteToggle", "Mute / Unmute");
        ToolTipService.SetToolTip(MiniMuteButton, $"{muteLabel} (M)");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(MiniMuteButton, muteLabel);

        string expandLabel = LocalizedStrings.Get("tray_showWindow", "Show Scena");
        ToolTipService.SetToolTip(MiniExpandButton, $"{expandLabel} (Ctrl+Shift+M)");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(MiniExpandButton, expandLabel);

        UpdatePinLabel();
    }

    private void UpdatePinLabel()
    {
        string baseLabel = LocalizedStrings.Get("settings_keepMiniOnTop", "Keep Mini-Player always on top");
        string stateLabel = _isAlwaysOnTop
            ? LocalizedStrings.Get("a11y_on", "On")
            : LocalizedStrings.Get("a11y_off", "Off");
        string pinLabel = $"{baseLabel}: {stateLabel}";
        ToolTipService.SetToolTip(MiniPinButton, pinLabel);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(MiniPinButton, pinLabel);
        MiniPinIcon.Glyph = _isAlwaysOnTop ? "\uE718" : "\uE77A";
    }

    private void ConfigureWindowChrome()
    {
        IntPtr hwnd = WindowNative.GetWindowHandle(this);
        double scale = GetDpiForWindow(hwnd) / 96.0;
        if (!double.IsFinite(scale) || scale <= 0)
        {
            scale = 1.0;
        }

        double defaultW = SpinaResources.Double("ScenaSpaceMiniDefaultWidth", 420);
        double defaultH = SpinaResources.Double("ScenaSpaceMiniDefaultHeight", 236);
        double minW = SpinaResources.Double("ScenaSpaceMiniMinWidth", 280);
        double minH = SpinaResources.Double("ScenaSpaceMiniMinHeight", 158);

        if (AppWindow.Presenter is OverlappedPresenter op)
        {
            op.IsAlwaysOnTop = _isAlwaysOnTop;
            op.IsResizable = true;
            op.IsMaximizable = false;
            op.IsMinimizable = true;
            op.PreferredMinimumWidth = (int)Math.Round(minW * scale);
            op.PreferredMinimumHeight = (int)Math.Round(minH * scale);
            op.PreferredMaximumWidth = (int)Math.Round(MaxMiniDipWidth * scale);
            op.PreferredMaximumHeight = (int)Math.Round(MaxMiniDipHeight * scale);
        }

        AppWindow.Resize(new SizeInt32(
            (int)Math.Round(defaultW * scale),
            (int)Math.Round(defaultH * scale)));

        string iconPath = Path.Combine(AppContext.BaseDirectory, "Assets", "Icons", "app.ico");
        if (File.Exists(iconPath))
        {
            try
            {
                AppWindow.SetIcon(iconPath);
            }
            catch
            {
                // Ignore icon set failure on minimal shells.
            }
        }
    }

    public void ApplyTheme(string theme)
    {
        bool effectiveDark = MainWindow.ResolveEffectiveIsDark(theme);
        MiniRootGrid.RequestedTheme = theme?.Trim().ToLowerInvariant() switch
        {
            "light" => ElementTheme.Light,
            "system" => ElementTheme.Default,
            _ => ElementTheme.Dark,
        };

        if (AppWindowTitleBar.IsCustomizationSupported() && AppWindow.TitleBar is { } bar)
        {
            bar.ButtonBackgroundColor = Colors.Transparent;
            bar.ButtonInactiveBackgroundColor = Colors.Transparent;
            bool isHighContrast = false;
            try
            {
                isHighContrast = new global::Windows.UI.ViewManagement.AccessibilitySettings().HighContrast;
            }
            catch
            {
                isHighContrast = false;
            }
            if (isHighContrast)
            {
                var ui = new global::Windows.UI.ViewManagement.UISettings();
                var fg = ui.GetColorValue(global::Windows.UI.ViewManagement.UIColorType.Foreground);
                bar.ButtonForegroundColor = fg;
                bar.ButtonInactiveForegroundColor = fg;
            }
            else
            {
                bar.ButtonForegroundColor = effectiveDark ? Colors.White : Colors.Black;
                bar.ButtonInactiveForegroundColor = effectiveDark ? Colors.Gray : Colors.DimGray;
            }
        }
    }

    private void SubscribeEvents()
    {
        if (_eventsSubscribed)
        {
            return;
        }
        var player = _services.CinemaPlayer;
        player.FrameAvailable += Player_FrameAvailable;
        player.StateChanged += Player_StateChanged;
        player.VideoDisplaySizeChanged += Player_VideoDisplaySizeChanged;
        _eventsSubscribed = true;
    }

    private void UnsubscribeEvents()
    {
        if (!_eventsSubscribed)
        {
            return;
        }
        var player = _services.CinemaPlayer;
        player.FrameAvailable -= Player_FrameAvailable;
        player.StateChanged -= Player_StateChanged;
        player.VideoDisplaySizeChanged -= Player_VideoDisplaySizeChanged;
        _eventsSubscribed = false;
    }

    private void Player_VideoDisplaySizeChanged(object? sender, VideoDisplaySizeEventArgs e)
    {
        if (_isClosed || e.Width <= 0 || e.Height <= 0)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            if (!_isClosed)
            {
                FitMiniPlayerForVideo(e.Width, e.Height);
            }
        });
    }

    private void MiniRootGrid_Loaded(object sender, RoutedEventArgs e)
    {
        SyncVideoSurfaceMode();
        UpdateSurfaceSize();
    }

    private void MiniRootGrid_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        UpdateSurfaceSize(e.NewSize.Width, e.NewSize.Height);
    }

    private void SyncVideoSurfaceMode()
    {
        bool useGpu = _services.CinemaPlayer.IsGpuRenderActive;
        MiniVideoSwapChainPanel.Visibility = useGpu ? Visibility.Visible : Visibility.Collapsed;
        MiniVideoImage.Visibility = useGpu ? Visibility.Collapsed : Visibility.Visible;
    }

    private IntPtr GetSwapChainPanelNativePtr()
    {
        if (MiniVideoSwapChainPanel is WinRT.IWinRTObject winRtObj && winRtObj.NativeObject is { } nativeObj)
        {
            return nativeObj.ThisPtr;
        }
        return IntPtr.Zero;
    }

    private void UpdateSurfaceSize(double width = 0, double height = 0)
    {
        if (_isClosed)
        {
            return;
        }
        double w = width > 0 ? width : MiniRootGrid.ActualWidth;
        double h = height > 0 ? height : MiniRootGrid.ActualHeight;
        if (w <= 0 || h <= 0)
        {
            return;
        }
        double scale = MiniRootGrid.XamlRoot?.RasterizationScale ?? 1.0;
        if (!double.IsFinite(scale) || scale <= 0)
        {
            scale = 1.0;
        }

        var player = _services.CinemaPlayer;
        if (player.IsGpuRenderActive)
        {
            if (!_gpuSurfaceAttached)
            {
                IntPtr panelPtr = GetSwapChainPanelNativePtr();
                if (panelPtr != IntPtr.Zero && player.AttachSwapChainPanel(panelPtr, w, h, scale))
                {
                    _gpuSurfaceAttached = true;
                }
            }
            else
            {
                player.SetSwapChainSize(w, h, scale);
            }
        }
        else
        {
            player.SetRenderSize((int)Math.Round(w * scale), (int)Math.Round(h * scale));
        }
    }

    private void DetachGpuSurface()
    {
        if (!_gpuSurfaceAttached)
        {
            return;
        }
        _gpuSurfaceAttached = false;
        IntPtr panelPtr = IntPtr.Zero;
        try
        {
            panelPtr = GetSwapChainPanelNativePtr();
        }
        catch
        {
            panelPtr = IntPtr.Zero;
        }
        _services.CinemaPlayer.DetachSwapChainPanel(panelPtr);
    }

    private void Player_FrameAvailable(object? sender, EventArgs e)
    {
        if (_isClosed || _services.CinemaPlayer.IsGpuRenderActive || Interlocked.Exchange(ref _frameDispatchPending, 1) == 1)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            try
            {
                if (_isClosed)
                {
                    return;
                }
                if (_services.CinemaPlayer.TryCopyLatestFrame(ref _uiFrameBuffer, out int w, out int h, out _))
                {
                    if (_videoBitmap is null || _videoBitmap.PixelWidth != w || _videoBitmap.PixelHeight != h)
                    {
                        _videoBitmap = new WriteableBitmap(w, h);
                        MiniVideoImage.Source = _videoBitmap;
                    }
                    using var stream = _videoBitmap.PixelBuffer.AsStream();
                    stream.Seek(0, SeekOrigin.Begin);
                    stream.Write(_uiFrameBuffer, 0, _uiFrameBuffer.Length);
                    _videoBitmap.Invalidate();
                }
            }
            catch
            {
                // Ignore transient WriteableBitmap resize race.
            }
            finally
            {
                Interlocked.Exchange(ref _frameDispatchPending, 0);
            }
        });
    }

    private void Player_StateChanged(object? sender, MpvStateSnapshot snapshot)
    {
        if (_isClosed)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            if (!_isClosed)
            {
                SyncState(snapshot);
            }
        });
    }

    private void SyncState(MpvStateSnapshot snapshot)
    {
        string fallbackTitle = LocalizedStrings.Get("nav_miniPlayer", "Mini-Player");
        string title = !string.IsNullOrWhiteSpace(snapshot.MediaTitle) ? snapshot.MediaTitle : fallbackTitle;
        MiniTitleText.Text = title;
        Title = title;

        MiniPlayPauseIcon.Glyph = snapshot.IsPlaying ? "\uE769" : "\uE768";
        MiniMuteIcon.Glyph = snapshot.IsMuted ? "\uE74F" : "\uE767";

        string pos = FormatTime(snapshot.PositionSeconds);
        MiniTimeText.Text = snapshot.DurationSeconds > 0
            ? $"{pos} / {FormatTime(snapshot.DurationSeconds)}"
            : pos;

        bool isAudioOnly = snapshot.IsLoaded
            && snapshot.VideoWidth <= 0
            && snapshot.VideoHeight <= 0
            && string.IsNullOrWhiteSpace(snapshot.VideoCodec);
        if (isAudioOnly)
        {
            SetAudioOnlyCollapsed(true);
        }
        else if (snapshot.VideoWidth > 0 && snapshot.VideoHeight > 0)
        {
            SetAudioOnlyCollapsed(false);
            FitMiniPlayerForVideo(snapshot.VideoWidth, snapshot.VideoHeight);
        }
    }

    private double GetWindowDpiScale()
    {
        IntPtr hwnd = WindowNative.GetWindowHandle(this);
        double scale = hwnd != IntPtr.Zero ? GetDpiForWindow(hwnd) / 96.0 : 1.0;
        return double.IsFinite(scale) && scale > 0 ? scale : 1.0;
    }

    private WindowFitSize MeasureOsBorderInsetsPx()
    {
        IntPtr hwnd = WindowNative.GetWindowHandle(this);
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

    private void SetAudioOnlyCollapsed(bool collapsed)
    {
        if (_isAudioOnlyCollapsed == collapsed)
        {
            return;
        }
        _isAudioOnlyCollapsed = collapsed;
        double scale = GetWindowDpiScale();
        var border = MeasureOsBorderInsetsPx();

        if (collapsed)
        {
            _lastVideoStageDipHeight = Math.Max(
                SpinaResources.Double("ScenaSpaceMiniDefaultHeight", 236),
                MiniRootGrid.ActualHeight);
            MiniVideoSwapChainPanel.Visibility = Visibility.Collapsed;
            MiniVideoImage.Visibility = Visibility.Collapsed;
            double barDipH = SpinaResources.Double("ScenaMiniPlayerTitleBarHeight", 32)
                + SpinaResources.Double("ScenaSpaceMiniPlaySize", 28)
                + SpinaResources.Double("ScenaSpaceControlMd", 32);
            int targetH = (int)Math.Round(barDipH * scale + border.Height);
            if (AppWindow.Presenter is OverlappedPresenter op)
            {
                op.PreferredMinimumHeight = Math.Max(1, targetH);
                op.PreferredMaximumHeight = Math.Max(targetH, (int)Math.Round(barDipH * scale + border.Height));
            }
            AppWindow.Resize(new SizeInt32(AppWindow.Size.Width, targetH));
            _lastFittedVideoRatio = null;
        }
        else
        {
            SyncVideoSurfaceMode();
            double minH = SpinaResources.Double("ScenaSpaceMiniMinHeight", 158);
            if (AppWindow.Presenter is OverlappedPresenter op)
            {
                op.PreferredMinimumHeight = (int)Math.Round(minH * scale + border.Height);
                op.PreferredMaximumHeight = (int)Math.Round(MaxMiniDipHeight * scale + border.Height);
            }
            if (_lastVideoStageDipHeight > 0)
            {
                AppWindow.Resize(new SizeInt32(
                    AppWindow.Size.Width,
                    (int)Math.Round(_lastVideoStageDipHeight * scale + border.Height)));
            }
        }
    }

    private void FitMiniPlayerForVideo(int videoDw, int videoDh)
    {
        if (_isClosed || _isAudioOnlyCollapsed || videoDw <= 0 || videoDh <= 0 || !_services.Kernel.IsAvailable)
        {
            return;
        }
        if (AppWindow.Presenter is not OverlappedPresenter op || op.State != OverlappedPresenterState.Restored)
        {
            return;
        }

        double scale = GetWindowDpiScale();
        var border = MeasureOsBorderInsetsPx();
        var pos = AppWindow.Position;
        var size = AppWindow.Size;
        if (size.Width <= 0 || size.Height <= 0)
        {
            return;
        }

        WindowFitRect workArea;
        try
        {
            var wa = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Nearest).WorkArea;
            workArea = new WindowFitRect(wa.X, wa.Y, wa.Width, wa.Height);
        }
        catch
        {
            workArea = new WindowFitRect(0, 0, 1920, 1080);
        }

        double minW = SpinaResources.Double("ScenaSpaceMiniMinWidth", 280) * scale;
        double minH = SpinaResources.Double("ScenaSpaceMiniMinHeight", 158) * scale;
        var req = new FitVideoAspectRequest(
            VideoDw: videoDw,
            VideoDh: videoDh,
            RotationDeg: 0,
            AspectOverride: null,
            CropRect: null,
            CurrentWindowRect: new WindowFitRect(pos.X, pos.Y, size.Width, size.Height),
            ChromeInsets: new WindowFitInsets(0, 0, 0, 0),
            OsBorderInsets: border,
            WorkAreaRect: workArea,
            MinStageSize: new WindowFitSize(Math.Round(minW), Math.Round(minH)),
            MaxStageSize: new WindowFitSize(Math.Round(MaxMiniDipWidth * scale), Math.Round(MaxMiniDipHeight * scale)),
            MaxFillFraction: 0.88,
            SizingPolicy: WindowFitSizingPolicy.PreserveArea.ToWireString(),
            PreferredStageArea: null,
            LastFittedRatio: _lastFittedVideoRatio,
            Epsilon: 0.01,
            Force: false);

        try
        {
            var resp = _services.Kernel.FitVideoAspect(req);
            _lastFittedVideoRatio = resp.EffectiveRatio;
            if (resp.ShouldResize)
            {
                AppWindow.MoveAndResize(new RectInt32(
                    (int)Math.Round(resp.TargetWindowRect.X),
                    (int)Math.Round(resp.TargetWindowRect.Y),
                    Math.Max(1, (int)Math.Round(resp.TargetWindowRect.Width)),
                    Math.Max(1, (int)Math.Round(resp.TargetWindowRect.Height))));
            }
        }
        catch
        {
            // Leave current Mini-Player size unchanged if kernel call fails.
        }
    }

    private static string FormatTime(double seconds)
    {
        if (!double.IsFinite(seconds) || seconds <= 0)
        {
            return "0:00";
        }
        var ts = TimeSpan.FromSeconds(seconds);
        return ts.TotalHours >= 1
            ? ts.ToString(@"h\:mm\:ss")
            : ts.ToString(@"m\:ss");
    }

    private void MiniRootGrid_PointerEntered(object sender, PointerRoutedEventArgs e)
    {
        MiniControlsBar.Opacity = 1.0;
    }

    private void MiniRootGrid_PointerExited(object sender, PointerRoutedEventArgs e)
    {
        MiniControlsBar.Opacity = 0.72;
    }

    private void MiniRootGrid_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e) =>
        RequestExpandAndClose();

    private void MiniPlayPauseButton_Click(object sender, RoutedEventArgs e) =>
        _services.CinemaPlayer.TogglePause();

    private void MiniMuteButton_Click(object sender, RoutedEventArgs e) =>
        _services.CinemaPlayer.SetMuted(!_services.CinemaPlayer.State.IsMuted);

    private void MiniPinButton_Click(object sender, RoutedEventArgs e)
    {
        _isAlwaysOnTop = !_isAlwaysOnTop;
        if (AppWindow.Presenter is OverlappedPresenter op)
        {
            op.IsAlwaysOnTop = _isAlwaysOnTop;
        }
        _services.Preferences.Update(p => p.MiniPlayerAlwaysOnTop = _isAlwaysOnTop);
        UpdatePinLabel();
    }

    private void MiniExpandButton_Click(object sender, RoutedEventArgs e) =>
        RequestExpandAndClose();

    private void PlayPauseAccelerator_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        _services.CinemaPlayer.TogglePause();
        args.Handled = true;
    }

    private void MuteAccelerator_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        _services.CinemaPlayer.SetMuted(!_services.CinemaPlayer.State.IsMuted);
        args.Handled = true;
    }

    private void CloseAccelerator_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        Close();
        args.Handled = true;
    }

    private void RequestExpandAndClose()
    {
        _onExpandRequested();
        Close();
    }

    private void OnWindowClosed()
    {
        if (_isClosed)
        {
            return;
        }
        _isClosed = true;
        UnsubscribeEvents();
        DetachGpuSurface();
    }
}

using System.Globalization;
using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Navigation;
using Scena.Windows.Models;
using Scena.Windows.Services;
using Scena.Windows.ViewModels;
using Windows.Storage.Pickers;
using Windows.System;
using WinRT.Interop;

namespace Scena.Windows.Views;

public sealed partial class CinemaStagePage
{
    private void CinemaVideoSurface_Loaded(object sender, RoutedEventArgs e)
    {
        SyncVideoSurfaceMode();
        UpdateRenderViewportSize();
        ApplyResponsiveHudLayout(CinemaVideoSurface.ActualWidth);
    }

    private void CinemaVideoSurface_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        UpdateRenderViewportSize(e.NewSize.Width, e.NewSize.Height);
        ApplyResponsiveHudLayout(e.NewSize.Width);
        ApplySubtitleStyle();
    }

    private void SyncVideoSurfaceMode()
    {
        bool useGpu = App.Services.CinemaPlayer.IsGpuRenderActive;
        VideoSwapChainPanel.Visibility = useGpu ? Visibility.Visible : Visibility.Collapsed;
        VideoImage.Visibility = useGpu ? Visibility.Collapsed : Visibility.Visible;
    }

    private IntPtr GetSwapChainPanelNativePtr()
    {
        if (VideoSwapChainPanel is WinRT.IWinRTObject winRtObj && winRtObj.NativeObject is { } nativeObj)
        {
            return nativeObj.ThisPtr;
        }
        return IntPtr.Zero;
    }

    private void AttachOrResizeGpuSurface(double width, double height, double scale)
    {
        var player = App.Services.CinemaPlayer;
        if (!player.IsGpuRenderActive || WindowHelper.MainWindow?.IsMiniPlayerOpen == true)
        {
            return;
        }
        if (!_gpuSurfaceAttached)
        {
            IntPtr panelPtr = GetSwapChainPanelNativePtr();
            if (panelPtr != IntPtr.Zero && player.AttachSwapChainPanel(panelPtr, width, height, scale))
            {
                _gpuSurfaceAttached = true;
            }
            return;
        }
        player.SetSwapChainSize(width, height, scale);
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
        App.Services.CinemaPlayer.DetachSwapChainPanel(panelPtr);
    }

    private void UpdateRenderViewportSize(double width = 0, double height = 0)
    {
        if (WindowHelper.MainWindow?.IsMiniPlayerOpen == true)
        {
            return;
        }
        double w = width > 0 ? width : CinemaVideoSurface.ActualWidth;
        double h = height > 0 ? height : CinemaVideoSurface.ActualHeight;
        if (w <= 0 || h <= 0)
        {
            return;
        }
        double scale = XamlRoot?.RasterizationScale ?? 1.0;
        if (!double.IsFinite(scale) || scale <= 0)
        {
            scale = 1.0;
        }
        var player = App.Services.CinemaPlayer;
        if (player.IsGpuRenderActive)
        {
            AttachOrResizeGpuSurface(w, h, scale);
        }
        else
        {
            player.SetRenderSize(
                (int)Math.Round(w * scale),
                (int)Math.Round(h * scale));
        }
    }

    private void VideoSurface_Tapped(object sender, TappedRoutedEventArgs e)
    {
        if (!ViewModel.HasMediaLoaded || !App.Services.Preferences.Current.SingleClickPause)
        {
            return;
        }
        if (e.OriginalSource is FrameworkElement fe
            && (IsDescendantOf(fe, TopFloatingHud) || IsDescendantOf(fe, BottomFloatingHud)))
        {
            return;
        }
        _singleTapTimer ??= new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(220) };
        _singleTapTimer.Stop();
        _singleTapTimer.Tick -= OnSingleTapTimerTick;
        _singleTapTimer.Tick += OnSingleTapTimerTick;
        _singleTapTimer.Start();
    }

    private void OnSingleTapTimerTick(object? sender, object e)
    {
        _singleTapTimer?.Stop();
        if (_isActive && App.Services.Preferences.Current.SingleClickPause)
        {
            _ = TryToggleSpacePlayPause();
        }
    }

    private static bool IsDescendantOf(DependencyObject? node, DependencyObject ancestor)
    {
        while (node is not null)
        {
            if (ReferenceEquals(node, ancestor))
            {
                return true;
            }
            node = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(node);
        }
        return false;
    }

    private void VideoSurface_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        _singleTapTimer?.Stop();
        SetFullscreen(!ViewModel.IsFullscreen);
    }
}

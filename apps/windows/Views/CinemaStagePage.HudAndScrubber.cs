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
    private void EnsureHudIdleTimer()
    {
        if (_hudIdleTimer is null)
        {
            _hudIdleTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(3) };
            _hudIdleTimer.Tick += (_, _) =>
            {
                if (ViewModel.IsPlaying && !_pointerOverHud && !ViewModel.IsInspectorVisible && !ViewModel.IsScrubbing)
                {
                    SetHudVisible(false);
                }
            };
        }
        _hudIdleTimer.Start();
    }

    private void SetHudVisible(bool visible)
    {
        _hudVisible = visible;
        double targetOpacity = visible ? 1.0 : 0.0;
        TopFloatingHud.Opacity = targetOpacity;
        TopFloatingHud.IsHitTestVisible = visible;
        BottomFloatingHud.Opacity = targetOpacity;
        BottomFloatingHud.IsHitTestVisible = visible;
        BottomHudScrim.Opacity = targetOpacity;
        ApplySubtitleStyle();
    }

    private void WakeHud()
    {
        if (!_hudVisible) SetHudVisible(true);
        _hudIdleTimer?.Stop();
        _hudIdleTimer?.Start();
    }

    private void ShowOsd(string message)
    {
        OsdPillText.Text = message;
        OsdPill.Opacity = 1.0;
        _osdTimer ??= new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(1000) };
        _osdTimer.Stop();
        _osdTimer.Tick -= OnOsdTimerTick;
        _osdTimer.Tick += OnOsdTimerTick;
        _osdTimer.Start();
    }

    private void OnOsdTimerTick(object? sender, object e)
    {
        _osdTimer?.Stop();
        OsdPill.Opacity = 0.0;
    }

    private void StageRoot_PointerMoved(object sender, PointerRoutedEventArgs e) => WakeHud();
    private void Hud_PointerEntered(object sender, PointerRoutedEventArgs e) { _pointerOverHud = true; WakeHud(); }
    private void Hud_PointerExited(object sender, PointerRoutedEventArgs e) { _pointerOverHud = false; WakeHud(); }

    private void InspectorToggleButton_Click(object sender, RoutedEventArgs e)
    {
        if (ViewModel.IsInspectorVisible) InspectorView.RefreshAll();
        WindowHelper.MainWindow?.NotifyCinemaInspectorChanged(ViewModel.IsInspectorVisible);
        WakeHud();
    }

    private void InspectorView_CloseRequested(object sender, EventArgs e)
    {
        ViewModel.IsInspectorVisible = false;
        WindowHelper.MainWindow?.NotifyCinemaInspectorChanged(false);
        WakeHud();
    }

    internal void ShowWindowFitOsd(string message) => ShowOsd(message);

    private void ApplyResponsiveHudLayout(double stageWidth)
    {
        double compactBp = Application.Current?.Resources.TryGetValue("ScenaSpaceCinemaCompactHudBreakpoint", out object? cObj) == true && cObj is double cVal ? cVal : 560.0;
        double wideBp = Application.Current?.Resources.TryGetValue("ScenaSpaceCinemaWideBreakpoint", out object? wObj) == true && wObj is double wVal ? wVal : 1040.0;
        CinemaHudTier tier = WindowFitGeometryHelper.ResolveCinemaHudTier(stageWidth, compactBp, wideBp);
        if (_appliedHudTier == tier)
        {
            return;
        }
        _appliedHudTier = tier;
        bool isWide = tier == CinemaHudTier.Wide;
        bool isCompact = tier == CinemaHudTier.Compact;

        // Bottom HUD
        InlineTrackSelectors.Visibility = isWide ? Visibility.Visible : Visibility.Collapsed;
        CompactTracksOverflowButton.Visibility = isWide ? Visibility.Collapsed : Visibility.Visible;
        VolumeSlider.Visibility = isCompact ? Visibility.Collapsed : Visibility.Visible;
        SpeedComboBox.Visibility = isCompact ? Visibility.Collapsed : Visibility.Visible;
        AutoNextToggle.Visibility = isCompact ? Visibility.Collapsed : Visibility.Visible;
        LoopToggle.Visibility = isCompact ? Visibility.Collapsed : Visibility.Visible;

        // Top HUD
        CinemaOpenLabel.Visibility = isWide ? Visibility.Visible : Visibility.Collapsed;
        LoadSubPrimaryButton.Visibility = isWide ? Visibility.Visible : Visibility.Collapsed;
        LoadSubSecondaryButton.Visibility = isWide ? Visibility.Visible : Visibility.Collapsed;
        OpenMediaButton.Visibility = isCompact ? Visibility.Collapsed : Visibility.Visible;
        OpenStreamButton.Visibility = isCompact ? Visibility.Collapsed : Visibility.Visible;
        ScreenshotButton.Visibility = isCompact ? Visibility.Collapsed : Visibility.Visible;
        CinemaShortcutsButton.Visibility = isCompact ? Visibility.Collapsed : Visibility.Visible;
    }

    private async void CinemaShortcutsButton_Click(object sender, RoutedEventArgs e)
    {
        await KeyboardShortcutsDialog.ShowAsync(XamlRoot, "cinema");
    }

    private void ScrubberOverlayCanvas_SizeChanged(object sender, SizeChangedEventArgs e) => RenderScrubberOverlay();

    private void RenderScrubberOverlay()
    {
        double w = ScrubberOverlayCanvas.ActualWidth;
        double h = ScrubberOverlayCanvas.ActualHeight;
        double dur = ViewModel.DurationSeconds;
        ScrubberOverlayCanvas.Children.Clear();
        if (w <= 0 || dur <= 0) return;

        // Translucent A–B loop range bar
        if (ViewModel.AbLoopA is { } a)
        {
            double xA = Math.Clamp((a / dur) * w, 0, w);
            double xB = ViewModel.AbLoopB is { } b ? Math.Clamp((b / dur) * w, xA, w) : xA + 2;
            var range = new Microsoft.UI.Xaml.Shapes.Rectangle
            {
                Width = Math.Max(2, xB - xA),
                Height = 6,
                RadiusX = 3,
                RadiusY = 3,
                Fill = LookupThemeBrush("ScenaBrushAbLoopRange"),
            };
            Canvas.SetLeft(range, xA);
            Canvas.SetTop(range, Math.Max(0, (h - 6) * 0.5));
            ScrubberOverlayCanvas.Children.Add(range);
        }

        // 1pt chapter ticks
        foreach (var ch in ViewModel.Chapters)
        {
            double x = Math.Clamp((ch.TimeSeconds / dur) * w, 0, w - 1);
            var tick = new Microsoft.UI.Xaml.Shapes.Rectangle
            {
                Width = 1,
                Height = 10,
                Fill = LookupThemeBrush("ScenaBrushCinemaText"),
                Opacity = 0.72,
            };
            Canvas.SetLeft(tick, x);
            Canvas.SetTop(tick, Math.Max(0, (h - 10) * 0.5));
            ScrubberOverlayCanvas.Children.Add(tick);
        }
    }

    private void SeekSlider_PointerMoved(object sender, PointerRoutedEventArgs e)
    {
        if (!ViewModel.HasMediaLoaded || SeekSlider.ActualWidth <= 0 || ViewModel.DurationSeconds <= 0)
        {
            HideScrubPreview();
            return;
        }
        double x = Math.Clamp(e.GetCurrentPoint(SeekSlider).Position.X, 0, SeekSlider.ActualWidth);
        double sec = (x / SeekSlider.ActualWidth) * ViewModel.DurationSeconds;
        ScrubPreviewText.Text = SubtitleOverlayHelper.FormatTimestamp(sec);
        bool showingThumb = ScrubPreviewImageFrame.Visibility == Visibility.Visible;
        double bubbleWidth = showingThumb ? 174 : 56;
        Canvas.SetLeft(ScrubPreviewBubble, Math.Clamp(x - (bubbleWidth * 0.5), 0, Math.Max(0, SeekSlider.ActualWidth - bubbleWidth)));
        Canvas.SetTop(ScrubPreviewBubble, showingThumb ? -128 : -36);
        ScrubPreviewBubble.Visibility = Visibility.Visible;

        string? mediaPath = App.Services.ActiveCinemaMediaPath ?? App.Services.CinemaPlayer.State.CurrentSource;
        int bucket = ScrubThumbnailService.ComputeBucketSeconds(sec, ViewModel.DurationSeconds);
        if (bucket == _hoveredScrubBucket || string.IsNullOrWhiteSpace(mediaPath))
        {
            return;
        }
        _hoveredScrubBucket = bucket;
        if (!App.Services.ScrubThumbnails.TryGetCached(mediaPath, bucket, out _))
        {
            ScrubPreviewImageFrame.Visibility = Visibility.Collapsed;
            Canvas.SetTop(ScrubPreviewBubble, -36);
        }
        _ = LoadScrubThumbnailAsync(mediaPath, sec, ViewModel.DurationSeconds, bucket, x);
    }

    private async Task LoadScrubThumbnailAsync(string mediaPath, double seconds, double durationSeconds, int bucket, double pointerX)
    {
        byte[]? jpeg = await App.Services.ScrubThumbnails.RequestThumbnailAsync(mediaPath, seconds, durationSeconds);
        if (!_isActive || bucket != _hoveredScrubBucket || jpeg is not { Length: > 0 })
        {
            return;
        }
        _dispatcher.TryEnqueue(async () =>
        {
            if (!_isActive || bucket != _hoveredScrubBucket) return;
            try
            {
                using var stream = new global::Windows.Storage.Streams.InMemoryRandomAccessStream();
                await stream.WriteAsync(jpeg.AsBuffer());
                stream.Seek(0);
                var bmp = new BitmapImage();
                await bmp.SetSourceAsync(stream);
                if (bucket != _hoveredScrubBucket) return;
                ScrubPreviewImage.Source = bmp;
                ScrubPreviewImageFrame.Visibility = Visibility.Visible;
                double clampedLeft = Math.Clamp(pointerX - 87, 0, Math.Max(0, SeekSlider.ActualWidth - 174));
                Canvas.SetLeft(ScrubPreviewBubble, clampedLeft);
                Canvas.SetTop(ScrubPreviewBubble, -128);
            }
            catch
            {
                ScrubPreviewImageFrame.Visibility = Visibility.Collapsed;
                Canvas.SetTop(ScrubPreviewBubble, -36);
            }
        });
    }

    private void HideScrubPreview()
    {
        _hoveredScrubBucket = -1;
        ScrubPreviewImageFrame.Visibility = Visibility.Collapsed;
        ScrubPreviewBubble.Visibility = Visibility.Collapsed;
    }

    private void SeekSlider_PointerExited(object sender, PointerRoutedEventArgs e) => HideScrubPreview();

    private void SeekSlider_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        ViewModel.IsScrubbing = true;
    }

    private void SeekSlider_PointerReleased(object sender, PointerRoutedEventArgs e)
    {
        if (ViewModel.IsScrubbing)
        {
            ViewModel.IsScrubbing = false;
            if (ViewModel.HasMediaLoaded)
            {
                App.Services.CinemaPlayer.Seek(SeekSlider.Value);
            }
        }
    }

    private void SeekSlider_ManipulationStarted(object sender, ManipulationStartedRoutedEventArgs e)
    {
        ViewModel.IsScrubbing = true;
    }

    private void SeekSlider_ManipulationCompleted(object sender, ManipulationCompletedRoutedEventArgs e)
    {
        ViewModel.IsScrubbing = false;
        if (ViewModel.HasMediaLoaded)
        {
            App.Services.CinemaPlayer.Seek(SeekSlider.Value);
        }
    }

    private void SeekSlider_PointerCaptureLost(object sender, PointerRoutedEventArgs e)
    {
        if (ViewModel.IsScrubbing)
        {
            ViewModel.IsScrubbing = false;
            if (ViewModel.HasMediaLoaded)
            {
                App.Services.CinemaPlayer.Seek(SeekSlider.Value);
            }
        }
    }

    private void SeekSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (_suppressSeekChange || !ViewModel.HasMediaLoaded)
        {
            return;
        }
        // During active thumb drag, preview timestamp smoothly and commit seek strictly on release.
        if (ViewModel.IsScrubbing)
        {
            ViewModel.PositionSeconds = e.NewValue;
            return;
        }
        if (Math.Abs(e.NewValue - e.OldValue) >= 0.05)
        {
            App.Services.CinemaPlayer.Seek(e.NewValue);
        }
    }
}

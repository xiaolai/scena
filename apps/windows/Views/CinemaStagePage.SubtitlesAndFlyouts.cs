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
    private void ApplySubtitleStyle()
    {
        var spec = ViewModel.SubtitleStyle;
        var family = new Microsoft.UI.Xaml.Media.FontFamily(spec.FontFamily);
        var weight = spec.FontWeight switch
        {
            "regular" => Microsoft.UI.Text.FontWeights.Normal,
            "medium" => Microsoft.UI.Text.FontWeights.Medium,
            "bold" => Microsoft.UI.Text.FontWeights.Bold,
            _ => Microsoft.UI.Text.FontWeights.SemiBold,
        };
        var fgBrush = ParseColorBrush(spec.TextColorHex, "ScenaBrushCinemaText");
        var secBrush = ParseColorBrush(spec.TextColorHex, "ScenaBrushCinemaSubText");

        PrimarySubtitleTextBlock.FontFamily = family;
        PrimarySubtitleShadow.FontFamily = family;
        PrimarySubtitleTextBlock.FontWeight = weight;
        PrimarySubtitleShadow.FontWeight = weight;
        PrimarySubtitleTextBlock.Foreground = fgBrush;

        SecondarySubtitleTextBlock.FontFamily = family;
        SecondarySubtitleShadow.FontFamily = family;
        SecondarySubtitleTextBlock.FontWeight = weight;
        SecondarySubtitleShadow.FontWeight = weight;
        SecondarySubtitleTextBlock.Foreground = secBrush;

        TopSecondarySubtitleText.FontFamily = family;
        TopSecondarySubtitleShadow.FontFamily = family;
        TopSecondarySubtitleText.FontWeight = weight;
        TopSecondarySubtitleShadow.FontWeight = weight;
        TopSecondarySubtitleText.Foreground = secBrush;

        TopPrimarySubtitleText.FontFamily = family;
        TopPrimarySubtitleShadow.FontFamily = family;
        TopPrimarySubtitleText.FontWeight = weight;
        TopPrimarySubtitleShadow.FontWeight = weight;
        TopPrimarySubtitleText.Foreground = fgBrush;

        TopStackedSecondaryText.FontFamily = family;
        TopStackedSecondaryShadow.FontFamily = family;
        TopStackedSecondaryText.FontWeight = weight;
        TopStackedSecondaryShadow.FontWeight = weight;
        TopStackedSecondaryText.Foreground = secBrush;

        bool isShadow = string.Equals(spec.BackdropStyle, "cinemaShadow", StringComparison.OrdinalIgnoreCase);
        bool isHighContrast = string.Equals(spec.BackdropStyle, "highContrastBox", StringComparison.OrdinalIgnoreCase);
        Microsoft.UI.Xaml.Media.Brush transparent = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent);
        Microsoft.UI.Xaml.Media.Brush bg = isShadow
            ? transparent
            : LookupThemeBrush(isHighContrast ? "ScenaBrushSubtitleHighContrast" : "ScenaBrushCinemaScrim");
        Microsoft.UI.Xaml.Media.Brush border = isShadow
            ? transparent
            : LookupThemeBrush(isHighContrast ? "ScenaBrushSubtitleHighContrastRim" : "ScenaBrushCinemaRim");
        Thickness borderThickness = isShadow
            ? SpinaResources.Thickness("ScenaThicknessNone")
            : SpinaResources.Thickness("ScenaThicknessStrokeThin");
        Thickness padding = isShadow
            ? SpinaResources.Thickness("ScenaThicknessPadTinyIcon")
            : SpinaResources.Thickness("ScenaThicknessPadSubtitlePill");
        CornerRadius radius = SpinaResources.CornerRadius(isHighContrast ? "ScenaCornerXs" : "ScenaCornerSubtitle");

        foreach (var overlay in new[] { SubtitleOverlayBorder, TopSecondarySubtitleBorder, TopPrimarySubtitleBorder, TopStackedSecondaryBorder })
        {
            overlay.Background = bg;
            overlay.BorderBrush = border;
            overlay.BorderThickness = borderThickness;
            overlay.Padding = padding;
            overlay.CornerRadius = radius;
        }

        Visibility shadowVis = isShadow ? Visibility.Visible : Visibility.Collapsed;
        PrimarySubtitleShadow.Visibility = shadowVis;
        SecondarySubtitleShadow.Visibility = shadowVis;
        TopSecondarySubtitleShadow.Visibility = shadowVis;
        TopPrimarySubtitleShadow.Visibility = shadowVis;
        TopStackedSecondaryShadow.Visibility = shadowVis;

        double surfaceH = CinemaVideoSurface.ActualHeight > 0 ? CinemaVideoSurface.ActualHeight : 560;
        var layout = SubtitleOverlayHelper.ResolveOverlayLayout(spec, surfaceH);
        TopSubtitlesHost.Spacing = layout.DualGapPx;
        double padX = SpinaResources.Double("ScenaSpaceXl", 24);
        TopSubtitlesHost.Margin = new Thickness(padX, layout.TopMarginPx, padX, 0);
        // Smooth subtitle lift: stay cleanly above floating bottom HUD when visible, settle down when hidden.
        double bottomOffset = _hudVisible ? Math.Max(layout.BottomMarginPx, 118.0) : layout.BottomMarginPx;
        SubtitleOverlayBorder.VerticalAlignment = VerticalAlignment.Bottom;
        SubtitleOverlayBorder.Margin = new Thickness(padX, 0, padX, bottomOffset);
    }

    private static Microsoft.UI.Xaml.Media.Brush LookupThemeBrush(string key) =>
        SpinaResources.Brush(key);

    private static Microsoft.UI.Xaml.Media.Brush ParseColorBrush(string hex, string fallbackKey)
    {
        try
        {
            string clean = hex.TrimStart('#');
            if (clean.Length == 6)
            {
                return new Microsoft.UI.Xaml.Media.SolidColorBrush(
                    (global::Windows.UI.Color)Microsoft.UI.Xaml.Markup.XamlBindingHelper.ConvertValue(
                        typeof(global::Windows.UI.Color), "#" + clean));
            }
            if (clean.Length == 8)
            {
                return new Microsoft.UI.Xaml.Media.SolidColorBrush(
                    (global::Windows.UI.Color)Microsoft.UI.Xaml.Markup.XamlBindingHelper.ConvertValue(
                        typeof(global::Windows.UI.Color), "#" + clean));
            }
        }
        catch
        {
            // Fall through to theme token.
        }
        return LookupThemeBrush(fallbackKey);
    }

    private void CompactTracksFlyout_Opening(object sender, object e)
    {
        CompactTracksFlyout.Items.Clear();

        var audioMenu = new MenuFlyoutSubItem { Text = LocalizedStrings.Get("audio_menuTitle", "Audio Track") };
        if (ViewModel.AudioTracks.Count == 0)
        {
            audioMenu.Items.Add(new MenuFlyoutItem { Text = LocalizedStrings.Get("audio_none", "No Audio Tracks"), IsEnabled = false });
        }
        else
        {
            foreach (var tr in ViewModel.AudioTracks)
            {
                var item = new MenuFlyoutItem { Text = tr.DisplayLabel };
                item.Click += (_, _) => App.Services.CinemaPlayer.SetAudioTrack(tr.Id);
                audioMenu.Items.Add(item);
            }
        }
        CompactTracksFlyout.Items.Add(audioMenu);

        var sub1Menu = new MenuFlyoutSubItem { Text = LocalizedStrings.Get("cinema_subSlot1", "Sub 1") };
        var loadSub1 = new MenuFlyoutItem { Text = LocalizedStrings.Get("cinema_loadPrimarySubtitle", "Load Primary Subtitle…") };
        loadSub1.Click += LoadPrimarySubButton_Click;
        sub1Menu.Items.Add(loadSub1);
        sub1Menu.Items.Add(new MenuFlyoutSeparator());
        foreach (var opt in ViewModel.SubtitleOptions)
        {
            var item = new MenuFlyoutItem { Text = opt.Label };
            item.Click += (_, _) => ViewModel.SelectPrimarySubtitle(opt);
            sub1Menu.Items.Add(item);
        }
        CompactTracksFlyout.Items.Add(sub1Menu);

        var sub2Menu = new MenuFlyoutSubItem { Text = LocalizedStrings.Get("cinema_subSlot2", "Sub 2") };
        var loadSub2 = new MenuFlyoutItem { Text = LocalizedStrings.Get("cinema_loadSecondarySubtitle", "Load Secondary Subtitle…") };
        loadSub2.Click += LoadSecondarySubButton_Click;
        sub2Menu.Items.Add(loadSub2);
        sub2Menu.Items.Add(new MenuFlyoutSeparator());
        foreach (var opt in ViewModel.SubtitleOptions)
        {
            var item = new MenuFlyoutItem { Text = opt.Label };
            item.Click += (_, _) => ViewModel.SelectSecondarySubtitle(opt);
            sub2Menu.Items.Add(item);
        }
        CompactTracksFlyout.Items.Add(sub2Menu);

        CompactTracksFlyout.Items.Add(new MenuFlyoutSeparator());
        var autoNextItem = new ToggleMenuFlyoutItem
        {
            Text = LocalizedStrings.Get("settings_autoNextEpisode", "Auto-Next"),
            IsChecked = ViewModel.AutoNext,
        };
        autoNextItem.Click += (_, _) => ViewModel.AutoNext = autoNextItem.IsChecked;
        CompactTracksFlyout.Items.Add(autoNextItem);

        var loopItem = new ToggleMenuFlyoutItem
        {
            Text = LocalizedStrings.Get("settings_loopPlayback", "Loop Playback"),
            IsChecked = ViewModel.LoopEnabled,
        };
        loopItem.Click += (_, _) => ViewModel.LoopEnabled = loopItem.IsChecked;
        CompactTracksFlyout.Items.Add(loopItem);
    }

    private void ProControlsFlyout_Opening(object sender, object e)
    {
        AudioDeviceSubMenu.Items.Clear();
        var devices = App.Services.CinemaPlayer.GetAudioDevices();
        if (devices.Count == 0)
        {
            AudioDeviceSubMenu.Items.Add(new MenuFlyoutItem { Text = LocalizedStrings.Get("audio_outputSystemDefault", "System Default"), IsEnabled = false });
            return;
        }
        foreach (var (name, desc) in devices)
        {
            var item = new MenuFlyoutItem { Text = desc, Tag = name };
            item.Click += (_, _) => App.Services.CinemaPlayer.SetAudioDevice(name);
            AudioDeviceSubMenu.Items.Add(item);
        }
    }

    private void EqPresetMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (sender is MenuFlyoutItem item && item.Tag is string tag)
        {
            bool enabled = !string.Equals(tag, "off", StringComparison.OrdinalIgnoreCase);
            string preset = enabled ? tag : "flat";
            App.Services.Preferences.Update(p =>
            {
                p.AudioEQEnabled = enabled;
                p.AudioEQPreset = preset;
            });
            App.Services.CinemaPlayer.SetAudioFilterChain(AudioDspPresets.BuildFilterString(preset, enabled));
            ViewModel.ShowStatus(enabled ? $"Audio EQ: {item.Text}" : "Audio EQ disabled.", "Informational");
        }
    }

    private void Sub1OffsetItem_Click(object sender, RoutedEventArgs e)
    {
        if (sender is MenuFlyoutItem item && double.TryParse(item.Tag as string, NumberStyles.Float, CultureInfo.InvariantCulture, out double delta))
        {
            ViewModel.PrimarySubOffsetSeconds = delta == 0 ? 0 : ViewModel.PrimarySubOffsetSeconds + delta;
            ViewModel.ShowStatus($"Sub 1 offset: {ViewModel.PrimarySubOffsetLabel}", "Informational");
        }
    }

    private void Sub2OffsetItem_Click(object sender, RoutedEventArgs e)
    {
        if (sender is MenuFlyoutItem item && double.TryParse(item.Tag as string, NumberStyles.Float, CultureInfo.InvariantCulture, out double delta))
        {
            ViewModel.SecondarySubOffsetSeconds = delta == 0 ? 0 : ViewModel.SecondarySubOffsetSeconds + delta;
            ViewModel.ShowStatus($"Sub 2 offset: {ViewModel.SecondarySubOffsetLabel}", "Informational");
        }
    }

    private void AbLoopA_Click(object sender, RoutedEventArgs e) => ViewModel.SetAbLoopA();
    private void AbLoopB_Click(object sender, RoutedEventArgs e) => ViewModel.SetAbLoopB();
    private void AbLoopClear_Click(object sender, RoutedEventArgs e) => ViewModel.ClearAbLoop();

    private void SleepTimerItem_Click(object sender, RoutedEventArgs e)
    {
        _sleepTimer?.Stop();
        _sleepTimer = null;
        ViewModel.SleepAtEndOfItem = false;

        if (sender is not MenuFlyoutItem item || item.Tag is not string tag) return;
        if (tag == "eof")
        {
            ViewModel.SleepAtEndOfItem = true;
            ViewModel.SleepTimerLabel = "EOF";
            ViewModel.ShowStatus(LocalizedStrings.Get("sleepTimer_endOfItem", "Sleep timer set for end of item."), "Informational");
            return;
        }
        if (!int.TryParse(tag, out int minutes) || minutes <= 0)
        {
            ViewModel.SleepTimerLabel = LocalizedStrings.Get("sleepTimer_off", "Off");
            ViewModel.ShowStatus(LocalizedStrings.Get("sleepTimer_cancelled", "Sleep timer off."), "Informational");
            return;
        }
        ViewModel.SleepTimerLabel = $"{minutes}m";
        _sleepTimer = new DispatcherTimer { Interval = TimeSpan.FromMinutes(minutes) };
        _sleepTimer.Tick += (_, _) =>
        {
            _sleepTimer?.Stop();
            _sleepTimer = null;
            ViewModel.SleepTimerLabel = LocalizedStrings.Get("sleepTimer_off", "Off");
            App.Services.CinemaPlayer.Pause();
            ViewModel.ShowStatus(LocalizedStrings.Get("sleepTimer_triggered", "Sleep timer paused playback."), "Informational");
        };
        _sleepTimer.Start();
        ViewModel.ShowStatus(LocalizedStrings.Format("cinema_winCinemastagepageSleepTimer0Min", "Sleep timer: {0} min", minutes), "Informational");
    }

    private async void CinemaPage_PreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        var focused = FocusManager.GetFocusedElement(XamlRoot);
        if (focused is TextBox or AutoSuggestBox or ComboBox)
        {
            return;
        }
        bool shift = Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Shift)
            .HasFlag(global::Windows.UI.Core.CoreVirtualKeyStates.Down);
        bool ctrl = Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Control)
            .HasFlag(global::Windows.UI.Core.CoreVirtualKeyStates.Down);
        switch (e.Key)
        {
            case VirtualKey.I when ctrl:
                ViewModel.IsInspectorVisible = !ViewModel.IsInspectorVisible;
                if (ViewModel.IsInspectorVisible) InspectorView.RefreshAll();
                WindowHelper.MainWindow?.NotifyCinemaInspectorChanged(ViewModel.IsInspectorVisible);
                ShowOsd(ViewModel.IsInspectorVisible ? "Inspector" : "Inspector Off");
                WakeHud();
                e.Handled = true;
                break;
            case VirtualKey.U when ctrl:
                e.Handled = true;
                if (XamlRoot is not null)
                {
                    var resolved = await OpenStreamDialog.ShowAsync(XamlRoot);
                    if (resolved is { Ok: true, StreamUrl: not null })
                    {
                        App.Services.ScrubThumbnails.Clear();
                        ViewModel.LoadMedia(resolved.StreamUrl);
                        SyncSubtitleSelectors();
                    }
                }
                break;
            case (VirtualKey)191 when ctrl || shift: // Ctrl+/ or ?
                e.Handled = true;
                await KeyboardShortcutsDialog.ShowAsync(XamlRoot, "cinema");
                break;
            case VirtualKey.Space:
                if (TryToggleSpacePlayPause())
                {
                    e.Handled = true;
                }
                break;
            case VirtualKey.Left:
                App.Services.CinemaPlayer.SeekRelative(shift ? -30 : -10);
                ShowOsd(shift ? "−30s" : "−10s");
                e.Handled = true;
                break;
            case VirtualKey.Right:
                App.Services.CinemaPlayer.SeekRelative(shift ? 30 : 10);
                ShowOsd(shift ? "+30s" : "+10s");
                e.Handled = true;
                break;
            case VirtualKey.Up:
                ViewModel.VolumePercent = Math.Min(200, ViewModel.VolumePercent + 5);
                ShowOsd($"Volume {Math.Round(ViewModel.VolumePercent)}%");
                e.Handled = true;
                break;
            case VirtualKey.Down:
                ViewModel.VolumePercent = Math.Max(0, ViewModel.VolumePercent - 5);
                ShowOsd($"Volume {Math.Round(ViewModel.VolumePercent)}%");
                e.Handled = true;
                break;
            case VirtualKey.M:
                ViewModel.ToggleMute();
                ShowOsd(ViewModel.IsMuted ? "Muted" : "Audio On");
                e.Handled = true;
                break;
            case (VirtualKey)219: // [
                ViewModel.PlaybackSpeed = Math.Max(MpvPlayerService.MinSpeed, ViewModel.PlaybackSpeed - 0.25);
                SyncSpeedSelector(ViewModel.PlaybackSpeed);
                ShowOsd($"{ViewModel.PlaybackSpeed:0.00}×");
                e.Handled = true;
                break;
            case (VirtualKey)221: // ]
                ViewModel.PlaybackSpeed = Math.Min(MpvPlayerService.MaxSpeed, ViewModel.PlaybackSpeed + 0.25);
                SyncSpeedSelector(ViewModel.PlaybackSpeed);
                ShowOsd($"{ViewModel.PlaybackSpeed:0.00}×");
                e.Handled = true;
                break;
            case VirtualKey.A:
                ViewModel.SetAbLoopA();
                RenderScrubberOverlay();
                ShowOsd($"A: {SubtitleOverlayHelper.FormatTimestamp(ViewModel.PositionSeconds)}");
                e.Handled = true;
                break;
            case VirtualKey.B:
                ViewModel.SetAbLoopB();
                RenderScrubberOverlay();
                ShowOsd($"Loop {ViewModel.AbLoopBadge}");
                e.Handled = true;
                break;
            case VirtualKey.G:
                ViewModel.PrimarySubOffsetSeconds -= 0.1;
                ShowOsd(LocalizedStrings.Format("cinema_hudSubtitleDelayFormat", "Subtitle Delay: {0}", ViewModel.PrimarySubOffsetLabel));
                e.Handled = true;
                break;
            case VirtualKey.H:
                ViewModel.PrimarySubOffsetSeconds += 0.1;
                ShowOsd(LocalizedStrings.Format("cinema_hudSubtitleDelayFormat", "Subtitle Delay: {0}", ViewModel.PrimarySubOffsetLabel));
                e.Handled = true;
                break;
            case VirtualKey.X:
                ViewModel.ClearAbLoop();
                RenderScrubberOverlay();
                ShowOsd("A–B Loop Cleared");
                e.Handled = true;
                break;
            case VirtualKey.F when !shift:
            case VirtualKey.F11:
                SetFullscreen(!ViewModel.IsFullscreen);
                e.Handled = true;
                break;
            case VirtualKey.P:
                SetMiniPlayer(!ViewModel.IsMiniPlayer);
                e.Handled = true;
                break;
        }
    }

    private async void LoadPrimarySubButton_Click(object sender, RoutedEventArgs e) =>
        await PickSubtitleAsync(isSecondary: false);

    private async void LoadSecondarySubButton_Click(object sender, RoutedEventArgs e) =>
        await PickSubtitleAsync(isSecondary: true);

    private async Task PickSubtitleAsync(bool isSecondary)
    {
        try
        {
            var picker = new FileOpenPicker();
            foreach (string ext in new[] { ".srt", ".vtt", ".ass", ".ssa" })
            {
                picker.FileTypeFilter.Add(ext);
            }
            if (WindowHelper.MainWindow is { } win)
            {
                InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(win));
            }
            var file = await picker.PickSingleFileAsync();
            if (file is not null)
            {
                if (ViewModel.LoadSubtitleFile(file.Path, isSecondary))
                {
                    var opt = ViewModel.SubtitleOptions.FirstOrDefault(
                        o => o.Id.EndsWith(Path.GetFullPath(file.Path), StringComparison.OrdinalIgnoreCase));
                    if (isSecondary)
                    {
                        SecondarySubComboBox.SelectedItem = opt;
                    }
                    else
                    {
                        PrimarySubComboBox.SelectedItem = opt;
                    }
                }
            }
        }
        catch (Exception ex)
        {
            ViewModel.ShowStatus($"Failed to open subtitle picker: {ex.Message}", "Error");
        }
    }
}

using System.Runtime.InteropServices;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Navigation;
using Scena.Windows.Models;
using Scena.Windows.Services;
using Scena.Windows.ViewModels;
using Scena.Windows.Views;
using Windows.Graphics;
using Windows.System;
using WinRT.Interop;

namespace Scena.Windows;

public sealed partial class MainWindow
{
    private void InitializeTrayAndSmtc(IntPtr hwnd)
    {
        _smtc = new SmtcService(hwnd, _services.Playback, DispatcherQueue);
        _trayIcon = new TrayIconService(
            hwnd,
            _services.Playback,
            DispatcherQueue,
            isDarkTheme: ResolveEffectiveIsDark(_services.Preferences.Current.Theme),
            onShowWindow: () => DispatcherQueue.TryEnqueue(RestoreWindowFromTray),
            onQuit: () => DispatcherQueue.TryEnqueue(() =>
            {
                CancelQuitArm(hideBanner: false);
                _ = _quitProtection.HandleMenuQuit();
                _forceQuit = true;
                Close();
            }),
            animationEnabled: _services.Preferences.Current.DockAnimationEnabled,
            animationStyle: _services.Preferences.Current.ResolveTrayAnimationStyle(),
            onSettings: () => DispatcherQueue.TryEnqueue(() => { RestoreWindowFromTray(); NavigateToSettings(0); }),
            onToggleMute: () => DispatcherQueue.TryEnqueue(() =>
            {
                switch (_services.Playback.ActiveSource)
                {
                    case PlaybackSourceKind.Cinema: _services.CinemaPlayer.SetMuted(!_services.CinemaPlayer.State.IsMuted); break;
                    case PlaybackSourceKind.Podcast: _services.PodcastPlayer.SetMuted(!_services.PodcastPlayer.State.IsMuted); break;
                    case PlaybackSourceKind.WebChannel when PersistentWebStage.ActiveChannel is { } ch: PersistentWebStage.ToggleMuteChannel(ch.PluginId); break;
                }
            }),
            getQuickChannels: () => ViewModel.GetPinnedChannels()
                .Concat(ViewModel.GetEnabledChannels(ChannelSection.Watching))
                .Take(6)
                .Select(c => (c.PluginId, c.Name))
                .ToList(),
            onOpenChannel: pluginId => DispatcherQueue.TryEnqueue(() => { RestoreWindowFromTray(); OpenChannelByPluginIdOrUrl(pluginId); }),
            getRecents: () => _services.WatchHistory.Document.Entries
                .Take(5)
                .Select(e => (e.Id, e.Title))
                .ToList(),
            onOpenRecent: entryId => DispatcherQueue.TryEnqueue(() =>
            {
                RestoreWindowFromTray();
                var entry = _services.WatchHistory.Document.Entries.FirstOrDefault(e => e.Id == entryId);
                if (entry is null) return;
                if (entry.SourceKind == "localFile") OpenCinema(entry.ResumeTarget, resumePositionSeconds: WatchHistoryService.ResolveResumePosition(entry.PositionSeconds, entry.IsCompleted));
                else if (entry.SourceKind == "podcast") OpenPodcasts(resumeTarget: entry.ResumeTarget, resumePositionSeconds: WatchHistoryService.ResolveResumePosition(entry.PositionSeconds, entry.IsCompleted));
                else OpenChannelByPluginIdOrUrl(entry.SourcePluginID, entry.ResumeTarget);
            }),
            onOpenFile: () => DispatcherQueue.TryEnqueue(async () =>
            {
                RestoreWindowFromTray();
                await ShowOpenFilePickerAsync();
            }),
            initiallyVisible: _services.Preferences.Current.ShowTrayIcon);
    }

    public async Task ShowOpenFilePickerAsync()
    {
        try
        {
            var picker = new global::Windows.Storage.Pickers.FileOpenPicker
            {
                SuggestedStartLocation = global::Windows.Storage.Pickers.PickerLocationId.VideosLibrary,
            };
            foreach (string ext in LocalLibraryService.AllSupportedMediaExtensions)
            {
                picker.FileTypeFilter.Add(ext);
            }
            InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
            var file = await picker.PickSingleFileAsync();
            if (file is not null && !string.IsNullOrWhiteSpace(file.Path))
            {
                OpenCinema(file.Path);
            }
        }
        catch (Exception ex)
        {
            ShowNotice($"Failed to open file picker: {ex.Message}");
        }
    }

    private async void TitleBarOpenFileButton_Click(object sender, RoutedEventArgs e) =>
        await ShowOpenFilePickerAsync();

    public async Task ShowOpenStreamDialogAsync(string? initialUrl = null)
    {
        if (Content?.XamlRoot is not { } root)
        {
            return;
        }
        var resolved = await OpenStreamDialog.ShowAsync(root, initialUrl);
        if (resolved is { Ok: true, StreamUrl: not null })
        {
            OpenCinema(resolved.StreamUrl);
        }
    }

    private void CancelQuitArm(bool hideBanner)
    {
        _quitArmGeneration++;
        _quitArmTimer?.Stop();
        _quitProtection.Reset();
        if (hideBanner)
        {
            string hint = LocalizedStrings.Get("quitProtection_toastHint", "Press Ctrl+Q again to quit");
            if (ViewModel.IsBannerOpen && string.Equals(ViewModel.BannerMessage, hint, StringComparison.Ordinal))
            {
                ViewModel.IsBannerOpen = false;
            }
        }
    }

    private void ScheduleQuitArmExpiry()
    {
        if (_quitArmTimer is null)
        {
            _quitArmTimer = DispatcherQueue.CreateTimer();
            _quitArmTimer.Interval = QuitProtectionPolicy.DefaultDoublePressWindow;
            _quitArmTimer.IsRepeating = false;
            _quitArmTimer.Tick += (_, _) =>
            {
                _quitProtection.Reset();
                string hint = LocalizedStrings.Get("quitProtection_toastHint", "Press Ctrl+Q again to quit");
                if (ViewModel.IsBannerOpen && string.Equals(ViewModel.BannerMessage, hint, StringComparison.Ordinal))
                {
                    ViewModel.IsBannerOpen = false;
                }
                if (_trayIcon?.IsRegistered == true)
                {
                    ShowWindow(WindowNative.GetWindowHandle(this), 0); // SW_HIDE
                }
            };
        }
        _quitArmTimer.Stop();
        _quitArmGeneration++;
        _quitArmTimer.Start();
    }

    private void RestoreWindowFromTray()
    {
        CancelQuitArm(hideBanner: true);
        IntPtr hwnd = WindowNative.GetWindowHandle(this);
        ShowWindow(hwnd, 9); // SW_RESTORE
        SetForegroundWindow(hwnd);
        Activate();
    }

    private void UpdateKeepAwake(bool active)
    {
        if (_keepAwakeActive == active || !OperatingSystem.IsWindows())
        {
            return;
        }
        _keepAwakeActive = active;
        _ = SetThreadExecutionState(active
            ? (EsContinuous | EsSystemRequired | EsDisplayRequired)
            : EsContinuous);
    }

    private void RestoreOrSizeWindow()
    {
        var prefs = _services.Preferences.Current;
        if (prefs.WindowWidth is >= 640 and <= 7680
            && prefs.WindowHeight is >= 480 and <= 4320)
        {
            AppWindow.Resize(new SizeInt32(prefs.WindowWidth.Value, prefs.WindowHeight.Value));
            if (prefs.WindowX is { } x && prefs.WindowY is { } y)
            {
                var pt = new PointInt32(x, y);
                bool visibleOnDisplay = false;
                try
                {
                    var areas = DisplayArea.FindAll();
                    for (int i = 0; i < areas.Count; i++)
                    {
                        var work = areas[i].WorkArea;
                        if (pt.X >= work.X - 64 && pt.X < work.X + work.Width - 64
                            && pt.Y >= work.Y - 16 && pt.Y < work.Y + work.Height - 64)
                        {
                            visibleOnDisplay = true;
                            break;
                        }
                    }
                }
                catch
                {
                    visibleOnDisplay = false;
                }
                if (visibleOnDisplay)
                {
                    AppWindow.Move(pt);
                }
            }
            return;
        }
        SizeWindowInDips(1280, 820);
    }

    private void PersistWindowGeometry()
    {
        if (AppWindow.Presenter is not OverlappedPresenter op || op.State != OverlappedPresenterState.Restored)
        {
            return;
        }
        var size = AppWindow.Size;
        var pos = AppWindow.Position;
        if (size.Width < 640 || size.Height < 480)
        {
            return;
        }
        _services.Preferences.Update(p =>
        {
            p.WindowWidth = size.Width;
            p.WindowHeight = size.Height;
            p.WindowX = pos.X;
            p.WindowY = pos.Y;
        });
    }

    public void EvictChannelSession(string pluginId) =>
        PersistentWebStage.EvictChannel(pluginId);

    private void SizeWindowInDips(double dipWidth, double dipHeight)
    {
        IntPtr hwnd = WindowNative.GetWindowHandle(this);
        double scale = GetDpiForWindow(hwnd) / 96.0;
        if (scale <= 0)
        {
            scale = 1.0;
        }
        AppWindow.Resize(new SizeInt32(
            (int)Math.Round(dipWidth * scale),
            (int)Math.Round(dipHeight * scale)));
    }

    private void ApplyWindowIcon()
    {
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

    private bool IsWebStageVisible => PersistentWebStage.Visibility == Visibility.Visible;
}

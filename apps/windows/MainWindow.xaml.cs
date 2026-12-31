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

public interface IStagePageActions
{
    void FocusSearch();
    void RefreshContent();
    bool TryNavigateBack();
    bool TryNavigateForward();
    void HandleEscape();
}

public sealed partial class MainWindow : Window
{
    private readonly AppServices _services;
    private readonly LaunchOptions _initialOptions;
    private string? _pendingMediaPath;
    private string? _pendingPrimarySubPath;
    private string? _pendingSecondarySubPath;
    private string? _pendingPodcastXmlPath;
    private bool _suppressNavSelection;
    private bool _forceQuit;
    private readonly QuitProtectionPolicy _quitProtection = new();
    private Microsoft.UI.Dispatching.DispatcherQueueTimer? _quitArmTimer;
    private uint _quitArmGeneration;
    private SmtcService? _smtc;
    private TrayIconService? _trayIcon;
    private bool _keepAwakeActive;

    private const uint EsContinuous = 0x80000000;
    private const uint EsSystemRequired = 0x00000001;
    private const uint EsDisplayRequired = 0x00000002;

    public string ActiveTheme { get; private set; } = "dark";
    public MainViewModel ViewModel { get; }

    [DllImport("User32.dll")]
    private static extern uint GetDpiForWindow(IntPtr hwnd);

    [DllImport("User32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    [DllImport("User32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("kernel32.dll")]
    private static extern uint SetThreadExecutionState(uint esFlags);

    public MainWindow(AppServices services, LaunchOptions initialOptions)
    {
        _services = services;
        _initialOptions = initialOptions;
        _pendingMediaPath = initialOptions.MediaPath;
        _pendingPrimarySubPath = initialOptions.PrimarySubtitlePath;
        _pendingSecondarySubPath = initialOptions.SecondarySubtitlePath;
        _pendingPodcastXmlPath = initialOptions.PodcastXmlPath;
        ViewModel = new MainViewModel(services);

        InitializeComponent();
        AppTitleBar.Title = LocalizedStrings.Get("app_name", "Scena");
        StartupInfoBar.Title = LocalizedStrings.Get("settings_tab_diagnostics", "Diagnostics");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(
            DoubanPillButton,
            LocalizedStrings.Get("inspector_ratingDouban", "Douban"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(
            ImdbPillButton,
            LocalizedStrings.Get("inspector_ratingIMDb", "IMDb"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(
            NavView,
            LocalizedStrings.Get("nav_toggleSidebar", "Main Navigation"));
        string openFileLabel = LocalizedStrings.Get("toolbar_openFile", "Open File…");
        ToolTipService.SetToolTip(TitleBarOpenFileButton, openFileLabel);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(TitleBarOpenFileButton, openFileLabel);

        ExtendsContentIntoTitleBar = true;
        SetTitleBar(AppTitleBar);

        RestoreOrSizeWindow();
        ApplyWindowIcon();
        ApplyTheme(_services.Preferences.Current.Theme);

        IntPtr hwnd = WindowNative.GetWindowHandle(this);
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
            }));
        AppWindow.Changed += (_, args) =>
        {
            if (args.DidPresenterChange)
            {
                bool isFullscreen = AppWindow.Presenter.Kind == AppWindowPresenterKind.FullScreen;
                _trayIcon?.SetFullscreenSuspended(isFullscreen);
            }
        };
        AppWindow.Closing += (_, args) =>
        {
            PersistWindowGeometry();
            if (!_forceQuit && _services.Preferences.Current.CloseToTray && _trayIcon?.IsRegistered == true)
            {
                args.Cancel = true;
                ShowWindow(hwnd, 0); // SW_HIDE
                return;
            }
            if (ContentFrame.Content is Views.CinemaStagePage cinema)
            {
                cinema.PrepareForWindowClose();
            }
            else if (ContentFrame.Content is Views.VideoWallPage wall)
            {
                wall.PrepareForWindowClose();
            }
        };
        Closed += (_, _) =>
        {
            UpdateKeepAwake(false);
            CancelQuitArm(hideBanner: false);
            PersistentWebStage.DisposeAllSessions();
            _smtc?.Dispose();
            _smtc = null;
            _trayIcon?.Dispose();
            _trayIcon = null;
        };
        _services.Playback.StateChanged += (_, snap) =>
        {
            bool keepAwake = snap.IsPlaying
                && snap.SourceKind is PlaybackSourceKind.Cinema or PlaybackSourceKind.VideoWall or PlaybackSourceKind.WebChannel;
            UpdateKeepAwake(keepAwake);
            DispatcherQueue.TryEnqueue(() => RefreshNowPlayingRow(snap));
        };

        var settingsAccel = new KeyboardAccelerator
        {
            Key = (global::Windows.System.VirtualKey)188, // VK_OEM_COMMA (Ctrl+,)
            Modifiers = global::Windows.System.VirtualKeyModifiers.Control,
        };
        settingsAccel.Invoked += SettingsAccelerator_Invoked;
        RootGrid.KeyboardAccelerators.Add(settingsAccel);

        // Secret Mode reveal/hide (Ctrl+Alt+Shift+H)
        var secretAccel = new KeyboardAccelerator
        {
            Key = VirtualKey.H,
            Modifiers = VirtualKeyModifiers.Control | VirtualKeyModifiers.Menu | VirtualKeyModifiers.Shift,
        };
        secretAccel.Invoked += (_, args) =>
        {
            ToggleSecretMode();
            args.Handled = true;
        };
        RootGrid.KeyboardAccelerators.Add(secretAccel);

        // Ctrl+1..9 quick sidebar navigation
        for (int i = 1; i <= 9; i++)
        {
            int idx = i - 1;
            var numAccel = new KeyboardAccelerator
            {
                Key = (VirtualKey)((int)VirtualKey.Number1 + idx),
                Modifiers = VirtualKeyModifiers.Control,
            };
            numAccel.Invoked += (_, args) =>
            {
                if (TryActivateNavIndex(idx)) args.Handled = true;
            };
            RootGrid.KeyboardAccelerators.Add(numAccel);
        }

        // Open Stream URL (Ctrl+U)
        var openStreamAccel = new KeyboardAccelerator
        {
            Key = VirtualKey.U,
            Modifiers = VirtualKeyModifiers.Control,
        };
        openStreamAccel.Invoked += async (_, args) =>
        {
            args.Handled = true;
            await ShowOpenStreamDialogAsync();
        };
        RootGrid.KeyboardAccelerators.Add(openStreamAccel);

        PopulateNavigationItems();
        NavigateToRoute(_initialOptions.Route, _initialOptions.ChannelSlug, _initialOptions.SettingsTabIndex);
        _ = Task.Run(() => _services.Ratings.MaybeAutoRefreshImdbWeeklyAsync());
        if (_services.Preferences.Current.AutoCheckUpdates)
        {
            _ = Task.Run(async () =>
            {
                var res = await UpdateCheckerService.CheckInBackgroundIfDueAsync(_services.Preferences.SupportDirectory);
                if (res is { Succeeded: true, HasUpdate: true, TagName: not null })
                {
                    DispatcherQueue.TryEnqueue(() =>
                        ShowNotice(LocalizedStrings.Format(
                            "updates_availableFormat",
                            "Update Available: {0}…",
                            res.TagName)));
                }
            });
        }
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

    public Visibility BoolToVisibility(bool value) =>
        value ? Visibility.Visible : Visibility.Collapsed;

    public static bool ResolveEffectiveIsDark(string? theme)
    {
        if (string.Equals(theme, "light", StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }
        if (string.Equals(theme, "dark", StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }
        try
        {
            var ui = new global::Windows.UI.ViewManagement.UISettings();
            var bg = ui.GetColorValue(global::Windows.UI.ViewManagement.UIColorType.Background);
            double luminance = (0.299 * bg.R) + (0.587 * bg.G) + (0.114 * bg.B);
            return luminance < 128.0;
        }
        catch
        {
            return true;
        }
    }

    public void ApplyLanguage()
    {
        AppTitleBar.Title = LocalizedStrings.Get("app_name", "Scena");
        StartupInfoBar.Title = LocalizedStrings.Get("settings_tab_diagnostics", "Diagnostics");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(
            DoubanPillButton,
            LocalizedStrings.Get("inspector_ratingDouban", "Douban"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(
            ImdbPillButton,
            LocalizedStrings.Get("inspector_ratingIMDb", "IMDb"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(
            NavView,
            LocalizedStrings.Get("nav_toggleSidebar", "Main Navigation"));
        string openFileLabel = LocalizedStrings.Get("toolbar_openFile", "Open File…");
        ToolTipService.SetToolTip(TitleBarOpenFileButton, openFileLabel);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(TitleBarOpenFileButton, openFileLabel);
        PopulateNavigationItems();
        if (ContentFrame.Content is SettingsPage settingsPage)
        {
            UpdateSettingsSubtitle(settingsPage.ViewModel.SelectedTabIndex);
        }
    }

    public void ApplyTheme(string theme)
    {
        string normalized = theme?.Trim().ToLowerInvariant() switch
        {
            "light" => "light",
            "system" => "system",
            _ => "dark",
        };
        ActiveTheme = normalized;
        bool effectiveDark = ResolveEffectiveIsDark(normalized);
        RootGrid.RequestedTheme = normalized switch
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

        _trayIcon?.UpdateThemeIcon(effectiveDark);
        RefreshChannelNavIcons(effectiveDark);
        PersistentWebStage.ApplyTheme(normalized);
    }

    public static string LocalizeChannelSection(ChannelSection section) => section switch
    {
        ChannelSection.Listening => LocalizedStrings.Get("nav_sectionAudio", "Listening"),
        ChannelSection.Reading => LocalizedStrings.Get("nav_sectionReading", "Reading"),
        _ => LocalizedStrings.Get("nav_sectionVideo", "Watching"),
    };

    private static string FormatChannelSubtitle(ChannelInfo channel) =>
        channel.DrmProtected
            ? LocalizedStrings.Get("webChannel_drmIsolatedBadge", "DRM · Isolated")
            : LocalizeChannelSection(channel.Section);

    private void RefreshChannelNavIcons(bool isDarkTheme)
    {
        foreach (object entry in NavView.MenuItems)
        {
            if (entry is NavigationViewItem item
                && item.Tag is string tag
                && tag.StartsWith("channel/", StringComparison.OrdinalIgnoreCase))
            {
                string slug = tag["channel/".Length..];
                var ch = _services.Channels.FindBySlug(slug);
                ChannelIconFactory.UpdateNavIcon(
                    item,
                    slug,
                    isDarkTheme,
                    ch?.Glyph ?? ChannelIconService.FallbackGlyphForSlug(slug));
            }
        }
    }

    public void HandleExternalActivation(LaunchOptions options)
    {
        RestoreWindowFromTray();
        if (!string.IsNullOrWhiteSpace(options.Theme))
        {
            ApplyTheme(options.Theme);
        }
        if (!string.IsNullOrWhiteSpace(options.MediaPath))
        {
            _pendingMediaPath = options.MediaPath;
            _pendingPrimarySubPath = options.PrimarySubtitlePath;
            _pendingSecondarySubPath = options.SecondarySubtitlePath;
        }
        if (!string.IsNullOrWhiteSpace(options.PodcastXmlPath))
        {
            _pendingPodcastXmlPath = options.PodcastXmlPath;
        }
        NavigateToRoute(options.Route, options.ChannelSlug, options.SettingsTabIndex);
    }

    public void OpenPodcasts(string? xmlPath = null, string? resumeTarget = null, double? resumePositionSeconds = null)
    {
        ShowFrameStage();
        SelectNavTag("podcasts");
        object? param = !string.IsNullOrWhiteSpace(resumeTarget)
            ? new PodcastNavArgs(xmlPath, resumeTarget, resumePositionSeconds)
            : xmlPath;
        ContentFrame.Navigate(typeof(PodcastsPage), param);
        ViewModel.ActiveTitle = LocalizedStrings.Get("nav_podcasts", "Podcasts");
        ViewModel.ActiveSubtitle = LocalizedStrings.Get("nav_rssAtomOpml", "RSS · Atom · OPML");
        UpdateBackButtonState();
    }

    public void ShowNotice(string message)
    {
        ViewModel.BannerMessage = message;
        ViewModel.IsBannerOpen = true;
    }

    public void OpenLocalLibrary(string? selectFilePath = null)
    {
        ShowFrameStage();
        SelectNavTag("library");
        ContentFrame.Navigate(typeof(LibraryPage), selectFilePath);
        ViewModel.ActiveTitle = LocalizedStrings.Get("nav_localMedia", "Local Media");
        ViewModel.ActiveSubtitle = LocalizedStrings.Get("window_winMainwindowFoldersNfoMetadata", "Folders & NFO Metadata");
        UpdateBackButtonState();
    }

    public void OpenVideoWall() => NavigateToRoute("video-wall");

    public void OpenCinema(
        string? mediaPath,
        IReadOnlyList<string>? playlist = null,
        string? primarySub = null,
        string? secondarySub = null,
        double? resumePositionSeconds = null)
    {
        ShowFrameStage();
        SelectNavTag("library");
        ContentFrame.Navigate(
            typeof(CinemaStagePage),
            new CinemaNavArgs(mediaPath, playlist, primarySub, secondarySub, resumePositionSeconds));
        ViewModel.ActiveTitle = string.IsNullOrWhiteSpace(mediaPath)
            ? LocalizedStrings.Get("cinema_title", "Cinema Player")
            : Path.GetFileNameWithoutExtension(mediaPath);
        ViewModel.ActiveSubtitle = LocalizedStrings.Get("window_winMainwindowNativeLibmpvPlayer", "Native libmpv Player");
        UpdateBackButtonState();
    }

    public void ToggleSecretMode()
    {
        ViewModel.IsSecretRevealed = !ViewModel.IsSecretRevealed;
        OnCatalogChanged();
        ShowNotice(ViewModel.IsSecretRevealed
            ? LocalizedStrings.Get("settings_secretReveal", "Secret channels revealed.")
            : LocalizedStrings.Get("settings_secretHide", "Secret channels hidden."));
    }

    private bool TryActivateNavIndex(int index)
    {
        var navItems = NavView.MenuItems.OfType<NavigationViewItem>().ToList();
        if (index < 0 || index >= navItems.Count) return false;
        var item = navItems[index];
        NavView.SelectedItem = item;
        if (item.Tag is string tag)
        {
            if (tag.StartsWith("channel/", StringComparison.OrdinalIgnoreCase))
                NavigateToRoute(tag, channelSlug: tag["channel/".Length..]);
            else
                NavigateToRoute(tag);
            return true;
        }
        return false;
    }

    public void OpenChannelByPluginIdOrUrl(string pluginId, string? targetUrl = null)
    {
        var channel = _services.Channels.FindByPluginId(pluginId);
        if (channel is not null)
        {
            if (!_services.ChannelsState.IsChannelEnabled(channel.PluginId))
            {
                ShowNotice(LocalizedStrings.Format("window_winMainwindowChannel0IsDisabled", "Channel '{0}' is disabled. Enable it in Settings → Channels to open it.", channel.Name));
                return;
            }
            SelectNavTag($"channel/{channel.Slug}");
            ShowWebStage(channel, targetUrl);
            ViewModel.ActiveTitle = channel.Name;
            ViewModel.ActiveSubtitle = FormatChannelSubtitle(channel);
            UpdateBackButtonState();
            return;
        }

        if (!string.IsNullOrWhiteSpace(targetUrl)
            && Uri.TryCreate(targetUrl, UriKind.Absolute, out var uri)
            && string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            _ = global::Windows.System.Launcher.LaunchUriAsync(uri);
        }
    }

    public void UpdateSettingsSubtitle(int tabIndex)
    {
        ViewModel.ActiveTitle = LocalizedStrings.SettingsTitle;
        ViewModel.ActiveSubtitle = tabIndex switch
        {
            1 => LocalizedStrings.Get("settings_tab_playback", "Playback"),
            2 => LocalizedStrings.Get("settings_tab_channels", "Channels"),
            3 => LocalizedStrings.Get("settings_tab_plugins", "Plugins"),
            4 => LocalizedStrings.Get("settings_tab_videoWall", "Wall"),
            5 => LocalizedStrings.Get("settings_tab_ratings", "Ratings"),
            _ => LocalizedStrings.Get("settings_tab_general", "General"),
        };
    }

    public void NavigateToSettings(int tabIndex = 0)
    {
        ShowFrameStage();
        _suppressNavSelection = true;
        NavView.SelectedItem = NavView.SettingsItem;
        _suppressNavSelection = false;

        ContentFrame.Navigate(typeof(SettingsPage), tabIndex);
        UpdateSettingsSubtitle(tabIndex);
        UpdateBackButtonState();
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

    private void ShowFrameStage()
    {
        PersistentWebStage.SetStageVisible(false);
        ContentFrame.Visibility = Visibility.Visible;
    }

    private void ShowWebStage(ChannelInfo channel, string? targetUrl)
    {
        // Pause hidden video stages so they never fight the active WebChannel while leaving audio podcasts alive.
        if (ContentFrame.Content is Views.CinemaStagePage)
        {
            if (_services.CinemaPlayer.State.IsPlaying)
            {
                _services.CinemaPlayer.Pause();
                _services.Playback.ReportPaused(PlaybackSourceKind.Cinema);
            }
        }
        else if (ContentFrame.Content is Views.VideoWallPage wall)
        {
            wall.PauseForHiddenStage();
        }
        ContentFrame.Visibility = Visibility.Collapsed;
        PersistentWebStage.ActivateChannel(channel, targetUrl);
    }

    public void RefreshSidebarIndicators()
    {
        OnCatalogChanged();
    }

    private void RefreshNowPlayingRow(PlaybackSnapshot snap)
    {
        if (NavView.MenuItems.OfType<NavigationViewItem>().FirstOrDefault(i => Equals(i.Tag, "__now_playing__")) is { } existing)
        {
            if (snap.SourceKind == PlaybackSourceKind.None)
            {
                NavView.MenuItems.Remove(existing);
            }
            else
            {
                existing.Content = MakeNowPlayingContent(snap);
            }
        }
        else if (snap.SourceKind != PlaybackSourceKind.None)
        {
            var np = new NavigationViewItem
            {
                Tag = "__now_playing__",
                Icon = new FontIcon { Glyph = "\uE768" },
                Content = MakeNowPlayingContent(snap),
            };
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(np, "Nav_NowPlaying");
            NavView.MenuItems.Insert(0, np);
        }
    }

    private static UIElement MakeNowPlayingContent(PlaybackSnapshot snap)
    {
        var row = new Grid { ColumnSpacing = 6 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var title = new TextBlock
        {
            Text = string.IsNullOrWhiteSpace(snap.Title) ? LocalizedStrings.Get("nav_nowPlaying", "Now Playing") : snap.Title,
            Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"],
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
            MaxLines = 1,
        };
        var badge = new FontIcon
        {
            Glyph = snap.IsPlaying ? "\uE995" : "\uE769",
            FontSize = 10,
            Foreground = (Brush)Application.Current.Resources["ScenaBrushPrimary"],
            VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(title, 0);
        Grid.SetColumn(badge, 1);
        row.Children.Add(title);
        row.Children.Add(badge);
        return row;
    }

    private void PopulateNavigationItems()
    {
        _suppressNavSelection = true;
        NavView.MenuItems.Clear();
        bool isDark = ResolveEffectiveIsDark(ActiveTheme);

        // Dynamic Now Playing row
        var snap = _services.Playback.Snapshot;
        if (snap.SourceKind != PlaybackSourceKind.None)
        {
            var np = new NavigationViewItem
            {
                Tag = "__now_playing__",
                Icon = new FontIcon { Glyph = "\uE768" },
                Content = MakeNowPlayingContent(snap),
            };
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(np, "Nav_NowPlaying");
            NavView.MenuItems.Add(np);
        }

        // Library + item count badges
        int historyCount = _services.WatchHistory.Document.Entries.Count;
        int unplayedPodcasts = CountUnplayedPodcastEpisodes();
        NavView.MenuItems.Add(new NavigationViewItemHeader { Content = LocalizedStrings.Get("nav_librarySection", "Library") });
        NavView.MenuItems.Add(MakeNavItem(LocalizedStrings.Get("nav_recentlyWatched", "Recently Enjoyed"), "recently-enjoyed", "\uE81C", historyCount > 0 ? historyCount : null));
        if (ViewModel.IsBuiltInPluginEnabled("com.scenaplayer.plugin.library"))
        {
            int folderCount = _services.Preferences.Current.LibraryFolders.Count;
            NavView.MenuItems.Add(MakeNavItem(LocalizedStrings.Get("nav_localMedia", "Local Media"), "library", "\uE8B7", folderCount > 0 ? folderCount : null));
        }

        // Pinned channels
        var pinned = ViewModel.GetPinnedChannels();
        if (pinned.Count > 0)
        {
            NavView.MenuItems.Add(new NavigationViewItemHeader { Content = LocalizedStrings.Get("nav_pinned", "Pinned") });
            foreach (var ch in pinned)
            {
                NavView.MenuItems.Add(MakeChannelNavItem(ch, isDark));
            }
        }

        // Watching
        NavView.MenuItems.Add(new NavigationViewItemHeader { Content = LocalizedStrings.Get("nav_sectionVideo", "Watching") });
        if (ViewModel.IsBuiltInPluginEnabled("com.scenaplayer.plugin.tubewall"))
        {
            int wallCount = _services.VideoWall.Document.Tiles.Count;
            NavView.MenuItems.Add(MakeNavItem(LocalizedStrings.Get("nav_tubeWall", "Wall"), "video-wall", "\uE714", wallCount > 0 ? wallCount : null));
        }
        foreach (var ch in ViewModel.GetEnabledChannels(ChannelSection.Watching).Where(c => !c.IsCustom))
        {
            NavView.MenuItems.Add(MakeChannelNavItem(ch, isDark));
        }

        // Listening
        NavView.MenuItems.Add(new NavigationViewItemHeader { Content = LocalizedStrings.Get("nav_sectionAudio", "Listening") });
        if (ViewModel.IsBuiltInPluginEnabled("com.scenaplayer.plugin.podcasts"))
        {
            NavView.MenuItems.Add(MakeNavItem(LocalizedStrings.Get("nav_podcasts", "Podcasts"), "podcasts", "\uE720", unplayedPodcasts > 0 ? unplayedPodcasts : null));
        }
        foreach (var ch in ViewModel.GetEnabledChannels(ChannelSection.Listening).Where(c => !c.IsCustom))
        {
            NavView.MenuItems.Add(MakeChannelNavItem(ch, isDark));
        }

        // Reading
        var readingChannels = ViewModel.GetEnabledChannels(ChannelSection.Reading).Where(c => !c.IsCustom).ToList();
        if (readingChannels.Count > 0)
        {
            NavView.MenuItems.Add(new NavigationViewItemHeader { Content = LocalizedStrings.Get("nav_sectionReading", "Reading") });
            foreach (var ch in readingChannels)
            {
                NavView.MenuItems.Add(MakeChannelNavItem(ch, isDark));
            }
        }

        // OTHER section (custom user channels)
        var customChannels = _services.ChannelsState.OrderChannels(
            _services.Channels.Channels.Where(c => c.IsCustom && _services.ChannelsState.IsChannelEnabled(c.PluginId) && !_services.ChannelsState.IsChannelSecret(c.PluginId)));
        if (customChannels.Count > 0)
        {
            NavView.MenuItems.Add(new NavigationViewItemHeader { Content = LocalizedStrings.Get("nav_sectionOther", "Other") });
            foreach (var ch in customChannels)
            {
                NavView.MenuItems.Add(MakeChannelNavItem(ch, isDark));
            }
        }

        // Secret (only when revealed via Ctrl+Alt+Shift+H)
        var secretChannels = ViewModel.GetSecretChannels();
        if (secretChannels.Count > 0)
        {
            NavView.MenuItems.Add(new NavigationViewItemHeader { Content = LocalizedStrings.Get("settings_secretPlugin", "Secret") });
            foreach (var ch in secretChannels)
            {
                NavView.MenuItems.Add(MakeChannelNavItem(ch, isDark, fallbackGlyph: "\uE72E"));
            }
        }

        _suppressNavSelection = false;
    }

    private int CountUnplayedPodcastEpisodes()
    {
        var completed = new HashSet<string>(
            _services.WatchHistory.Document.Entries.Where(e => e.IsCompleted).Select(e => e.ResumeTarget),
            StringComparer.OrdinalIgnoreCase);
        return _services.Podcasts.Document.Shows.SelectMany(s => s.Episodes).Count(ep => !completed.Contains(ep.AudioUrl));
    }

    private NavigationViewItem MakeChannelNavItem(ChannelInfo ch, bool isDarkTheme, string? fallbackGlyph = null)
    {
        string tag = $"channel/{ch.Slug}";
        bool isPlaying = PersistentWebStage.IsChannelPlaying(ch.PluginId);
        bool isMuted = PersistentWebStage.IsChannelMuted(ch.PluginId);
        bool isPinned = _services.ChannelsState.IsChannelPinned(ch.PluginId);

        var row = new Grid { ColumnSpacing = 4 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.Children.Add(new TextBlock
        {
            Text = ch.Name,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
            MaxLines = 1,
        });

        if (isPlaying || isMuted)
        {
            var muteBtn = new Button
            {
                Padding = new Thickness(4, 1, 4, 1),
                Background = new SolidColorBrush(Colors.Transparent),
                BorderThickness = new Thickness(0),
                Content = new FontIcon
                {
                    Glyph = isMuted ? "\uE74F" : "\uE995",
                    FontSize = 11,
                    Foreground = (Brush)Application.Current.Resources[isMuted ? "TextFillColorSecondaryBrush" : "ScenaBrushPrimary"],
                },
            };
            muteBtn.Click += (_, _) => PersistentWebStage.ToggleMuteChannel(ch.PluginId);
            Grid.SetColumn(muteBtn, 1);
            row.Children.Add(muteBtn);
        }

        // Right-click Context MenuFlyout
        var flyout = new MenuFlyout();
        var pinItem = new MenuFlyoutItem { Text = isPinned ? (LocalizedStrings.Get("nav_unpin", "Unpin")) : (LocalizedStrings.Get("window_winMainwindowPinToSidebar", "Pin to Sidebar")) };
        pinItem.Click += (_, _) => { _services.ChannelsState.SetChannelPinned(ch.PluginId, !isPinned); OnCatalogChanged(); };
        var openExtItem = new MenuFlyoutItem { Text = LocalizedStrings.Get("webChannel_openInBrowser", "Open in Browser") };
        openExtItem.Click += (_, _) =>
        {
            string url = PersistentWebStage.GetActiveUrlForChannel(ch.PluginId) ?? ch.Descriptor.HomeURL;
            if (Uri.TryCreate(url, UriKind.Absolute, out var uri)) _ = global::Windows.System.Launcher.LaunchUriAsync(uri);
        };
        var copyLinkItem = new MenuFlyoutItem { Text = LocalizedStrings.Get("webChannel_copyLink", "Copy Link") };
        copyLinkItem.Click += (_, _) =>
        {
            string url = PersistentWebStage.GetActiveUrlForChannel(ch.PluginId) ?? ch.Descriptor.HomeURL;
            var pkg = new global::Windows.ApplicationModel.DataTransfer.DataPackage();
            pkg.SetText(url);
            global::Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(pkg);
            ShowNotice(LocalizedStrings.Get("window_winMainwindowCopiedLink", "Copied link."));
        };
        var muteItem = new MenuFlyoutItem { Text = LocalizedStrings.Get(isMuted ? "nav_unmuteSource" : "nav_muteSource", isMuted ? "Unmute" : "Mute") };
        muteItem.Click += (_, _) => PersistentWebStage.ToggleMuteChannel(ch.PluginId);
        var wallItem = new MenuFlyoutItem { Text = LocalizedStrings.Get("webChannel_sendToVideoWall", "Send to Wall") };
        wallItem.Click += (_, _) =>
        {
            string url = PersistentWebStage.GetActiveUrlForChannel(ch.PluginId) ?? ch.Descriptor.HomeURL;
            if (_services.VideoWall.AddTile(ch.Name, url, "web") is not null) ShowNotice(LocalizedStrings.Format("window_winMainwindowSent0ToVideo", "Sent {0} to Wall.", ch.Name));
        };
        var signOutItem = new MenuFlyoutItem { Text = LocalizedStrings.Get("webChannel_signOut", "Sign Out / Clear Session") };
        signOutItem.Click += (_, _) => PersistentWebStage.SignOutChannel(ch.PluginId);

        flyout.Items.Add(pinItem);
        flyout.Items.Add(openExtItem);
        flyout.Items.Add(copyLinkItem);
        flyout.Items.Add(muteItem);
        flyout.Items.Add(wallItem);
        flyout.Items.Add(new MenuFlyoutSeparator());
        flyout.Items.Add(signOutItem);

        var item = new NavigationViewItem
        {
            Content = row,
            Tag = tag,
            Icon = ChannelIconFactory.CreateNavIcon(ch.Slug, isDarkTheme, fallbackGlyph ?? ch.Glyph),
            ContextFlyout = flyout,
        };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(item, $"Nav_{tag.Replace('/', '_')}");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(item, ch.Name);
        return item;
    }

    private static NavigationViewItem MakeNavItem(string label, string tag, string glyph, int? countBadge = null)
    {
        object content = label;
        if (countBadge is > 0)
        {
            var grid = new Grid { ColumnSpacing = 6 };
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            grid.Children.Add(new TextBlock { Text = label, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center });
            var pill = new Border
            {
                CornerRadius = new CornerRadius(9),
                Padding = new Thickness(6, 1, 6, 1),
                Background = (Brush)Application.Current.Resources["SubtleFillColorSecondaryBrush"],
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock
                {
                    Text = countBadge.Value > 99 ? "99+" : countBadge.Value.ToString(),
                    FontSize = 10,
                    Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"],
                },
            };
            Grid.SetColumn(pill, 1);
            grid.Children.Add(pill);
            content = grid;
        }
        var item = new NavigationViewItem
        {
            Content = content,
            Tag = tag,
            Icon = new FontIcon { Glyph = glyph },
        };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(item, $"Nav_{tag.Replace('/', '_')}");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(item, label);
        return item;
    }

    private void NavigateToRoute(string route, string? channelSlug = null, int? settingsTab = null)
    {
        if (settingsTab.HasValue)
        {
            NavigateToSettings(settingsTab.Value);
            return;
        }

        if (!string.IsNullOrEmpty(channelSlug))
        {
            var ch = _services.Channels.FindBySlug(channelSlug);
            if (ch is null)
            {
                if (!_services.Kernel.IsAvailable)
                {
                    ShowNotice(_services.Kernel.UnavailableReason
                        ?? "Native Rust core DLL is unavailable; channels cannot be opened.");
                }
                else
                {
                    ShowNotice($"{LocalizedStrings.Get("webChannel_notFound", "Channel not found: ")}{channelSlug}");
                }
                NavigateToRoute("recently-enjoyed");
                return;
            }
            if (!_services.ChannelsState.IsChannelEnabled(ch.PluginId))
            {
                ShowNotice(LocalizedStrings.Format("window_winMainwindowChannel0IsDisabled", "Channel '{0}' is disabled. Enable it in Settings → Channels to open it.", ch.Name));
                NavigateToRoute("recently-enjoyed");
                return;
            }
            SelectNavTag($"channel/{ch.Slug}");
            ShowWebStage(ch, null);
            ViewModel.ActiveTitle = ch.Name;
            ViewModel.ActiveSubtitle = FormatChannelSubtitle(ch);
            UpdateBackButtonState();
            return;
        }

        if (route == "__now_playing__")
        {
            switch (_services.Playback.Snapshot.SourceKind)
            {
                case PlaybackSourceKind.Cinema: NavigateToRoute("cinema"); return;
                case PlaybackSourceKind.Podcast: NavigateToRoute("podcasts"); return;
                case PlaybackSourceKind.VideoWall: NavigateToRoute("video-wall"); return;
                case PlaybackSourceKind.WebChannel when PersistentWebStage.ActiveChannel is { } ac:
                    ShowWebStage(ac, null);
                    ViewModel.ActiveTitle = ac.Name;
                    ViewModel.ActiveSubtitle = FormatChannelSubtitle(ac);
                    return;
            }
        }

        ShowFrameStage();
        switch (route)
        {
            case "library":
                SelectNavTag("library");
                ContentFrame.Navigate(typeof(LibraryPage));
                ViewModel.ActiveTitle = LocalizedStrings.Get("nav_localMedia", "Local Media");
                ViewModel.ActiveSubtitle = LocalizedStrings.Get("window_winMainwindowFoldersNfoMetadata", "Folders & NFO Metadata");
                break;
            case "cinema":
                string? mediaPath = _pendingMediaPath;
                string? sub1 = _pendingPrimarySubPath;
                string? sub2 = _pendingSecondarySubPath;
                _pendingMediaPath = null;
                _pendingPrimarySubPath = null;
                _pendingSecondarySubPath = null;
                OpenCinema(mediaPath, playlist: null, primarySub: sub1, secondarySub: sub2);
                return;
            case "video-wall":
                SelectNavTag("video-wall");
                ContentFrame.Navigate(typeof(VideoWallPage));
                ViewModel.ActiveTitle = LocalizedStrings.Get("nav_tubeWall", "Wall");
                ViewModel.ActiveSubtitle = LocalizedStrings.Get("window_winMainwindowMultiTileLiveGrid", "Multi-Tile Live Grid");
                break;
            case "podcasts":
                string? podcastXml = _pendingPodcastXmlPath;
                _pendingPodcastXmlPath = null;
                SelectNavTag("podcasts");
                ContentFrame.Navigate(typeof(PodcastsPage), podcastXml);
                ViewModel.ActiveTitle = LocalizedStrings.Get("nav_podcasts", "Podcasts");
                ViewModel.ActiveSubtitle = LocalizedStrings.Get("nav_rssAtomOpml", "RSS · Atom · OPML");
                break;
            default:
                SelectNavTag("recently-enjoyed");
                ContentFrame.Navigate(typeof(RecentlyEnjoyedPage));
                ViewModel.ActiveTitle = LocalizedStrings.Get("nav_recentlyWatched", "Recently Enjoyed");
                ViewModel.ActiveSubtitle = LocalizedStrings.Get("window_winMainwindowUnifiedHistory", "Unified History");
                break;
        }

        UpdateBackButtonState();
    }

    private void SelectNavTag(string tag)
    {
        _suppressNavSelection = true;
        NavigationViewItem? matched = null;
        foreach (object item in NavView.MenuItems)
        {
            if (item is NavigationViewItem nvi && string.Equals(nvi.Tag as string, tag, StringComparison.OrdinalIgnoreCase))
            {
                matched = nvi;
                break;
            }
        }
        NavView.SelectedItem = matched;
        _suppressNavSelection = false;
    }

    private void NavView_Loaded(object sender, RoutedEventArgs e)
    {
        if (NavView.SettingsItem is NavigationViewItem settingsItem)
        {
            settingsItem.Content = LocalizedStrings.SettingsTitle;
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(settingsItem, "Nav_settings");
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(settingsItem, LocalizedStrings.SettingsTitle);
        }
    }

    private void NavView_SelectionChanged(NavigationView sender, NavigationViewSelectionChangedEventArgs args)
    {
        if (_suppressNavSelection)
        {
            return;
        }

        if (args.IsSettingsSelected)
        {
            NavigateToSettings(0);
            return;
        }

        if (args.SelectedItem is NavigationViewItem item && item.Tag is string tag)
        {
            if (tag.StartsWith("channel/", StringComparison.OrdinalIgnoreCase))
            {
                NavigateToRoute(tag, channelSlug: tag["channel/".Length..]);
            }
            else
            {
                NavigateToRoute(tag);
            }
        }
    }

    private void ContentFrame_Navigated(object sender, NavigationEventArgs e)
    {
        SyncChromeFromActivePage(e.Content, e.Parameter);
        UpdateBackButtonState();
    }

    private void SyncChromeFromActivePage(object? content, object? parameter)
    {
        if (ContentFrame.Content is not (LibraryPage or CinemaStagePage or WebChannelStagePage))
        {
            ViewModel.SetContextualRatings(null);
        }
        switch (content)
        {
            case RecentlyEnjoyedPage:
                SelectNavTag("recently-enjoyed");
                ViewModel.ActiveTitle = LocalizedStrings.Get("nav_recentlyWatched", "Recently Enjoyed");
                ViewModel.ActiveSubtitle = LocalizedStrings.Get("window_winMainwindowUnifiedHistory", "Unified History");
                break;
            case LibraryPage:
                SelectNavTag("library");
                ViewModel.ActiveTitle = LocalizedStrings.Get("nav_localMedia", "Local Media");
                ViewModel.ActiveSubtitle = LocalizedStrings.Get("window_winMainwindowFoldersNfoMetadata", "Folders & NFO Metadata");
                break;
            case CinemaStagePage cinemaPage:
                SelectNavTag("library");
                ViewModel.ActiveTitle = cinemaPage.ViewModel.Title;
                ViewModel.ActiveSubtitle = LocalizedStrings.Get("window_winMainwindowNativeLibmpvPlayer", "Native libmpv Player");
                break;
            case PodcastsPage:
                SelectNavTag("podcasts");
                ViewModel.ActiveTitle = LocalizedStrings.Get("nav_podcasts", "Podcasts");
                ViewModel.ActiveSubtitle = LocalizedStrings.Get("nav_rssAtomOpml", "RSS · Atom · OPML");
                break;
            case VideoWallPage:
                SelectNavTag("video-wall");
                ViewModel.ActiveTitle = LocalizedStrings.Get("nav_tubeWall", "Wall");
                ViewModel.ActiveSubtitle = LocalizedStrings.Get("window_winMainwindowMultiTileLiveGrid", "Multi-Tile Live Grid");
                break;
            case WebChannelStagePage webPage:
                var channel = (parameter as WebChannelNavArgs)?.Channel ?? webPage.ActiveChannel;
                if (channel is not null)
                {
                    SelectNavTag($"channel/{channel.Slug}");
                    ViewModel.ActiveTitle = channel.Name;
                    ViewModel.ActiveSubtitle = FormatChannelSubtitle(channel);
                }
                break;
            case SettingsPage settingsPage:
                _suppressNavSelection = true;
                NavView.SelectedItem = NavView.SettingsItem;
                _suppressNavSelection = false;
                int tabIdx = parameter is int idx ? idx : settingsPage.ViewModel.SelectedTabIndex;
                UpdateSettingsSubtitle(tabIdx);
                break;
        }
    }

    public void RefreshBackButtonState() => UpdateBackButtonState();

    private void UpdateBackButtonState()
    {
        bool pageCanGoBack = IsWebStageVisible
            ? PersistentWebStage.CanGoBack
            : ContentFrame.Content is IStagePageActions actions && actions.TryNavigateBackSupported();
        ViewModel.CanGoBack = (!IsWebStageVisible && ContentFrame.CanGoBack) || pageCanGoBack;
    }

    public void OnCatalogChanged()
    {
        object? selectedTag = (NavView.SelectedItem as NavigationViewItem)?.Tag;
        bool wasSettings = ReferenceEquals(NavView.SelectedItem, NavView.SettingsItem);
        PopulateNavigationItems();
        if (wasSettings)
        {
            _suppressNavSelection = true;
            NavView.SelectedItem = NavView.SettingsItem;
            _suppressNavSelection = false;
        }
        else if (selectedTag is string tag)
        {
            SelectNavTag(tag);
        }
    }

    public void SetContextualRatings(ContextualRatingState? state)
    {
        ViewModel.SetContextualRatings(state);
    }

    public void OnRatingsChanged()
    {
        ViewModel.RefreshRatingsPills();
    }

    public void OnDockAnimationChanged(bool enabled)
    {
        _trayIcon?.SetAnimationEnabled(enabled);
    }

    public void OnTrayAnimationStyleChanged(string style)
    {
        _trayIcon?.SetAnimationStyle(style);
    }

    private void AppTitleBar_PaneToggleRequested(TitleBar sender, object args)
    {
        NavView.IsPaneOpen = !NavView.IsPaneOpen;
    }

    private void AppTitleBar_BackRequested(TitleBar sender, object args)
    {
        HandleBack();
    }

    private void HandleBack()
    {
        if (IsWebStageVisible)
        {
            _ = PersistentWebStage.TryNavigateBack();
            return;
        }
        if (ContentFrame.Content is IStagePageActions actions && actions.TryNavigateBack())
        {
            return;
        }
        if (ContentFrame.CanGoBack)
        {
            ContentFrame.GoBack();
        }
    }

    private void ImdbPillButton_Click(object sender, RoutedEventArgs e)
    {
        if (ViewModel.ContextualRatings is { } ctx)
        {
            OpenChannelByPluginIdOrUrl("com.scenaplayer.plugin.imdb", ctx.ImdbTargetUrl);
        }
        else
        {
            NavigateToSettings(5);
        }
    }

    private void DoubanPillButton_Click(object sender, RoutedEventArgs e)
    {
        if (ViewModel.ContextualRatings is { } ctx
            && Uri.TryCreate(ctx.DoubanTargetUrl, UriKind.Absolute, out var uri)
            && string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            _ = global::Windows.System.Launcher.LaunchUriAsync(uri);
        }
        else
        {
            NavigateToSettings(5);
        }
    }

    private void SearchAccelerator_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        if (IsWebStageVisible)
        {
            PersistentWebStage.FocusSearch();
            args.Handled = true;
            return;
        }
        if (ContentFrame.Content is IStagePageActions actions)
        {
            actions.FocusSearch();
            args.Handled = true;
        }
    }

    private void RefreshAccelerator_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        if (IsWebStageVisible)
        {
            PersistentWebStage.RefreshContent();
            args.Handled = true;
            return;
        }
        if (ContentFrame.Content is IStagePageActions actions)
        {
            actions.RefreshContent();
            args.Handled = true;
        }
    }

    private void BackAccelerator_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        HandleBack();
        args.Handled = true;
    }

    private void ForwardAccelerator_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        if (IsWebStageVisible)
        {
            if (PersistentWebStage.TryNavigateForward()) args.Handled = true;
            return;
        }
        if (ContentFrame.Content is IStagePageActions actions && actions.TryNavigateForward())
        {
            args.Handled = true;
        }
        else if (ContentFrame.CanGoForward)
        {
            ContentFrame.GoForward();
            args.Handled = true;
        }
    }

    private void SettingsAccelerator_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        NavigateToSettings(0);
        args.Handled = true;
    }

    private void HideToTrayAccelerator_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        CancelQuitArm(hideBanner: true);
        if (_trayIcon?.IsRegistered == true)
        {
            ShowWindow(WindowNative.GetWindowHandle(this), 0); // SW_HIDE
        }
        else
        {
            // Tray unavailable: minimize instead of closing so playback stays protected.
            ShowWindow(WindowNative.GetWindowHandle(this), 6); // SW_MINIMIZE
            ShowNotice(LocalizedStrings.Get("quitProtection_toastHint", "Press Ctrl+Q again to quit"));
        }
        args.Handled = true;
    }

    private void QuitShortcutAccelerator_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        if (_quitProtection.HandleKeyboardQuit() == QuitProtectionAction.QuitNow)
        {
            CancelQuitArm(hideBanner: true);
            _forceQuit = true;
            Close();
        }
        else
        {
            // Keep the window visible and focused during the 1.5s arm window so a second Ctrl+Q
            // reaches Scena instead of the window underneath; hide to tray only on timer expiry.
            ShowNotice(LocalizedStrings.Get("quitProtection_toastHint", "Press Ctrl+Q again to quit"));
            ScheduleQuitArmExpiry();
        }
        args.Handled = true;
    }

    private void RootGrid_PreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Space && !IsWebStageVisible && ContentFrame.Content is CinemaStagePage cinemaPage)
        {
            var focused = FocusManager.GetFocusedElement(RootGrid.XamlRoot);
            if (focused is TextBox or AutoSuggestBox or ComboBox)
            {
                return;
            }
            if (cinemaPage.TryToggleSpacePlayPause())
            {
                e.Handled = true;
            }
        }
    }

    private void EscapeAccelerator_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        if (ViewModel.IsBannerOpen)
        {
            ViewModel.IsBannerOpen = false;
            args.Handled = true;
            return;
        }
        if (IsWebStageVisible)
        {
            PersistentWebStage.HandleEscape();
            args.Handled = true;
            return;
        }
        if (ContentFrame.Content is IStagePageActions actions)
        {
            actions.HandleEscape();
            args.Handled = true;
        }
    }
}

public static class StagePageActionExtensions
{
    public static bool TryNavigateBackSupported(this IStagePageActions actions) =>
        actions is WebChannelStagePage webPage && webPage.CanGoBack;
}

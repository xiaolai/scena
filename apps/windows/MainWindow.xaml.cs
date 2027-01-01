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
    private bool _isClosed;
    private readonly WebChannelFullscreenPolicy _webChannelFullscreen = new();
    private bool? _savedNavIsPaneVisible;
    private bool? _savedNavIsPaneOpen;
    private Visibility? _savedTitleBarVisibility;
    private Visibility? _savedStartupInfoBarVisibility;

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
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("User32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool IsIconic(IntPtr hWnd);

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
        InitializeTrayAndSmtc(hwnd);
        InitializeWindowFit(hwnd);
        AppWindow.Changed += (_, args) =>
        {
            if (args.DidPresenterChange)
            {
                bool isFullscreen = AppWindow.Presenter.Kind == AppWindowPresenterKind.FullScreen;
                _trayIcon?.SetFullscreenSuspended(isFullscreen);
                ApplyWebChannelFullscreenTransition(_webChannelFullscreen.OnWindowPresenterChanged(isFullscreen));
            }
            HandleWindowFitAppWindowChanged(args);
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
            _isClosed = true;
            CloseMiniPlayer();
            UpdateKeepAwake(false);
            CancelQuitArm(hideBanner: false);
            PersistentWebStage.DisposeAllSessions();
            TeardownWindowFit();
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

        RegisterKeyboardAccelerators();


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


    public void SetWebChannelFullscreen(string ownerPageInstanceId, bool entersFullscreen)
    {
        if (_isClosed) return;
        bool isWindowFullscreen = AppWindow.Presenter.Kind == AppWindowPresenterKind.FullScreen;
        var transition = _webChannelFullscreen.OnElementFullscreenChanged(
            ownerPageInstanceId,
            entersFullscreen,
            isWindowFullscreen);
        ApplyWebChannelFullscreenTransition(transition);
    }

    public void ReleaseWebChannelFullscreen(string ownerPageInstanceId)
    {
        if (_isClosed) return;
        var transition = _webChannelFullscreen.OnOwnerReleased(
            ownerPageInstanceId,
            requestDocumentExitFullscreen: false);
        ApplyWebChannelFullscreenTransition(transition);
    }

    private void ApplyWebChannelFullscreenTransition(WebChannelFullscreenTransition transition)
    {
        if (_isClosed) return;
        if (transition.ShouldHideChrome)
        {
            if (_savedNavIsPaneVisible is null)
            {
                _savedNavIsPaneVisible = NavView.IsPaneVisible;
                _savedNavIsPaneOpen = NavView.IsPaneOpen;
                _savedTitleBarVisibility = AppTitleBar.Visibility;
                _savedStartupInfoBarVisibility = StartupInfoBar.Visibility;
            }
            AppTitleBar.Visibility = Visibility.Collapsed;
            StartupInfoBar.Visibility = Visibility.Collapsed;
            NavView.IsPaneOpen = false;
            NavView.IsPaneVisible = false;
            PersistentWebStage.SetElementFullscreenChrome(true);
        }

        if (transition.ShouldEnterWindowFullscreen)
        {
            try
            {
                AppWindow.SetPresenter(AppWindowPresenterKind.FullScreen);
            }
            catch
            {
                _webChannelFullscreen.ClearWindowFullscreenOwnership();
            }
        }
        else if (transition.ShouldExitWindowFullscreen)
        {
            try
            {
                if (AppWindow.Presenter.Kind == AppWindowPresenterKind.FullScreen)
                {
                    AppWindow.SetPresenter(AppWindowPresenterKind.Overlapped);
                }
            }
            catch { }
        }

        if (transition.ShouldRestoreChrome)
        {
            PersistentWebStage.SetElementFullscreenChrome(false);
            if (_savedNavIsPaneVisible is { } paneVisible)
            {
                NavView.IsPaneVisible = paneVisible;
                NavView.IsPaneOpen = _savedNavIsPaneOpen ?? false;
                AppTitleBar.Visibility = _savedTitleBarVisibility ?? Visibility.Visible;
                StartupInfoBar.Visibility = _savedStartupInfoBarVisibility ?? Visibility.Visible;
                _savedNavIsPaneVisible = null;
                _savedNavIsPaneOpen = null;
                _savedTitleBarVisibility = null;
                _savedStartupInfoBarVisibility = null;
            }
        }

        if (transition.ShouldExitDocumentFullscreen)
        {
            PersistentWebStage.ExitElementFullscreen(transition.ReleasedOwnerKey);
        }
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
        _miniPlayerWindow?.ApplyTheme(normalized);
    }
}

public static class StagePageActionExtensions
{
    public static bool TryNavigateBackSupported(this IStagePageActions actions) =>
        actions is WebChannelStagePage webPage && webPage.CanGoBack;
}

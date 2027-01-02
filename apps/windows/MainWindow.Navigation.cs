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

    private void ShowFrameStage()
    {
        PersistentWebStage.SetStageVisible(false);
        ContentFrame.Visibility = Visibility.Visible;
        _smtc?.Refresh();
    }

    private void ShowWebStage(ChannelInfo channel, string? targetUrl)
    {
        // Pause hidden video stages so they never fight the active WebChannel while leaving audio podcasts and detached Mini-Player alive.
        if (ContentFrame.Content is Views.CinemaStagePage)
        {
            if (_services.CinemaPlayer.State.IsPlaying && !IsMiniPlayerOpen)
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
        HandleWindowFitRouteChanged(isCinema: false);
        _smtc?.Refresh();
    }

    private sealed class ChannelNavIndicator
    {
        public required string PluginId { get; init; }
        public required Grid Row { get; init; }
        public Button? MuteButton { get; set; }
        public MenuFlyoutItem? MuteMenuItem { get; set; }
    }

    private readonly Dictionary<string, ChannelNavIndicator> _channelNavIndicators = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<string, (Border Pill, TextBlock Label)> _navCountBadges = new(StringComparer.OrdinalIgnoreCase);

    public void HideOrLeaveVideoWall()
    {
        if (_trayIcon?.IsRegistered == true)
        {
            ShowWindow(WindowNative.GetWindowHandle(this), 0); // SW_HIDE
            return;
        }
        NavigateToRoute("recently-enjoyed");
    }

    public void RefreshSidebarIndicators()
    {
        bool isDark = ResolveEffectiveIsDark(ActiveTheme);
        ElementTheme theme = isDark ? ElementTheme.Dark : ElementTheme.Light;
        RefreshNowPlayingRow(_services.Playback.Snapshot);
        _smtc?.Refresh();

        UpdateCountBadge("recently-enjoyed", _services.WatchHistory.Document.Entries.Count);
        UpdateCountBadge("library", _services.Preferences.Current.LibraryFolders.Count);
        UpdateCountBadge("video-wall", _services.VideoWall.Document.Tiles.Count);
        UpdateCountBadge("podcasts", CountUnplayedPodcastEpisodes());

        foreach (var indicator in _channelNavIndicators.Values)
        {
            bool isPlaying = PersistentWebStage.IsChannelPlaying(indicator.PluginId);
            bool isMuted = PersistentWebStage.IsChannelMuted(indicator.PluginId);
            if (isPlaying || isMuted)
            {
                if (indicator.MuteButton is null)
                {
                    var btn = CreateChannelMuteButton(indicator.PluginId, isMuted, theme);
                    Grid.SetColumn(btn, 1);
                    indicator.Row.Children.Add(btn);
                    indicator.MuteButton = btn;
                }
                else if (indicator.MuteButton.Content is FontIcon icon)
                {
                    icon.Glyph = isMuted ? "\uE74F" : "\uE995";
                    icon.Foreground = SpinaResources.Brush(isMuted ? "ScenaBrushOnSurface" : "ScenaBrushPrimary", theme);
                    indicator.MuteButton.Visibility = Visibility.Visible;
                }
            }
            else if (indicator.MuteButton is not null)
            {
                indicator.MuteButton.Visibility = Visibility.Collapsed;
            }
            if (indicator.MuteMenuItem is not null)
            {
                indicator.MuteMenuItem.Text = LocalizedStrings.Get(isMuted ? "nav_unmuteSource" : "nav_muteSource", isMuted ? "Unmute" : "Mute");
            }
        }
    }

    private void UpdateCountBadge(string tag, int count)
    {
        if (!_navCountBadges.TryGetValue(tag, out var badge)) return;
        badge.Pill.Visibility = count > 0 ? Visibility.Visible : Visibility.Collapsed;
        badge.Label.Text = count > 99 ? "99+" : count.ToString();
    }

    private Button CreateChannelMuteButton(string pluginId, bool isMuted, ElementTheme theme)
    {
        var muteBtn = new Button
        {
            Padding = SpinaResources.Thickness("ScenaThicknessPadMuteBtn"),
            Background = new SolidColorBrush(Colors.Transparent),
            BorderThickness = SpinaResources.Thickness("ScenaThicknessNone"),
            Content = new FontIcon
            {
                Glyph = isMuted ? "\uE74F" : "\uE995",
                FontSize = SpinaResources.Double("ScenaFontSizeCaption", 11),
                Foreground = SpinaResources.Brush(isMuted ? "ScenaBrushOnSurface" : "ScenaBrushPrimary", theme),
            },
        };
        muteBtn.Click += (_, _) => PersistentWebStage.ToggleMuteChannel(pluginId);
        return muteBtn;
    }

    private void RefreshNowPlayingRow(PlaybackSnapshot snap)
    {
        ElementTheme theme = ResolveEffectiveIsDark(ActiveTheme) ? ElementTheme.Dark : ElementTheme.Light;
        if (NavView.MenuItems.OfType<NavigationViewItem>().FirstOrDefault(i => Equals(i.Tag, "__now_playing__")) is { } existing)
        {
            if (snap.SourceKind == PlaybackSourceKind.None)
            {
                NavView.MenuItems.Remove(existing);
            }
            else
            {
                existing.Content = MakeNowPlayingContent(snap, theme);
            }
        }
        else if (snap.SourceKind != PlaybackSourceKind.None)
        {
            var np = new NavigationViewItem
            {
                Tag = "__now_playing__",
                Icon = new FontIcon { Glyph = "\uE768" },
                Content = MakeNowPlayingContent(snap, theme),
            };
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(np, "Nav_NowPlaying");
            NavView.MenuItems.Insert(0, np);
        }
    }

    private static UIElement MakeNowPlayingContent(PlaybackSnapshot snap, ElementTheme theme)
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
            Foreground = SpinaResources.Brush("ScenaBrushPrimary", theme),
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
        _channelNavIndicators.Clear();
        _navCountBadges.Clear();
        bool isDark = ResolveEffectiveIsDark(ActiveTheme);
        ElementTheme theme = isDark ? ElementTheme.Dark : ElementTheme.Light;

        // Dynamic Now Playing row
        var snap = _services.Playback.Snapshot;
        if (snap.SourceKind != PlaybackSourceKind.None)
        {
            var np = new NavigationViewItem
            {
                Tag = "__now_playing__",
                Icon = new FontIcon { Glyph = "\uE768" },
                Content = MakeNowPlayingContent(snap, theme),
            };
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(np, "Nav_NowPlaying");
            NavView.MenuItems.Add(np);
        }

        // Library + item count badges
        int historyCount = _services.WatchHistory.Document.Entries.Count;
        int unplayedPodcasts = CountUnplayedPodcastEpisodes();
        NavView.MenuItems.Add(new NavigationViewItemHeader { Content = LocalizedStrings.Get("nav_librarySection", "Library") });
        NavView.MenuItems.Add(MakeNavItem(LocalizedStrings.Get("nav_recentlyWatched", "Recently Enjoyed"), "recently-enjoyed", "\uE81C", isDark, historyCount > 0 ? historyCount : null));
        if (ViewModel.IsBuiltInPluginEnabled("com.scenaplayer.plugin.library"))
        {
            int folderCount = _services.Preferences.Current.LibraryFolders.Count;
            NavView.MenuItems.Add(MakeNavItem(LocalizedStrings.Get("nav_localMedia", "Local Media"), "library", "\uE8B7", isDark, folderCount > 0 ? folderCount : null));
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
            NavView.MenuItems.Add(MakeNavItem(LocalizedStrings.Get("nav_tubeWall", "Wall"), "video-wall", "\uE714", isDark, wallCount > 0 ? wallCount : null));
        }
        foreach (var ch in ViewModel.GetEnabledChannels(ChannelSection.Watching).Where(c => !c.IsCustom))
        {
            NavView.MenuItems.Add(MakeChannelNavItem(ch, isDark));
        }

        // Listening
        NavView.MenuItems.Add(new NavigationViewItemHeader { Content = LocalizedStrings.Get("nav_sectionAudio", "Listening") });
        if (ViewModel.IsBuiltInPluginEnabled("com.scenaplayer.plugin.podcasts"))
        {
            NavView.MenuItems.Add(MakeNavItem(LocalizedStrings.Get("nav_podcasts", "Podcasts"), "podcasts", "\uE720", isDark, unplayedPodcasts > 0 ? unplayedPodcasts : null));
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

        Button? muteBtn = null;
        if (isPlaying || isMuted)
        {
            ElementTheme theme = isDarkTheme ? ElementTheme.Dark : ElementTheme.Light;
            muteBtn = CreateChannelMuteButton(ch.PluginId, isMuted, theme);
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

        _channelNavIndicators[ch.PluginId] = new ChannelNavIndicator
        {
            PluginId = ch.PluginId,
            Row = row,
            MuteButton = muteBtn,
            MuteMenuItem = muteItem,
        };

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

    private NavigationViewItem MakeNavItem(string label, string tag, string glyph, bool isDarkTheme, int? countBadge = null)
    {
        ElementTheme theme = isDarkTheme ? ElementTheme.Dark : ElementTheme.Light;
        var grid = new Grid { ColumnSpacing = 6 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.Children.Add(new TextBlock { Text = label, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center });
        var countLabel = new TextBlock
        {
            Text = countBadge is > 99 ? "99+" : (countBadge is > 0 ? countBadge.Value.ToString() : string.Empty),
            FontSize = SpinaResources.Double("ScenaFontSizeBadge", 10),
            Foreground = SpinaResources.Brush("ScenaBrushOnSurface", theme),
        };
        var pill = new Border
        {
            CornerRadius = SpinaResources.CornerRadius("ScenaCornerPill"),
            Padding = SpinaResources.Thickness("ScenaThicknessPadBadgePill"),
            Background = SpinaResources.Brush("ScenaBrushChrome", theme),
            BorderBrush = SpinaResources.Brush("CardStrokeColorDefaultBrush", theme),
            BorderThickness = SpinaResources.Thickness("ScenaThicknessStrokeThin"),
            VerticalAlignment = VerticalAlignment.Center,
            Visibility = countBadge is > 0 ? Visibility.Visible : Visibility.Collapsed,
            Child = countLabel,
        };
        Grid.SetColumn(pill, 1);
        grid.Children.Add(pill);
        _navCountBadges[tag] = (pill, countLabel);
        var item = new NavigationViewItem
        {
            Content = grid,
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
        HandleWindowFitRouteChanged(isCinema: !IsWebStageVisible && e.Content is CinemaStagePage);
        _smtc?.Refresh();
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

    public void OnShowTrayIconChanged(bool visible)
    {
        _trayIcon?.SetVisible(visible);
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
}

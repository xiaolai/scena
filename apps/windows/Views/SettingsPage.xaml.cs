using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;
using Scena.Windows.Services;
using Scena.Windows.ViewModels;
using Windows.Storage.Pickers;
using WinRT.Interop;

namespace Scena.Windows.Views;

public sealed partial class SettingsPage : Page, IStagePageActions
{
    public static string RemoveHiddenFolderLabel =>
        LocalizedStrings.Get("settings_removeHiddenFolder", "Remove");

    public static string RemoveWallFeedLabel =>
        LocalizedStrings.Get("wall_removeFeed", "Remove");

    public static Visibility BoolToVis(bool value) =>
        value ? Visibility.Visible : Visibility.Collapsed;

    private bool _suppressTabSelection;
    private bool _suppressComboEvents;
    private bool _suppressFeedToggle;
    private string? _latestReleaseUrl;

    public SettingsViewModel ViewModel { get; }

    public SettingsPage()
    {
        ViewModel = new SettingsViewModel(
            App.Services,
            onThemeChanged: theme => WindowHelper.MainWindow?.ApplyTheme(theme),
            onCatalogChanged: () => WindowHelper.MainWindow?.OnCatalogChanged(),
            onRatingsChanged: () => WindowHelper.MainWindow?.OnRatingsChanged(),
            onDockAnimationChanged: enabled => WindowHelper.MainWindow?.OnDockAnimationChanged(enabled),
            onChannelSessionInvalidated: pluginId => WindowHelper.MainWindow?.EvictChannelSession(pluginId),
            onTrayAnimationStyleChanged: style => WindowHelper.MainWindow?.OnTrayAnimationStyleChanged(style),
            onLanguageChanged: _ =>
            {
                ApplyLocalization();
                SyncCombosFromViewModel();
                WindowHelper.MainWindow?.ApplyLanguage();
            },
            onShowTrayIconChanged: visible => WindowHelper.MainWindow?.OnShowTrayIconChanged(visible));
        InitializeComponent();
        ApplyLocalization();
        bool isDarkIcons = MainWindow.ResolveEffectiveIsDark(WindowHelper.MainWindow?.ActiveTheme ?? App.Services.Preferences.Current.Theme);
        ImdbIndexExpander.HeaderIcon = ChannelIconFactory.CreateNavIcon("imdb", isDarkIcons, "\uE734");
        DoubanExpander.HeaderIcon = ChannelIconFactory.CreateNavIcon("douban", isDarkIcons, "\uE8F2");
        SyncCombosFromViewModel();
        ViewModel.PropertyChanged += (_, args) =>
        {
            if (args.PropertyName is nameof(SettingsViewModel.SubtitleFontFamily)
                or nameof(SettingsViewModel.SubtitleFontSize)
                or nameof(SettingsViewModel.SubtitleFontWeight)
                or nameof(SettingsViewModel.SubtitleTextColor)
                or nameof(SettingsViewModel.SubtitleBackdropStyle)
                or nameof(SettingsViewModel.SubtitleVerticalPosition)
                or nameof(SettingsViewModel.SubtitleVerticalMarginPercent)
                or nameof(SettingsViewModel.SecondarySubtitleTopAnchored))
            {
                UpdateSubtitlePreview();
            }
        };
        UpdateSubtitlePreview();
    }

    private void ApplyLocalization()
    {
        PageTitleText.Text = LocalizedStrings.SettingsTitle;
        PageSubtitleText.Text = LocalizedStrings.Get("settings_winSettingspageManageAppearancePlaybackChan", "Manage appearance, playback, channels, plugins, wall, and local ratings.");
        SettingsStatusInfoBar.Title = LocalizedStrings.SettingsTitle;

        TabGeneral.Text = LocalizedStrings.Get("settings_tab_general", "General");
        TabPlayback.Text = LocalizedStrings.Get("settings_tab_playback", "Playback");
        TabChannels.Text = LocalizedStrings.Get("settings_tab_channels", "Channels");
        TabPlugins.Text = LocalizedStrings.Get("settings_tab_plugins", "Plugins");
        TabVideoWall.Text = LocalizedStrings.Get("settings_tab_videoWall", "Wall");
        TabRatings.Text = LocalizedStrings.Get("settings_tab_ratings", "Ratings");

        ThemeSystemRadio.Content = LocalizedStrings.Get("settings_appearanceSystem", "System");
        ThemeDarkRadio.Content = LocalizedStrings.Get("settings_appearanceDark", "Dark");
        ThemeLightRadio.Content = LocalizedStrings.Get("settings_appearanceLight", "Light");
        AppearanceCard.Header = LocalizedStrings.Get("settings_appearance", "Appearance");
        AppearanceCard.Description = LocalizedStrings.Get("settings_winSettingspageChooseTheActiveWindows", "Choose the active Windows 11 Mica surface theme and sync WebView2 color scheme.");
        LanguageCard.Header = LocalizedStrings.Get("settings_language", "Language");
        LanguageCard.Description = LocalizedStrings.Get("settings_languageDesc", "Choose the interface language. Changes apply immediately.");
        LangSystemItem.Content = LocalizedStrings.Get("settings_languageSystem", "System Default");
        LangEnglishItem.Content = LocalizedStrings.Get("settings_languageEnglish", "English");
        LangZhHansItem.Content = LocalizedStrings.Get("settings_languageChineseSimplified", "简体中文");
        LanguageRestartHintText.Text = LocalizedStrings.Get("settings_languageRestartHint", "Some system menus update after relaunching Scena.");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(UiLanguageCombo, LocalizedStrings.Get("settings_language", "Language"));
        ShowTrayIconCard.Header = LocalizedStrings.Get("settings_showTrayIcon", "Show system tray icon");
        ShowTrayIconCard.Description = LocalizedStrings.Get("settings_showTrayIconDesc", "Keep Scena accessible from the taskbar notification area.");
        CloseToTrayCard.Header = LocalizedStrings.Get("settings_winSettingspageCloseToSystemTray", "Close to System Tray");
        CloseToTrayCard.Description = LocalizedStrings.Get("settings_winSettingspageKeepPlayingInBackground", "Keep playing in background when closing the window; quit from the tray menu to exit.");
        DockAnimationCard.Header = LocalizedStrings.Get("settings_trayAnimationStyle", "Tray icon animation");
        DockAnimationCard.Description = LocalizedStrings.Get("settings_trayAnimationStyleDescription", "Animate the tray icon while media is playing. The app icon stays static.");
        TrayAnimBuildEchoItem.Content = LocalizedStrings.Get("settings_trayAnimation_buildEcho", "Build & Echo");
        TrayAnimDepthShimmerItem.Content = LocalizedStrings.Get("settings_trayAnimation_depthShimmer", "Depth Shimmer");
        TrayAnimOffItem.Content = LocalizedStrings.Get("settings_trayAnimation_off", "Off");
        HistoryPrivacyExpander.Header = LocalizedStrings.Get("settings_watchHistoryPrivacy", "Watch History & Privacy");
        HistoryPrivacyExpander.Description = LocalizedStrings.Get("settings_winSettingspagePauseRecordingClearHistory", "Pause recording, clear history, or hide private folders from Library and Recently Enjoyed.");
        PauseHistoryCard.Header = LocalizedStrings.Get("settings_pauseHistory", "Pause Watch History");
        ClearHistoryCard.Header = LocalizedStrings.Get("settings_clearHistory", "Clear Recently Watched");
        HiddenFoldersCard.Header = LocalizedStrings.Get("settings_hiddenFolders", "Hidden Folders");
        KernelStatusCard.Header = LocalizedStrings.Get("settings_rustCoreKernel", "Shared Rust Core Kernel");
        AutoCheckUpdatesCard.Header = LocalizedStrings.Get("settings_autoCheckUpdates", "Automatically check for updates");
        AutoCheckUpdatesCard.Description = LocalizedStrings.Get("settings_autoCheckUpdatesDesc", "Check GitHub Releases once a day in the background.");
        UpdatesCard.Header = LocalizedStrings.Get("updates_sectionTitle", "Software Updates");
        UpdatesCard.Description = $"v{UpdateCheckerService.CurrentVersion}";
        CheckUpdatesButton.Content = LocalizedStrings.Get("updates_checkForUpdates", "Check for Updates…");
        OpenReleaseButton.Content = LocalizedStrings.Get("updates_openReleasePage", "View Release");
        SupportDirCard.Header = LocalizedStrings.Get("settings_appSupportDir", "App Support Directory");
        RevealSupportFolderButton.Content = LocalizedStrings.Get("settings_revealSupportFolder", "Reveal");
        SettingsClearHistoryButton.Content = LocalizedStrings.Get("settings_clearHistory", "Clear History…");
        AddHiddenFolderButton.Content = LocalizedStrings.Get("settings_addHiddenFolder", "Add Folder…");

        DefaultVolumeCard.Header = LocalizedStrings.Get("settings_defaultVolume", "Default Volume");
        DefaultVolumeCard.Description = LocalizedStrings.Get("settings_winSettingspageSeededFromSpinadefaultsSoft", "Seeded from SpinaDefaults (soft-limiter aware up to 200% boost).");
        PlaybackSpeedCard.Header = LocalizedStrings.Get("settings_playbackSpeed", "Playback Speed");
        PlaybackSpeedCard.Description = LocalizedStrings.Get("settings_playbackDefaultRate", "Default speed multiplier for new sessions.");
        QueueLoopExpander.Header = LocalizedStrings.Get("settings_winSettingspageQueueLoopBehavior", "Queue & Loop Behavior");
        AutoNextCard.Header = LocalizedStrings.Get("settings_autoNextEpisode", "Auto-Next Episode");
        LoopCard.Header = LocalizedStrings.Get("settings_winSettingspageLoopPlayback", "Loop Playback");
        KeepMiniOnTopCard.Header = LocalizedStrings.Get("settings_keepMiniOnTop", "Keep Mini-Player always on top");
        KeepMiniOnTopCard.Description = LocalizedStrings.Get("settings_keepMiniOnTopDesc", "Float the compact Mini-Player above other windows.");
        AutoPauseAudioFocusCard.Header = LocalizedStrings.Get("settings_autoPauseAudioFocus", "Pause other sources when switching playback");
        AutoPauseAudioFocusCard.Description = LocalizedStrings.Get("settings_autoPauseAudioFocusDesc", "Automatically pause other Scena playback sources when starting a new one.");
        SingleClickPauseCard.Header = LocalizedStrings.Get("settings_singleClickPause", "Single-click video to play or pause");
        SingleClickPauseCard.Description = LocalizedStrings.Get("settings_singleClickPauseDesc", "Toggle play/pause on single click; double-click toggles fullscreen.");
        WindowAspectFitCard.Header = LocalizedStrings.Get("settings_windowAspectFit", "Fit Window to Video Aspect");
        WindowAspectFitCard.Description = LocalizedStrings.Get("settings_windowAspectFitDesc", "Automatically adapt the player window to match the active video aspect ratio.");
        WindowFitOffItem.Content = LocalizedStrings.Get("settings_windowAspectFitOff", "Off");
        WindowFitOnStartItem.Content = LocalizedStrings.Get("settings_windowAspectFitOnVideoStart", "On Video Start");
        WindowFitAndLockItem.Content = LocalizedStrings.Get("settings_windowAspectFitAndLock", "Fit and Lock");
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(WindowAspectFitCombo, LocalizedStrings.Get("settings_windowAspectFit", "Fit Window to Video Aspect"));
        RestoreWindowOnLeaveVideoCard.Header = LocalizedStrings.Get("settings_restoreWindowOnLeaveVideo", "Restore window size when leaving video");
        AutoCropBlackBarsCard.Header = LocalizedStrings.Get("settings_autoCropBlackBars", "Auto-crop black bars");
        AutoCropBlackBarsCard.Description = LocalizedStrings.Get("settings_autoCropBlackBarsDesc", "Detect baked-in black bars and fit the window to the active picture area.");
        AudioDspExpander.Header = LocalizedStrings.Get("audio_dspSection", "Audio DSP");
        AudioDspExpander.Description = LocalizedStrings.Get("settings_winSettingspageRealTimeMpv10", "Real-time mpv 10-band EQ preset and audio delay.");
        AudioEqEnableCard.Header = LocalizedStrings.Get("audio_eqEnable", "10-Band EQ");
        AudioEqPresetCard.Header = LocalizedStrings.Get("audio_eqPreset", "Preset");
        EqFlatItem.Content = LocalizedStrings.Get("audio_eqPreset_flat", "Flat");
        EqDialogueItem.Content = LocalizedStrings.Get("audio_eqPreset_dialogue", "Dialogue / Voice");
        EqBassItem.Content = LocalizedStrings.Get("audio_eqPreset_bassBoost", "Bass Boost");
        EqCinemaItem.Content = LocalizedStrings.Get("audio_eqPreset_cinema", "Cinema");
        EqMusicItem.Content = LocalizedStrings.Get("audio_eqPreset_music", "Music");
        EqLateNightItem.Content = LocalizedStrings.Get("audio_eqPreset_lateNight", "Late Night");
        EqTrebleItem.Content = LocalizedStrings.Get("audio_eqPreset_trebleLift", "Treble Lift");
        AudioDelayCard.Header = LocalizedStrings.Get("audio_delay", "Audio Delay (ms)");
        SubtitleStudioExpander.Header = LocalizedStrings.Get("subtitle_studioTitle", "Subtitle Studio");
        SubtitleStudioExpander.Description = LocalizedStrings.Get("settings_winSettingspageCustomizeFontFamilySize", "Customize font family, size, weight, color, backdrop style, and position.");
        SubPreviewCard.Header = LocalizedStrings.Get("settings_winSettingspageLivePreview", "Live Preview");
        SubPreviewCard.Description = LocalizedStrings.Get("settings_winSettingspageUpdatesReflectLiveOn", "Updates reflect live on the Cinema dual-subtitle stage.");
        SubSizePresetsCard.Header = LocalizedStrings.Get("subtitle_sizePresets", "Presets");
        SubSizeSmallButton.Content = LocalizedStrings.Get("subtitle_sizeSmall", "Small");
        SubSizeMediumButton.Content = LocalizedStrings.Get("subtitle_sizeMedium", "Medium");
        SubSizeLargeButton.Content = LocalizedStrings.Get("subtitle_sizeLarge", "Large");
        SubSizeXlButton.Content = LocalizedStrings.Get("subtitle_sizeExtraLarge", "Extra Large");
        SubFontSizeCard.Header = LocalizedStrings.Get("subtitle_size", "Size");
        SubFontFamilyCard.Header = LocalizedStrings.Get("subtitle_fontFamily", "Font Family");
        SubFontSystemItem.Content = LocalizedStrings.Get("settings_appearanceSystem", "System");
        SubFontWeightCard.Header = LocalizedStrings.Get("subtitle_fontWeight", "Weight");
        SubWeightRegularItem.Content = LocalizedStrings.Get("subtitle_weightRegular", "Regular");
        SubWeightMediumItem.Content = LocalizedStrings.Get("subtitle_weightMedium", "Medium");
        SubWeightSemiboldItem.Content = LocalizedStrings.Get("subtitle_weightSemibold", "Semibold");
        SubWeightBoldItem.Content = LocalizedStrings.Get("subtitle_weightBold", "Bold");
        SubTextColorCard.Header = LocalizedStrings.Get("subtitle_textColor", "Color");
        SubColorWhiteItem.Content = LocalizedStrings.Get("subtitle_colorWhite", "White");
        SubColorYellowItem.Content = LocalizedStrings.Get("settings_winSettingspageYellow", "Yellow");
        SubColorCyanItem.Content = LocalizedStrings.Get("subtitle_colorCyan", "Cyan");
        SubColorGreenItem.Content = LocalizedStrings.Get("settings_winSettingspageGreen", "Green");
        SubBackdropCard.Header = LocalizedStrings.Get("subtitle_backdrop", "Backdrop");
        SubShadowItem.Content = LocalizedStrings.Get("subtitle_backdropCinemaShadow", "Cinema Shadow");
        SubPillItem.Content = LocalizedStrings.Get("subtitle_backdropTranslucentPill", "Translucent Pill");
        SubHighContrastItem.Content = LocalizedStrings.Get("subtitle_backdropHighContrastBox", "High Contrast Box");
        SubPositionCard.Header = LocalizedStrings.Get("subtitle_verticalPosition", "Position");
        SubPosBottomItem.Content = LocalizedStrings.Get("subtitle_positionBottom", "Bottom");
        SubPosLowerItem.Content = LocalizedStrings.Get("subtitle_positionLower", "Lower");
        SubPosTopItem.Content = LocalizedStrings.Get("subtitle_positionTop", "Top");
        SubMarginCard.Header = LocalizedStrings.Get("subtitle_verticalMargin", "Vertical Margin (%)");
        SubSecondaryTopCard.Header = LocalizedStrings.Get("subtitle_secondaryTopAnchored", "Anchor Secondary Subtitle at Top");
        ScreenshotSubsCard.Header = LocalizedStrings.Get("settings_winSettingspageIncludeSubtitlesInScreenshot", "Include Subtitles in Screenshots");
        SubResetStyleCard.Header = LocalizedStrings.Get("subtitle_resetStyle", "Reset Style");
        SubResetStyleButton.Content = LocalizedStrings.Get("subtitle_resetStyle", "Reset Style");

        LegacyProfileInfoBar.Title = LocalizedStrings.Get("settings_winSettingspageSharedSsoProfileMigration", "Shared SSO Profile Migration");
        MasterChannelsCard.Header = LocalizedStrings.Get("settings_masterWebChannels", "Enable Web Channels");
        MasterChannelsCard.Description = LocalizedStrings.Get("settings_winSettingspageMasterTogglePersistedVia", "Master toggle persisted via Rust core in channels-state.json.");
        ChannelsHintText.Text = LocalizedStrings.Get("settings_winSettingspageDefaultChannelsShareSso", "Default channels share SSO. Pin, reorder, mark Secret (Ctrl+Alt+Shift+H), or isolate per channel.");
        ImportChannelButton.Content = LocalizedStrings.Get("settings_winSettingspageImportChannelJson", "Import Channel JSON…");
        ResetSharedProfileButton.Content = LocalizedStrings.Get("settings_resetSharedProfile", "Reset Shared Profile…");

        string pluginsDir = ViewModel.ExternalPluginsDirectoryText;
        string windowsScenaDir = Path.GetDirectoryName(pluginsDir)
            ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Scena");
        PluginsHintText.Text = LocalizedStrings.Format(
            "settings_pluginsFooterFormat",
            "Toggle capabilities live without restarting playback. Drop external JSON-RPC plugins into {0}\\Plugins. Web channels are managed in the Channels tab.",
            windowsScenaDir)
            .Replace($"{windowsScenaDir}/Plugins", pluginsDir, StringComparison.OrdinalIgnoreCase);
        YtDlpPluginCard.Header = LocalizedStrings.Get("settings_winSettingspageYtDlpExternalJson", "yt-dlp (External JSON-RPC)");
        ApplyPluginsAndScheduleLocalization();

        WallLayoutCard.Header = LocalizedStrings.Get("wall_directorAndLayoutSection", "Default Layout");
        WallStageRailItem.Content = LocalizedStrings.Get("wall_layout_stageRail", "Stage + Rail");
        WallSpotlightItem.Content = LocalizedStrings.Get("wall_layout_spotlight", "Spotlight");
        WallDirectorCard.Header = LocalizedStrings.Get("wall_directorMode", "Director Mode");
        WallDirectorCard.Description = LocalizedStrings.Get("wall_heatDirectorDesc", "Automatically focus tiles at high-activity moments.");
        WallDirectorHeatItem.Content = LocalizedStrings.Get("wall_director_smartHeat", "Smart Heat");
        WallDirectorRandomItem.Content = LocalizedStrings.Get("wall_director_randomCruise", "Random");
        WallDirectorOffItem.Content = LocalizedStrings.Get("wall_director_off", "Off");
        WallPacingCard.Header = LocalizedStrings.Get("wall_pacingPreset", "Pacing");
        WallPacingCalmItem.Content = LocalizedStrings.Get("wall_directorPresetCalm", "Calm");
        WallPacingBalancedItem.Content = LocalizedStrings.Get("wall_directorPresetBalanced", "Balanced");
        WallPacingEnergeticItem.Content = LocalizedStrings.Get("wall_directorPresetEnergetic", "Energetic");
        WallMinHoldCard.Header = LocalizedStrings.Get("wall_minHold", "Min Hold (s)");
        WallMaxHoldCard.Header = LocalizedStrings.Get("wall_maxHold", "Max Hold (s)");
        WallCooldownCard.Header = LocalizedStrings.Get("wall_cooldown", "Cooldown (s)");
        WallPreCueCard.Header = LocalizedStrings.Get("wall_preCueHighlights", "Pre-Cue Highlights");
        WallCrossfadeCard.Header = LocalizedStrings.Get("wall_audioCrossfade", "Audio Crossfade");
        WallFavoritesCard.Header = LocalizedStrings.Get("wall_favoritesFolder", "Favorites Folder");
        RefreshWallFavoritesDescription();
        ChooseFavoritesFolderButton.Content = LocalizedStrings.Get("wall_chooseFolder", "Choose Folder…");
        ResetTasteProfileButton.Content = LocalizedStrings.Get("wall_resetTasteProfile", "Reset Taste Profile");
        WallFeedsExpander.Header = LocalizedStrings.Get("wall_feedsSchedule", "Feeds & Schedule");
        FetchWallFeedsButton.Content = LocalizedStrings.Get("wall_fetchNow", "Fetch Now");
        AddWallFeedCard.Header = LocalizedStrings.Get("wall_addFeedBucket", "Add Feed");
        AddWallFeedButton.Content = LocalizedStrings.Get("wall_addFeedBucket", "Add Feed");
        WallFeedNameBox.PlaceholderText = LocalizedStrings.Get("settings_name", "Name");
        WallFeedUrlBox.PlaceholderText = LocalizedStrings.Get("settings_wallFeedUrlPlaceholder", "https://...");

        ImdbIndexExpander.Header = LocalizedStrings.Get("settings_ratingsImdbSection", "IMDb Ratings Index");
        DownloadImdbButton.Content = LocalizedStrings.Get("settings_winSettingspageDownloadUpdate", "Download & Update");
        ImportImdbButton.Content = LocalizedStrings.Get("settings_winSettingspageImportGz", "Import .gz…");
        ImdbProgressCard.Header = LocalizedStrings.Get("settings_imdbDownloading", "Downloading title.ratings.tsv.gz…");
        ImdbWeeklyRefreshCard.Header = LocalizedStrings.Get("settings_winSettingspageWeeklyAutoRefresh", "Weekly Auto-Refresh");
        ImdbWeeklyRefreshCard.Description = LocalizedStrings.Get("settings_winSettingspageSilentlyRefreshTheLocal", "Silently refresh the local offline IMDb SQLite index every 7 days.");
        ImdbPathCard.Header = LocalizedStrings.Get("settings_imdbDatabasePath", "IMDb Database Path");
        TmdbExpander.Header = LocalizedStrings.Get("settings_winSettingspageTmdbMetadataAvailability", "TMDb Metadata & Availability");
        TmdbApiKeyCard.Header = LocalizedStrings.Get("settings_winSettingspageApiKeyBearerToken", "API Key / Bearer Token");
        TmdbApiKeyBox.PlaceholderText = LocalizedStrings.Get("settings_winSettingspageV3KeyOrV4", "v3 key or v4 Bearer token");
        TmdbApiKeyCard.Description = LocalizedStrings.Get("settings_winSettingspageOptionalStoredEncryptedVia", "Optional; stored encrypted via Windows DPAPI and never logged.");
        SaveTmdbKeyButton.Content = LocalizedStrings.Get("wall_save", "Save");
        ClearTmdbKeyButton.Content = LocalizedStrings.Get("toolbar_clearHistory", "Clear");
        TmdbLanguageCard.Header = LocalizedStrings.Get("settings_tmdbLanguage", "Metadata Language");
        TmdbLangAutoItem.Content = LocalizedStrings.Get("settings_appearanceSystem", "Auto");
        DoubanExpander.Header = LocalizedStrings.Get("inspector_ratingDouban", "Douban Ratings (Optional)");
        ResetDoubanBreakerButton.Content = LocalizedStrings.Get("settings_winSettingspageResetBreaker", "Reset Breaker");
        DoubanPillCard.Header = LocalizedStrings.Get("settings_winSettingspageShowDoubanPillIn", "Show Douban Pill in Toolbar");
        DoubanPillCard.Description = LocalizedStrings.Get("settings_ratingsDoubanFooter", "Hidden by default. No anti-bot bypass or cookie forging.");
        DoubanLookupCard.Header = LocalizedStrings.Get("settings_ratingsDoubanEnable", "Enable Polite Lookup (Opt-in)");
        DoubanLookupCard.Description = LocalizedStrings.Get("settings_ratingsPolicyNote", "Disabled by default. Offline IMDb stays strictly local.");
        DoubanEndpointCard.Header = LocalizedStrings.Get("settings_winSettingspageCustomHttpsEndpointOptional", "Custom HTTPS Endpoint (Optional)");
        DoubanEndpointCard.Description = LocalizedStrings.Get("settings_winSettingspageLeaveEmptyToUse", "Leave empty to use default polite subject_suggest.");
        DoubanEndpointBox.PlaceholderText = LocalizedStrings.Get("settings_doubanEndpointPlaceholder", "https://movie.douban.com/j/subject_suggest");
        DoubanTokenCard.Header = LocalizedStrings.Get("settings_winSettingspageBearerTokenOptional", "Bearer Token (Optional)");
        DoubanTokenCard.Description = LocalizedStrings.Get("settings_winSettingspageOptionalTokenSentTo", "Optional token sent to your configured endpoint (DPAPI-protected).");
        DoubanTokenBox.PlaceholderText = LocalizedStrings.Get("settings_doubanTokenPlaceholder", "Optional Bearer token");
        SaveDoubanTokenButton.Content = LocalizedStrings.Get("wall_save", "Save");
        ClearDoubanTokenButton.Content = LocalizedStrings.Get("toolbar_clearHistory", "Clear");
        RatingsCacheMaintCard.Header = LocalizedStrings.Get("settings_winSettingspageRatingsCacheMaintenance", "Ratings Cache Maintenance");
        RatingsCacheMaintCard.Description = LocalizedStrings.Get("settings_winSettingspageClearExpiredEntriesOr", "Clear expired entries or wipe caches while preserving manual Fix Match pins.");
        ClearExpiredCacheButton.Content = LocalizedStrings.Get("settings_cacheClearExpired", "Clear Expired");
        ClearCacheKeepPinsButton.Content = LocalizedStrings.Get("settings_winSettingspageClearCacheKeepPins", "Clear Cache (Keep Pins)");
    }

    private void SyncCombosFromViewModel()
    {
        _suppressComboEvents = true;
        try
        {
            SelectComboTag(TrayAnimationStyleCombo, ViewModel.TrayAnimationStyle);
            SelectComboTag(UiLanguageCombo, ViewModel.UiLanguage);
            SelectComboTag(WindowAspectFitCombo, ViewModel.WindowAspectFitMode);
            SelectComboTag(AudioEqPresetCombo, ViewModel.AudioEQPreset);
            SelectComboTag(SubFontFamilyCombo, ViewModel.SubtitleFontFamily);
            SelectComboTag(SubFontWeightCombo, ViewModel.SubtitleFontWeight);
            SelectComboTag(SubTextColorCombo, ViewModel.SubtitleTextColor);
            SelectComboTag(SubBackdropCombo, ViewModel.SubtitleBackdropStyle);
            SelectComboTag(SubPositionCombo, ViewModel.SubtitleVerticalPosition);
            SelectComboTag(WallLayoutPrefCombo, ViewModel.WallLayoutStyle);
            SelectComboTag(WallDirectorCombo, ViewModel.WallDirectorMode);
            SelectComboTag(WallPacingCombo, ViewModel.WallPacingPreset);
            SelectComboTag(TmdbLanguageCombo, ViewModel.TmdbLanguage);
        }
        finally
        {
            _suppressComboEvents = false;
        }
    }

    private static void SelectComboTag(ComboBox combo, string tag)
    {
        for (int i = 0; i < combo.Items.Count; i++)
        {
            if (combo.Items[i] is ComboBoxItem item && string.Equals(item.Tag as string, tag, StringComparison.OrdinalIgnoreCase))
            {
                combo.SelectedIndex = i;
                return;
            }
        }
        if (combo.Items.Count > 0) combo.SelectedIndex = 0;
    }

    public Visibility BoolToVisibility(bool value) => value ? Visibility.Visible : Visibility.Collapsed;
    public bool InvertBool(bool value) => !value;

    public InfoBarSeverity ToInfoBarSeverity(string severity) => severity switch
    {
        "Error" => InfoBarSeverity.Error,
        "Warning" => InfoBarSeverity.Warning,
        "Success" => InfoBarSeverity.Success,
        _ => InfoBarSeverity.Informational,
    };

    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        base.OnNavigatedTo(e);
        ViewModel.RefreshStatus();
        ViewModel.PopulateChannels();
        SyncCombosFromViewModel();
        int tabIdx = e.Parameter is int idx ? Math.Clamp(idx, 0, 5) : 0;
        SelectTab(tabIdx);
    }

    private void SelectTab(int index)
    {
        _suppressTabSelection = true;
        try
        {
            ViewModel.SelectedTabIndex = index;
            SettingsTabs.SelectedItem = index switch
            {
                1 => TabPlayback,
                2 => TabChannels,
                3 => TabPlugins,
                4 => TabVideoWall,
                5 => TabRatings,
                _ => TabGeneral,
            };
            UpdateTabVisibility(index);
            WindowHelper.MainWindow?.UpdateSettingsSubtitle(index);
        }
        finally
        {
            _suppressTabSelection = false;
        }
    }

    private void SettingsTabs_SelectionChanged(SelectorBar sender, SelectorBarSelectionChangedEventArgs args)
    {
        if (_suppressTabSelection) return;
        if (sender.SelectedItem?.Tag is string tag && int.TryParse(tag, out int idx))
        {
            ViewModel.SelectedTabIndex = idx;
            UpdateTabVisibility(idx);
            WindowHelper.MainWindow?.UpdateSettingsSubtitle(idx);
        }
    }

    private void UpdateTabVisibility(int index)
    {
        GeneralPanel.Visibility = index == 0 ? Visibility.Visible : Visibility.Collapsed;
        PlaybackPanel.Visibility = index == 1 ? Visibility.Visible : Visibility.Collapsed;
        ChannelsPanel.Visibility = index == 2 ? Visibility.Visible : Visibility.Collapsed;
        PluginsPanel.Visibility = index == 3 ? Visibility.Visible : Visibility.Collapsed;
        VideoWallSettingsPanel.Visibility = index == 4 ? Visibility.Visible : Visibility.Collapsed;
        RatingsPanel.Visibility = index == 5 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void TrayAnimationStyleCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_suppressComboEvents && TrayAnimationStyleCombo.SelectedItem is ComboBoxItem item && item.Tag is string tag)
            ViewModel.TrayAnimationStyle = tag;
    }

    private void UiLanguageCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_suppressComboEvents && UiLanguageCombo.SelectedItem is ComboBoxItem item && item.Tag is string tag)
            ViewModel.UiLanguage = tag;
    }

    private void WindowAspectFitCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_suppressComboEvents && WindowAspectFitCombo.SelectedItem is ComboBoxItem item && item.Tag is string tag)
            ViewModel.WindowAspectFitMode = tag;
    }

    private void AudioEqPresetCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_suppressComboEvents && AudioEqPresetCombo.SelectedItem is ComboBoxItem item && item.Tag is string tag)
            ViewModel.AudioEQPreset = tag;
    }

    private void SubFontFamilyCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_suppressComboEvents && SubFontFamilyCombo.SelectedItem is ComboBoxItem item && item.Tag is string tag)
            ViewModel.SubtitleFontFamily = tag;
    }

    private void SubFontWeightCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_suppressComboEvents && SubFontWeightCombo.SelectedItem is ComboBoxItem item && item.Tag is string tag)
            ViewModel.SubtitleFontWeight = tag;
    }

    private void SubTextColorCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_suppressComboEvents && SubTextColorCombo.SelectedItem is ComboBoxItem item && item.Tag is string tag)
            ViewModel.SubtitleTextColor = tag;
    }

    private void SubBackdropCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_suppressComboEvents && SubBackdropCombo.SelectedItem is ComboBoxItem item && item.Tag is string tag)
            ViewModel.SubtitleBackdropStyle = tag;
    }

    private void SubPositionCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_suppressComboEvents && SubPositionCombo.SelectedItem is ComboBoxItem item && item.Tag is string tag)
            ViewModel.SubtitleVerticalPosition = tag;
    }

    private void WallLayoutPrefCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_suppressComboEvents && WallLayoutPrefCombo.SelectedItem is ComboBoxItem item && item.Tag is string tag)
            ViewModel.WallLayoutStyle = tag;
    }

    private void WallDirectorCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_suppressComboEvents && WallDirectorCombo.SelectedItem is ComboBoxItem item && item.Tag is string tag)
            ViewModel.WallDirectorMode = tag;
    }

    private void WallPacingCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_suppressComboEvents && WallPacingCombo.SelectedItem is ComboBoxItem item && item.Tag is string tag)
            ViewModel.ApplyWallPacingPreset(tag);
    }

    private void RefreshWallFavoritesDescription()
    {
        WallFavoritesCard.Description = $"{ViewModel.WallFavoritesDir} · {ViewModel.WallStoresSummary}";
    }

    private async void ChooseFavoritesFolderButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var picker = new FolderPicker { SuggestedStartLocation = PickerLocationId.VideosLibrary };
            picker.FileTypeFilter.Add("*");
            if (WindowHelper.MainWindow is { } win)
                InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(win));
            var folder = await picker.PickSingleFolderAsync();
            if (folder is not null && !string.IsNullOrWhiteSpace(folder.Path))
            {
                ViewModel.WallFavoritesDir = folder.Path;
                RefreshWallFavoritesDescription();
            }
        }
        catch (Exception ex)
        {
            ViewModel.ReportError($"Failed to choose favorites folder: {ex.Message}");
        }
    }

    private void AddWallFeedButton_Click(object sender, RoutedEventArgs e)
    {
        int daily = WallFeedDailyCountCombo.SelectedItem is ComboBoxItem dItem && int.TryParse(dItem.Tag as string, out int dc) ? dc : 9;
        int maxH = WallFeedQualityCombo.SelectedItem is ComboBoxItem qItem && int.TryParse(qItem.Tag as string, out int mh) ? mh : 1080;
        _suppressFeedToggle = true;
        try
        {
            if (ViewModel.AddWallFeed(WallFeedNameBox.Text, WallFeedUrlBox.Text, daily, maxH))
            {
                WallFeedNameBox.Text = string.Empty;
                WallFeedUrlBox.Text = string.Empty;
                RefreshWallFavoritesDescription();
            }
        }
        finally
        {
            _suppressFeedToggle = false;
        }
    }

    private void RemoveWallFeedButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is string id)
        {
            _suppressFeedToggle = true;
            try
            {
                ViewModel.RemoveWallFeed(id);
                RefreshWallFavoritesDescription();
            }
            finally
            {
                _suppressFeedToggle = false;
            }
        }
    }

    private void WallFeedEnabledToggle_Toggled(object sender, RoutedEventArgs e)
    {
        if (_suppressFeedToggle || sender is not ToggleSwitch sw || sw.Tag is not string id) return;
        ViewModel.SetWallFeedEnabled(id, sw.IsOn);
    }

    private async void FetchWallFeedsButton_Click(object sender, RoutedEventArgs e)
    {
        FetchWallFeedsButton.IsEnabled = false;
        try
        {
            await ViewModel.FetchWallFeedsNowAsync();
        }
        finally
        {
            FetchWallFeedsButton.IsEnabled = true;
        }
    }

    private void LegacyNotice_Closed(InfoBar sender, InfoBarClosedEventArgs args)
    {
        if (args.Reason == InfoBarCloseReason.CloseButton)
        {
            ViewModel.DismissLegacyProfileNotice();
            if (ViewModel.ShowLegacyProfileNotice) LegacyProfileInfoBar.IsOpen = true;
        }
    }

    private void MoveChannelUpButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is ChannelToggleRow row) row.MoveUp();
    }

    private void MoveChannelDownButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is ChannelToggleRow row) row.MoveDown();
    }

    private void RemoveCustomChannelButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is ChannelToggleRow row) row.RequestRemoveCustom();
    }

    private void RemoveExtraHostButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is ChannelExtraHostItem item)
        {
            var row = ViewModel.ChannelRows.FirstOrDefault(r => string.Equals(r.Info.PluginId, item.PluginId, StringComparison.OrdinalIgnoreCase));
            row?.RemoveExtraHost(item.Host);
        }
    }

    private async void ImportChannelButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var picker = new FileOpenPicker();
            picker.FileTypeFilter.Add(".json");
            if (WindowHelper.MainWindow is { } win)
                InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(win));
            var file = await picker.PickSingleFileAsync();
            if (file is null) return;
            string json = await File.ReadAllTextAsync(file.Path);
            ViewModel.ImportCustomChannelJson(json);
        }
        catch (Exception ex)
        {
            ViewModel.ReportError($"Failed to import channel manifest: {ex.Message}");
        }
    }

    private void TmdbLanguageCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_suppressComboEvents && TmdbLanguageCombo.SelectedItem is ComboBoxItem item && item.Tag is string tag)
            ViewModel.TmdbLanguage = tag;
    }

    private void SaveTmdbKeyButton_Click(object sender, RoutedEventArgs e)
    {
        string raw = TmdbApiKeyBox.Password;
        TmdbApiKeyBox.Password = string.Empty;
        ViewModel.SaveTmdbKey(raw);
    }

    private void ClearTmdbKeyButton_Click(object sender, RoutedEventArgs e) => ViewModel.ClearTmdbKey();

    private void SaveDoubanTokenButton_Click(object sender, RoutedEventArgs e)
    {
        string raw = DoubanTokenBox.Password;
        DoubanTokenBox.Password = string.Empty;
        ViewModel.SaveDoubanToken(raw);
    }

    private void ClearDoubanTokenButton_Click(object sender, RoutedEventArgs e) => ViewModel.ClearDoubanToken();
    private void ResetDoubanBreakerButton_Click(object sender, RoutedEventArgs e) => ViewModel.ResetDoubanBreaker();

    private async void DownloadImdbButton_Click(object sender, RoutedEventArgs e) =>
        await ViewModel.DownloadIMDbDatasetAsync();

    private void UpdateSubtitlePreview()
    {
        if (SubStudioPreviewPrimary is null || SubStudioPreviewPill is null) return;
        var spec = SubtitleOverlayHelper.ResolveStyleSpec(App.Services.Preferences.Current);
        var family = new Microsoft.UI.Xaml.Media.FontFamily(spec.FontFamily);
        var weight = spec.FontWeight switch
        {
            "regular" => Microsoft.UI.Text.FontWeights.Normal,
            "medium" => Microsoft.UI.Text.FontWeights.Medium,
            "bold" => Microsoft.UI.Text.FontWeights.Bold,
            _ => Microsoft.UI.Text.FontWeights.SemiBold,
        };
        double scaled = Math.Clamp(spec.FontSize * 0.45, 11, 22);
        SubStudioPreviewPrimary.FontFamily = family;
        SubStudioPreviewPrimary.FontWeight = weight;
        SubStudioPreviewPrimary.FontSize = scaled;
        SubStudioPreviewSecondary.FontFamily = family;
        SubStudioPreviewSecondary.FontSize = Math.Max(10, Math.Round(scaled * 0.78));

        string hex = spec.TextColorHex.TrimStart('#');
        if (hex.Length == 6)
        {
            var c = (global::Windows.UI.Color)Microsoft.UI.Xaml.Markup.XamlBindingHelper.ConvertValue(
                typeof(global::Windows.UI.Color), "#" + hex);
            SubStudioPreviewPrimary.Foreground = new Microsoft.UI.Xaml.Media.SolidColorBrush(c);
        }

        bool isShadow = string.Equals(spec.BackdropStyle, "cinemaShadow", StringComparison.OrdinalIgnoreCase);
        bool isHighContrast = string.Equals(spec.BackdropStyle, "highContrastBox", StringComparison.OrdinalIgnoreCase);
        SubStudioPreviewPill.Background = isShadow
            ? new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent)
            : SpinaResources.Brush(isHighContrast ? "ScenaBrushSubtitleHighContrast" : "ScenaBrushCinemaScrim");
        SubStudioPreviewPill.BorderThickness = SpinaResources.Thickness(isShadow ? "ScenaThicknessNone" : "ScenaThicknessStrokeThin");
        SubStudioPreviewPill.CornerRadius = SpinaResources.CornerRadius(isHighContrast ? "ScenaCornerXs" : "ScenaCornerSubtitle");
        bool atTop = string.Equals(spec.VerticalPosition, "top", StringComparison.OrdinalIgnoreCase);
        double offset = Math.Clamp(spec.VerticalMarginPercent * 0.7, 2, 20);
        SubStudioPreviewPill.VerticalAlignment = atTop ? VerticalAlignment.Top : VerticalAlignment.Bottom;
        SubStudioPreviewPill.Margin = atTop ? new Thickness(0, offset, 0, 0) : new Thickness(0, 0, 0, offset);
    }

    private void SubSizePresetButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && double.TryParse(btn.Tag as string, out double size))
        {
            ViewModel.ApplySubtitleSizePreset(size);
        }
    }

    private void SubResetStyleButton_Click(object sender, RoutedEventArgs e)
    {
        ViewModel.ResetSubtitleStyle();
        SyncCombosFromViewModel();
    }

    private void RevealSupportFolderButton_Click(object sender, RoutedEventArgs e)
    {
        string dir = App.Services.Preferences.SupportDirectory;
        try
        {
            Directory.CreateDirectory(dir);
            System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo("explorer.exe", $"\"{dir}\"")
            {
                UseShellExecute = true,
            });
        }
        catch (Exception ex)
        {
            ViewModel.ReportError($"Failed to open support folder: {ex.Message}");
        }
    }

    private async void ImportImdbButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var picker = new FileOpenPicker();
            picker.FileTypeFilter.Add(".gz");
            if (WindowHelper.MainWindow is { } win)
                InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(win));
            var file = await picker.PickSingleFileAsync();
            if (file is not null)
                await ViewModel.ImportIMDbGzipAsync(file.Path);
        }
        catch (Exception ex)
        {
            ViewModel.ReportError($"Failed to import IMDb archive: {ex.Message}");
        }
    }

    private void ClearExpiredCacheButton_Click(object sender, RoutedEventArgs e) => ViewModel.ClearExpiredRatingsCache();
    private void ClearCacheKeepPinsButton_Click(object sender, RoutedEventArgs e) => ViewModel.ClearRatingsCachesPreservingPins();
    private void ResetTasteProfileButton_Click(object sender, RoutedEventArgs e)
    {
        ViewModel.ResetTasteProfile();
        RefreshWallFavoritesDescription();
    }

    private async void ResetSharedProfileButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var dialog = new ContentDialog
            {
                Title = LocalizedStrings.Get("settings_resetSharedProfileConfirmTitle", "Reset Shared Profile?"),
                Content = LocalizedStrings.Get(
                    "settings_resetSharedProfileConfirmMessage",
                    "This clears cookies and site data shared across default channels. You will need to sign in again."),
                PrimaryButtonText = LocalizedStrings.Get("settings_resetSharedProfileAction", "Reset Profile"),
                CloseButtonText = LocalizedStrings.Get("panel_cancel", "Cancel"),
                DefaultButton = ContentDialogButton.Close,
                XamlRoot = XamlRoot,
            };
            if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
            var (ok, message) = await WebChannelStagePage.ResetSharedProfileAsync(App.Services.Preferences);
            if (ok) ViewModel.ReportSuccess(message);
            else ViewModel.ReportError(message);
        }
        catch (Exception ex)
        {
            ViewModel.ReportError($"Failed to reset shared profile: {ex.Message}");
        }
    }

    private async void ClearHistoryButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var dialog = new ContentDialog
            {
                Title = LocalizedStrings.Get("settings_clearHistoryConfirmTitle", "Clear Recently Watched?"),
                Content = LocalizedStrings.Get(
                    "settings_clearHistoryConfirmMessage",
                    "This deletes all watch history entries and cached thumbnails. Your hidden folders list is kept."),
                PrimaryButtonText = LocalizedStrings.Get("settings_clearHistoryAction", "Clear History"),
                CloseButtonText = LocalizedStrings.Get("panel_cancel", "Cancel"),
                DefaultButton = ContentDialogButton.Close,
                XamlRoot = XamlRoot,
            };
            if (await dialog.ShowAsync() == ContentDialogResult.Primary)
                ViewModel.ClearWatchHistory();
        }
        catch (Exception ex)
        {
            ViewModel.ReportError($"Failed to clear watch history: {ex.Message}");
        }
    }

    private async void AddHiddenFolderButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var picker = new FolderPicker { SuggestedStartLocation = PickerLocationId.VideosLibrary };
            picker.FileTypeFilter.Add("*");
            if (WindowHelper.MainWindow is { } win)
                InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(win));
            var folder = await picker.PickSingleFolderAsync();
            if (folder is not null && !string.IsNullOrWhiteSpace(folder.Path))
                ViewModel.AddHiddenFolder(folder.Path);
        }
        catch (Exception ex)
        {
            ViewModel.ReportError($"Failed to open folder picker: {ex.Message}");
        }
    }

    private void RemoveHiddenFolderButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is string folder)
            ViewModel.RemoveHiddenFolder(folder);
    }

    private async void CheckUpdatesButton_Click(object sender, RoutedEventArgs e)
    {
        CheckUpdatesButton.IsEnabled = false;
        OpenReleaseButton.Visibility = Visibility.Collapsed;
        _latestReleaseUrl = null;
        UpdatesCard.Description = LocalizedStrings.Get("updates_checking", "Checking for updates…");
        try
        {
            var result = await UpdateCheckerService.CheckLatestReleaseAsync();
            if (!result.Succeeded)
            {
                UpdatesCard.Description = LocalizedStrings.Get("updates_checkFailed", "Could not check for updates");
                return;
            }
            if (!result.HasUpdate)
            {
                UpdatesCard.Description = LocalizedStrings.Get("updates_upToDate", "Scena is up to date");
                return;
            }
            UpdatesCard.Description = LocalizedStrings.Format(
                "updates_availableFormat",
                "Update Available: {0}…",
                result.TagName ?? string.Empty);
            if (UpdateCheckerService.IsSafeReleaseUrl(result.ReleaseUrl))
            {
                _latestReleaseUrl = result.ReleaseUrl;
                OpenReleaseButton.Visibility = Visibility.Visible;
            }
        }
        finally
        {
            CheckUpdatesButton.IsEnabled = true;
        }
    }

    private async void OpenReleaseButton_Click(object sender, RoutedEventArgs e)
    {
        if (!UpdateCheckerService.IsSafeReleaseUrl(_latestReleaseUrl))
        {
            return;
        }
        if (Uri.TryCreate(_latestReleaseUrl, UriKind.Absolute, out var uri))
        {
            await global::Windows.System.Launcher.LaunchUriAsync(uri);
        }
    }

    public void FocusSearch() { }
    public void RefreshContent() => ViewModel.RefreshStatus();
    public bool TryNavigateBack() => false;
    public bool TryNavigateForward() => false;
    public void HandleEscape()
    {
        if (ViewModel.IsStatusOpen) ViewModel.IsStatusOpen = false;
    }
}

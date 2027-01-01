using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Scena.Windows.Services;
using Scena.Windows.ViewModels;
using Windows.Storage.Pickers;
using WinRT.Interop;

namespace Scena.Windows.Views;

public sealed partial class SettingsPage
{
    private void ApplyPluginsAndScheduleLocalization()
    {
        ExternalPluginsHeadingText.Text = LocalizedStrings.Get("plugins_sectionCore", "Core & Extension Plugins");
        RefreshPluginsButton.Content = LocalizedStrings.Get("toolbar_refresh", "Refresh");
        ImportPluginButton.Content = LocalizedStrings.Get("plugins_import", "Import…");
        ScheduleWallFeedsButton.Content = LocalizedStrings.Get("wall_scheduleDaily", "Schedule Daily");
        UnscheduleWallFeedsButton.Content = LocalizedStrings.Get("wall_unscheduleDaily", "Unschedule");

        CompanionToolsCard.Header = LocalizedStrings.Get("settings_toolsHealthTitle", "Companion Tools");
        CompanionToolsCard.Description = ViewModel.BuildCompanionToolsSummary();
        RecheckToolsButton.Content = LocalizedStrings.Get("settings_toolsHealthRefresh", "Recheck");

        WebChannelBackgroundAudioCard.Header = LocalizedStrings.Get("settings_webChannelBackgroundAudio", "Allow background audio for video channels");
        WebChannelBackgroundAudioCard.Description = LocalizedStrings.Get("settings_webChannelBackgroundAudioDesc", "Keep audio playing when switching away from a video web channel or hiding the window.");

        ApplySettingsA11yNames();
    }

    private void ApplySettingsA11yNames()
    {
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(UiLanguageCombo, LocalizedStrings.Get("settings_a11y_interfaceLanguage", "Interface language"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ShowTrayIconToggle, LocalizedStrings.Get("settings_a11y_showTrayIcon", "Show system tray icon"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(CloseToTrayToggle, LocalizedStrings.Get("settings_a11y_closeToTray", "Close window to system tray"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(TrayAnimationStyleCombo, LocalizedStrings.Get("settings_a11y_trayAnimationStyle", "Tray icon animation style"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(PauseHistoryToggle, LocalizedStrings.Get("settings_a11y_pauseHistory", "Pause watch history"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(SettingsClearHistoryButton, LocalizedStrings.Get("settings_a11y_clearHistory", "Clear watch history"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(AddHiddenFolderButton, LocalizedStrings.Get("settings_a11y_addHiddenFolder", "Add hidden folder"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(AutoCheckUpdatesToggle, LocalizedStrings.Get("settings_a11y_autoCheckUpdates", "Automatically check for updates"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(CheckUpdatesButton, LocalizedStrings.Get("settings_a11y_checkForUpdates", "Check for Updates"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(RevealSupportFolderButton, LocalizedStrings.Get("settings_a11y_revealSupportFolder", "Reveal support folder in Explorer"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(DefaultVolumeSlider, LocalizedStrings.Get("settings_a11y_defaultVolume", "Default Volume"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(PlaybackSpeedBox, LocalizedStrings.Get("settings_a11y_playbackSpeed", "Playback Speed"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(AutoNextToggle, LocalizedStrings.Get("settings_a11y_autoNextEpisode", "Auto-Next Episode"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(LoopPlaybackToggle, LocalizedStrings.Get("settings_a11y_loopPlayback", "Loop Playback"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(KeepMiniOnTopToggle, LocalizedStrings.Get("settings_a11y_keepMiniOnTop", "Keep Mini-Player always on top"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(AutoPauseAudioFocusToggle, LocalizedStrings.Get("settings_a11y_autoPauseAudioFocus", "Pause other sources when switching playback"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(SingleClickPauseToggle, LocalizedStrings.Get("settings_a11y_singleClickPause", "Single-click video to play or pause"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(WebChannelBackgroundAudioToggle, LocalizedStrings.Get("settings_webChannelBackgroundAudio", "Allow background audio for video channels"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(WallCooldownBox, LocalizedStrings.Get("settings_a11y_directorCooldown", "Director cooldown seconds"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(WallPreCueToggle, LocalizedStrings.Get("settings_a11y_wallPreCue", "Pre-cue highlights"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(WallCrossfadeToggle, LocalizedStrings.Get("settings_a11y_wallAudioCrossfade", "Audio crossfade"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ChooseFavoritesFolderButton, LocalizedStrings.Get("settings_a11y_chooseFavoritesFolder", "Choose favorites folder"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ResetTasteProfileButton, LocalizedStrings.Get("settings_a11y_resetTasteProfile", "Reset taste profile"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ScheduleWallFeedsButton, LocalizedStrings.Get("settings_a11y_scheduleWallFeeds", "Register scheduled daily Wall feed job"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(UnscheduleWallFeedsButton, LocalizedStrings.Get("settings_a11y_unscheduleWallFeeds", "Remove scheduled Wall feed job"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(FetchWallFeedsButton, LocalizedStrings.Get("settings_a11y_fetchWallFeeds", "Fetch Wall feeds now"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(DownloadImdbButton, LocalizedStrings.Get("settings_a11y_imdbDownload", "Download IMDb ratings dataset"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ImportImdbButton, LocalizedStrings.Get("settings_a11y_imdbImportGzip", "Import IMDb ratings gzip file"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ImdbWeeklyRefreshToggle, LocalizedStrings.Get("settings_a11y_imdbAutoRefresh", "Auto-refresh IMDb index weekly"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(TmdbApiKeyBox, LocalizedStrings.Get("settings_a11y_tmdbApiKey", "TMDb API key or Bearer token"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(TmdbLanguageCombo, LocalizedStrings.Get("settings_a11y_tmdbLanguage", "TMDb metadata language"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ResetDoubanBreakerButton, LocalizedStrings.Get("settings_a11y_doubanResetBreaker", "Reset Douban circuit breaker"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(DoubanRatingsToggle, LocalizedStrings.Get("settings_a11y_doubanShowInTitleBar", "Show Douban pill in title bar"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(DoubanLookupToggle, LocalizedStrings.Get("settings_a11y_doubanEnable", "Enable opt-in Douban lookup"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(DoubanEndpointBox, LocalizedStrings.Get("settings_a11y_doubanCustomEndpoint", "Custom Douban HTTPS endpoint"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(DoubanTokenBox, LocalizedStrings.Get("settings_a11y_doubanToken", "Douban Bearer token"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ClearExpiredCacheButton, LocalizedStrings.Get("settings_a11y_clearExpiredCache", "Clear expired ratings cache"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ClearCacheKeepPinsButton, LocalizedStrings.Get("settings_a11y_clearCacheKeepPins", "Clear ratings cache keeping user pins"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(OpenReleaseButton, LocalizedStrings.Get("updates_openReleasePage", "View Release"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(AudioEqEnableToggle, LocalizedStrings.Get("inspector_a11y_eqEnable", "Enable 10-band EQ"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(AudioEqPresetCombo, LocalizedStrings.Get("inspector_a11y_eqPreset", "EQ Preset"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(AudioDelayNumberBox, LocalizedStrings.Get("audio_delay", "Audio Delay"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(SubFontSizeSlider, LocalizedStrings.Get("subtitle_size", "Size"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(SubFontFamilyCombo, LocalizedStrings.Get("subtitle_fontFamily", "Font Family"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(SubFontWeightCombo, LocalizedStrings.Get("subtitle_fontWeight", "Weight"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(SubTextColorCombo, LocalizedStrings.Get("subtitle_textColor", "Color"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(SubBackdropCombo, LocalizedStrings.Get("subtitle_backdrop", "Backdrop"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(SubPositionCombo, LocalizedStrings.Get("subtitle_verticalPosition", "Position"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(SubMarginSlider, LocalizedStrings.Get("subtitle_verticalMargin", "Vertical Margin (%)"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(SubSecondaryTopToggle, LocalizedStrings.Get("subtitle_secondaryTopAnchored", "Anchor Secondary Subtitle at Top"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ScreenshotSubsToggle, LocalizedStrings.Get("settings_winSettingspageIncludeSubtitlesInScreenshot", "Include Subtitles in Screenshots"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(SubResetStyleButton, LocalizedStrings.Get("subtitle_resetStyle", "Reset Style"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(MasterChannelsToggle, LocalizedStrings.Get("settings_masterWebChannels", "Enable Web Channels"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ImportChannelButton, LocalizedStrings.Get("settings_winSettingspageImportChannelJson", "Import Channel JSON…"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ResetSharedProfileButton, LocalizedStrings.Get("settings_resetSharedProfile", "Reset Shared Profile…"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ChannelsListView, LocalizedStrings.Get("settings_tab_channels", "Channels"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(RefreshPluginsButton, LocalizedStrings.Get("toolbar_refresh", "Refresh"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ImportPluginButton, LocalizedStrings.Get("plugins_import", "Import…"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(WallLayoutPrefCombo, LocalizedStrings.Get("wall_defaultLayout", "Default Layout"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(WallDirectorCombo, LocalizedStrings.Get("wall_directorMode", "Director Mode"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(WallPacingCombo, LocalizedStrings.Get("wall_directorPacing", "Director Pacing"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(WallMinHoldBox, LocalizedStrings.Get("wall_minHold", "Min Hold"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(WallMaxHoldBox, LocalizedStrings.Get("wall_maxHold", "Max Hold"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(SaveTmdbKeyButton, LocalizedStrings.Get("wall_save", "Save"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ClearTmdbKeyButton, LocalizedStrings.Get("toolbar_clearHistory", "Clear"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(SaveDoubanTokenButton, LocalizedStrings.Get("wall_save", "Save"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ClearDoubanTokenButton, LocalizedStrings.Get("toolbar_clearHistory", "Clear"));
    }

    private void RecheckToolsButton_Click(object sender, RoutedEventArgs e)
    {
        ViewModel.RefreshStatus();
        CompanionToolsCard.Description = ViewModel.BuildCompanionToolsSummary();
    }

    private void RefreshPluginsButton_Click(object sender, RoutedEventArgs e)
    {
        ViewModel.RefreshExternalPlugins();
        ViewModel.ReportSuccess($"Scanned external plugins ({ViewModel.ExternalPluginRows.Count} found).");
    }

    private async void ImportPluginButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var picker = new FileOpenPicker();
            picker.FileTypeFilter.Add(".json");
            if (WindowHelper.MainWindow is { } win)
                InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(win));
            var file = await picker.PickSingleFileAsync();
            if (file is null) return;
            ViewModel.ImportExternalPlugin(file.Path);
        }
        catch (Exception ex)
        {
            ViewModel.ReportError($"Failed to import plugin manifest: {ex.Message}");
        }
    }

    private void StartPluginButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is ExternalPluginRow row) row.Start();
    }

    private void StopPluginButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is ExternalPluginRow row) row.Stop();
    }

    private void RestartPluginButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is ExternalPluginRow row) row.Restart();
    }

    private void RemovePluginButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is ExternalPluginRow row) row.Remove();
    }

    private async void ScheduleWallFeedsButton_Click(object sender, RoutedEventArgs e)
    {
        ScheduleWallFeedsButton.IsEnabled = false;
        try
        {
            await ViewModel.ScheduleWallFeedsTaskAsync();
        }
        finally
        {
            ScheduleWallFeedsButton.IsEnabled = true;
        }
    }

    private async void UnscheduleWallFeedsButton_Click(object sender, RoutedEventArgs e)
    {
        UnscheduleWallFeedsButton.IsEnabled = false;
        try
        {
            await ViewModel.UnscheduleWallFeedsTaskAsync();
        }
        finally
        {
            UnscheduleWallFeedsButton.IsEnabled = true;
        }
    }
}

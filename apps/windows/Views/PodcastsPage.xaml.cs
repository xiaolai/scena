using System.Diagnostics;
using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Navigation;
using Scena.Windows.Services;
using Scena.Windows.ViewModels;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage.Pickers;
using Windows.System;
using WinRT.Interop;

namespace Scena.Windows.Views;

public sealed record PodcastNavArgs(string? XmlPath, string? ResumeTarget = null, double? ResumePositionSeconds = null);

public sealed partial class PodcastsPage : Page, IStagePageActions
{
    private bool _isActive;
    private bool _suppressSeek;
    private bool _suppressSpeedChange;

    public static string CopyLinkLabel => LocalizedStrings.Get("podcasts_winPodcastspageCopyLink", "Copy Link");
    public static string DeleteDownloadLabel => LocalizedStrings.Get("podcasts_winPodcastspageDeleteDownload", "Delete Download");
    public static string RevealLabel => LocalizedStrings.Get("library_winLibrarypageRevealInExplorer", "Reveal in Explorer");
    public static string ToggleShowNotesTooltip => LocalizedStrings.Get("podcasts_a11y_toggleShowNotes", "Toggle show notes");
    public static string ToggleShowNotesA11y => LocalizedStrings.Get("podcasts_a11y_toggleShowNotes", "Toggle show notes");
    public static string DownloadOfflineTooltip => LocalizedStrings.Get("podcasts_tooltip_downloadOffline", "Download for offline playback");
    public static string DownloadEpisodeA11y => LocalizedStrings.Get("podcasts_a11y_downloadEpisode", "Download episode");
    public static string DeleteDownloadTooltip => LocalizedStrings.Get("podcasts_tooltip_deleteDownload", "Downloaded (click to delete)");
    public static string DeleteDownloadA11y => LocalizedStrings.Get("podcasts_a11y_deleteDownload", "Delete downloaded episode");
    public static string PlayEpisodeTooltip => LocalizedStrings.Get("podcasts_tooltip_playEpisode", "Play episode");
    public static string PlayEpisodeA11y => LocalizedStrings.Get("podcasts_a11y_playEpisode", "Play episode");
    public static Visibility BoolToVis(bool value) => value ? Visibility.Visible : Visibility.Collapsed;
    public static double UnplayedDotOpacity(bool isUnplayed) => isUnplayed ? 1.0 : 0.0;

    public PodcastsViewModel ViewModel { get; }

    public PodcastsPage()
    {
        ViewModel = new PodcastsViewModel(App.Services);
        InitializeComponent();
        string pageTitle = LocalizedStrings.Get("nav_podcasts", "Podcasts");
        PageTitleText.Text = pageTitle;
        StatusInfoBar.Title = pageTitle;
        PageSubtitleText.Text = LocalizedStrings.Get("podcasts_winPodcastspageRssAtomOpmlParsed", "RSS/Atom & OPML parsed locally with offline downloads, per-show speed, and inline Show Notes.");
        FeedUrlBox.PlaceholderText = LocalizedStrings.Get("podcasts_winPodcastspageHttpsFeedUrlOr", "https:// feed URL or .xml");
        SubscribeLabel.Text = LocalizedStrings.Get("podcasts_addFeed", "Subscribe");
        ImportLabel.Text = LocalizedStrings.Get("podcasts_importShort", "Import");
        ExportLabel.Text = LocalizedStrings.Get("podcasts_exportShort", "Export");
        ShowsHeaderText.Text = LocalizedStrings.Get("podcasts_showsTitle", "Shows");
        FilterAllEpItem.Text = LocalizedStrings.Get("history_filterAll", "All");
        FilterUnplayedEpItem.Text = LocalizedStrings.Get("podcasts_filterUnplayed", "Unplayed");
        FilterDownloadedEpItem.Text = LocalizedStrings.Get("podcasts_filterDownloaded", "Downloaded");
        EpisodeSearchBox.PlaceholderText = LocalizedStrings.Get("podcasts_winPodcastspageSearchEpisodes", "Search episodes…");
        VoiceClarityLabel.Text = LocalizedStrings.Get("podcasts_winPodcastspageVoice", "Voice");
        EmptyShowsText.Text = LocalizedStrings.Get("podcasts_winPodcastspageSubscribeToAnHttps", "Subscribe to an HTTPS feed, import OPML, or open a local XML file.");
        SelectShowHintText.Text = LocalizedStrings.Get("podcasts_winPodcastspageSelectOrAddA", "Select or add a podcast show to browse episodes.");
        PodcastOverflowImportItem.Text = LocalizedStrings.Get("podcasts_importOPML", "Import OPML…");
        PodcastOverflowExportItem.Text = LocalizedStrings.Get("podcasts_exportOPML", "Export OPML…");
        PodcastOverflowSearchItem.Text = LocalizedStrings.Get("podcasts_searchTitle", "Search Podcasts");
        PodcastOverflowRefreshItem.Text = LocalizedStrings.Get("tray_refreshFeedsShortcut", "Refresh feeds (F5)");
        PodcastBack15Text.Text = LocalizedStrings.Get("cinema_back15Short", "-15s");
        PodcastFwd30Text.Text = LocalizedStrings.Get("cinema_forward30Short", "+30s");
        ToolTipService.SetToolTip(SearchPodcastsButton, LocalizedStrings.Get("podcasts_searchTitle", "Search Podcasts"));
        ToolTipService.SetToolTip(RefreshButton, LocalizedStrings.Get("tray_refreshFeedsShortcut", "Refresh feeds (F5)"));
        ToolTipService.SetToolTip(PodcastsOverflowButton, LocalizedStrings.Get("webChannel_more", "More actions"));
        ToolTipService.SetToolTip(HeaderVoiceClarityToggle, LocalizedStrings.Get("podcasts_winPodcastspageVoice", "Voice Clarity EQ"));
        ToolTipService.SetToolTip(UnsubscribeButton, LocalizedStrings.Get("podcasts_unsubscribe", "Unsubscribe"));
        ToolTipService.SetToolTip(PodcastBack15Button, LocalizedStrings.Get("cinema_back15Short", "Skip back 15 seconds"));
        ToolTipService.SetToolTip(PodcastPlayPauseButton, LocalizedStrings.Get("tray_playPause", "Play / Pause"));
        ToolTipService.SetToolTip(PodcastFwd30Button, LocalizedStrings.Get("cinema_forward30Short", "Skip forward 30 seconds"));
        ToolTipService.SetToolTip(OpenXmlButton, LocalizedStrings.Get("podcasts_tooltip_openLocalXml", "Open local RSS/Atom XML file"));
        ToolTipService.SetToolTip(ActiveShowNotesButton, LocalizedStrings.Get("podcasts_tooltip_activeShowNotes", "Active Episode Show Notes"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(FeedUrlBox, LocalizedStrings.Get("podcasts_a11y_feedURL", "Podcast RSS feed URL"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(SubscribeButton, LocalizedStrings.Get("podcasts_a11y_subscribe", "Subscribe to podcast feed"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ImportOpmlButton, LocalizedStrings.Get("podcasts_a11y_importOpml", "Import OPML"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ExportOpmlButton, LocalizedStrings.Get("podcasts_exportOPML", "Export OPML"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(SearchPodcastsButton, LocalizedStrings.Get("podcasts_searchTitle", "Search Podcasts"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(RefreshButton, LocalizedStrings.Get("tray_refreshFeedsShortcut", "Refresh feeds (F5)"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(PodcastsOverflowButton, LocalizedStrings.Get("podcasts_a11y_moreActions", "More podcast actions"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(OpenXmlButton, LocalizedStrings.Get("podcasts_tooltip_openLocalXml", "Open local RSS/Atom XML file"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ShowsListView, LocalizedStrings.Get("podcasts_a11y_showsList", "Subscribed podcast shows"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ShowSpeedComboBox, LocalizedStrings.Get("podcasts_a11y_showSpeed", "Per-show playback speed"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(UnsubscribeButton, LocalizedStrings.Get("podcasts_a11y_unsubscribe", "Unsubscribe from show"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(EpisodeSearchBox, LocalizedStrings.Get("podcasts_a11y_searchEpisodes", "Search episodes"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(EpisodesListView, LocalizedStrings.Get("podcasts_a11y_episodesList", "Podcast episodes"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(PodcastBack15Button, LocalizedStrings.Get("podcasts_a11y_skipBack15", "Skip back 15 seconds"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(PodcastPlayPauseButton, LocalizedStrings.Get("podcasts_a11y_playPause", "Play or pause podcast"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(PodcastFwd30Button, LocalizedStrings.Get("podcasts_a11y_skipForward30", "Skip forward 30 seconds"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ActiveShowNotesButton, LocalizedStrings.Get("podcasts_a11y_activeShowNotes", "Show active episode notes"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(HeaderVoiceClarityToggle, LocalizedStrings.Get("podcasts_voiceClarityEQ", "Voice Clarity EQ"));
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(PodcastSeekSlider, LocalizedStrings.Get("a11y_podcastSeekBar", "Podcast seek bar"));

        PodcastSeekSlider.AddHandler(PointerPressedEvent, new PointerEventHandler(PodcastSeekSlider_PointerPressed), handledEventsToo: true);
        PodcastSeekSlider.AddHandler(PointerReleasedEvent, new PointerEventHandler(PodcastSeekSlider_PointerReleased), handledEventsToo: true);
        PodcastSeekSlider.PointerCaptureLost += PodcastSeekSlider_PointerCaptureLost;
        SyncSpeedSelector(ViewModel.Speed);
    }

    public Visibility BoolToVisibility(bool value) => value ? Visibility.Visible : Visibility.Collapsed;
    public Visibility InvertBoolToVisibility(bool value) => value ? Visibility.Collapsed : Visibility.Visible;
    public bool InvertBool(bool value) => !value;

    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        base.OnNavigatedTo(e);
        _isActive = true;
        var player = App.Services.PodcastPlayer;
        player.StateChanged += Player_StateChanged;
        player.FileLoaded += Player_FileLoaded;
        player.EndOfFileReached += Player_EndOfFileReached;
        player.PlaybackError += Player_PlaybackError;
        App.Services.PodcastAutoAdvanced += Services_PodcastAutoAdvanced;
        if (e.NavigationMode == NavigationMode.Back && player.State.IsLoaded)
        {
            _suppressSeek = true;
            ViewModel.ApplyPlayerState(player.State);
            _suppressSeek = false;
        }
        SyncSpeedSelector(ViewModel.Speed);

        if (e.NavigationMode != NavigationMode.Back && e.Parameter is PodcastNavArgs navArgs)
        {
            if (!string.IsNullOrWhiteSpace(navArgs.XmlPath) && File.Exists(navArgs.XmlPath) && App.Services.Podcasts.TryConsumeLaunchFeedPath(navArgs.XmlPath))
                ViewModel.SubscribeLocalFile(navArgs.XmlPath);
            else
                ViewModel.ReloadShows();
            if (!string.IsNullOrWhiteSpace(navArgs.ResumeTarget))
                ViewModel.PlayEpisodeByResumeTarget(navArgs.ResumeTarget, navArgs.ResumePositionSeconds);
        }
        else if (e.NavigationMode != NavigationMode.Back && e.Parameter is string xmlPath && !string.IsNullOrWhiteSpace(xmlPath) && File.Exists(xmlPath) && App.Services.Podcasts.TryConsumeLaunchFeedPath(xmlPath))
        {
            ViewModel.SubscribeLocalFile(xmlPath);
        }
        else
        {
            ViewModel.ReloadShows();
        }
    }

    protected override void OnNavigatedFrom(NavigationEventArgs e)
    {
        base.OnNavigatedFrom(e);
        _isActive = false;
        var player = App.Services.PodcastPlayer;
        player.StateChanged -= Player_StateChanged;
        player.FileLoaded -= Player_FileLoaded;
        player.EndOfFileReached -= Player_EndOfFileReached;
        player.PlaybackError -= Player_PlaybackError;
        App.Services.PodcastAutoAdvanced -= Services_PodcastAutoAdvanced;
    }

    private void Services_PodcastAutoAdvanced(object? sender, Scena.Windows.Models.PodcastEpisode next)
    {
        if (!_isActive) return;
        DispatcherQueue.TryEnqueue(() =>
        {
            if (_isActive)
            {
                ViewModel.SyncActiveEpisodeFromService();
                SyncSpeedSelector(ViewModel.Speed);
            }
        });
    }

    private void Player_FileLoaded(object? sender, string source)
    {
        if (!_isActive) return;
        DispatcherQueue.TryEnqueue(() => { if (_isActive) ViewModel.OnFileLoaded(source); });
    }

    private void Player_EndOfFileReached(object? sender, string source)
    {
        if (!_isActive) return;
        DispatcherQueue.TryEnqueue(() => { if (_isActive) ViewModel.OnEndOfFile(source); });
    }

    private void Player_StateChanged(object? sender, MpvStateSnapshot snapshot)
    {
        if (!_isActive) return;
        DispatcherQueue.TryEnqueue(() =>
        {
            if (!_isActive) return;
            _suppressSeek = true;
            ViewModel.ApplyPlayerState(snapshot);
            SyncSpeedSelector(ViewModel.Speed);
            _suppressSeek = false;
        });
    }

    private void Player_PlaybackError(object? sender, string message)
    {
        if (!_isActive) return;
        DispatcherQueue.TryEnqueue(() => { ViewModel.StatusMessage = message; ViewModel.IsStatusOpen = true; });
    }

    private void EpisodeFilterBar_SelectionChanged(SelectorBar sender, SelectorBarSelectionChangedEventArgs args)
    {
        if (sender.SelectedItem?.Tag is string tag) ViewModel.EpisodeFilter = tag;
    }

    private void ToggleShowNotesButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is PodcastEpisodeItemVm item)
            item.IsNotesExpanded = !item.IsNotesExpanded;
    }

    private async void ActiveShowNotesButton_Click(object sender, RoutedEventArgs e)
    {
        if (ViewModel.ActiveEpisode is null) return;
        var dialog = new ContentDialog
        {
            Title = ViewModel.ActiveEpisode.Title,
            Content = new ScrollViewer
            {
                MaxHeight = 420,
                Content = new TextBlock { Text = ViewModel.ActiveShowNotes, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true },
            },
            CloseButtonText = LocalizedStrings.Get("panel_close", "Close"),
            DefaultButton = ContentDialogButton.Close,
            XamlRoot = XamlRoot,
        };
        await dialog.ShowAsync();
    }

    private void TogglePlayedMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (sender is MenuFlyoutItem item && item.Tag is PodcastEpisodeItemVm ep) ViewModel.ToggleEpisodePlayed(ep);
    }

    private void CopyEpisodeLinkMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (sender is MenuFlyoutItem item && item.Tag is PodcastEpisodeItemVm ep)
        {
            var pkg = new DataPackage();
            pkg.SetText(ep.AudioUrl);
            Clipboard.SetContent(pkg);
            ViewModel.StatusMessage = LocalizedStrings.Get("podcasts_winPodcastspageCopiedEpisodeLink", "Copied episode link.");
            ViewModel.IsStatusOpen = true;
        }
    }

    private void DeleteDownloadMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (sender is MenuFlyoutItem item && item.Tag is PodcastEpisodeItemVm ep) ViewModel.DeleteDownload(ep);
    }

    private void DeleteDownloadButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is PodcastEpisodeItemVm ep) ViewModel.DeleteDownload(ep);
    }

    private void RevealDownloadMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (sender is MenuFlyoutItem item && item.Tag is PodcastEpisodeItemVm ep)
        {
            string path = ViewModel.GetDownloadFilePath(ep.Episode);
            if (File.Exists(path))
            {
                try { Process.Start(new ProcessStartInfo("explorer.exe", $"/select,\"{path}\"") { UseShellExecute = true }); } catch { }
            }
        }
    }

    private async void SubscribeButton_Click(object sender, RoutedEventArgs e) => await ViewModel.SubscribeAsync();

    private async void FeedUrlBox_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter) { e.Handled = true; await ViewModel.SubscribeAsync(); }
    }

    private async void LoadFeedFileButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var picker = new FileOpenPicker();
            picker.FileTypeFilter.Add(".xml"); picker.FileTypeFilter.Add(".rss"); picker.FileTypeFilter.Add(".atom");
            if (WindowHelper.MainWindow is { } win) InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(win));
            var file = await picker.PickSingleFileAsync();
            if (file is not null) ViewModel.SubscribeLocalFile(file.Path);
        }
        catch (Exception ex) { ViewModel.StatusMessage = ex.Message; ViewModel.IsStatusOpen = true; }
    }

    private async void ImportOpmlButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var picker = new FileOpenPicker();
            picker.FileTypeFilter.Add(".opml"); picker.FileTypeFilter.Add(".xml");
            if (WindowHelper.MainWindow is { } win) InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(win));
            var file = await picker.PickSingleFileAsync();
            if (file is not null) ViewModel.ImportOpmlBytes(await File.ReadAllBytesAsync(file.Path));
        }
        catch (Exception ex) { ViewModel.StatusMessage = ex.Message; ViewModel.IsStatusOpen = true; }
    }

    private async void ExportOpmlButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var picker = new FileSavePicker { SuggestedFileName = "scena-podcasts" };
            picker.FileTypeChoices.Add("OPML Subscriptions", [".opml"]);
            if (WindowHelper.MainWindow is { } win) InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(win));
            var file = await picker.PickSaveFileAsync();
            if (file is not null)
            {
                await File.WriteAllTextAsync(file.Path, ViewModel.ExportOpmlXml());
                ViewModel.StatusMessage = $"Exported OPML to {file.Path}";
                ViewModel.IsStatusOpen = true;
            }
        }
        catch (Exception ex) { ViewModel.StatusMessage = ex.Message; ViewModel.IsStatusOpen = true; }
    }

    private async void RefreshButton_Click(object sender, RoutedEventArgs e) => await ViewModel.RefreshAllAsync();

    private async void DownloadEpisodeButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is PodcastEpisodeItemVm ep) await ViewModel.DownloadEpisodeAsync(ep);
    }

    private async void SearchPodcastsButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var queryBox = new TextBox { PlaceholderText = LocalizedStrings.Get("podcasts_searchPlaceholder", "Search podcasts…") };
            var queryDialog = new ContentDialog { Title = LocalizedStrings.Get("podcasts_searchTitle", "Search Podcasts"), Content = queryBox, PrimaryButtonText = LocalizedStrings.Get("panel_ok", "Search"), CloseButtonText = LocalizedStrings.Get("panel_cancel", "Cancel"), DefaultButton = ContentDialogButton.Primary, XamlRoot = XamlRoot };
            if (await queryDialog.ShowAsync() != ContentDialogResult.Primary || string.IsNullOrWhiteSpace(queryBox.Text)) return;
            var results = await ViewModel.SearchItunesAsync(queryBox.Text);
            if (results.Count == 0) { ViewModel.StatusMessage = "No matching podcasts found."; ViewModel.IsStatusOpen = true; return; }
            var list = new ListView { SelectionMode = ListViewSelectionMode.Single, Height = 280 };
            foreach (var r in results) list.Items.Add(new ListViewItem { Content = $"{r.Title} — {r.Author}", Tag = r.FeedUrl });
            list.SelectedIndex = 0;
            var pickDialog = new ContentDialog { Title = LocalizedStrings.Get("podcasts_searchResults", "Select Podcast to Subscribe"), Content = list, PrimaryButtonText = LocalizedStrings.Get("podcasts_addFeed", "Subscribe"), CloseButtonText = LocalizedStrings.Get("panel_cancel", "Cancel"), DefaultButton = ContentDialogButton.Primary, XamlRoot = XamlRoot };
            if (await pickDialog.ShowAsync() == ContentDialogResult.Primary && list.SelectedItem is ListViewItem sel && sel.Tag is string feedUrl)
                await ViewModel.SubscribeAsync(feedUrl);
        }
        catch (Exception ex) { ViewModel.StatusMessage = ex.Message; ViewModel.IsStatusOpen = true; }
    }

    private void UnsubscribeButton_Click(object sender, RoutedEventArgs e) => ViewModel.UnsubscribeSelected();

    private void EpisodesListView_ItemClick(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is PodcastEpisodeItemVm ep) ViewModel.PlayEpisode(ep.Episode, ep.ResumeSeconds > 10 ? ep.ResumeSeconds : null);
    }

    private void PlayEpisodeButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is PodcastEpisodeItemVm ep) ViewModel.PlayEpisode(ep.Episode, ep.ResumeSeconds > 10 ? ep.ResumeSeconds : null);
    }

    private void SkipBackButton_Click(object sender, RoutedEventArgs e) => ViewModel.SeekRelative(-15);
    private void SkipForwardButton_Click(object sender, RoutedEventArgs e) => ViewModel.SeekRelative(30);
    private void TogglePlayPauseButton_Click(object sender, RoutedEventArgs e) => ViewModel.TogglePlayPause();

    private void SyncSpeedSelector(double speed)
    {
        _suppressSpeedChange = true;
        int matchIdx = 1;
        double bestDelta = double.MaxValue;
        for (int i = 0; i < ShowSpeedComboBox.Items.Count; i++)
        {
            if (ShowSpeedComboBox.Items[i] is ComboBoxItem item && double.TryParse(item.Tag as string, NumberStyles.Float, CultureInfo.InvariantCulture, out double val))
            {
                double delta = Math.Abs(val - speed);
                if (delta < bestDelta) { bestDelta = delta; matchIdx = i; }
            }
        }
        if (ShowSpeedComboBox.SelectedIndex != matchIdx) ShowSpeedComboBox.SelectedIndex = matchIdx;
        _suppressSpeedChange = false;
    }

    private void PodcastSeekSlider_PointerPressed(object sender, PointerRoutedEventArgs e) => ViewModel.IsScrubbing = true;
    private void PodcastSeekSlider_PointerReleased(object sender, PointerRoutedEventArgs e)
    {
        if (ViewModel.IsScrubbing) { ViewModel.IsScrubbing = false; if (ViewModel.HasActiveEpisode) ViewModel.SeekTo(PodcastSeekSlider.Value); }
    }
    private void PodcastSeekSlider_PointerCaptureLost(object sender, PointerRoutedEventArgs e)
    {
        if (ViewModel.IsScrubbing) { ViewModel.IsScrubbing = false; if (ViewModel.HasActiveEpisode) ViewModel.SeekTo(PodcastSeekSlider.Value); }
    }
    private void PodcastSeekSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (_suppressSeek || !ViewModel.HasActiveEpisode) return;
        if (ViewModel.IsScrubbing) { ViewModel.PositionSeconds = e.NewValue; return; }
        if (Math.Abs(e.NewValue - e.OldValue) >= 0.05) ViewModel.SeekTo(e.NewValue);
    }
    private void PodcastSpeedComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (ViewModel is null || _suppressSpeedChange) return;
        if (ShowSpeedComboBox.SelectedItem is ComboBoxItem item && double.TryParse(item.Tag as string, NumberStyles.Float, CultureInfo.InvariantCulture, out double val))
            ViewModel.Speed = val;
    }

    public void FocusSearch() => EpisodeSearchBox.Focus(FocusState.Programmatic);
    public void RefreshContent() => _ = ViewModel.RefreshAllAsync();
    public bool TryNavigateBack() => false;
    public bool TryNavigateForward() => false;
    public void HandleEscape() { if (ViewModel.IsStatusOpen) ViewModel.IsStatusOpen = false; }
}

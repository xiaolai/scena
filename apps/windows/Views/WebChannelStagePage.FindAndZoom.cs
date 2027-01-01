using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.Web.WebView2.Core;
using Scena.Windows.Models;
using Scena.Windows.Services;
using Scena.Windows.ViewModels;
using Windows.ApplicationModel.DataTransfer;
using Windows.System;

namespace Scena.Windows.Views;

public sealed partial class WebChannelStagePage
{
    private void ApplyLightsDownVisual(bool enabled)
    {
        ChannelRootGrid.Background = enabled
            ? (Brush)Application.Current.Resources["ScenaBrushCinemaSurface"]
            : new SolidColorBrush(Microsoft.UI.Colors.Transparent);
        WebStageHost.Padding = SpinaResources.Thickness("ScenaThicknessNone");
    }

    private void LightsDownToggle_Click(object sender, RoutedEventArgs e)
    {
        bool enabled = LightsDownToggle.IsChecked == true;
        ViewModel.SetLightsDown(enabled);
        ApplyLightsDownVisual(enabled);
    }

    private void UpdateImdbBadgeUi(ContextualRatingState? state)
    {
        if (state is { HasImdb: true })
        {
            ImdbOverlayText.Text = state.ImdbPillLabel;
            ToolTipService.SetToolTip(ImdbOverlayBadge, state.ImdbTooltip);
            ImdbOverlayBadge.Visibility = Visibility.Visible;
        }
        else
        {
            ImdbOverlayBadge.Visibility = Visibility.Collapsed;
        }
    }

    private void ImdbOverlayBadge_Click(object sender, RoutedEventArgs e)
    {
        if (ViewModel.ActiveSession?.CurrentRatings is { } state)
        {
            WindowHelper.MainWindow?.OpenChannelByPluginIdOrUrl("com.scenaplayer.plugin.imdb", state.ImdbTargetUrl);
        }
    }

    private void ChannelMenuFlyout_Opening(object sender, object e)
    {
        if (ViewModel.ActiveChannel is not { } ch) return;
        bool pinned = App.Services.ChannelsState.IsChannelPinned(ch.PluginId);
        bool secret = App.Services.ChannelsState.IsChannelSecret(ch.PluginId);
        MenuPinItem.Text = pinned ? LocalizedStrings.Get("webChannel_unpin", "Unpin from Sidebar") : LocalizedStrings.Get("webChannel_pin", "Pin to Sidebar");
        MenuSecretItem.Text = secret ? LocalizedStrings.Get("settings_secretHide", "Remove Secret Mark") : LocalizedStrings.Get("settings_secretChannel", "Mark as Secret");
        MenuCopyLinkItem.Text = LocalizedStrings.Get("podcasts_winPodcastspageCopyLink", "Copy Link");
        MenuSendToWallItem.Text = LocalizedStrings.Get("webChannel_sendToVideoWall", "Send to Wall");
        MenuZoomResetItem.Text = LocalizedStrings.Get("webChannel_winWebchannelstagepageResetZoom100", "Reset Zoom (100%)");
        MenuClearSessionItem.Text = LocalizedStrings.Get("webChannel_signOutConfirmAction", "Clear Session Data…");
        MenuOpenExternalItem.Text = LocalizedStrings.Get("webChannel_openInBrowser", "Open in Browser");
    }

    private void MenuPinItem_Click(object sender, RoutedEventArgs e)
    {
        if (ViewModel.ActiveChannel is not { } ch) return;
        App.Services.ChannelsState.SetChannelPinned(ch.PluginId, !App.Services.ChannelsState.IsChannelPinned(ch.PluginId));
        WindowHelper.MainWindow?.OnCatalogChanged();
    }

    private void MenuSecretItem_Click(object sender, RoutedEventArgs e)
    {
        if (ViewModel.ActiveChannel is not { } ch) return;
        bool next = !App.Services.ChannelsState.IsChannelSecret(ch.PluginId);
        App.Services.ChannelsState.SetChannelSecret(ch.PluginId, next);
        ViewModel.IsolationBadgeText = WebChannelPolicyService.FormatProfileBadge(ch, next, App.Services.Preferences.IsChannelIsolated(ch.PluginId));
        IsolationBadgeTextBlock.Text = ViewModel.IsolationBadgeText;
        WindowHelper.MainWindow?.OnCatalogChanged();
    }

    private void CopyLinkButton_Click(object sender, RoutedEventArgs e)
    {
        string? url = (ViewModel.ActiveSession is { } s && TryGetHost(s, out var h) ? h.WebView.CoreWebView2?.Source : null)
            ?? AddressTextBlock.Text;
        if (string.IsNullOrWhiteSpace(url)) return;
        var pkg = new DataPackage();
        pkg.SetText(url);
        Clipboard.SetContent(pkg);
        WindowHelper.MainWindow?.ShowNotice(LocalizedStrings.Get("webChannel_winWebchannelstagepageCopiedLinkToClipboard", "Copied link to clipboard."));
    }

    private void SendToWallButton_Click(object sender, RoutedEventArgs e)
    {
        if (ViewModel.ActiveSession is not { } s) return;
        string url = (TryGetHost(s, out var h) ? h.WebView.CoreWebView2?.Source : null) ?? s.LastObservedUrl;
        if (string.IsNullOrWhiteSpace(url)) return;
        if (App.Services.VideoWall.AddTile(s.Channel.Name, url, "web") is not null)
        {
            WindowHelper.MainWindow?.ShowNotice(LocalizedStrings.Format("window_winMainwindowSent0ToVideo", "Sent {0} to Wall.", s.Channel.Name));
        }
    }

    private void ZoomInButton_Click(object sender, RoutedEventArgs e) => AdjustZoom(0.1);
    private void ZoomOutButton_Click(object sender, RoutedEventArgs e) => AdjustZoom(-0.1);

    private void ZoomResetButton_Click(object sender, RoutedEventArgs e)
    {
        if (ViewModel.ResetZoom() is { } s)
        {
            ApplyZoomToSession(s);
        }
    }

    private void AdjustZoom(double delta)
    {
        if (ViewModel.AdjustZoom(delta) is { } s)
        {
            ApplyZoomToSession(s);
        }
    }

    private void ApplyZoomToSession(WebChannelSessionState session)
    {
        if (!session.Initialized || session.TornDown || !TryGetHost(session, out var host) || host.WebView.CoreWebView2 is not { } core) return;
        ApplyZoomFactorToCore(core, session.ZoomFactor);
    }

    // Windows App SDK 1.8 WinUI 3 WebView2 does not expose CoreWebView2Controller.ZoomFactor
    // (microsoft/microsoft-ui-xaml#5772); Chromium's standard CSS zoom property supports both <1.0 and >1.0.
    private static void ApplyZoomFactorToCore(CoreWebView2 core, double zoomFactor)
    {
        try
        {
            double clamped = double.IsFinite(zoomFactor) ? Math.Clamp(zoomFactor, 0.5, 3.0) : 1.0;
            string factor = clamped.ToString("0.00", System.Globalization.CultureInfo.InvariantCulture);
            _ = core.ExecuteScriptAsync($"if (document.documentElement) document.documentElement.style.zoom='{factor}';");
        }
        catch { }
    }

    // Floating Ctrl+F Find-in-Page
    private void FindTextBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        if (string.IsNullOrEmpty(FindTextBox.Text))
        {
            FindStatusText.Text = string.Empty;
            FindStatusText.Visibility = Visibility.Collapsed;
            return;
        }
        _ = ExecuteFindAsync(backwards: false);
    }

    private void FindTextBox_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter)
        {
            bool shift = Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Shift)
                .HasFlag(global::Windows.UI.Core.CoreVirtualKeyStates.Down);
            _ = ExecuteFindAsync(backwards: shift);
            e.Handled = true;
        }
        else if (e.Key == VirtualKey.Escape)
        {
            FindBar.Visibility = Visibility.Collapsed;
            FindStatusText.Text = string.Empty;
            FindStatusText.Visibility = Visibility.Collapsed;
            e.Handled = true;
        }
    }

    private void FindPrevButton_Click(object sender, RoutedEventArgs e) => _ = ExecuteFindAsync(backwards: true);
    private void FindNextButton_Click(object sender, RoutedEventArgs e) => _ = ExecuteFindAsync(backwards: false);
    private void FindCloseButton_Click(object sender, RoutedEventArgs e)
    {
        FindBar.Visibility = Visibility.Collapsed;
        FindStatusText.Text = string.Empty;
        FindStatusText.Visibility = Visibility.Collapsed;
    }

    private async Task ExecuteFindAsync(bool backwards)
    {
        if (ViewModel.ActiveSession is not { Initialized: true, TornDown: false } s
            || !TryGetHost(s, out var host)
            || host.WebView.CoreWebView2 is not { } core) return;
        string q = FindTextBox.Text;
        if (string.IsNullOrEmpty(q))
        {
            FindStatusText.Text = string.Empty;
            FindStatusText.Visibility = Visibility.Collapsed;
            return;
        }
        try
        {
            string encoded = JsonSerializer.Serialize(q);
            string raw = await core.ExecuteScriptAsync(
                $"window.find({encoded}, false, {(backwards ? "true" : "false")}, true, false, false, false);");
            if (!string.Equals(FindTextBox.Text, q, StringComparison.Ordinal)) return;
            bool found = string.Equals(raw?.Trim(), "true", StringComparison.OrdinalIgnoreCase);
            FindStatusText.Text = found ? "✓" : "0";
            FindStatusText.Foreground = found
                ? (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"]
                : (Brush)Application.Current.Resources["SystemFillColorCriticalBrush"];
            FindStatusText.Visibility = Visibility.Visible;
            string statusTooltip = found
                ? LocalizedStrings.Get("webChannel_findMatchFound", "Match found")
                : LocalizedStrings.Get("webChannel_findNoMatches", "No matches");
            ToolTipService.SetToolTip(FindStatusText, statusTooltip);
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(FindStatusText, statusTooltip);
        }
        catch
        {
            FindStatusText.Text = string.Empty;
            FindStatusText.Visibility = Visibility.Collapsed;
        }
    }

    private void UpdateNavButtons()
    {
        bool ok = ViewModel.ActiveSession is { Initialized: true, TornDown: false } s && TryGetHost(s, out var h) && h.WebView.CoreWebView2 is not null;
        if (ok && ViewModel.ActiveSession is { } active && TryGetHost(active, out var host))
        {
            BackButton.IsEnabled = host.WebView.CoreWebView2?.CanGoBack == true;
            ForwardButton.IsEnabled = host.WebView.CoreWebView2?.CanGoForward == true;
        }
        else
        {
            BackButton.IsEnabled = false;
            ForwardButton.IsEnabled = false;
        }
        WindowHelper.MainWindow?.RefreshBackButtonState();
    }

    private void BackButton_Click(object sender, RoutedEventArgs e) => TryNavigateBack();
    private void ForwardButton_Click(object sender, RoutedEventArgs e) => TryNavigateForward();
    private void ReloadButton_Click(object sender, RoutedEventArgs e) => RefreshContent();

    private void HomeButton_Click(object sender, RoutedEventArgs e)
    {
        if (ViewModel.ActiveSession is { Initialized: true, TornDown: false } s
            && TryGetHost(s, out var host)
            && host.WebView.CoreWebView2 is { } core)
        {
            core.Navigate(WebChannelStageViewModel.GetEffectiveHomeUrl(s.Channel, s.RegionId));
        }
    }

    private async void RetryButton_Click(object sender, RoutedEventArgs e)
    {
        if (ViewModel.ActiveSession is not { } s || !TryGetHost(s, out var host)) return;
        ViewModel.IsRecoveryInfoOpen = false;
        RecoveryInfoBar.IsOpen = false;
        string retryUrl = !string.IsNullOrWhiteSpace(s.LastRequestedUrl)
            ? s.LastRequestedUrl
            : WebChannelStageViewModel.GetEffectiveHomeUrl(s.Channel, s.RegionId);
        if (s.NeedsReinitOnRetry || !s.Initialized || host.WebView.CoreWebView2 is null)
        {
            ReleaseSessionFullscreen(s, requestScriptExit: false);
            if (host.WebView.CoreWebView2 is { } oldCore)
            {
                try { DetachHandlers(host, oldCore); } catch { }
            }
            s.Initialized = false;
            try { host.WebView.Close(); } catch { }
            WebViewHost.Children.Remove(host.WebView);
            host.WebView = CreateWebViewElement();
            WebViewHost.Children.Add(host.WebView);
            await InitializeSessionAsync(s, retryUrl);
            return;
        }
        host.WebView.CoreWebView2.Navigate(retryUrl);
    }

    private void RegionComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressRegionSelection || ViewModel.ActiveSession is not { } s) return;
        if (RegionComboBox.SelectedItem is ComboBoxItem item && item.Tag is string regionId)
        {
            if (ViewModel.SetSelectedRegion(s, regionId)
                && s.Initialized && !s.TornDown
                && TryGetHost(s, out var host)
                && host.WebView.CoreWebView2 is { } core)
            {
                core.Navigate(WebChannelStageViewModel.GetEffectiveHomeUrl(s.Channel, regionId));
            }
        }
    }

    private void OpenExternalButton_Click(object sender, RoutedEventArgs e)
    {
        string target = (ViewModel.ActiveSession is { } s && TryGetHost(s, out var h) ? h.WebView.CoreWebView2?.Source : null)
            ?? AddressTextBlock.Text;
        if (Uri.TryCreate(target, UriKind.Absolute, out var uri)) _ = global::Windows.System.Launcher.LaunchUriAsync(uri);
    }

    private void AllowHostButton_Click(object sender, RoutedEventArgs e)
    {
        var (added, session, pendingUrl) = ViewModel.AddPendingAllowedHost();
        if (!added || session is null) return;
        BlockedHostInfoBar.IsOpen = false;
        if (session.Initialized && !string.IsNullOrEmpty(pendingUrl)
            && TryGetHost(session, out var host)
            && host.WebView.CoreWebView2 is { } core)
        {
            core.Navigate(pendingUrl);
        }
    }

    private void OpenBlockedExternalButton_Click(object sender, RoutedEventArgs e)
    {
        if (IsHttpsUrl(ViewModel.PendingBlockedUrl) && Uri.TryCreate(ViewModel.PendingBlockedUrl, UriKind.Absolute, out var uri))
        {
            _ = global::Windows.System.Launcher.LaunchUriAsync(uri);
        }
        ViewModel.IsBlockedHostInfoOpen = false;
        BlockedHostInfoBar.IsOpen = false;
    }

    public void FocusSearch()
    {
        FindBar.Visibility = Visibility.Visible;
        FindTextBox.Focus(FocusState.Programmatic);
        FindTextBox.SelectAll();
    }

    public void RefreshContent()
    {
        if (ViewModel.ActiveSession is { Initialized: true, TornDown: false } s
            && TryGetHost(s, out var host)
            && host.WebView.CoreWebView2 is { } core)
        {
            ViewModel.IsRecoveryInfoOpen = false;
            RecoveryInfoBar.IsOpen = false;
            core.Reload();
        }
    }

    public bool TryNavigateBack()
    {
        if (ViewModel.ActiveSession is { Initialized: true, TornDown: false } s
            && TryGetHost(s, out var host)
            && host.WebView.CoreWebView2 is { CanGoBack: true } core)
        {
            core.GoBack();
            return true;
        }
        return false;
    }

    public bool TryNavigateForward()
    {
        if (ViewModel.ActiveSession is { Initialized: true, TornDown: false } s
            && TryGetHost(s, out var host)
            && host.WebView.CoreWebView2 is { CanGoForward: true } core)
        {
            core.GoForward();
            return true;
        }
        return false;
    }

    public void HandleEscape()
    {
        if (FindBar.Visibility == Visibility.Visible) FindBar.Visibility = Visibility.Collapsed;
        else if (BlockedHostInfoBar.IsOpen) { ViewModel.IsBlockedHostInfoOpen = false; BlockedHostInfoBar.IsOpen = false; }
        else if (RecoveryInfoBar.IsOpen) { ViewModel.IsRecoveryInfoOpen = false; RecoveryInfoBar.IsOpen = false; }
        else if (ViewModel.ActiveSession is { IsElementFullscreen: true } s) ExitElementFullscreen(s.PageInstanceId);
    }
}

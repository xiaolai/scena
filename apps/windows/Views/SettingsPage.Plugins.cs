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
        ExternalPluginsHeadingText.Text = LocalizedStrings.Get("plugins_externalStdioHeading", "External Stdio Plugins");
        RefreshPluginsButton.Content = LocalizedStrings.Get("action_refresh", "Refresh");
        ImportPluginButton.Content = LocalizedStrings.Get("plugins_importManifest", "Import plugin.json…");
        ScheduleWallFeedsButton.Content = LocalizedStrings.Get("wall_scheduleDaily", "Schedule Daily");
        UnscheduleWallFeedsButton.Content = LocalizedStrings.Get("wall_unscheduleDaily", "Unschedule");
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

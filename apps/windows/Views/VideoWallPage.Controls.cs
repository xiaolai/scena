using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Scena.Windows.Models;
using Scena.Windows.Services;
using Scena.Windows.ViewModels;
using Windows.Storage.Pickers;
using Windows.System;
using WinRT.Interop;

namespace Scena.Windows.Views;

public sealed partial class VideoWallPage
{
    private void PrevPageButton_Click(object sender, RoutedEventArgs e)
    {
        ViewModel.PrevPage();
        RebuildAndLayoutCanvas();
        SyncHeroSurface();
    }

    private void NextPageButton_Click(object sender, RoutedEventArgs e)
    {
        ViewModel.NextPage();
        RebuildAndLayoutCanvas();
        SyncHeroSurface();
    }

    private void ShuffleTilesButton_Click(object sender, RoutedEventArgs e)
    {
        if (ViewModel.ShuffleTiles())
        {
            RebuildAndLayoutCanvas();
            SyncHeroSurface();
        }
    }

    private async void AddFolderTileButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var picker = new FolderPicker { SuggestedStartLocation = PickerLocationId.VideosLibrary };
            picker.FileTypeFilter.Add("*");
            if (WindowHelper.MainWindow is { } win) InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(win));
            var folder = await picker.PickSingleFolderAsync();
            if (folder is not null && !string.IsNullOrWhiteSpace(folder.Path))
            {
                ViewModel.AddFolderRecursive(folder.Path);
                RebuildAndLayoutCanvas();
                SyncHeroSurface();
            }
        }
        catch (Exception ex)
        {
            ViewModel.ShowError($"Failed to scan folder: {ex.Message}");
        }
    }

    private void DirectorToggleButton_Click(object sender, RoutedEventArgs e)
    {
        if (ViewModel.DirectorRunning)
        {
            _directorTimer ??= new DispatcherTimer { Interval = TimeSpan.FromSeconds(2) };
            _directorTimer.Tick -= OnDirectorTick;
            _directorTimer.Tick += OnDirectorTick;
            _directorTimer.Start();
        }
        else
        {
            _directorTimer?.Stop();
        }
    }

    private void OnDirectorTick(object? sender, object e)
    {
        ViewModel.TickDirector();
        SyncHeroSurface();
    }

    private void BookmarkTileButton_Click(object sender, RoutedEventArgs e) => ViewModel.BookmarkActiveTile();
    private void StartFirstPeakButton_Click(object sender, RoutedEventArgs e) => ViewModel.SeekActiveTileToFirstPeak();
    private void RandomHeatButton_Click(object sender, RoutedEventArgs e) => ViewModel.SeekActiveTileToRandomHeatPoint();
    private void FavoriteTileButton_Click(object sender, RoutedEventArgs e) => ViewModel.CycleActiveTileFavorite();
    private async void TrimClipMenuItem_Click(object sender, RoutedEventArgs e)
    {
        double halfWindow = sender is MenuFlyoutItem item && double.TryParse(item.Tag as string, out double hw) ? hw : 30.0;
        await ViewModel.TrimActiveTileClipAsync(halfWindow);
    }
    private void TrashTileButton_Click(object sender, RoutedEventArgs e)
    {
        if (_heroTile == ViewModel.ActiveHeroTile) { _heroTile?.DetachHeroSurface(); _heroTile = null; }
        ViewModel.TrashActiveTile();
        RebuildAndLayoutCanvas();
        SyncHeroSurface();
    }
    private void UndoTrashButton_Click(object sender, RoutedEventArgs e)
    {
        if (ViewModel.UndoLastTrash())
        {
            RebuildAndLayoutCanvas();
            SyncHeroSurface();
        }
    }
    private void ToggleDrawerButton_Click(object sender, RoutedEventArgs e) =>
        LibraryDrawer.Visibility = LibraryDrawer.Visibility == Visibility.Visible ? Visibility.Collapsed : Visibility.Visible;
    private void CloseDrawerButton_Click(object sender, RoutedEventArgs e) => LibraryDrawer.Visibility = Visibility.Collapsed;
    private void MuteAllButton_Click(object sender, RoutedEventArgs e) { ViewModel.ToggleMuteAll(); SyncHeroSurface(); }
    private async void ShortcutsButton_Click(object sender, RoutedEventArgs e) =>
        await KeyboardShortcutsDialog.ShowAsync(XamlRoot, "videowall");

    private void SeekBookmarkButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is VideoWallBookmarkEntry bm) ViewModel.SeekToBookmark(bm);
    }

    private async void RenameBookmarkButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is VideoWallBookmarkEntry bm)
        {
            string? next = await PromptTextAsync(LocalizedStrings.Get("wall_winVideowallpageRenameBookmark", "Rename Bookmark"), bm.Title);
            if (!string.IsNullOrWhiteSpace(next)) ViewModel.RenameBookmark(bm.Id, next);
        }
    }

    private void DeleteBookmarkButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is VideoWallBookmarkEntry bm) ViewModel.RemoveBookmark(bm.Id);
    }

    private async void SaveCollectionButton_Click(object sender, RoutedEventArgs e)
    {
        string? name = await PromptTextAsync(LocalizedStrings.Get("wall_winVideowallpageSaveCurrentCollection", "Save Current Collection"), $"Wall {DateTime.Now:HH:mm}");
        if (!string.IsNullOrWhiteSpace(name)) ViewModel.SaveCurrentCollection(name);
    }

    private void LoadCollectionButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is VideoWallCollectionEntry col) ViewModel.LoadCollection(col);
    }

    private async void RenameCollectionButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is VideoWallCollectionEntry col)
        {
            string? next = await PromptTextAsync(LocalizedStrings.Get("wall_winVideowallpageRenameCollection", "Rename Collection"), col.Name);
            if (!string.IsNullOrWhiteSpace(next)) ViewModel.RenameCollection(col.Id, next);
        }
    }

    private void DeleteCollectionButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button btn && btn.Tag is VideoWallCollectionEntry col) ViewModel.DeleteCollection(col.Id);
    }

    private async Task<string?> PromptTextAsync(string title, string initial)
    {
        var box = new TextBox { Text = initial };
        var dialog = new ContentDialog
        {
            Title = title,
            Content = box,
            PrimaryButtonText = LocalizedStrings.Get("panel_ok", "OK"),
            CloseButtonText = LocalizedStrings.Get("panel_cancel", "Cancel"),
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = XamlRoot,
        };
        return await dialog.ShowAsync() == ContentDialogResult.Primary ? box.Text.Trim() : null;
    }

    private async void ShowAddUrlDialog_Click(object sender, RoutedEventArgs e)
    {
        var box = new TextBox { PlaceholderText = "https://... or local video path", Text = ViewModel.StreamInput };
        var dialog = new ContentDialog
        {
            Title = LocalizedStrings.Get("wall_tile_addStream", "Add Stream / Video Tile"),
            Content = box,
            PrimaryButtonText = LocalizedStrings.Get("panel_ok", "Add"),
            CloseButtonText = LocalizedStrings.Get("panel_cancel", "Cancel"),
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = XamlRoot,
        };
        if (await dialog.ShowAsync() == ContentDialogResult.Primary)
        {
            ViewModel.StreamInput = box.Text;
            if (ViewModel.AddTileFromInput())
            {
                RebuildAndLayoutCanvas();
                SyncHeroSurface();
            }
        }
    }

    private async void AddLocalTileButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var picker = new FileOpenPicker { SuggestedStartLocation = PickerLocationId.VideosLibrary };
            foreach (string ext in LocalLibraryService.SupportedVideoExtensions) picker.FileTypeFilter.Add(ext);
            if (WindowHelper.MainWindow is { } win) InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(win));
            var file = await picker.PickSingleFileAsync();
            if (file is not null)
            {
                ViewModel.AddTile(System.IO.Path.GetFileNameWithoutExtension(file.Path), file.Path, "local");
                RebuildAndLayoutCanvas();
                SyncHeroSurface();
            }
        }
        catch (Exception ex)
        {
            ViewModel.ShowError($"Failed to open video picker: {ex.Message}");
        }
    }

    private void LayoutComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressLayoutSelection) return;
        if (LayoutComboBox.SelectedItem is ComboBoxItem item && item.Tag is string layout)
        {
            ViewModel.Layout = layout;
            RebuildAndLayoutCanvas();
        }
    }

    private static DisplayArea? FindSecondaryDisplayArea()
    {
        try
        {
            var all = DisplayArea.FindAll();
            if (all is null || all.Count < 2) return null;
            DisplayArea? current = WindowHelper.MainWindow is { } mainWin
                ? DisplayArea.GetFromWindowId(mainWin.AppWindow.Id, DisplayAreaFallback.Primary)
                : DisplayArea.Primary;
            foreach (var da in all)
            {
                if (current is null || da.DisplayId.Value != current.DisplayId.Value)
                {
                    return da;
                }
            }
        }
        catch { }
        return null;
    }

    private void HeroWindowButton_Click(object sender, RoutedEventArgs e)
    {
        if (_heroWindow is not null)
        {
            try { _heroWindow.Activate(); } catch { }
            SyncHeroSurface();
            return;
        }
        var swapPanel = new SwapChainPanel { HorizontalAlignment = HorizontalAlignment.Stretch, VerticalAlignment = VerticalAlignment.Stretch, Visibility = Visibility.Collapsed };
        var img = new Image { Stretch = Stretch.Uniform };
        var host = new Grid { Background = LookupBrush("ScenaBrushCinemaSurface") };
        host.Children.Add(swapPanel);
        host.Children.Add(img);
        var win = new Window { Title = "Scena — Wall Hero", Content = host };
        swapPanel.Loaded += (_, _) => SyncHeroSurface();
        swapPanel.SizeChanged += (_, _) => SyncHeroSurface();
        win.Closed += (_, _) => { _heroTile?.DetachHeroSurface(); _heroTile = null; _heroWindow = null; _heroSwapChainPanel = null; _heroImage = null; };
        _heroWindow = win;
        _heroSwapChainPanel = swapPanel;
        _heroImage = img;

        var secondary = FindSecondaryDisplayArea();
        if (secondary is not null)
        {
            try
            {
                win.AppWindow.MoveAndResize(secondary.OuterBounds);
                win.AppWindow.SetPresenter(AppWindowPresenterKind.FullScreen);
            }
            catch { }
        }
        win.Activate();
        DispatcherQueue.TryEnqueue(SyncHeroSurface);
    }

    private void SyncHeroSurface()
    {
        if (_heroWindow is null) return;
        var active = ViewModel.Tiles.FirstOrDefault(t => t.IsHero) ?? ViewModel.Tiles.FirstOrDefault();
        if (_heroTile != active) { _heroTile?.DetachHeroSurface(); _heroTile = active; }
        if (active is null)
        {
            if (_heroSwapChainPanel is not null) _heroSwapChainPanel.Visibility = Visibility.Collapsed;
            if (_heroImage is not null) _heroImage.Source = null;
            return;
        }
        if (active.IsGpuRenderActive && _heroSwapChainPanel is not null)
        {
            if (_heroImage is not null) _heroImage.Visibility = Visibility.Collapsed;
            _heroSwapChainPanel.Visibility = Visibility.Visible;
            double w = _heroSwapChainPanel.ActualWidth;
            double h = _heroSwapChainPanel.ActualHeight;
            if (w > 0 && h > 0)
            {
                double scale = _heroSwapChainPanel.XamlRoot?.RasterizationScale ?? XamlRoot?.RasterizationScale ?? 1.0;
                active.AttachOrResizeHeroSurface(GetPanelNativePtr(_heroSwapChainPanel), w, h, double.IsFinite(scale) && scale > 0 ? scale : 1.0);
            }
            return;
        }
        if (_heroSwapChainPanel is not null) _heroSwapChainPanel.Visibility = Visibility.Collapsed;
        if (_heroImage is not null) { _heroImage.Visibility = Visibility.Visible; _heroImage.Source = active.FrameBitmap; }
    }

    private void OpenTileInCinemaOrWeb(VideoWallTileViewModel tile)
    {
        if (tile.IsWebTile && Uri.TryCreate(tile.SourceUri, UriKind.Absolute, out var webUri)
            && (string.Equals(webUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)
                || string.Equals(webUri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)))
        {
            _ = global::Windows.System.Launcher.LaunchUriAsync(webUri);
            return;
        }
        tile.RequestOpenCinema();
    }

    private async void VideoWallPage_PreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (FocusManager.GetFocusedElement(XamlRoot) is TextBox or AutoSuggestBox or ComboBox) return;
        bool shift = Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Shift)
            .HasFlag(global::Windows.UI.Core.CoreVirtualKeyStates.Down);
        bool ctrl = Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Control)
            .HasFlag(global::Windows.UI.Core.CoreVirtualKeyStates.Down);
        switch (e.Key)
        {
            case VirtualKey.Z when ctrl:
                if (ViewModel.UndoLastTrash()) { RebuildAndLayoutCanvas(); SyncHeroSurface(); e.Handled = true; }
                break;
            case VirtualKey.R:
                if (ViewModel.ShuffleTiles()) { RebuildAndLayoutCanvas(); SyncHeroSurface(); e.Handled = true; }
                break;
            case VirtualKey.Space: ViewModel.ToggleHeroPlayPause(); e.Handled = true; break;
            case VirtualKey.N: ViewModel.AdvanceToNextTile(); SyncHeroSurface(); e.Handled = true; break;
            case VirtualKey.L: ViewModel.CycleLayout(); SyncLayoutSelector(ViewModel.Layout); e.Handled = true; break;
            case VirtualKey.B: ViewModel.BookmarkActiveTile(); e.Handled = true; break;
            case VirtualKey.M: ViewModel.ToggleMuteAll(); SyncHeroSurface(); e.Handled = true; break;
            case (VirtualKey)191 when shift: // ?
                e.Handled = true;
                await KeyboardShortcutsDialog.ShowAsync(XamlRoot, "videowall");
                break;
        }
    }

    public void FocusSearch() => ShowAddUrlDialog_Click(this, new RoutedEventArgs());
    public void RefreshContent()
    {
        _heroTile?.DetachHeroSurface();
        _heroTile = null;
        ClearTileHosts();
        ViewModel.LoadTiles();
        RebuildAndLayoutCanvas();
        SyncHeroSurface();
    }
    public bool TryNavigateBack() => false;
    public bool TryNavigateForward() => false;
    public void HandleEscape()
    {
        if (LibraryDrawer.Visibility == Visibility.Visible)
        {
            LibraryDrawer.Visibility = Visibility.Collapsed;
            return;
        }
        if (ViewModel.IsStatusOpen)
        {
            ViewModel.IsStatusOpen = false;
            return;
        }
        // Esc hide & mute when no drawer/dialog is open.
        ViewModel.MuteAll();
        PauseForHiddenStage();
        ReleaseHeroWindow();
        WindowHelper.MainWindow?.HideOrLeaveVideoWall();
    }
}

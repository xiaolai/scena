using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Navigation;
using Microsoft.UI.Xaml.Shapes;
using Scena.Windows.Models;
using Scena.Windows.Services;
using Scena.Windows.ViewModels;
using Windows.Foundation;
using Windows.Storage.Pickers;
using Windows.System;
using WinRT.Interop;

namespace Scena.Windows.Views;

public sealed partial class VideoWallPage : Page, IStagePageActions
{
    private bool _suppressLayoutSelection;
    private DispatcherTimer? _directorTimer;
    private Window? _heroWindow;
    private Image? _heroImage;
    private SwapChainPanel? _heroSwapChainPanel;
    private VideoWallTileViewModel? _heroTile;
    private readonly Dictionary<string, TileSurfaceHost> _tileHosts = new(StringComparer.OrdinalIgnoreCase);

    public VideoWallViewModel ViewModel { get; }

    private sealed class TileSurfaceHost
    {
        public required VideoWallTileViewModel Tile { get; init; }
        public required Border Root { get; init; }
        public required Border OnStageBadge { get; init; }
        public required Border UpNextBadge { get; init; }
        public required Border HoverChrome { get; init; }
        public required Canvas HeatmapCanvas { get; init; }
        public required Polyline HeatmapLine { get; init; }
        public required Rectangle ScrubberFill { get; init; }
        public required Canvas ScrubberTrack { get; init; }
        public required TextBlock TitleBlock { get; init; }
        public required FontIcon AudioIcon { get; init; }
        public required FontIcon PlayPauseIcon { get; init; }
        public required SwapChainPanel SwapPanel { get; init; }
        public required Image FrameImage { get; init; }
        public Storyboard? PulseStoryboard { get; set; }
        public bool IsHovered { get; set; }
    }

    public VideoWallPage()
    {
        ViewModel = new VideoWallViewModel(App.Services, DispatcherQueue);
        ViewModel.OpenInCinemaHandler = path => WindowHelper.MainWindow?.OpenCinema(path);
        ViewModel.LayoutInvalidated += (_, _) => DispatcherQueue.TryEnqueue(RebuildAndLayoutCanvas);
        InitializeComponent();

        StatusInfoBar.Title = LocalizedStrings.Get("nav_tubeWall", "Wall");
        string addLocalTip = LocalizedStrings.Get("settings_addLocalTile", "Add local video tile");
        ToolTipService.SetToolTip(AddLocalTileButton, addLocalTip);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(AddLocalTileButton, addLocalTip);
        ToolTipService.SetToolTip(AddStreamButton, LocalizedStrings.Get("wall_winVideowallpageAddStreamUrl", "Add Stream URL"));
        ToolTipService.SetToolTip(AddFolderTileButton, LocalizedStrings.Get("wall_scanFolderRecursive", "Add folder recursively"));
        ToolTipService.SetToolTip(ShuffleTilesButton, $"{LocalizedStrings.Get("wall_shuffleTiles", "Shuffle tile order")} (R)");
        WallLayoutStageRailItem.Content = LocalizedStrings.Get("wall_layout_stageRail", "Stage + Rail");
        WallLayoutSpotlightItem.Content = LocalizedStrings.Get("wall_layout_spotlight", "Spotlight");
        EmptyWallTitleText.Text = LocalizedStrings.Get("wall_tile_buildTitle", "Build Your Wall");
        EmptyWallSubtitleText.Text = LocalizedStrings.Get("wall_tile_gridSubtitle", "74%/26% Stage + Rail broadcast stage, hover-only chrome, heatmap curve, and 400ms audio crossfade.");
        EmptyWallAddLabel.Text = LocalizedStrings.Get("wall_tile_addLocal", "Add Local Video");
        EmptyWallAddUrlLabel.Text = LocalizedStrings.Get("wall_winVideowallpageAddStreamUrl", "Add Stream URL");
        BookmarksHeaderText.Text = LocalizedStrings.Get("inspector_bookmarks", "Bookmarks");
        CollectionsHeaderText.Text = LocalizedStrings.Get("wall_winVideowallpageCollections", "Collections");
        SaveCollectionLabel.Text = LocalizedStrings.Get("wall_winVideowallpageSave", "Save");
        ToolTipService.SetToolTip(DirectorToggleButton, LocalizedStrings.Get("wall_heatDirectorAutoSwitch", "Heat Director auto-switching"));
        ToolTipService.SetToolTip(StartFirstPeakButton, LocalizedStrings.Get("wall_startFirstPeak", "Start at First Peak"));
        ToolTipService.SetToolTip(RandomHeatButton, LocalizedStrings.Get("wall_randomHeatPoint", "Random Heat Point"));
        ToolTipService.SetToolTip(TrimClipButton, LocalizedStrings.Get("wall_trimClip", "Trim Clip"));
        ToolTipService.SetToolTip(TrashTileButton, LocalizedStrings.Get("wall_removeTile", "Trash active tile"));
        ToolTipService.SetToolTip(UndoTrashButton, $"{LocalizedStrings.Get("wall_undoTrash", "Undo Trash")} (Ctrl+Z)");
        ToolTipService.SetToolTip(BookmarkTileButton, LocalizedStrings.Get("wall_tile_bookmarkActive", "Bookmark active tile (B)"));
        ToolTipService.SetToolTip(ToggleDrawerButton, LocalizedStrings.Get("wall_winVideowallpageBookmarksCollections", "Bookmarks & Collections"));
        ToolTipService.SetToolTip(HeroWindowButton, LocalizedStrings.Get("wall_heroWindow", "Hero Window"));
        ToolTipService.SetToolTip(MuteAllButton, LocalizedStrings.Get("wall_tile_muteAll", "Mute / Restore audio (M)"));
        ToolTipService.SetToolTip(ShortcutsButton, LocalizedStrings.Get("wall_winVideowallpageKeyboardShortcuts", "Keyboard Shortcuts (?)"));

        SyncLayoutSelector(ViewModel.Layout);
    }

    public Visibility BoolToVisibility(bool value) => value ? Visibility.Visible : Visibility.Collapsed;

    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        base.OnNavigatedTo(e);
        ViewModel.LoadTiles();
        DispatcherQueue.TryEnqueue(RebuildAndLayoutCanvas);
    }

    internal void PauseForHiddenStage()
    {
        _directorTimer?.Stop();
        ViewModel.DirectorRunning = false;
        foreach (var tile in ViewModel.Tiles)
        {
            if (!tile.IsWebTile)
            {
                tile.Pause();
            }
        }
        App.Services.Playback.ReportPaused(Scena.Windows.Models.PlaybackSourceKind.VideoWall);
    }

    internal void PrepareForWindowClose()
    {
        _directorTimer?.Stop();
        _directorTimer = null;
        ReleaseHeroWindow();
        ClearTileHosts();
        ViewModel.Dispose();
    }

    private void ReleaseHeroWindow()
    {
        _heroTile?.DetachHeroSurface();
        _heroTile = null;
        var win = _heroWindow;
        _heroWindow = null;
        _heroSwapChainPanel = null;
        _heroImage = null;
        try { win?.Close(); } catch { }
    }

    protected override void OnNavigatedFrom(NavigationEventArgs e)
    {
        base.OnNavigatedFrom(e);
        PrepareForWindowClose();
    }

    private void ClearTileHosts()
    {
        foreach (var host in _tileHosts.Values)
        {
            host.PulseStoryboard?.Stop();
            host.Tile.DetachGpuSurface(GetPanelNativePtr(host.SwapPanel));
        }
        _tileHosts.Clear();
        WallCanvas.Children.Clear();
    }

    private void RebuildAndLayoutCanvas()
    {
        var pageTiles = ViewModel.VisibleTiles;
        var activeIds = new HashSet<string>(pageTiles.Select(t => t.Id), StringComparer.OrdinalIgnoreCase);
        foreach (string staleId in _tileHosts.Keys.Where(id => !activeIds.Contains(id)).ToList())
        {
            var stale = _tileHosts[staleId];
            stale.PulseStoryboard?.Stop();
            stale.Tile.DetachGpuSurface(GetPanelNativePtr(stale.SwapPanel));
            WallCanvas.Children.Remove(stale.Root);
            _tileHosts.Remove(staleId);
        }

        foreach (var tile in pageTiles)
        {
            if (!_tileHosts.TryGetValue(tile.Id, out var host)
                || !WallTileHostReconciler.CanReuseHost(host.Tile, tile))
            {
                if (host is not null)
                {
                    host.PulseStoryboard?.Stop();
                    host.Tile.DetachGpuSurface(GetPanelNativePtr(host.SwapPanel));
                    WallCanvas.Children.Remove(host.Root);
                    _tileHosts.Remove(tile.Id);
                }
                host = CreateTileHost(tile);
                _tileHosts[tile.Id] = host;
                WallCanvas.Children.Add(host.Root);
            }
            UpdateTileVisualState(host);
        }

        ApplyCanvasGeometry();
    }

    private TileSurfaceHost CreateTileHost(VideoWallTileViewModel tile)
    {
        var root = new Border
        {
            Background = LookupBrush("ScenaBrushCinemaSurface"),
            BorderThickness = SpinaResources.Thickness("ScenaThicknessNone"),
            CornerRadius = SpinaResources.CornerRadius("ScenaCornerTile"),
        };
        var grid = new Grid();

        var placeholderIcon = new FontIcon
        {
            Glyph = tile.IsWebTile ? "\uE774" : "\uE714",
            FontSize = SpinaResources.Double("ScenaFontSizeIconWallEmpty", 30),
            Foreground = LookupBrush("ScenaBrushCinemaSubText"),
            Opacity = 0.45,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
        };
        grid.Children.Add(placeholderIcon);

        var swapPanel = new SwapChainPanel
        {
            HorizontalAlignment = HorizontalAlignment.Stretch,
            VerticalAlignment = VerticalAlignment.Stretch,
            Visibility = tile.IsGpuSurfaceVisible ? Visibility.Visible : Visibility.Collapsed,
        };
        grid.Children.Add(swapPanel);

        var frameImage = new Image
        {
            Stretch = Stretch.UniformToFill,
            Visibility = tile.IsSoftwareImageVisible ? Visibility.Visible : Visibility.Collapsed,
            Source = tile.FrameBitmap,
        };
        grid.Children.Add(frameImage);

        // Subtle anticipation badges (minimal chrome at rest!)
        var onStageBadge = new Border
        {
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Top,
            Margin = SpinaResources.Thickness("ScenaThicknessPadCard"),
            Padding = SpinaResources.Thickness("ScenaThicknessPadBadgeChip"),
            CornerRadius = SpinaResources.CornerRadius("ScenaCornerSm"),
            Background = LookupBrush("ScenaBrushCardOverlayPill"),
            BorderBrush = LookupBrush("ScenaBrushCinemaRim"),
            BorderThickness = SpinaResources.Thickness("ScenaThicknessStrokeThin"),
            Opacity = 0.9,
            Child = new TextBlock
            {
                Text = LocalizedStrings.Get("wall_onStage", "On Stage"),
                Style = SpinaResources.Style("CaptionTextBlockStyle"),
                Foreground = LookupBrush("ScenaBrushCinemaText"),
            },
        };
        grid.Children.Add(onStageBadge);

        var upNextBadge = new Border
        {
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Top,
            Margin = SpinaResources.Thickness("ScenaThicknessPadCard"),
            Padding = SpinaResources.Thickness("ScenaThicknessPadBadgeChip"),
            CornerRadius = SpinaResources.CornerRadius("ScenaCornerSm"),
            Background = LookupBrush("ScenaBrushAnticipationAmber"),
            Visibility = Visibility.Collapsed,
            Child = new TextBlock
            {
                Text = LocalizedStrings.Get("wall_winVideowallpageUpNext", "Up Next"),
                Style = SpinaResources.Style("CaptionTextBlockStyle"),
                Foreground = LookupBrush("ScenaBrushCinemaSurface"),
            },
        };
        grid.Children.Add(upNextBadge);

        // Hover-only bottom chrome: clickable 0Hz heatmap curve + scrubber with gold bookmark diamonds + actions
        var hoverChrome = new Border
        {
            VerticalAlignment = VerticalAlignment.Bottom,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            Background = LookupBrush("ScenaBrushCinemaHud"),
            BorderBrush = LookupBrush("ScenaBrushCinemaRim"),
            BorderThickness = SpinaResources.Thickness("ScenaThicknessBorderTopThin"),
            Padding = SpinaResources.Thickness("ScenaThicknessPadWallTileBar"),
            Opacity = 0.0,
            IsHitTestVisible = false,
        };
        var chromeStack = new StackPanel { Spacing = 4 };

        var heatmapCanvas = new Canvas
        {
            Height = 22,
            Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
            IsHitTestVisible = true,
        };
        var heatmapLine = new Polyline
        {
            Stroke = LookupBrush("ScenaBrushCurveAccent"),
            StrokeThickness = 2.0,
        };
        heatmapCanvas.Children.Add(heatmapLine);
        heatmapCanvas.PointerPressed += (_, args) =>
        {
            if (heatmapCanvas.ActualWidth <= 0) return;
            double frac = Math.Clamp(args.GetCurrentPoint(heatmapCanvas).Position.X / heatmapCanvas.ActualWidth, 0.0, 1.0);
            tile.SeekTo(frac * tile.DurationSeconds);
        };
        chromeStack.Children.Add(heatmapCanvas);

        var scrubberTrack = new Canvas
        {
            Height = 12,
            Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
        };
        var trackBg = new Rectangle
        {
            Height = 4,
            Fill = LookupBrush("ScenaBrushCinemaRim"),
            RadiusX = 2,
            RadiusY = 2,
        };
        Canvas.SetTop(trackBg, 4);
        scrubberTrack.Children.Add(trackBg);
        var scrubberFill = new Rectangle
        {
            Height = 4,
            Fill = LookupBrush("ScenaBrushPrimary"),
            RadiusX = 2,
            RadiusY = 2,
        };
        Canvas.SetTop(scrubberFill, 4);
        scrubberTrack.Children.Add(scrubberFill);
        scrubberTrack.SizeChanged += (_, _) =>
        {
            trackBg.Width = scrubberTrack.ActualWidth;
            RenderScrubberAndDiamonds(scrubberTrack, scrubberFill, tile);
        };
        scrubberTrack.PointerPressed += (_, args) =>
        {
            if (scrubberTrack.ActualWidth <= 0) return;
            double frac = Math.Clamp(args.GetCurrentPoint(scrubberTrack).Position.X / scrubberTrack.ActualWidth, 0.0, 1.0);
            tile.SeekTo(frac * tile.DurationSeconds);
        };
        chromeStack.Children.Add(scrubberTrack);

        var bar = new Grid { ColumnSpacing = 4 };
        bar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        for (int i = 0; i < 4; i++) bar.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var titleBlock = new TextBlock
        {
            Text = tile.Title,
            Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"],
            Foreground = LookupBrush("ScenaBrushCinemaText"),
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
            MaxLines = 1,
        };
        Grid.SetColumn(titleBlock, 0);
        bar.Children.Add(titleBlock);

        var audioIcon = new FontIcon { Glyph = tile.AudioGlyph, FontSize = 12, Foreground = LookupBrush("ScenaBrushCinemaText") };
        var audioBtn = MakeTileIconButton(audioIcon, "Switch audio to tile");
        audioBtn.Click += (_, _) => { ViewModel.SelectAudioTile(tile); SyncHeroSurface(); };
        Grid.SetColumn(audioBtn, 1);
        bar.Children.Add(audioBtn);

        var playIcon = new FontIcon { Glyph = tile.PlayPauseGlyph, FontSize = 12, Foreground = LookupBrush("ScenaBrushCinemaText") };
        var playBtn = MakeTileIconButton(playIcon, "Play or pause tile");
        playBtn.Click += (_, _) => tile.TogglePlayPause();
        Grid.SetColumn(playBtn, 2);
        bar.Children.Add(playBtn);

        var cinemaBtn = MakeTileIconButton(new FontIcon { Glyph = "\uE740", FontSize = 12, Foreground = LookupBrush("ScenaBrushCinemaText") }, "Open in Cinema");
        cinemaBtn.Click += (_, _) => OpenTileInCinemaOrWeb(tile);
        Grid.SetColumn(cinemaBtn, 3);
        bar.Children.Add(cinemaBtn);

        var removeBtn = MakeTileIconButton(new FontIcon { Glyph = "\uE711", FontSize = 10, Foreground = LookupBrush("ScenaBrushCinemaText") }, "Remove tile");
        removeBtn.Click += (_, _) =>
        {
            if (_heroTile == tile) { _heroTile.DetachHeroSurface(); _heroTile = null; }
            tile.RequestRemove();
            SyncHeroSurface();
        };
        Grid.SetColumn(removeBtn, 4);
        bar.Children.Add(removeBtn);

        chromeStack.Children.Add(bar);
        hoverChrome.Child = chromeStack;
        grid.Children.Add(hoverChrome);
        root.Child = grid;

        var pulseSb = new Storyboard { RepeatBehavior = RepeatBehavior.Forever, AutoReverse = true };
        var pulseAnim = new DoubleAnimation { From = 0.45, To = 1.0, Duration = new Duration(TimeSpan.FromMilliseconds(650)) };
        Storyboard.SetTarget(pulseAnim, upNextBadge);
        Storyboard.SetTargetProperty(pulseAnim, "Opacity");
        pulseSb.Children.Add(pulseAnim);

        var host = new TileSurfaceHost
        {
            Tile = tile,
            Root = root,
            OnStageBadge = onStageBadge,
            UpNextBadge = upNextBadge,
            HoverChrome = hoverChrome,
            HeatmapCanvas = heatmapCanvas,
            HeatmapLine = heatmapLine,
            ScrubberFill = scrubberFill,
            ScrubberTrack = scrubberTrack,
            TitleBlock = titleBlock,
            AudioIcon = audioIcon,
            PlayPauseIcon = playIcon,
            SwapPanel = swapPanel,
            FrameImage = frameImage,
            PulseStoryboard = pulseSb,
        };

        root.PointerEntered += (_, _) =>
        {
            host.IsHovered = true;
            hoverChrome.Opacity = 1.0;
            hoverChrome.IsHitTestVisible = true;
            RenderHeatmap(host);
            RenderScrubberAndDiamonds(scrubberTrack, scrubberFill, tile);
        };
        root.PointerExited += (_, _) =>
        {
            host.IsHovered = false;
            hoverChrome.Opacity = 0.0;
            hoverChrome.IsHitTestVisible = false;
        };
        root.Tapped += (_, _) =>
        {
            if (!tile.IsAudioActive)
            {
                ViewModel.SelectAudioTile(tile);
                SyncHeroSurface();
            }
        };
        swapPanel.Loaded += (_, _) => UpdateTileSwapChain(host);
        swapPanel.SizeChanged += (_, _) => UpdateTileSwapChain(host);
        swapPanel.Unloaded += (_, _) => tile.DetachGpuSurface(GetPanelNativePtr(swapPanel));
        heatmapCanvas.SizeChanged += (_, _) => RenderHeatmap(host);

        tile.PropertyChanged += (_, args) =>
        {
            DispatcherQueue.TryEnqueue(() =>
            {
                if (!_tileHosts.ContainsKey(tile.Id)) return;
                if (args.PropertyName is nameof(VideoWallTileViewModel.FrameBitmap))
                    frameImage.Source = tile.FrameBitmap;
                if (args.PropertyName is nameof(VideoWallTileViewModel.IsGpuSurfaceVisible) or nameof(VideoWallTileViewModel.IsSoftwareImageVisible))
                {
                    swapPanel.Visibility = tile.IsGpuSurfaceVisible ? Visibility.Visible : Visibility.Collapsed;
                    frameImage.Visibility = tile.IsSoftwareImageVisible ? Visibility.Visible : Visibility.Collapsed;
                }
                UpdateTileVisualState(host);
            });
        };

        return host;
    }

    private static Button MakeTileIconButton(FontIcon icon, string a11yName)
    {
        var btn = new Button
        {
            Content = icon,
            Padding = SpinaResources.Thickness("ScenaThicknessPadCompactIcon"),
            Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
            BorderThickness = SpinaResources.Thickness("ScenaThicknessNone"),
        };
        ToolTipService.SetToolTip(btn, a11yName);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(btn, a11yName);
        return btn;
    }

    private void UpdateTileVisualState(TileSurfaceHost host)
    {
        host.AudioIcon.Glyph = host.Tile.AudioGlyph;
        host.PlayPauseIcon.Glyph = host.Tile.PlayPauseGlyph;
        host.OnStageBadge.Visibility = host.Tile.ShowOnStageBadge ? Visibility.Visible : Visibility.Collapsed;
        host.UpNextBadge.Visibility = host.Tile.IsUpNext ? Visibility.Visible : Visibility.Collapsed;
        if (host.Tile.IsUpNext)
        {
            host.Root.BorderBrush = LookupBrush("ScenaBrushAnticipationAmber");
            host.Root.BorderThickness = SpinaResources.Thickness("ScenaThicknessBorderUpNext");
            host.PulseStoryboard?.Begin();
        }
        else
        {
            host.PulseStoryboard?.Stop();
            host.UpNextBadge.Opacity = 1.0;
            // Clean borderless video at rest!
            host.Root.BorderThickness = SpinaResources.Thickness(host.IsHovered ? "ScenaThicknessStrokeThin" : "ScenaThicknessNone");
            host.Root.BorderBrush = LookupBrush("ScenaBrushCinemaRim");
        }
        RenderScrubberAndDiamonds(host.ScrubberTrack, host.ScrubberFill, host.Tile);
    }

    private void RenderHeatmap(TileSurfaceHost host)
    {
        double w = host.HeatmapCanvas.ActualWidth;
        double h = host.HeatmapCanvas.ActualHeight;
        if (w <= 0 || h <= 0) return;
        var coords = WallLayoutHelper.BuildCurveCoordinates(host.Tile.HeatmapPoints, w, h);
        var pts = new PointCollection();
        foreach (var (x, y) in coords) pts.Add(new Point(x, y));
        host.HeatmapLine.Points = pts;
    }

    private void RenderScrubberAndDiamonds(Canvas track, Rectangle fill, VideoWallTileViewModel tile)
    {
        double w = track.ActualWidth;
        if (w <= 0) return;
        fill.Width = Math.Clamp(tile.ProgressFraction * w, 0, w);

        foreach (var existing in track.Children.OfType<Polygon>().ToList())
            track.Children.Remove(existing);

        foreach (double frac in ViewModel.GetBookmarkFractionsForTile(tile))
        {
            double cx = Math.Clamp(frac * w, 4, w - 4);
            var diamond = new Polygon
            {
                Fill = LookupBrush("ScenaBrushBookmarkGold"),
                Points = [new Point(cx, 1), new Point(cx + 4, 6), new Point(cx, 11), new Point(cx - 4, 6)],
            };
            track.Children.Add(diamond);
        }
    }

    private void WallCanvas_SizeChanged(object sender, SizeChangedEventArgs e) => ApplyCanvasGeometry();

    private void ApplyCanvasGeometry()
    {
        double w = WallCanvas.ActualWidth;
        double h = Math.Max(0, WallCanvas.ActualHeight - 72); // keep room for floating bottom capsule dock
        var pageTiles = ViewModel.VisibleTiles;
        if (w <= 0 || h <= 0 || pageTiles.Count == 0) return;

        int heroIdx = pageTiles.ToList().FindIndex(t => t.IsHero);
        if (heroIdx < 0) heroIdx = 0;

        var frames = WallLayoutHelper.ComputeFrames(
            count: pageTiles.Count,
            layout: ViewModel.Layout,
            canvasWidth: w,
            canvasHeight: h,
            heroIndex: heroIdx,
            gutter: 10.0,
            tileRadius: 12.0,
            heroRadius: 14.0,
            heroWidthRatio: WallLayoutHelper.DefaultHeroWidthRatio);

        double scale = XamlRoot?.RasterizationScale ?? 1.0;
        if (!double.IsFinite(scale) || scale <= 0) scale = 1.0;

        bool isSpotlight = ViewModel.IsSpotlight;
        foreach (var f in frames)
        {
            if (f.Index >= pageTiles.Count) continue;
            var tile = pageTiles[f.Index];
            if (!_tileHosts.TryGetValue(tile.Id, out var host)) continue;

            host.Root.Width = f.Rect.Width;
            host.Root.Height = f.Rect.Height;
            host.Root.CornerRadius = SpinaResources.CornerRadius(f.IsHero ? "ScenaCornerTile" : "ScenaCornerTile");
            host.Root.Opacity = isSpotlight && !f.IsHero ? 0.0 : 1.0;
            host.Root.IsHitTestVisible = !isSpotlight || f.IsHero;
            Canvas.SetLeft(host.Root, f.Rect.X);
            Canvas.SetTop(host.Root, f.Rect.Y);
            Canvas.SetZIndex(host.Root, f.ZIndex);
            tile.SetRenderSize((int)Math.Round(f.Rect.Width * scale), (int)Math.Round(f.Rect.Height * scale));
            UpdateTileSwapChain(host);
            RenderHeatmap(host);
        }
    }

    private void UpdateTileSwapChain(TileSurfaceHost host)
    {
        double w = host.SwapPanel.ActualWidth;
        double h = host.SwapPanel.ActualHeight;
        if (w <= 0 || h <= 0) return;
        double scale = host.SwapPanel.XamlRoot?.RasterizationScale ?? XamlRoot?.RasterizationScale ?? 1.0;
        if (!double.IsFinite(scale) || scale <= 0) scale = 1.0;
        host.Tile.AttachOrResizeGpuSurface(GetPanelNativePtr(host.SwapPanel), w, h, scale);
    }

    private static IntPtr GetPanelNativePtr(SwapChainPanel panel) =>
        panel is WinRT.IWinRTObject obj && obj.NativeObject is { } native ? native.ThisPtr : IntPtr.Zero;

    private static Brush LookupBrush(string key) =>
        Application.Current.Resources.TryGetValue(key, out object? res) && res is Brush b
            ? b
            : new SolidColorBrush(Microsoft.UI.Colors.Transparent);

    private void SyncLayoutSelector(string layout)
    {
        _suppressLayoutSelection = true;
        LayoutComboBox.SelectedIndex = layout switch
        {
            "stageRail" => 0,
            "spotlight" => 1,
            "1x2" => 2,
            "2x3" => 4,
            _ => 3,
        };
        _suppressLayoutSelection = false;
    }
}

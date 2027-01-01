using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Scena.Windows.Services;

namespace Scena.Windows.Views;

/// <summary>
/// Categorized Keyboard Shortcuts modal (<c>Ctrl+/</c> or <c>?</c>) covering Cinema, Video Wall,
/// Web Channels, and Global Navigation shortcuts in Fluent 2 style.
/// </summary>
public static class KeyboardShortcutsDialog
{
    public sealed record ShortcutEntry(string Keys, string Description);
    public sealed record ShortcutCategory(string Title, IReadOnlyList<ShortcutEntry> Items);

    public static IReadOnlyList<ShortcutCategory> BuildCatalog(string focus = "all")
    {
        var cinema = new ShortcutCategory(
            LocalizedStrings.Get("cinema_title", "Cinema Player"),
            [
                new("Space", LocalizedStrings.Get("tray_playPause", "Play / Pause")),
                new("← / →", LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogSeek10s10sShift", "Seek -10s / +10s (Shift: 30s)")),
                new("↑ / ↓", LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogVolume55Up", "Volume +5% / -5% (up to 200% boost)")),
                new("M", LocalizedStrings.Get("shortcuts_muteToggle", "Mute / Unmute")),
                new("[ / ]", LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogDecreaseIncreaseSpeed0", "Decrease / Increase speed 0.25×")),
                new("A / B / X", LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogSetASetB", "Set A / Set B / Clear A–B loop")),
                new("Ctrl+I", LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogToggleInspector10Band", "Toggle Inspector (10-Band EQ & Video)")),
                new("Ctrl+U", LocalizedStrings.Get("openURL_streamTitle", "Open Stream URL")),
                new("F / F11", LocalizedStrings.Get("a11y_toggleFullscreen", "Toggle fullscreen")),
                new("Shift+F", LocalizedStrings.Get("shortcuts_fitWindowToVideo", "Fit Window to Video")),
                new("Ctrl+Alt+1", LocalizedStrings.Get("shortcuts_actualVideoSize", "Actual Video Size (1×)")),
                new("Ctrl+Alt+2", LocalizedStrings.Get("shortcuts_doubleVideoSize", "Double Video Size (2×)")),
                new("Shift+C", LocalizedStrings.Get("shortcuts_autoCropBlackBars", "Toggle Auto-Crop Black Bars")),
                new("Ctrl+Shift+M / P", LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogToggleCompactMiniPlayer", "Toggle compact Mini-Player")),
                new("Ctrl+/ · ?", LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogShowKeyboardShortcuts", "Show keyboard shortcuts")),
            ]);

        var wall = new ShortcutCategory(
            LocalizedStrings.Get("history_tubeWallSource", "Wall"),
            [
                new("Space", LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogPlayPauseActiveHero", "Play / Pause active hero tile")),
                new("N", LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogAdvanceToNextTile", "Advance to next tile")),
                new("L", LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogCycleLayoutStageRail", "Cycle layout (Stage+Rail / 1×2 / 2×2 / 2×3)")),
                new("B", LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogBookmarkActiveTileAt", "Bookmark active tile at timestamp")),
                new("M", LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogMuteAllRestoreActive", "Mute all / restore active audio")),
                new("Esc", LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogDismissOverlaysDialogs", "Dismiss overlays & dialogs")),
                new("?", LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogShowKeyboardShortcuts", "Show keyboard shortcuts")),
            ]);

        var web = new ShortcutCategory(
            LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogWebChannelsNavigation", "Web Channels & Navigation"),
            [
                new("Ctrl+F", LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogFindInPageFocus", "Find in page / focus search")),
                new("Ctrl+1–9", LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogQuickSwitchSidebarItems", "Quick-switch sidebar items")),
                new("Alt+← / Alt+→", LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogNavigateBackForward", "Navigate Back / Forward")),
                new("F5", LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogReloadCurrentPage", "Reload current page")),
                new("Ctrl+,", LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogOpenSettings", "Open Settings")),
                new("Ctrl+W", LocalizedStrings.Get("shortcuts_hideToTray", "Hide to Tray / Close Window")),
                new("Ctrl+Q (×2)", LocalizedStrings.Get("shortcuts_doubleQuit", "Hide to Tray (Press Twice to Quit)")),
                new("Ctrl+Alt+Shift+H", LocalizedStrings.Get("shortcuts_winKeyboardshortcutsdialogRevealHideSecretChannels", "Reveal / Hide Secret channels")),
            ]);

        return focus.ToLowerInvariant() switch
        {
            "videowall" => [wall, cinema, web],
            _ => [cinema, wall, web],
        };
    }

    private static ElementTheme ResolveDialogTheme(XamlRoot xamlRoot, string focus)
    {
        if (focus.Equals("cinema", StringComparison.OrdinalIgnoreCase)
            || focus.Equals("videowall", StringComparison.OrdinalIgnoreCase))
        {
            return ElementTheme.Dark;
        }
        if (WindowHelper.MainWindow is { } win)
        {
            return MainWindow.ResolveEffectiveIsDark(win.ActiveTheme) ? ElementTheme.Dark : ElementTheme.Light;
        }
        if (xamlRoot.Content is FrameworkElement fe && fe.ActualTheme != ElementTheme.Default)
        {
            return fe.ActualTheme;
        }
        return ElementTheme.Dark;
    }

    private static Brush ResolveThemeBrush(string key, ElementTheme theme, string fallbackTokenKey)
    {
        string dictKey = theme == ElementTheme.Dark ? "Dark" : "Light";
        if (Application.Current.Resources.ThemeDictionaries.TryGetValue(dictKey, out var obj)
            && obj is ResourceDictionary rd
            && rd.TryGetValue(key, out var bObj)
            && bObj is Brush b)
        {
            return b;
        }
        foreach (var merged in Application.Current.Resources.MergedDictionaries)
        {
            if (merged.ThemeDictionaries.TryGetValue(dictKey, out var mObj)
                && mObj is ResourceDictionary mrd
                && mrd.TryGetValue(key, out var mbObj)
                && mbObj is Brush mb)
            {
                return mb;
            }
        }
        return SpinaResources.Brush(fallbackTokenKey, theme);
    }

    public static async Task ShowAsync(XamlRoot xamlRoot, string focus = "all")
    {
        ElementTheme theme = ResolveDialogTheme(xamlRoot, focus);
        bool dark = theme == ElementTheme.Dark;

        var accentBrush = ResolveThemeBrush("AccentTextFillColorPrimaryBrush", theme, "ScenaBrushPrimary");
        var cardBg = ResolveThemeBrush("SubtleFillColorSecondaryBrush", theme, "ScenaBrushSurface");
        var cardBorder = ResolveThemeBrush("CardStrokeColorDefaultBrush", theme, "ScenaBrushCinemaRim");
        var keyCapBg = ResolveThemeBrush("CardBackgroundFillColorDefaultBrush", theme, "ScenaBrushChrome");
        var keyCapBorder = ResolveThemeBrush("ControlStrokeColorDefaultBrush", theme, "ScenaBrushCinemaRim");
        var textPrimary = ResolveThemeBrush("TextFillColorPrimaryBrush", theme, "ScenaBrushOnBackground");

        var rootStack = new StackPanel
        {
            Spacing = SpinaResources.Double("ScenaSpaceCardGap", 14),
            MinWidth = SpinaResources.Double("ScenaSpaceShortcutsDialogMinWidth", 500),
            RequestedTheme = theme,
        };

        foreach (var category in BuildCatalog(focus))
        {
            var section = new StackPanel { Spacing = SpinaResources.Double("ScenaSpaceRowPadV", 6) };
            section.Children.Add(new TextBlock
            {
                Text = category.Title,
                Style = SpinaResources.Style("BodyStrongTextBlockStyle"),
                Foreground = accentBrush,
            });

            var card = new Border
            {
                CornerRadius = SpinaResources.CornerRadius("ScenaCornerDialogCard"),
                Background = cardBg,
                BorderBrush = cardBorder,
                BorderThickness = SpinaResources.Thickness("ScenaThicknessStrokeThin"),
                Padding = SpinaResources.Thickness("ScenaThicknessPadDialogCard"),
            };
            var rows = new StackPanel { Spacing = SpinaResources.Double("ScenaSpaceRowPadV", 6) };
            foreach (var entry in category.Items)
            {
                var row = new Grid { ColumnSpacing = SpinaResources.Double("ScenaSpaceMd", 12) };
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                var desc = new TextBlock
                {
                    Text = entry.Description,
                    Style = SpinaResources.Style("CaptionTextBlockStyle"),
                    Foreground = textPrimary,
                    VerticalAlignment = VerticalAlignment.Center,
                };
                var keyCap = new Border
                {
                    CornerRadius = SpinaResources.CornerRadius("ScenaCornerKeyCap"),
                    Background = keyCapBg,
                    BorderBrush = keyCapBorder,
                    BorderThickness = SpinaResources.Thickness("ScenaThicknessStrokeThin"),
                    Padding = SpinaResources.Thickness("ScenaThicknessPadKeyCap"),
                    Child = new TextBlock
                    {
                        Text = entry.Keys,
                        FontFamily = new FontFamily("Consolas"),
                        Style = SpinaResources.Style("CaptionTextBlockStyle"),
                        Foreground = textPrimary,
                        VerticalAlignment = VerticalAlignment.Center,
                    },
                };
                Grid.SetColumn(desc, 0);
                Grid.SetColumn(keyCap, 1);
                row.Children.Add(desc);
                row.Children.Add(keyCap);
                rows.Children.Add(row);
            }
            card.Child = rows;
            section.Children.Add(card);
            rootStack.Children.Add(section);
        }

        var dialog = new ContentDialog
        {
            Title = LocalizedStrings.Get("shortcuts_title", "Keyboard Shortcuts"),
            RequestedTheme = theme,
            Background = dark ? ResolveThemeBrush("ScenaBrushCinemaHud", theme, "ScenaBrushCinemaHud") : null,
            Content = new ScrollViewer
            {
                MaxHeight = SpinaResources.Double("ScenaSpaceShortcutsDialogMaxHeight", 460),
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                RequestedTheme = theme,
                Content = rootStack,
            },
            CloseButtonText = LocalizedStrings.Get("panel_close", "Close"),
            DefaultButton = ContentDialogButton.Close,
            XamlRoot = xamlRoot,
        };
        if (dark)
        {
            dialog.Foreground = textPrimary;
            dialog.BorderBrush = cardBorder;
        }
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(dialog, "KeyboardShortcutsDialog");
        await dialog.ShowAsync();
    }
}

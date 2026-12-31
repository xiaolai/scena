using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;

namespace Scena.Windows.Views;

internal static class WindowHelper
{
    public static MainWindow? MainWindow { get; set; }
}

internal static class SpinaResources
{
    public static double Double(string key, double fallback = 0) =>
        Application.Current.Resources.TryGetValue(key, out object? res) && res is double d ? d : fallback;

    public static Thickness Thickness(string key) =>
        Application.Current.Resources.TryGetValue(key, out object? res) && res is Thickness t ? t : default;

    public static CornerRadius CornerRadius(string key) =>
        Application.Current.Resources.TryGetValue(key, out object? res) && res is CornerRadius r ? r : default;

    public static Style? Style(string key) =>
        Application.Current.Resources.TryGetValue(key, out object? res) && res is Style s ? s : null;

    public static Brush Brush(string key, ElementTheme theme = ElementTheme.Default)
    {
        if (theme is ElementTheme.Dark or ElementTheme.Light)
        {
            string dictKey = theme == ElementTheme.Dark ? "Dark" : "Light";
            if (Application.Current.Resources.ThemeDictionaries.TryGetValue(dictKey, out object? tdObj)
                && tdObj is ResourceDictionary td
                && td.TryGetValue(key, out object? tbObj)
                && tbObj is Brush tb)
            {
                return tb;
            }
            foreach (var merged in Application.Current.Resources.MergedDictionaries)
            {
                if (merged.ThemeDictionaries.TryGetValue(dictKey, out object? mObj)
                    && mObj is ResourceDictionary mrd
                    && mrd.TryGetValue(key, out object? mbObj)
                    && mbObj is Brush mb)
                {
                    return mb;
                }
            }
        }
        return Application.Current.Resources.TryGetValue(key, out object? res) && res is Brush b
            ? b
            : new SolidColorBrush(Colors.Transparent);
    }

    public static global::Windows.UI.Color Color(string key, ElementTheme theme = ElementTheme.Default)
    {
        if (theme is ElementTheme.Dark or ElementTheme.Light)
        {
            string dictKey = theme == ElementTheme.Dark ? "Dark" : "Light";
            if (Application.Current.Resources.ThemeDictionaries.TryGetValue(dictKey, out object? tdObj)
                && tdObj is ResourceDictionary td
                && td.TryGetValue(key, out object? tcObj)
                && tcObj is global::Windows.UI.Color tc)
            {
                return tc;
            }
            foreach (var merged in Application.Current.Resources.MergedDictionaries)
            {
                if (merged.ThemeDictionaries.TryGetValue(dictKey, out object? mObj)
                    && mObj is ResourceDictionary mrd
                    && mrd.TryGetValue(key, out object? mcObj)
                    && mcObj is global::Windows.UI.Color mc)
                {
                    return mc;
                }
            }
        }
        return Application.Current.Resources.TryGetValue(key, out object? res) && res is global::Windows.UI.Color c
            ? c
            : Colors.Transparent;
    }

    public static string ColorHex(string key, ElementTheme theme)
    {
        var c = Color(key, theme);
        return $"#{c.R:X2}{c.G:X2}{c.B:X2}";
    }
}

public static class ImageSourceHelper
{
    public static ImageSource? FromUrlOrPath(string? value) => CreateBitmap(value, decodePixelWidth: 0);

    /// <summary>
    /// Hardware-accelerated blurred atmospheric backdrop via low-res bilinear upscaling (zero Win2D dependency).
    /// </summary>
    public static ImageSource? FromUrlOrPathBlurred(string? value) => CreateBitmap(value, decodePixelWidth: 28);

    private static ImageSource? CreateBitmap(string? value, int decodePixelWidth)
    {
        if (string.IsNullOrWhiteSpace(value))
        {
            return null;
        }
        try
        {
            Uri? uri = null;
            if (Uri.TryCreate(value, UriKind.Absolute, out var parsed) && parsed.Scheme is "https" or "http" or "file" or "ms-appx")
            {
                uri = parsed;
            }
            else if (Path.IsPathRooted(value) && File.Exists(value))
            {
                uri = new Uri(value);
            }
            if (uri is null)
            {
                return null;
            }
            var bmp = new BitmapImage(uri);
            if (decodePixelWidth > 0)
            {
                bmp.DecodePixelType = DecodePixelType.Logical;
                bmp.DecodePixelWidth = decodePixelWidth;
            }
            return bmp;
        }
        catch
        {
            // Leave placeholder glyph visible on invalid artwork URI.
        }
        return null;
    }
}

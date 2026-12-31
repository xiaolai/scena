using System.Globalization;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Text;
using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Markup;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Shapes;
using Scena.Windows.Services;
using Windows.Foundation;
using Windows.Storage.Streams;
using Windows.UI;
using WinPath = Microsoft.UI.Xaml.Shapes.Path;

namespace Scena.Windows.Views;

/// <summary>
/// Theme-aware vector icon control rendering Scena's monochrome channel brand SVGs
/// natively via WinUI 3 Shapes (supporting strokes, fills, ellipses, rects, polygons, and rotate transforms).
/// Automatically inherits and tracks Foreground tint across Dark, Light, and High Contrast themes.
/// </summary>
public sealed class ChannelIconView : ContentControl
{
    public static readonly DependencyProperty SlugProperty = DependencyProperty.Register(
        nameof(Slug),
        typeof(string),
        typeof(ChannelIconView),
        new PropertyMetadata(string.Empty, OnIconPropertyChanged));

    public static readonly DependencyProperty IconSizeProperty = DependencyProperty.Register(
        nameof(IconSize),
        typeof(double),
        typeof(ChannelIconView),
        new PropertyMetadata(16.0, OnIconPropertyChanged));

    public static readonly DependencyProperty FallbackGlyphProperty = DependencyProperty.Register(
        nameof(FallbackGlyph),
        typeof(string),
        typeof(ChannelIconView),
        new PropertyMetadata("\uE7F4", OnIconPropertyChanged));

    public string Slug
    {
        get => (string)GetValue(SlugProperty);
        set => SetValue(SlugProperty, value);
    }

    public double IconSize
    {
        get => (double)GetValue(IconSizeProperty);
        set => SetValue(IconSizeProperty, value);
    }

    public string FallbackGlyph
    {
        get => (string)GetValue(FallbackGlyphProperty);
        set => SetValue(FallbackGlyphProperty, value);
    }

    public ChannelIconView()
    {
        IsTabStop = false;
        HorizontalContentAlignment = HorizontalAlignment.Center;
        VerticalContentAlignment = VerticalAlignment.Center;
        RegisterPropertyChangedCallback(ForegroundProperty, (_, _) => Rebuild());
        ActualThemeChanged += (_, _) => Rebuild();
        Loaded += (_, _) => Rebuild();
    }

    private static void OnIconPropertyChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
    {
        if (d is ChannelIconView view)
        {
            view.Rebuild();
        }
    }

    private void Rebuild()
    {
        double size = double.IsFinite(IconSize) && IconSize > 0 ? IconSize : 16.0;
        Width = size;
        Height = size;

        Brush? brush = Foreground;
        if (brush is null)
        {
            brush = ChannelIconFactory.ResolveThemeForegroundBrush(ActualTheme);
        }

        string? slug = Slug;
        if (!string.IsNullOrWhiteSpace(slug))
        {
            var svgDoc = ChannelIconService.GetParsedIcon(slug);
            if (svgDoc is not null)
            {
                Content = ChannelIconFactory.BuildVectorVisual(svgDoc, brush, size);
                return;
            }
        }

        string glyph = string.IsNullOrEmpty(FallbackGlyph)
            ? ChannelIconService.FallbackGlyphForSlug(slug)
            : FallbackGlyph;
        Content = new FontIcon
        {
            Glyph = glyph,
            FontSize = Math.Max(10, Math.Round(size * 0.85)),
            Foreground = brush,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
        };
    }
}

public static class ChannelIconFactory
{
    public static Brush ResolveThemeForegroundBrush(ElementTheme theme)
    {
        bool isDark = theme switch
        {
            ElementTheme.Light => false,
            ElementTheme.Dark => true,
            _ => MainWindow.ResolveEffectiveIsDark(App.Services?.Preferences.Current.Theme),
        };

        try
        {
            if (new global::Windows.UI.ViewManagement.AccessibilitySettings().HighContrast)
            {
                var ui = new global::Windows.UI.ViewManagement.UISettings();
                return new SolidColorBrush(ui.GetColorValue(global::Windows.UI.ViewManagement.UIColorType.Foreground));
            }
        }
        catch
        {
            // Ignore HC lookup failures.
        }

        if (Application.Current.Resources.TryGetValue("TextFillColorPrimaryBrush", out object? res) && res is Brush resBrush)
        {
            return resBrush;
        }
        return SpinaResources.Brush("ScenaBrushOnBackground", isDark ? ElementTheme.Dark : ElementTheme.Light);
    }

    public static string ResolveTintHex(bool isDarkTheme)
    {
        try
        {
            if (new global::Windows.UI.ViewManagement.AccessibilitySettings().HighContrast)
            {
                var ui = new global::Windows.UI.ViewManagement.UISettings();
                var c = ui.GetColorValue(global::Windows.UI.ViewManagement.UIColorType.Foreground);
                return $"#{c.R:X2}{c.G:X2}{c.B:X2}";
            }
        }
        catch
        {
            // Fallback to theme token hex.
        }
        return SpinaResources.ColorHex("ScenaColorOnBackground", isDarkTheme ? ElementTheme.Dark : ElementTheme.Light);
    }

    /// <summary>
    /// Creates a theme-tinted <see cref="IconElement"/> for <see cref="NavigationViewItem.Icon"/>
    /// backed by native Direct2D <see cref="SvgImageSource"/> (with <c>FontIcon</c> fallback).
    /// </summary>
    public static IconElement CreateNavIcon(string slug, bool isDarkTheme, string fallbackGlyph = "\uE7F4")
    {
        string? rawXml = ChannelIconService.LoadSvgXml(slug);
        if (string.IsNullOrWhiteSpace(rawXml))
        {
            return new FontIcon { Glyph = fallbackGlyph };
        }

        string hex = ResolveTintHex(isDarkTheme);
        string tinted = ChannelIconService.TintSvgXml(rawXml, hex);
        var svgSource = new SvgImageSource
        {
            RasterizePixelWidth = 64,
            RasterizePixelHeight = 64,
        };
        _ = LoadSvgIntoSourceAsync(svgSource, tinted);

        return new ImageIcon
        {
            Source = svgSource,
            Width = 18,
            Height = 18,
        };
    }

    public static void UpdateNavIcon(NavigationViewItem item, string slug, bool isDarkTheme, string fallbackGlyph = "\uE7F4")
    {
        item.Icon = CreateNavIcon(slug, isDarkTheme, fallbackGlyph);
    }

    private static async Task LoadSvgIntoSourceAsync(SvgImageSource source, string svgXml)
    {
        try
        {
            byte[] utf8 = Encoding.UTF8.GetBytes(svgXml);
            using var stream = new InMemoryRandomAccessStream();
            await stream.WriteAsync(utf8.AsBuffer());
            stream.Seek(0);
            await source.SetSourceAsync(stream);
        }
        catch
        {
            // Leave transparent without throwing during navigation teardown.
        }
    }

    public static UIElement BuildVectorVisual(ChannelSvgDocument doc, Brush brush, double size)
    {
        var canvas = new Canvas
        {
            Width = doc.ViewBoxWidth,
            Height = doc.ViewBoxHeight,
        };

        foreach (var shape in doc.Shapes)
        {
            Shape? el = shape.Kind switch
            {
                ChannelSvgShapeKind.Path => CreatePathElement(shape),
                ChannelSvgShapeKind.Circle or ChannelSvgShapeKind.Ellipse => CreateEllipseElement(shape),
                ChannelSvgShapeKind.Rect => CreateRectElement(shape),
                ChannelSvgShapeKind.Polygon => CreatePolygonElement(shape),
                _ => null,
            };
            if (el is null)
            {
                continue;
            }

            if (shape.UsesFill)
            {
                el.Fill = brush;
            }
            if (shape.UsesStroke)
            {
                el.Stroke = brush;
                el.StrokeThickness = shape.StrokeWidth;
                el.StrokeStartLineCap = MapLineCap(shape.StrokeLineCap);
                el.StrokeEndLineCap = MapLineCap(shape.StrokeLineCap);
                el.StrokeDashCap = MapLineCap(shape.StrokeLineCap);
                el.StrokeLineJoin = MapLineJoin(shape.StrokeLineJoin);
            }
            if (shape.Rotate is { } rot)
            {
                double localCx = rot.CenterX - shape.X;
                double localCy = rot.CenterY - shape.Y;
                el.RenderTransform = new RotateTransform
                {
                    Angle = rot.Angle,
                    CenterX = shape.Kind is ChannelSvgShapeKind.Path or ChannelSvgShapeKind.Polygon ? rot.CenterX : localCx,
                    CenterY = shape.Kind is ChannelSvgShapeKind.Path or ChannelSvgShapeKind.Polygon ? rot.CenterY : localCy,
                };
            }

            canvas.Children.Add(el);
        }

        return new Viewbox
        {
            Width = size,
            Height = size,
            Stretch = Stretch.Uniform,
            Child = canvas,
        };
    }

    private static WinPath? CreatePathElement(ChannelSvgShape shape)
    {
        if (string.IsNullOrWhiteSpace(shape.PathData))
        {
            return null;
        }
        try
        {
            string prefix = shape.FillEvenOdd ? "F0 " : "F1 ";
            string escaped = System.Security.SecurityElement.Escape(prefix + shape.PathData) ?? string.Empty;
            string xaml = $"<Path xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\" Data=\"{escaped}\" />";
            return XamlReader.Load(xaml) as WinPath;
        }
        catch
        {
            return null;
        }
    }

    private static Ellipse CreateEllipseElement(ChannelSvgShape shape)
    {
        var el = new Ellipse
        {
            Width = shape.Width,
            Height = shape.Height,
        };
        Canvas.SetLeft(el, shape.X);
        Canvas.SetTop(el, shape.Y);
        return el;
    }

    private static Rectangle CreateRectElement(ChannelSvgShape shape)
    {
        var el = new Rectangle
        {
            Width = shape.Width,
            Height = shape.Height,
            RadiusX = shape.Rx,
            RadiusY = shape.Ry > 0 ? shape.Ry : shape.Rx,
        };
        Canvas.SetLeft(el, shape.X);
        Canvas.SetTop(el, shape.Y);
        return el;
    }

    private static Polygon? CreatePolygonElement(ChannelSvgShape shape)
    {
        if (string.IsNullOrWhiteSpace(shape.Points))
        {
            return null;
        }
        var pts = new PointCollection();
        var tokens = shape.Points.Split([' ', ',', '\t', '\r', '\n'], StringSplitOptions.RemoveEmptyEntries);
        for (int i = 0; i + 1 < tokens.Length; i += 2)
        {
            if (double.TryParse(tokens[i], NumberStyles.Float, CultureInfo.InvariantCulture, out double px)
                && double.TryParse(tokens[i + 1], NumberStyles.Float, CultureInfo.InvariantCulture, out double py))
            {
                pts.Add(new Point(px, py));
            }
        }
        if (pts.Count == 0)
        {
            return null;
        }
        return new Polygon
        {
            Points = pts,
            FillRule = shape.FillEvenOdd ? FillRule.EvenOdd : FillRule.Nonzero,
        };
    }

    private static PenLineCap MapLineCap(string cap) => cap switch
    {
        "round" => PenLineCap.Round,
        "square" => PenLineCap.Square,
        _ => PenLineCap.Flat,
    };

    private static PenLineJoin MapLineJoin(string join) => join switch
    {
        "round" => PenLineJoin.Round,
        "bevel" => PenLineJoin.Bevel,
        _ => PenLineJoin.Miter,
    };
}

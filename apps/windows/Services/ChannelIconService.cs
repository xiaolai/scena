using System.Collections.Concurrent;
using System.Globalization;
using System.Text.RegularExpressions;
using System.Xml.Linq;

namespace Scena.Windows.Services;

public enum ChannelSvgShapeKind
{
    Path,
    Circle,
    Ellipse,
    Rect,
    Polygon,
}

public sealed record SvgRotateTransform(double Angle, double CenterX, double CenterY);

public sealed record ChannelSvgShape(
    ChannelSvgShapeKind Kind,
    string? PathData = null,
    string? Points = null,
    double X = 0,
    double Y = 0,
    double Width = 0,
    double Height = 0,
    double Rx = 0,
    double Ry = 0,
    bool UsesFill = false,
    bool FillEvenOdd = false,
    bool UsesStroke = false,
    double StrokeWidth = 1.75,
    string StrokeLineCap = "butt",
    string StrokeLineJoin = "miter",
    SvgRotateTransform? Rotate = null);

public sealed record ChannelSvgDocument(
    double ViewBoxWidth,
    double ViewBoxHeight,
    IReadOnlyList<ChannelSvgShape> Shapes);

/// <summary>
/// Pure WinUI-free monochrome SVG resolver, parser, memory cache, and theme-color tinter
/// for all 32 Scena channel brand symbols (bundled in Assets/ChannelSymbols with plugin icon.svg fallback).
/// </summary>
public static class ChannelIconService
{
    private const int MaxSvgBytes = 64 * 1024;

    private static readonly ConcurrentDictionary<string, string?> PathCache = new(StringComparer.OrdinalIgnoreCase);
    private static readonly ConcurrentDictionary<string, string?> RawXmlCache = new(StringComparer.OrdinalIgnoreCase);
    private static readonly ConcurrentDictionary<string, ChannelSvgDocument?> ParsedCache = new(StringComparer.OrdinalIgnoreCase);

    private static readonly Regex RotateRegex = new(
        @"rotate\(\s*([-+]?\d*\.?\d+)(?:[\s,]+([-+]?\d*\.?\d+)[\s,]+([-+]?\d*\.?\d+))?\s*\)",
        RegexOptions.Compiled | RegexOptions.CultureInvariant);

    private static readonly Regex CurrentColorRegex = new(
        @"\bcurrentColor\b",
        RegexOptions.Compiled | RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

    private static readonly Regex SafeHexColorRegex = new(
        @"^#[0-9A-Fa-f]{6}$",
        RegexOptions.Compiled | RegexOptions.CultureInvariant);

    public static void ClearCaches()
    {
        PathCache.Clear();
        RawXmlCache.Clear();
        ParsedCache.Clear();
    }

    public static string NormalizeSlug(string? slugOrPluginId)
    {
        if (string.IsNullOrWhiteSpace(slugOrPluginId))
        {
            return string.Empty;
        }
        string raw = slugOrPluginId.Trim().ToLowerInvariant();
        if (raw.StartsWith("com.scenaplayer.plugin.", StringComparison.Ordinal))
        {
            raw = raw["com.scenaplayer.plugin.".Length..];
        }
        else if (raw.Contains('.'))
        {
            raw = raw[(raw.LastIndexOf('.') + 1)..];
        }
        return raw switch
        {
            "prime-video" or "prime_video" => "primevideo",
            "apple-tv" or "apple_tv" => "appletv",
            "disney-plus" or "disney_plus" => "disneyplus",
            "paramount-plus" or "paramount_plus" => "paramountplus",
            "qqmusic" => "qq-music",
            "neteasemusic" => "netease-music",
            "youtubemusic" => "youtube-music",
            "applemusic" => "apple-music",
            "applepodcasts" => "apple-podcasts",
            "tencentvideo" => "tencent-video",
            _ => raw,
        };
    }

    public static bool IsSafeSlug(string slug) =>
        !string.IsNullOrEmpty(slug)
        && slug.All(c => char.IsAsciiLetterOrDigit(c) || c == '-' || c == '_');

    public static string? ResolveSvgPath(string? slugOrPluginId, string? baseDirectory = null)
    {
        string slug = NormalizeSlug(slugOrPluginId);
        if (!IsSafeSlug(slug))
        {
            return null;
        }

        if (baseDirectory is null)
        {
            return PathCache.GetOrAdd(slug, static s => FindSvgPath(s, AppContext.BaseDirectory));
        }
        return FindSvgPath(slug, baseDirectory);
    }

    private static string? FindSvgPath(string slug, string startDir)
    {
        var roots = new List<string> { startDir };
        string cwd = Directory.GetCurrentDirectory();
        if (!string.Equals(cwd, startDir, StringComparison.OrdinalIgnoreCase))
        {
            roots.Add(cwd);
        }

        foreach (string start in roots)
        {
            DirectoryInfo? current = new(start);
            for (int depth = 0; depth < 9 && current is not null; depth++)
            {
                string[] candidates =
                [
                    Path.Combine(current.FullName, "Assets", "ChannelSymbols", $"{slug}.svg"),
                    Path.Combine(current.FullName, "plugins", "streaming", "channels", slug, "icon.svg"),
                    Path.Combine(current.FullName, "apps", "windows", "Assets", "ChannelSymbols", $"{slug}.svg"),
                ];
                foreach (string candidate in candidates)
                {
                    if (File.Exists(candidate))
                    {
                        return candidate;
                    }
                }
                current = current.Parent;
            }
        }
        return null;
    }

    public static string? LoadSvgXml(string? slugOrPluginId, string? baseDirectory = null)
    {
        string slug = NormalizeSlug(slugOrPluginId);
        if (!IsSafeSlug(slug))
        {
            return null;
        }

        if (baseDirectory is null)
        {
            return RawXmlCache.GetOrAdd(slug, static s => ReadSvgFile(FindSvgPath(s, AppContext.BaseDirectory)));
        }
        return ReadSvgFile(FindSvgPath(slug, baseDirectory));
    }

    private static string? ReadSvgFile(string? path)
    {
        if (string.IsNullOrEmpty(path) || !File.Exists(path))
        {
            return null;
        }
        try
        {
            var info = new FileInfo(path);
            if (info.Length is <= 0 or > MaxSvgBytes)
            {
                return null;
            }
            return File.ReadAllText(path);
        }
        catch
        {
            return null;
        }
    }

    public static ChannelSvgDocument? GetParsedIcon(string? slugOrPluginId, string? baseDirectory = null)
    {
        string slug = NormalizeSlug(slugOrPluginId);
        if (!IsSafeSlug(slug))
        {
            return null;
        }

        if (baseDirectory is null)
        {
            return ParsedCache.GetOrAdd(slug, static s =>
            {
                string? xml = LoadSvgXml(s);
                return xml is null ? null : ParseSvg(xml);
            });
        }
        string? explicitXml = LoadSvgXml(slug, baseDirectory);
        return explicitXml is null ? null : ParseSvg(explicitXml);
    }

    private static readonly string DefaultFallbackTintColor = $"#{byte.MaxValue:X2}{byte.MaxValue:X2}{byte.MaxValue:X2}";

    public static string TintSvgXml(string svgXml, string hexColor)
    {
        string safeHex = SafeHexColorRegex.IsMatch(hexColor) ? hexColor : DefaultFallbackTintColor;
        return CurrentColorRegex.Replace(svgXml, safeHex);
    }

    public static ChannelSvgDocument? ParseSvg(string? svgXml)
    {
        if (string.IsNullOrWhiteSpace(svgXml) || svgXml.Length > MaxSvgBytes)
        {
            return null;
        }

        try
        {
            var doc = XDocument.Parse(svgXml, LoadOptions.None);
            var root = doc.Root;
            if (root is null || !string.Equals(root.Name.LocalName, "svg", StringComparison.OrdinalIgnoreCase))
            {
                return null;
            }

            double vbW = 24;
            double vbH = 24;
            string? viewBox = root.Attribute("viewBox")?.Value;
            if (!string.IsNullOrWhiteSpace(viewBox))
            {
                var parts = viewBox.Split([' ', ','], StringSplitOptions.RemoveEmptyEntries);
                if (parts.Length == 4
                    && TryParseDouble(parts[2], out double w) && w > 0
                    && TryParseDouble(parts[3], out double h) && h > 0)
                {
                    vbW = w;
                    vbH = h;
                }
            }

            string? rootFill = root.Attribute("fill")?.Value?.Trim();
            string? rootStroke = root.Attribute("stroke")?.Value?.Trim();
            double rootStrokeWidth = ParseDoubleAttr(root, "stroke-width", 1.75);
            string rootLineCap = root.Attribute("stroke-linecap")?.Value?.Trim().ToLowerInvariant() ?? "butt";
            string rootLineJoin = root.Attribute("stroke-linejoin")?.Value?.Trim().ToLowerInvariant() ?? "miter";

            var shapes = new List<ChannelSvgShape>();
            foreach (var el in root.Descendants())
            {
                string tag = el.Name.LocalName.ToLowerInvariant();
                if (tag is not ("path" or "circle" or "ellipse" or "rect" or "polygon"))
                {
                    continue;
                }

                string? fillAttr = el.Attribute("fill")?.Value?.Trim() ?? rootFill;
                string? strokeAttr = el.Attribute("stroke")?.Value?.Trim() ?? rootStroke;
                bool usesStroke = IsPaintEnabled(strokeAttr);
                bool usesFill = fillAttr is null ? !usesStroke : IsPaintEnabled(fillAttr);

                double strokeWidth = ParseDoubleAttr(el, "stroke-width", rootStrokeWidth);
                string lineCap = el.Attribute("stroke-linecap")?.Value?.Trim().ToLowerInvariant() ?? rootLineCap;
                string lineJoin = el.Attribute("stroke-linejoin")?.Value?.Trim().ToLowerInvariant() ?? rootLineJoin;
                string? fillRule = el.Attribute("fill-rule")?.Value?.Trim().ToLowerInvariant();
                bool evenOdd = string.Equals(fillRule, "evenodd", StringComparison.Ordinal);
                var rotate = ParseRotateTransform(el.Attribute("transform")?.Value);

                switch (tag)
                {
                    case "path":
                        string? d = el.Attribute("d")?.Value;
                        if (!string.IsNullOrWhiteSpace(d))
                        {
                            shapes.Add(new ChannelSvgShape(
                                ChannelSvgShapeKind.Path,
                                PathData: d.Trim(),
                                UsesFill: usesFill,
                                FillEvenOdd: evenOdd,
                                UsesStroke: usesStroke,
                                StrokeWidth: strokeWidth,
                                StrokeLineCap: lineCap,
                                StrokeLineJoin: lineJoin,
                                Rotate: rotate));
                        }
                        break;

                    case "circle":
                        double cx = ParseDoubleAttr(el, "cx", 0);
                        double cy = ParseDoubleAttr(el, "cy", 0);
                        double r = ParseDoubleAttr(el, "r", 0);
                        if (r > 0)
                        {
                            shapes.Add(new ChannelSvgShape(
                                ChannelSvgShapeKind.Circle,
                                X: cx - r,
                                Y: cy - r,
                                Width: r * 2,
                                Height: r * 2,
                                UsesFill: usesFill,
                                UsesStroke: usesStroke,
                                StrokeWidth: strokeWidth,
                                StrokeLineCap: lineCap,
                                StrokeLineJoin: lineJoin,
                                Rotate: rotate));
                        }
                        break;

                    case "ellipse":
                        double ecx = ParseDoubleAttr(el, "cx", 0);
                        double ecy = ParseDoubleAttr(el, "cy", 0);
                        double erx = ParseDoubleAttr(el, "rx", 0);
                        double ery = ParseDoubleAttr(el, "ry", 0);
                        if (erx > 0 && ery > 0)
                        {
                            shapes.Add(new ChannelSvgShape(
                                ChannelSvgShapeKind.Ellipse,
                                X: ecx - erx,
                                Y: ecy - ery,
                                Width: erx * 2,
                                Height: ery * 2,
                                UsesFill: usesFill,
                                UsesStroke: usesStroke,
                                StrokeWidth: strokeWidth,
                                StrokeLineCap: lineCap,
                                StrokeLineJoin: lineJoin,
                                Rotate: rotate));
                        }
                        break;

                    case "rect":
                        double rx = ParseDoubleAttr(el, "x", 0);
                        double ry = ParseDoubleAttr(el, "y", 0);
                        double rw = ParseDoubleAttr(el, "width", 0);
                        double rh = ParseDoubleAttr(el, "height", 0);
                        double cornerX = ParseDoubleAttr(el, "rx", 0);
                        double cornerY = ParseDoubleAttr(el, "ry", cornerX);
                        if (rw > 0 && rh > 0)
                        {
                            shapes.Add(new ChannelSvgShape(
                                ChannelSvgShapeKind.Rect,
                                X: rx,
                                Y: ry,
                                Width: rw,
                                Height: rh,
                                Rx: cornerX,
                                Ry: cornerY,
                                UsesFill: usesFill,
                                UsesStroke: usesStroke,
                                StrokeWidth: strokeWidth,
                                StrokeLineCap: lineCap,
                                StrokeLineJoin: lineJoin,
                                Rotate: rotate));
                        }
                        break;

                    case "polygon":
                        string? points = el.Attribute("points")?.Value?.Trim();
                        if (!string.IsNullOrWhiteSpace(points))
                        {
                            shapes.Add(new ChannelSvgShape(
                                ChannelSvgShapeKind.Polygon,
                                Points: points,
                                UsesFill: usesFill,
                                FillEvenOdd: evenOdd,
                                UsesStroke: usesStroke,
                                StrokeWidth: strokeWidth,
                                StrokeLineCap: lineCap,
                                StrokeLineJoin: lineJoin,
                                Rotate: rotate));
                        }
                        break;
                }
            }

            return shapes.Count == 0 ? null : new ChannelSvgDocument(vbW, vbH, shapes);
        }
        catch
        {
            return null;
        }
    }

    public static string FallbackGlyphForSlug(string? slugOrPluginId, string defaultGlyph = "\uE7F4")
    {
        string slug = NormalizeSlug(slugOrPluginId);
        return slug switch
        {
            "netflix" or "imdb" or "primevideo" or "appletv" => "\uE8B2",
            "weread" or "kindle" => "\uE736",
            "podcasts" or "apple-podcasts" or "ximalaya" => "\uE720",
            "spotify" or "apple-music" or "netease-music" or "qq-music" or "youtube-music" or "soundcloud" or "audible" => "\uE8D6",
            _ => defaultGlyph,
        };
    }

    private static bool IsPaintEnabled(string? value) =>
        !string.IsNullOrWhiteSpace(value)
        && !string.Equals(value, "none", StringComparison.OrdinalIgnoreCase)
        && !string.Equals(value, "transparent", StringComparison.OrdinalIgnoreCase);

    private static double ParseDoubleAttr(XElement el, string attrName, double fallback)
    {
        string? raw = el.Attribute(attrName)?.Value;
        return TryParseDouble(raw, out double parsed) && double.IsFinite(parsed) ? parsed : fallback;
    }

    private static bool TryParseDouble(string? raw, out double value) =>
        double.TryParse(raw?.Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out value);

    private static SvgRotateTransform? ParseRotateTransform(string? transform)
    {
        if (string.IsNullOrWhiteSpace(transform))
        {
            return null;
        }
        var match = RotateRegex.Match(transform);
        if (!match.Success || !TryParseDouble(match.Groups[1].Value, out double angle))
        {
            return null;
        }
        double cx = match.Groups[2].Success && TryParseDouble(match.Groups[2].Value, out double px) ? px : 0;
        double cy = match.Groups[3].Success && TryParseDouble(match.Groups[3].Value, out double py) ? py : 0;
        return new SvgRotateTransform(angle, cx, cy);
    }
}

using Scena.Windows.Models;

namespace Scena.Windows.Services;

public static class SubtitleOverlayHelper
{
    private const int LookbackWindow = 16;

    private static readonly string[] SupportedExtensions = [".srt", ".vtt", ".ass", ".ssa"];

    public static string? DetectFormat(string filePath)
    {
        string ext = Path.GetExtension(filePath).TrimStart('.').ToLowerInvariant();
        return ext is "srt" or "vtt" or "ass" or "ssa" ? ext : null;
    }

    /// <summary>
    /// Binary-searches sorted subtitle cues (matching Rust core's lookback window for stacked cues).
    /// </summary>
    public static string? ActiveCueText(IReadOnlyList<SubtitleCue>? cues, double timeSeconds)
    {
        if (cues is null || cues.Count == 0 || !double.IsFinite(timeSeconds) || timeSeconds < 0)
        {
            return null;
        }

        int low = 0;
        int high = cues.Count - 1;
        int candidate = -1;
        while (low <= high)
        {
            int mid = low + ((high - low) / 2);
            if (cues[mid].StartTime <= timeSeconds)
            {
                candidate = mid;
                low = mid + 1;
            }
            else
            {
                high = mid - 1;
            }
        }

        if (candidate < 0)
        {
            return null;
        }

        int floor = Math.Max(0, candidate - LookbackWindow);
        List<string> active = [];
        for (int i = floor; i <= candidate; i++)
        {
            var cue = cues[i];
            if (cue.StartTime <= timeSeconds
                && timeSeconds < cue.EndTime
                && !string.IsNullOrWhiteSpace(cue.Text)
                && !active.Contains(cue.Text, StringComparer.Ordinal))
            {
                active.Add(cue.Text);
            }
        }

        return active.Count == 0 ? null : string.Join("\n", active);
    }

    /// <summary>
    /// Discovers sidecar subtitle files adjacent to <paramref name="mediaPath"/> matching its stem.
    /// </summary>
    public static IReadOnlyList<string> DiscoverSidecarSubtitles(string mediaPath)
    {
        if (string.IsNullOrWhiteSpace(mediaPath))
        {
            return [];
        }

        string? dir = Path.GetDirectoryName(mediaPath);
        string stem = Path.GetFileNameWithoutExtension(mediaPath);
        if (string.IsNullOrEmpty(dir) || string.IsNullOrEmpty(stem) || !Directory.Exists(dir))
        {
            return [];
        }

        List<string> matches = [];
        try
        {
            foreach (string file in Directory.EnumerateFiles(dir))
            {
                string ext = Path.GetExtension(file).ToLowerInvariant();
                if (!SupportedExtensions.Contains(ext, StringComparer.Ordinal))
                {
                    continue;
                }
                string name = Path.GetFileNameWithoutExtension(file);
                if (string.Equals(name, stem, StringComparison.OrdinalIgnoreCase)
                    || name.StartsWith(stem + ".", StringComparison.OrdinalIgnoreCase)
                    || name.StartsWith(stem + "_", StringComparison.OrdinalIgnoreCase))
                {
                    matches.Add(Path.GetFullPath(file));
                }
            }
        }
        catch
        {
            return [];
        }

        return matches
            .OrderBy(p => Path.GetFileName(p).Length)
            .ThenBy(p => p, StringComparer.OrdinalIgnoreCase)
            .ToList();
    }

    public static string FormatTimestamp(double seconds)
    {
        if (!double.IsFinite(seconds) || seconds < 0)
        {
            return "00:00";
        }
        var ts = TimeSpan.FromSeconds(seconds);
        return ts.TotalHours >= 1
            ? $"{(int)ts.TotalHours:00}:{ts.Minutes:00}:{ts.Seconds:00}"
            : $"{ts.Minutes:00}:{ts.Seconds:00}";
    }

    public static string InferLabel(string filePath)
    {
        string ext = Path.GetExtension(filePath).TrimStart('.').ToUpperInvariant();
        string name = Path.GetFileNameWithoutExtension(filePath);
        int dot = name.LastIndexOf('.');
        if (dot > 0 && dot + 1 < name.Length)
        {
            string suffix = name[(dot + 1)..].ToUpperInvariant();
            if (suffix.Length is >= 2 and <= 6)
            {
                return string.IsNullOrEmpty(ext) ? suffix : $"{suffix} · {ext}";
            }
        }
        return string.IsNullOrEmpty(ext) ? Path.GetFileName(filePath) : ext;
    }

    public static SubtitleStyleSpec ResolveStyleSpec(AppPreferences prefs)
    {
        double fontSize = double.IsFinite(prefs.SubtitleFontSize)
            ? Math.Clamp(prefs.SubtitleFontSize, 14, 72)
            : 22;
        double secondarySize = Math.Max(12, Math.Round(fontSize * 0.78));
        string fontFamily = string.IsNullOrWhiteSpace(prefs.SubtitleFontFamily) || string.Equals(prefs.SubtitleFontFamily, "system", StringComparison.OrdinalIgnoreCase)
            ? "Segoe UI Variable Text"
            : prefs.SubtitleFontFamily.Trim();
        string weight = (prefs.SubtitleFontWeight?.Trim().ToLowerInvariant()) switch
        {
            "regular" or "normal" => "regular",
            "medium" => "medium",
            "bold" => "bold",
            _ => "semibold",
        };
        string colorHex = ResolveTextColorHex(prefs.SubtitleTextColor);
        string backdrop = (prefs.SubtitleBackdropStyle?.Trim().ToLowerInvariant()) switch
        {
            "cinemashadow" or "shadow" => "cinemaShadow",
            "highcontrastbox" or "highcontrast" or "box" => "highContrastBox",
            _ => "translucentPill",
        };
        string verticalPos = (prefs.SubtitleVerticalPosition?.Trim().ToLowerInvariant()) switch
        {
            "top" => "top",
            "lower" => "lower",
            _ => "bottom",
        };
        double marginPercent = double.IsFinite(prefs.SubtitleVerticalMarginPercent)
            ? Math.Clamp(prefs.SubtitleVerticalMarginPercent, 0, 30)
            : 6.0;
        return new SubtitleStyleSpec(
            fontFamily,
            fontSize,
            secondarySize,
            weight,
            colorHex,
            backdrop,
            verticalPos,
            marginPercent,
            prefs.SecondarySubtitleTopAnchored);
    }

    /// <summary>
    /// Centralized user-configurable subtitle text color defaults (distinct from UI chrome theme tokens).
    /// </summary>
    public static class TextColorPalette
    {
        public const string White = "#F8FAFC";
        public const string Yellow = "#FFE066";
        public const string Cyan = "#7DE2F5";
        public const string Green = "#8BE28B";
        public const string WarmWhite = "#FFF5E1";
    }

    public static string ResolveTextColorHex(string? raw)
    {
        string token = raw?.Trim().ToLowerInvariant() ?? string.Empty;
        return token switch
        {
            "yellow" or "gold" => TextColorPalette.Yellow,
            "cyan" => TextColorPalette.Cyan,
            "green" => TextColorPalette.Green,
            "warmwhite" or "ivory" => TextColorPalette.WarmWhite,
            _ when token.StartsWith('#') && (token.Length == 7 || token.Length == 9) => token.ToUpperInvariant(),
            _ => TextColorPalette.White,
        };
    }

    public static bool ComputeHasSleepTimer(bool sleepAtEndOfItem, string? sleepTimerLabel) =>
        sleepAtEndOfItem
        || (!string.IsNullOrWhiteSpace(sleepTimerLabel)
            && !string.Equals(sleepTimerLabel.Trim(), "Off", StringComparison.OrdinalIgnoreCase)
            && !string.Equals(sleepTimerLabel.Trim(), "关闭", StringComparison.OrdinalIgnoreCase));

    public static bool ComputeHasAbLoop(double? a, double? b) => a.HasValue || b.HasValue;

    public static string FormatAbLoopBadge(double? a, double? b) => (a, b) switch
    {
        (null, null) => "A–B",
        ({ } av, null) => $"A {FormatTimestamp(av)}",
        ({ } av, { } bv) => $"{FormatTimestamp(av)}–{FormatTimestamp(bv)}",
        (null, { } bv) => $"–{FormatTimestamp(bv)}",
    };

    /// <summary>
    /// Resolves non-overlapping slot placement for primary &amp; secondary subtitles across all 4
    /// combinations of <c>VerticalPosition</c> and <c>SecondarySubtitleTopAnchored</c>.
    /// When both land at the top, they share a single unified top StackPanel separated by <see cref="SubtitleSlotLayout.DualGapPx"/>.
    /// </summary>
    public static SubtitleSlotLayout ResolveOverlayLayout(SubtitleStyleSpec spec, double surfaceHeight)
    {
        double safeHeight = double.IsFinite(surfaceHeight) && surfaceHeight > 0 ? surfaceHeight : 560;
        double marginPx = Math.Round(safeHeight * (spec.VerticalMarginPercent / 100.0));
        bool primaryAtTop = string.Equals(spec.VerticalPosition, "top", StringComparison.OrdinalIgnoreCase);
        bool primaryLower = string.Equals(spec.VerticalPosition, "lower", StringComparison.OrdinalIgnoreCase);
        double topMarginPx = Math.Max(78, marginPx + 64);
        double bottomMarginPx = primaryLower ? Math.Max(8, marginPx * 0.4) : Math.Max(16, marginPx);

        string primarySlot = primaryAtTop ? "top-stack-primary" : "bottom-stack-primary";
        string secondarySlot = (primaryAtTop, spec.SecondaryTopAnchored) switch
        {
            (true, true) => "top-stack-secondary-above",
            (true, false) => "top-stack-secondary-below",
            (false, true) => "top-stack-secondary-above",
            (false, false) => "bottom-stack-secondary-below",
        };
        bool usesUnifiedTopStack = primaryAtTop;
        return new SubtitleSlotLayout(
            PrimaryAtTop: primaryAtTop,
            UsesUnifiedTopStack: usesUnifiedTopStack,
            PrimarySlot: primarySlot,
            SecondarySlot: secondarySlot,
            TopMarginPx: topMarginPx,
            BottomMarginPx: bottomMarginPx,
            DualGapPx: 6.0);
    }
}

public sealed record SubtitleSlotLayout(
    bool PrimaryAtTop,
    bool UsesUnifiedTopStack,
    string PrimarySlot,
    string SecondarySlot,
    double TopMarginPx,
    double BottomMarginPx,
    double DualGapPx);

public sealed record SubtitleStyleSpec(
    string FontFamily,
    double FontSize,
    double SecondaryFontSize,
    string FontWeight,
    string TextColorHex,
    string BackdropStyle,
    string VerticalPosition,
    double VerticalMarginPercent,
    bool SecondaryTopAnchored);

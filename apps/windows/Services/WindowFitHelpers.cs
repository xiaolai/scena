using System.Globalization;
using System.Text.Json;

namespace Scena.Windows.Services;

public readonly record struct CropRectPx(int X, int Y, int Width, int Height);

/// <summary>
/// Filters noisy FFmpeg cropdetect samples so libmpv video-crop only updates after
/// consecutive agreeing frames covering at least 40% of the active frame area.
/// </summary>
public sealed class CropDetectStabilityFilter
{
    public const int RequiredConsecutiveFrames = 5;
    public const int TolerancePx = 2;
    public const double MinActiveAreaFraction = 0.40;
    public const string FilterLabel = "scena_cropdetect";
    public const string FilterSpec = $"@{FilterLabel}:lavfi=[cropdetect=limit=24:round=2:reset=0]";

    private CropRectPx? _pending;
    private int _consecutiveCount;
    private CropRectPx? _applied;

    public int ConsecutiveCount => _consecutiveCount;
    public CropRectPx? AppliedCrop => _applied;

    public void Reset()
    {
        _pending = null;
        _consecutiveCount = 0;
        _applied = null;
    }

    public bool Feed(CropRectPx candidate, int frameWidth, int frameHeight, out CropRectPx stableCrop)
    {
        stableCrop = default;
        if (!IsValidCrop(candidate, frameWidth, frameHeight))
        {
            _pending = null;
            _consecutiveCount = 0;
            return false;
        }

        if (_pending is { } pending && WithinTolerance(pending, candidate, TolerancePx))
        {
            _consecutiveCount++;
        }
        else
        {
            _pending = candidate;
            _consecutiveCount = 1;
        }

        if (_consecutiveCount < RequiredConsecutiveFrames)
        {
            return false;
        }

        if (_applied is { } applied && WithinTolerance(applied, candidate, TolerancePx))
        {
            return false;
        }

        _applied = candidate;
        stableCrop = candidate;
        return true;
    }

    public static bool IsValidCrop(CropRectPx candidate, int frameWidth, int frameHeight)
    {
        if (frameWidth <= 0 || frameHeight <= 0)
        {
            return false;
        }
        if (candidate.X < 0 || candidate.Y < 0 || candidate.Width <= 0 || candidate.Height <= 0)
        {
            return false;
        }
        if (candidate.X + candidate.Width > frameWidth + 1
            || candidate.Y + candidate.Height > frameHeight + 1)
        {
            return false;
        }
        double cropArea = (double)candidate.Width * candidate.Height;
        double frameArea = (double)frameWidth * frameHeight;
        return cropArea >= MinActiveAreaFraction * frameArea;
    }

    public static bool WithinTolerance(CropRectPx a, CropRectPx b, int tolerancePx) =>
        Math.Abs(a.X - b.X) <= tolerancePx
        && Math.Abs(a.Y - b.Y) <= tolerancePx
        && Math.Abs(a.Width - b.Width) <= tolerancePx
        && Math.Abs(a.Height - b.Height) <= tolerancePx;

    public static bool IsFullFrame(CropRectPx crop, int frameWidth, int frameHeight, int tolerancePx = TolerancePx) =>
        crop.X <= tolerancePx
        && crop.Y <= tolerancePx
        && Math.Abs(crop.Width - frameWidth) <= tolerancePx
        && Math.Abs(crop.Height - frameHeight) <= tolerancePx;

    public static string FormatMpvVideoCrop(CropRectPx crop, int frameWidth, int frameHeight)
    {
        if (IsFullFrame(crop, frameWidth, frameHeight))
        {
            return string.Empty;
        }
        return string.Format(
            CultureInfo.InvariantCulture,
            "{0}x{1}+{2}+{3}",
            crop.Width,
            crop.Height,
            crop.X,
            crop.Y);
    }

    public static bool TryParseCropDetectMetadata(string? json, out CropRectPx crop)
    {
        crop = default;
        if (string.IsNullOrWhiteSpace(json))
        {
            return false;
        }
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                return false;
            }
            if (!TryReadInt(root, "lavfi.cropdetect.x", out int x)
                || !TryReadInt(root, "lavfi.cropdetect.y", out int y)
                || !TryReadInt(root, "lavfi.cropdetect.w", out int w)
                || !TryReadInt(root, "lavfi.cropdetect.h", out int h))
            {
                return false;
            }
            if (w <= 0 || h <= 0 || x < 0 || y < 0)
            {
                return false;
            }
            crop = new CropRectPx(x, y, w, h);
            return true;
        }
        catch (JsonException)
        {
            return false;
        }
    }

    private static bool TryReadInt(JsonElement obj, string key, out int value)
    {
        value = 0;
        if (!obj.TryGetProperty(key, out var prop))
        {
            return false;
        }
        if (prop.ValueKind == JsonValueKind.Number && prop.TryGetInt32(out value))
        {
            return true;
        }
        if (prop.ValueKind == JsonValueKind.String
            && int.TryParse(prop.GetString(), NumberStyles.Integer, CultureInfo.InvariantCulture, out value))
        {
            return true;
        }
        return false;
    }
}

public static class WindowFitGeometryHelper
{
    public const int WmszLeft = 1;
    public const int WmszRight = 2;
    public const int WmszTop = 3;
    public const int WmszTopLeft = 4;
    public const int WmszTopRight = 5;
    public const int WmszBottom = 6;
    public const int WmszBottomLeft = 7;
    public const int WmszBottomRight = 8;

    public static WindowFitSize ComputeOsBorderInsets(
        int windowWidthPx,
        int windowHeightPx,
        int clientWidthPx,
        int clientHeightPx)
    {
        return new WindowFitSize(
            Math.Max(0.0, windowWidthPx - clientWidthPx),
            Math.Max(0.0, windowHeightPx - clientHeightPx));
    }

    public static WindowFitDraggedEdge MapWin32SizingEdge(int wmszEdge) => wmszEdge switch
    {
        WmszLeft => WindowFitDraggedEdge.Left,
        WmszRight => WindowFitDraggedEdge.Right,
        WmszTop => WindowFitDraggedEdge.Top,
        WmszTopLeft => WindowFitDraggedEdge.TopLeft,
        WmszTopRight => WindowFitDraggedEdge.TopRight,
        WmszBottom => WindowFitDraggedEdge.Bottom,
        WmszBottomLeft => WindowFitDraggedEdge.BottomLeft,
        WmszBottomRight => WindowFitDraggedEdge.BottomRight,
        _ => WindowFitDraggedEdge.Auto,
    };

    public static WindowFitRect ClampRectToWorkArea(WindowFitRect rect, WindowFitRect workArea)
    {
        double w = Math.Min(Math.Max(1.0, rect.Width), Math.Max(1.0, workArea.Width));
        double h = Math.Min(Math.Max(1.0, rect.Height), Math.Max(1.0, workArea.Height));
        double maxX = workArea.X + (workArea.Width - w);
        double maxY = workArea.Y + (workArea.Height - h);
        double x = Math.Clamp(rect.X, workArea.X, Math.Max(workArea.X, maxX));
        double y = Math.Clamp(rect.Y, workArea.Y, Math.Max(workArea.Y, maxY));
        return new WindowFitRect(x, y, w, h);
    }

    public static WindowFitRect AdjustWidthForChromeToggle(
        WindowFitRect currentRect,
        double deltaChromeWidthPx,
        double minWindowWidthPx,
        WindowFitRect workArea)
    {
        double targetWidth = Math.Clamp(
            currentRect.Width + deltaChromeWidthPx,
            Math.Max(1.0, minWindowWidthPx),
            Math.Max(1.0, workArea.Width));
        return ClampRectToWorkArea(
            new WindowFitRect(currentRect.X, currentRect.Y, targetWidth, currentRect.Height),
            workArea);
    }

    public static bool RectsApproximatelyEqual(WindowFitRect a, WindowFitRect b, double tolerancePx = 2.0) =>
        Math.Abs(a.X - b.X) <= tolerancePx
        && Math.Abs(a.Y - b.Y) <= tolerancePx
        && Math.Abs(a.Width - b.Width) <= tolerancePx
        && Math.Abs(a.Height - b.Height) <= tolerancePx;

    public static bool LooksAeroSnapped(
        WindowFitRect windowRect,
        WindowFitRect normalRect,
        WindowFitRect workArea,
        double tolerancePx = 24.0)
    {
        if (windowRect.Width <= 0 || windowRect.Height <= 0 || workArea.Width <= 0 || workArea.Height <= 0)
        {
            return false;
        }
        bool differsFromNormal = !RectsApproximatelyEqual(windowRect, normalRect, tolerancePx);
        bool spansWorkAreaHeight = Math.Abs(windowRect.Height - workArea.Height) <= tolerancePx;
        bool halfOrQuarterWidth = windowRect.Width <= workArea.Width * 0.78;
        bool dockedEdge = Math.Abs(windowRect.X - workArea.X) <= tolerancePx
            || Math.Abs((windowRect.X + windowRect.Width) - (workArea.X + workArea.Width)) <= tolerancePx;
        return differsFromNormal && spansWorkAreaHeight && halfOrQuarterWidth && dockedEdge;
    }

    public static CinemaHudTier ResolveCinemaHudTier(
        double stageWidth,
        double compactBreakpoint = 560.0,
        double wideBreakpoint = 1040.0)
    {
        if (!double.IsFinite(stageWidth) || stageWidth <= 0)
        {
            return CinemaHudTier.Wide;
        }
        if (stageWidth < compactBreakpoint)
        {
            return CinemaHudTier.Compact;
        }
        if (stageWidth < wideBreakpoint)
        {
            return CinemaHudTier.Medium;
        }
        return CinemaHudTier.Wide;
    }
}

public enum CinemaHudTier
{
    Compact,
    Medium,
    Wide,
}

/// <summary>
/// Separates persisted browse window geometry from ephemeral programmatic video-fit geometry
/// so auto-fitting a video never overwrites the user's preferred browse window size/position.
/// </summary>
public sealed class WindowGeometryTracker
{
    public WindowFitRect? BrowseRect { get; private set; }
    public WindowFitRect? VideoFittedRect { get; private set; }
    public bool IsVideoFitActive { get; private set; }

    public void RecordUserBrowseRect(WindowFitRect rect)
    {
        if (rect.Width < 1 || rect.Height < 1)
        {
            return;
        }
        if (IsVideoFitActive)
        {
            // Keep browseRect untouched while a programmatic video fit is active.
            return;
        }
        BrowseRect = rect;
    }

    public void EnterVideoFit(WindowFitRect currentRectBeforeFit, WindowFitRect fittedRect)
    {
        if (!IsVideoFitActive && currentRectBeforeFit.Width >= 1 && currentRectBeforeFit.Height >= 1)
        {
            BrowseRect = currentRectBeforeFit;
        }
        IsVideoFitActive = true;
        VideoFittedRect = fittedRect;
    }

    public void UpdateVideoFittedRect(WindowFitRect fittedRect)
    {
        if (IsVideoFitActive && fittedRect.Width >= 1 && fittedRect.Height >= 1)
        {
            VideoFittedRect = fittedRect;
        }
    }

    public WindowFitRect GetPersistableRect(WindowFitRect currentRect) =>
        IsVideoFitActive && BrowseRect is { } browse ? browse : currentRect;

    public bool TryConsumeRestoreRect(out WindowFitRect browseRect)
    {
        if (IsVideoFitActive && BrowseRect is { } saved)
        {
            IsVideoFitActive = false;
            VideoFittedRect = null;
            browseRect = saved;
            return true;
        }
        IsVideoFitActive = false;
        VideoFittedRect = null;
        browseRect = new WindowFitRect(0, 0, 0, 0);
        return false;
    }

    public void ClearVideoFitWithoutRestore()
    {
        IsVideoFitActive = false;
        VideoFittedRect = null;
    }

    /// Returns true only when the window is hidden or minimized and needs SW_RESTORE before foregrounding.
    /// Avoids calling SW_RESTORE on already-visible Aero-snapped or maximized windows (which unsnaps them).
    public static bool ShouldRestoreWindowBeforeForeground(bool isVisible, bool isIconic) =>
        !isVisible || isIconic;
}

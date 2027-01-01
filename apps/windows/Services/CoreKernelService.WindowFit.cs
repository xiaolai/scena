using System.Text.Json.Serialization;

namespace Scena.Windows.Services;

public static class WindowAspectFitModes
{
    public const string Off = "off";
    public const string OnVideoStart = "onVideoStart";
    public const string FitAndLock = "fitAndLock";

    public static string Normalize(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return Spina.Generated.SpinaDefaults.WindowAspectFitMode;
        }
        string trimmed = raw.Trim();
        if (string.Equals(trimmed, Off, StringComparison.OrdinalIgnoreCase))
        {
            return Off;
        }
        if (string.Equals(trimmed, FitAndLock, StringComparison.OrdinalIgnoreCase))
        {
            return FitAndLock;
        }
        if (string.Equals(trimmed, OnVideoStart, StringComparison.OrdinalIgnoreCase))
        {
            return OnVideoStart;
        }
        return Spina.Generated.SpinaDefaults.WindowAspectFitMode;
    }
}

public enum WindowFitSizingPolicy
{
    PreserveArea,
    Scale1x,
    Scale2x,
    MaxFit,
}

public enum WindowFitDraggedEdge
{
    Left,
    Right,
    Top,
    Bottom,
    TopLeft,
    TopRight,
    BottomLeft,
    BottomRight,
    Auto,
}

public static class WindowFitWireExtensions
{
    public static string ToWireString(this WindowFitSizingPolicy policy) => policy switch
    {
        WindowFitSizingPolicy.Scale1x => "scale_1x",
        WindowFitSizingPolicy.Scale2x => "scale_2x",
        WindowFitSizingPolicy.MaxFit => "max_fit",
        _ => "preserve_area",
    };

    public static string ToWireString(this WindowFitDraggedEdge edge) => edge switch
    {
        WindowFitDraggedEdge.Left => "left",
        WindowFitDraggedEdge.Right => "right",
        WindowFitDraggedEdge.Top => "top",
        WindowFitDraggedEdge.Bottom => "bottom",
        WindowFitDraggedEdge.TopLeft => "topLeft",
        WindowFitDraggedEdge.TopRight => "topRight",
        WindowFitDraggedEdge.BottomLeft => "bottomLeft",
        WindowFitDraggedEdge.BottomRight => "bottomRight",
        _ => "auto",
    };
}

public sealed record WindowFitRect(
    [property: JsonPropertyName("x")] double X,
    [property: JsonPropertyName("y")] double Y,
    [property: JsonPropertyName("width")] double Width,
    [property: JsonPropertyName("height")] double Height);

public sealed record WindowFitSize(
    [property: JsonPropertyName("width")] double Width,
    [property: JsonPropertyName("height")] double Height);

public sealed record WindowFitInsets(
    [property: JsonPropertyName("left")] double Left,
    [property: JsonPropertyName("right")] double Right,
    [property: JsonPropertyName("top")] double Top,
    [property: JsonPropertyName("bottom")] double Bottom);

public sealed record FitVideoAspectRequest(
    [property: JsonPropertyName("videoDw")] double VideoDw,
    [property: JsonPropertyName("videoDh")] double VideoDh,
    [property: JsonPropertyName("rotationDeg")] int RotationDeg,
    [property: JsonPropertyName("aspectOverride")] string? AspectOverride,
    [property: JsonPropertyName("cropRect")] WindowFitRect? CropRect,
    [property: JsonPropertyName("currentWindowRect")] WindowFitRect CurrentWindowRect,
    [property: JsonPropertyName("chromeInsets")] WindowFitInsets ChromeInsets,
    [property: JsonPropertyName("osBorderInsets")] WindowFitSize OsBorderInsets,
    [property: JsonPropertyName("workAreaRect")] WindowFitRect WorkAreaRect,
    [property: JsonPropertyName("minStageSize")] WindowFitSize MinStageSize,
    [property: JsonPropertyName("maxStageSize")] WindowFitSize? MaxStageSize = null,
    [property: JsonPropertyName("maxFillFraction")] double MaxFillFraction = 0.88,
    [property: JsonPropertyName("sizingPolicy")] string SizingPolicy = "preserve_area",
    [property: JsonPropertyName("preferredStageArea")] double? PreferredStageArea = null,
    [property: JsonPropertyName("lastFittedRatio")] double? LastFittedRatio = null,
    [property: JsonPropertyName("epsilon")] double Epsilon = 0.01,
    [property: JsonPropertyName("force")] bool Force = false);

public sealed record FitVideoAspectResponse(
    [property: JsonPropertyName("shouldResize")] bool ShouldResize,
    [property: JsonPropertyName("reason")] string Reason,
    [property: JsonPropertyName("effectiveRatio")] double EffectiveRatio,
    [property: JsonPropertyName("targetStageSize")] WindowFitSize TargetStageSize,
    [property: JsonPropertyName("targetWindowRect")] WindowFitRect TargetWindowRect,
    [property: JsonPropertyName("clampedByMinBounds")] bool ClampedByMinBounds,
    [property: JsonPropertyName("clampedByScreen")] bool ClampedByScreen);

public sealed record ConstrainResizeRequest(
    [property: JsonPropertyName("proposedWindowRect")] WindowFitRect ProposedWindowRect,
    [property: JsonPropertyName("draggedEdge")] string DraggedEdge,
    [property: JsonPropertyName("effectiveRatio")] double EffectiveRatio,
    [property: JsonPropertyName("chromeInsets")] WindowFitInsets ChromeInsets,
    [property: JsonPropertyName("osBorderInsets")] WindowFitSize OsBorderInsets,
    [property: JsonPropertyName("workAreaRect")] WindowFitRect WorkAreaRect,
    [property: JsonPropertyName("minStageSize")] WindowFitSize MinStageSize,
    [property: JsonPropertyName("maxStageSize")] WindowFitSize? MaxStageSize = null,
    [property: JsonPropertyName("anchorWindowRect")] WindowFitRect? AnchorWindowRect = null);

public sealed record ConstrainResizeResponse(
    [property: JsonPropertyName("constrainedWindowRect")] WindowFitRect ConstrainedWindowRect,
    [property: JsonPropertyName("stageSize")] WindowFitSize StageSize,
    [property: JsonPropertyName("clampedByMinBounds")] bool ClampedByMinBounds,
    [property: JsonPropertyName("clampedByScreen")] bool ClampedByScreen);

public sealed partial class CoreKernelService
{
    public FitVideoAspectResponse FitVideoAspect(FitVideoAspectRequest request) =>
        Dispatch<FitVideoAspectResponse>("window.fit_video_aspect", request);

    public ConstrainResizeResponse ConstrainResize(ConstrainResizeRequest request) =>
        Dispatch<ConstrainResizeResponse>("window.constrain_resize", request);
}

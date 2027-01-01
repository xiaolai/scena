using Scena.Windows.Models;
using Scena.Windows.Services;
using Xunit;

namespace Scena.Windows.Tests;

public sealed class WindowAspectFitTests : IDisposable
{
    private readonly string _tempDir;

    public WindowAspectFitTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), $"scena-wf-tests-{Guid.NewGuid():N}");
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try
        {
            if (Directory.Exists(_tempDir))
            {
                Directory.Delete(_tempDir, recursive: true);
            }
        }
        catch
        {
            // Ignore temp cleanup races.
        }
    }

    [Fact]
    public void FitVideoAspect_RoundTrip_PreservesAreaAndAccountsForChromeAndBorder()
    {
        using var kernel = new CoreKernelService();
        Assert.True(kernel.IsAvailable, kernel.UnavailableReason ?? "Core DLL unavailable");

        var chrome = new WindowFitInsets(Left: 248, Right: 288, Top: 44, Bottom: 0);
        var border = new WindowFitSize(Width: 16, Height: 9);
        var req = new FitVideoAspectRequest(
            VideoDw: 2560,
            VideoDh: 1080,
            RotationDeg: 0,
            AspectOverride: null,
            CropRect: null,
            CurrentWindowRect: new WindowFitRect(200, 100, 1400, 820),
            ChromeInsets: chrome,
            OsBorderInsets: border,
            WorkAreaRect: new WindowFitRect(0, 0, 2560, 1400),
            MinStageSize: new WindowFitSize(380, 240),
            MaxFillFraction: 0.88,
            SizingPolicy: WindowFitSizingPolicy.PreserveArea.ToWireString(),
            Force: true);

        var resp = kernel.FitVideoAspect(req);

        Assert.True(resp.ShouldResize);
        Assert.Equal("fitted", resp.Reason);
        Assert.InRange(resp.EffectiveRatio, 2.36, 2.38);

        double stageRatio = resp.TargetStageSize.Width / resp.TargetStageSize.Height;
        Assert.InRange(Math.Abs(stageRatio - resp.EffectiveRatio) / resp.EffectiveRatio, 0.0, 0.01);

        double overheadW = chrome.Left + chrome.Right + border.Width;
        double overheadH = chrome.Top + chrome.Bottom + border.Height;
        Assert.Equal(resp.TargetStageSize.Width + overheadW, resp.TargetWindowRect.Width, precision: 0);
        Assert.Equal(resp.TargetStageSize.Height + overheadH, resp.TargetWindowRect.Height, precision: 0);
    }

    [Fact]
    public void FitVideoAspect_Scale1x_Scale2x_FillMode_Epsilon_AndNegativeMonitor()
    {
        using var kernel = new CoreKernelService();
        Assert.True(kernel.IsAvailable, kernel.UnavailableReason ?? "Core DLL unavailable");

        var negWorkArea = new WindowFitRect(-1920, -100, 1920, 1040);
        var baseReq = new FitVideoAspectRequest(
            VideoDw: 640,
            VideoDh: 360,
            RotationDeg: 0,
            AspectOverride: null,
            CropRect: null,
            CurrentWindowRect: new WindowFitRect(-1500, 100, 960, 540),
            ChromeInsets: new WindowFitInsets(0, 0, 44, 0),
            OsBorderInsets: new WindowFitSize(16, 8),
            WorkAreaRect: negWorkArea,
            MinStageSize: new WindowFitSize(380, 240),
            SizingPolicy: WindowFitSizingPolicy.Scale1x.ToWireString(),
            Force: true);

        var r1x = kernel.FitVideoAspect(baseReq);
        Assert.Equal(640, r1x.TargetStageSize.Width, precision: 0);
        Assert.Equal(360, r1x.TargetStageSize.Height, precision: 0);
        Assert.True(r1x.TargetWindowRect.X >= negWorkArea.X - 0.5);
        Assert.True(r1x.TargetWindowRect.X + r1x.TargetWindowRect.Width <= negWorkArea.X + negWorkArea.Width + 0.5);

        var r2x = kernel.FitVideoAspect(baseReq with
        {
            SizingPolicy = WindowFitSizingPolicy.Scale2x.ToWireString(),
        });
        Assert.Equal(1280, r2x.TargetStageSize.Width, precision: 0);
        Assert.Equal(720, r2x.TargetStageSize.Height, precision: 0);

        var rFill = kernel.FitVideoAspect(baseReq with { AspectOverride = "fill", Force = false });
        Assert.False(rFill.ShouldResize);
        Assert.Equal("fill_mode", rFill.Reason);

        var rEps = kernel.FitVideoAspect(baseReq with
        {
            LastFittedRatio = 640.0 / 360.0,
            Epsilon = 0.01,
            Force = false,
        });
        Assert.False(rEps.ShouldResize);
        Assert.Equal("within_epsilon", rEps.Reason);
    }

    [Fact]
    public void ConstrainResize_RoundTrip_MaintainsRatioWithChromeAndClampsMinAndScreen()
    {
        using var kernel = new CoreKernelService();
        Assert.True(kernel.IsAvailable, kernel.UnavailableReason ?? "Core DLL unavailable");

        var chrome = new WindowFitInsets(Left: 248, Right: 288, Top: 44, Bottom: 0);
        var border = new WindowFitSize(Width: 16, Height: 8);
        var ratio = 16.0 / 9.0;
        var workArea = new WindowFitRect(0, 0, 1920, 1040);

        var edgeResp = kernel.ConstrainResize(new ConstrainResizeRequest(
            ProposedWindowRect: new WindowFitRect(100, 100, 1400, 900),
            DraggedEdge: WindowFitDraggedEdge.Right.ToWireString(),
            EffectiveRatio: ratio,
            ChromeInsets: chrome,
            OsBorderInsets: border,
            WorkAreaRect: workArea,
            MinStageSize: new WindowFitSize(380, 240),
            AnchorWindowRect: new WindowFitRect(100, 100, 1200, 600)));

        double actualRatio = edgeResp.StageSize.Width / edgeResp.StageSize.Height;
        Assert.InRange(Math.Abs(actualRatio - ratio) / ratio, 0.0, 0.01);
        Assert.False(edgeResp.ClampedByMinBounds);
        Assert.False(edgeResp.ClampedByScreen);

        var minResp = kernel.ConstrainResize(new ConstrainResizeRequest(
            ProposedWindowRect: new WindowFitRect(100, 100, 120, 100),
            DraggedEdge: WindowFitDraggedEdge.BottomRight.ToWireString(),
            EffectiveRatio: ratio,
            ChromeInsets: new WindowFitInsets(0, 0, 44, 0),
            OsBorderInsets: border,
            WorkAreaRect: workArea,
            MinStageSize: new WindowFitSize(380, 240)));

        Assert.True(minResp.ClampedByMinBounds);
        Assert.True(minResp.StageSize.Width >= 380);
        Assert.True(minResp.StageSize.Height >= 240);
    }

    [Fact]
    public void CropDetectStabilityFilter_Requires5MatchingFramesWithin2pxAndRejectsSmallArea()
    {
        var filter = new CropDetectStabilityFilter();
        const int frameW = 1920;
        const int frameH = 1080;

        Assert.False(filter.Feed(new CropRectPx(0, 138, 1920, 804), frameW, frameH, out _));
        Assert.False(filter.Feed(new CropRectPx(0, 140, 1920, 802), frameW, frameH, out _));
        Assert.False(filter.Feed(new CropRectPx(1, 139, 1918, 804), frameW, frameH, out _));
        Assert.False(filter.Feed(new CropRectPx(0, 138, 1920, 803), frameW, frameH, out _));
        Assert.Equal(4, filter.ConsecutiveCount);

        // 5th frame within 2px tolerance commits crop.
        Assert.True(filter.Feed(new CropRectPx(0, 140, 1919, 802), frameW, frameH, out var stable));
        Assert.Equal("1919x802+0+140", CropDetectStabilityFilter.FormatMpvVideoCrop(stable, frameW, frameH));

        // Duplicate matching frames after commit are suppressed.
        Assert.False(filter.Feed(new CropRectPx(0, 139, 1920, 803), frameW, frameH, out _));

        // Less than 40% active area is rejected and resets the streak.
        Assert.False(filter.Feed(new CropRectPx(400, 300, 600, 400), frameW, frameH, out _));
        Assert.Equal(0, filter.ConsecutiveCount);

        // Jump > 2px starts a new streak and commits full-frame return to clear video-crop.
        for (int i = 0; i < 4; i++)
        {
            Assert.False(filter.Feed(new CropRectPx(0, 0, frameW, frameH), frameW, frameH, out _));
        }
        Assert.True(filter.Feed(new CropRectPx(0, 0, frameW, frameH), frameW, frameH, out var full));
        Assert.Equal(string.Empty, CropDetectStabilityFilter.FormatMpvVideoCrop(full, frameW, frameH));
    }

    [Fact]
    public void CropDetectStabilityFilter_ParsesStringAndNumericMetadata()
    {
        string stringJson = "{\"lavfi.cropdetect.x\":\"0\",\"lavfi.cropdetect.y\":\"138\",\"lavfi.cropdetect.w\":\"1920\",\"lavfi.cropdetect.h\":\"804\"}";
        Assert.True(CropDetectStabilityFilter.TryParseCropDetectMetadata(stringJson, out var c1));
        Assert.Equal(new CropRectPx(0, 138, 1920, 804), c1);

        string intJson = "{\"lavfi.cropdetect.x\":12,\"lavfi.cropdetect.y\":0,\"lavfi.cropdetect.w\":1896,\"lavfi.cropdetect.h\":1080}";
        Assert.True(CropDetectStabilityFilter.TryParseCropDetectMetadata(intJson, out var c2));
        Assert.Equal(new CropRectPx(12, 0, 1896, 1080), c2);

        Assert.False(CropDetectStabilityFilter.TryParseCropDetectMetadata("{\"lavfi.cropdetect.w\":\"0\"}", out _));
    }

    [Fact]
    public void GeometryHelpers_HandleBorderInsets_NegativeMonitorClamp_ChromeToggle_AndAeroSnap()
    {
        var border = WindowFitGeometryHelper.ComputeOsBorderInsets(1296, 768, 1280, 720);
        Assert.Equal(new WindowFitSize(16, 48), border);

        var clampedBorder = WindowFitGeometryHelper.ComputeOsBorderInsets(800, 600, 820, 610);
        Assert.Equal(new WindowFitSize(0, 0), clampedBorder);

        var negMonitor = new WindowFitRect(-1920, -200, 1920, 1080);
        var clamped = WindowFitGeometryHelper.ClampRectToWorkArea(new WindowFitRect(-2100, -300, 800, 600), negMonitor);
        Assert.Equal(-1920, clamped.X);
        Assert.Equal(-200, clamped.Y);

        var expanded = WindowFitGeometryHelper.AdjustWidthForChromeToggle(
            new WindowFitRect(100, 100, 1200, 700),
            deltaChromeWidthPx: 288,
            minWindowWidthPx: 400,
            workArea: new WindowFitRect(0, 0, 1400, 900));
        Assert.Equal(1400, expanded.Width);
        Assert.Equal(0, expanded.X);

        Assert.Equal(WindowFitDraggedEdge.Left, WindowFitGeometryHelper.MapWin32SizingEdge(WindowFitGeometryHelper.WmszLeft));
        Assert.Equal(WindowFitDraggedEdge.BottomRight, WindowFitGeometryHelper.MapWin32SizingEdge(WindowFitGeometryHelper.WmszBottomRight));
        Assert.Equal(WindowFitDraggedEdge.Auto, WindowFitGeometryHelper.MapWin32SizingEdge(99));

        Assert.True(WindowFitGeometryHelper.LooksAeroSnapped(
            windowRect: new WindowFitRect(0, 0, 960, 1040),
            normalRect: new WindowFitRect(200, 120, 1280, 760),
            workArea: new WindowFitRect(0, 0, 1920, 1040)));
        Assert.False(WindowFitGeometryHelper.LooksAeroSnapped(
            windowRect: new WindowFitRect(200, 120, 1280, 760),
            normalRect: new WindowFitRect(200, 120, 1280, 760),
            workArea: new WindowFitRect(0, 0, 1920, 1040)));
    }

    [Fact]
    public void WindowGeometryTracker_SuppressesProgrammaticFitOverwriteAndRestoresBrowseRect()
    {
        var tracker = new WindowGeometryTracker();
        var browse = new WindowFitRect(120, 80, 1240, 760);
        var fitted = new WindowFitRect(80, 140, 1360, 580);
        var draggedVideo = new WindowFitRect(60, 160, 1400, 597);

        tracker.RecordUserBrowseRect(browse);
        tracker.EnterVideoFit(browse, fitted);
        tracker.RecordUserBrowseRect(draggedVideo); // Must NOT overwrite browse rect while fitted.
        tracker.UpdateVideoFittedRect(draggedVideo);

        Assert.Equal(browse, tracker.GetPersistableRect(draggedVideo));
        Assert.True(tracker.TryConsumeRestoreRect(out var restored));
        Assert.Equal(browse, restored);
        Assert.False(tracker.TryConsumeRestoreRect(out _));

        // ClearVideoFitWithoutRestore leaves the tracker ready for normal browse persistence.
        tracker.EnterVideoFit(browse, fitted);
        tracker.ClearVideoFitWithoutRestore();
        Assert.Equal(draggedVideo, tracker.GetPersistableRect(draggedVideo));
    }

    [Fact]
    public void Preferences_WindowFitDefaultsAndNormalizationRoundTrip()
    {
        var prefs = new AppPreferences();
        Assert.Equal("onVideoStart", prefs.WindowAspectFitMode);
        Assert.True(prefs.RestoreWindowOnLeaveVideo);
        Assert.False(prefs.AutoCropBlackBars);

        Assert.Equal("off", WindowAspectFitModes.Normalize("OFF"));
        Assert.Equal("fitAndLock", WindowAspectFitModes.Normalize("fitAndLock"));
        Assert.Equal("onVideoStart", WindowAspectFitModes.Normalize("bogus"));

        var store = new AppPreferencesStore(_tempDir);
        Assert.True(store.Update(p =>
        {
            p.WindowAspectFitMode = WindowAspectFitModes.FitAndLock;
            p.RestoreWindowOnLeaveVideo = false;
            p.AutoCropBlackBars = true;
        }));

        var reloaded = new AppPreferencesStore(_tempDir);
        reloaded.Load();
        Assert.Equal(WindowAspectFitModes.FitAndLock, reloaded.Current.WindowAspectFitMode);
        Assert.False(reloaded.Current.RestoreWindowOnLeaveVideo);
        Assert.True(reloaded.Current.AutoCropBlackBars);
    }

    [Fact]
    public void LocalizedStrings_ContainWindowFitKeys()
    {
        Assert.NotEqual("MISSING", LocalizedStrings.GetForLanguage(false, "settings_windowAspectFit", "MISSING"));
        Assert.NotEqual("MISSING", LocalizedStrings.GetForLanguage(false, "shortcuts_fitWindowToVideo", "MISSING"));
        Assert.NotEqual("MISSING", LocalizedStrings.GetForLanguage(false, "shortcuts_actualVideoSize", "MISSING"));
        Assert.NotEqual("MISSING", LocalizedStrings.GetForLanguage(false, "shortcuts_doubleVideoSize", "MISSING"));
        Assert.NotEqual("MISSING", LocalizedStrings.GetForLanguage(false, "shortcuts_autoCropBlackBars", "MISSING"));
        Assert.NotEqual("MISSING", LocalizedStrings.GetForLanguage(true, "osd_windowFitted", "MISSING"));
    }

    [Fact]
    public void CoreKernel_FitVideoAspect_FillBypassedWhenForced()
    {
        var kernel = CoreKernelService.Shared;
        if (!kernel.IsAvailable) return;

        var baseReq = new FitVideoAspectRequest(
            VideoDw: 1920,
            VideoDh: 1080,
            RotationDeg: 0,
            AspectOverride: "fill",
            CropRect: null,
            CurrentWindowRect: new WindowFitRect(100, 100, 1240, 760),
            ChromeInsets: new WindowFitInsets(0, 0, 0, 0),
            OsBorderInsets: new WindowFitSize(0, 0),
            WorkAreaRect: new WindowFitRect(0, 0, 1920, 1080),
            MinStageSize: new WindowFitSize(380, 240),
            MaxStageSize: null,
            MaxFillFraction: 0.88,
            SizingPolicy: WindowFitSizingPolicy.PreserveArea.ToWireString(),
            PreferredStageArea: null,
            LastFittedRatio: null,
            Epsilon: 0.01,
            Force: false);

        var skipped = kernel.FitVideoAspect(baseReq);
        Assert.False(skipped.ShouldResize);
        Assert.Equal("fill_mode", skipped.Reason);

        var forced = kernel.FitVideoAspect(baseReq with { AspectOverride = null, Force = true });
        Assert.True(forced.EffectiveRatio > 1.7 && forced.EffectiveRatio < 1.8);
    }

    [Fact]
    public void GeometryTracker_RestoresBrowseRectOnAudioSwitch()
    {
        var tracker = new WindowGeometryTracker();
        var browse = new WindowFitRect(80, 60, 1240, 760);
        var portraitFit = new WindowFitRect(400, 40, 500, 889);

        tracker.RecordUserBrowseRect(browse);
        tracker.EnterVideoFit(browse, portraitFit);
        Assert.True(tracker.IsVideoFitActive);
        Assert.True(tracker.TryConsumeRestoreRect(out var restored));
        Assert.Equal(browse, restored);
        Assert.False(tracker.IsVideoFitActive);
    }

    [Fact]
    public void ShouldRestoreWindowBeforeForeground_PreservesVisibleSnappedWindow()
    {
        Assert.False(WindowGeometryTracker.ShouldRestoreWindowBeforeForeground(isVisible: true, isIconic: false));
        Assert.True(WindowGeometryTracker.ShouldRestoreWindowBeforeForeground(isVisible: false, isIconic: false));
        Assert.True(WindowGeometryTracker.ShouldRestoreWindowBeforeForeground(isVisible: true, isIconic: true));
        Assert.True(WindowGeometryTracker.ShouldRestoreWindowBeforeForeground(isVisible: false, isIconic: true));
    }

    [Fact]
    public void ResolveCinemaHudTier_CoversPortraitAeroSnapAndWideBreakpoints()
    {
        Assert.Equal(CinemaHudTier.Compact, WindowFitGeometryHelper.ResolveCinemaHudTier(444));
        Assert.Equal(CinemaHudTier.Compact, WindowFitGeometryHelper.ResolveCinemaHudTier(559.9));
        Assert.Equal(CinemaHudTier.Medium, WindowFitGeometryHelper.ResolveCinemaHudTier(560));
        Assert.Equal(CinemaHudTier.Medium, WindowFitGeometryHelper.ResolveCinemaHudTier(718));
        Assert.Equal(CinemaHudTier.Medium, WindowFitGeometryHelper.ResolveCinemaHudTier(1039.9));
        Assert.Equal(CinemaHudTier.Wide, WindowFitGeometryHelper.ResolveCinemaHudTier(1040));
        Assert.Equal(CinemaHudTier.Wide, WindowFitGeometryHelper.ResolveCinemaHudTier(1280));
        Assert.Equal(CinemaHudTier.Wide, WindowFitGeometryHelper.ResolveCinemaHudTier(0));
        Assert.Equal(CinemaHudTier.Wide, WindowFitGeometryHelper.ResolveCinemaHudTier(double.NaN));
    }
}

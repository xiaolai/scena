using Scena.Windows.Services;
using Xunit;

namespace Scena.Windows.Tests;

[Collection("MpvProcessEnv")]
public sealed class D3D11GpuRendererTests
{
    [Theory]
    [InlineData("1", true)]
    [InlineData("true", true)]
    [InlineData("YES", true)]
    [InlineData("on", true)]
    [InlineData("0", false)]
    [InlineData("false", false)]
    [InlineData("", false)]
    [InlineData("   ", false)]
    public void IsForceSoftwareRenderRequested_ParsesEnvFlagCleanly(string raw, bool expected)
    {
        Assert.Equal(expected, D3D11GpuRenderer.IsForceSoftwareRenderRequested(raw));
    }

    [Fact]
    public void ResolveBackendDecision_HonorsForceSwFallbackAndGpuPriority()
    {
        var forced = D3D11GpuRenderer.ResolveBackendDecision(forceSoftware: true, d3d11Available: true, MpvNative.MpvRenderRendererGpuNext);
        Assert.False(forced.UseGpu);
        Assert.Equal(D3D11GpuRenderer.BackendSwDynamic, forced.BackendId);
        Assert.Contains("SCENA_FORCE_SW_RENDER", forced.FallbackReason);

        var unavailable = D3D11GpuRenderer.ResolveBackendDecision(forceSoftware: false, d3d11Available: false, d3d11Error: "No D3D11 device");
        Assert.False(unavailable.UseGpu);
        Assert.Equal(D3D11GpuRenderer.BackendSwDynamic, unavailable.BackendId);
        Assert.Equal("No D3D11 device", unavailable.FallbackReason);

        var gpuNext = D3D11GpuRenderer.ResolveBackendDecision(forceSoftware: false, d3d11Available: true, MpvNative.MpvRenderRendererGpuNext);
        Assert.True(gpuNext.UseGpu);
        Assert.Equal(D3D11GpuRenderer.BackendD3D11GpuNext, gpuNext.BackendId);
        Assert.Equal("gpu-next", gpuNext.MpvRenderer);
        Assert.Null(gpuNext.FallbackReason);

        var gpuLegacy = D3D11GpuRenderer.ResolveBackendDecision(forceSoftware: false, d3d11Available: true, MpvNative.MpvRenderRendererGpu);
        Assert.True(gpuLegacy.UseGpu);
        Assert.Equal(D3D11GpuRenderer.BackendD3D11Gpu, gpuLegacy.BackendId);
        Assert.Equal("gpu", gpuLegacy.MpvRenderer);
        Assert.Null(gpuLegacy.FallbackReason);
    }

    [Theory]
    [InlineData(0, 0, 1.0, 16, 16)]
    [InlineData(-100, double.NaN, 1.5, 16, 16)]
    [InlineData(1280, 720, 1.0, 1280, 720)]
    [InlineData(1280, 720, 1.5, 1920, 1080)]
    [InlineData(1281, 721, 1.0, 1280, 720)]
    [InlineData(5000, 4000, 2.0, 3840, 3840)]
    [InlineData(1920, 1080, 2.0, 3840, 2160)]
    [InlineData(640, 360, 0.0, 640, 360)]
    public void ClampSwapChainSize_HandlesScalingOddDimsNaNAndBounds(
        double logicalW,
        double logicalH,
        double scale,
        int expectedW,
        int expectedH)
    {
        var (w, h) = D3D11GpuRenderer.ClampSwapChainSize(logicalW, logicalH, scale);
        Assert.Equal(expectedW, w);
        Assert.Equal(expectedH, h);
        Assert.Equal(0, w % 2);
        Assert.Equal(0, h % 2);
    }

    [Fact]
    public void FormatFeatureLevel_FormatsStandardLevels()
    {
        Assert.Equal("11.0", D3D11GpuRenderer.FormatFeatureLevel(0xB000));
        Assert.Equal("11.1", D3D11GpuRenderer.FormatFeatureLevel(0xB100));
        Assert.Equal("12.1", D3D11GpuRenderer.FormatFeatureLevel(0xC100));
        Assert.Equal("unknown", D3D11GpuRenderer.FormatFeatureLevel(0));
    }

    [Fact]
    public void ProbeAndCreateDispose_SucceedsOnWindowsAndIsIdempotent()
    {
        if (!OperatingSystem.IsWindows())
        {
            var nonWin = D3D11GpuRenderer.ProbeCapability();
            Assert.False(nonWin.Available);
            return;
        }

        var probe = D3D11GpuRenderer.ProbeCapability();
        Assert.True(probe.Available, probe.Error ?? "Expected D3D11 capability on Windows.");
        Assert.True(probe.FeatureLevel >= 0xB000, $"Expected FL >= 11.0, got 0x{probe.FeatureLevel:X}");
        Assert.False(string.IsNullOrWhiteSpace(probe.AdapterName));

        var renderer = D3D11GpuRenderer.TryCreate(out string? err);
        Assert.NotNull(renderer);
        Assert.Null(err);
        Assert.NotEqual(IntPtr.Zero, renderer!.DeviceHandle);
        Assert.False(renderer.IsSwapChainAttached);
        Assert.Equal(0, renderer.RenderedFrameCount);

        // Resize/Detach/Render without an attached panel must safely no-op.
        Assert.False(renderer.Resize(1280, 720, 1.0));
        Assert.False(renderer.RenderFrame(_ => 0, out _, out _));
        renderer.DetachSwapChainPanel(IntPtr.Zero);

        // Double Dispose must be idempotent with zero crash.
        renderer.Dispose();
        renderer.Dispose();
        Assert.Equal(IntPtr.Zero, renderer.DeviceHandle);
    }

    [Fact]
    public void ShouldRenderGpuFrame_ForcesPausedRedrawOnlyWhenAttached()
    {
        // Detached: never draw; skip only when mpv signals a pending frame update.
        Assert.False(D3D11GpuRenderer.ShouldRenderGpuFrame(updateFlags: 0, forceRedraw: true, swapChainAttached: false));
        Assert.False(D3D11GpuRenderer.ShouldRenderGpuFrame(updateFlags: MpvNative.MpvRenderUpdateFrame, forceRedraw: false, swapChainAttached: false));
        Assert.False(D3D11GpuRenderer.ShouldSkipUnattachedFrame(updateFlags: 0, swapChainAttached: false));
        Assert.True(D3D11GpuRenderer.ShouldSkipUnattachedFrame(updateFlags: MpvNative.MpvRenderUpdateFrame, swapChainAttached: false));

        // Attached: draw on forced redraw even when paused (updateFlags == 0) or on normal frame update.
        Assert.False(D3D11GpuRenderer.ShouldRenderGpuFrame(updateFlags: 0, forceRedraw: false, swapChainAttached: true));
        Assert.True(D3D11GpuRenderer.ShouldRenderGpuFrame(updateFlags: 0, forceRedraw: true, swapChainAttached: true));
        Assert.True(D3D11GpuRenderer.ShouldRenderGpuFrame(updateFlags: MpvNative.MpvRenderUpdateFrame, forceRedraw: false, swapChainAttached: true));
        Assert.False(D3D11GpuRenderer.ShouldSkipUnattachedFrame(updateFlags: MpvNative.MpvRenderUpdateFrame, swapChainAttached: true));
    }

    [Fact]
    public void ProbeCapability_RepeatedCallsDoNotCrashOrLeakFactory()
    {
        if (!OperatingSystem.IsWindows())
        {
            return;
        }
        for (int i = 0; i < 8; i++)
        {
            var probe = D3D11GpuRenderer.ProbeCapability();
            Assert.True(probe.Available, probe.Error ?? $"Probe iteration {i} failed.");
        }
    }

    [Fact]
    public void HdrOutputColorSpace_AndSwapChainFormatDecision_MatchDxgiConstants()
    {
        Assert.False(D3D11GpuRenderer.IsHdrOutputColorSpace(D3D11GpuRenderer.DxgiColorSpaceRgbFullG22NoneP709));
        Assert.True(D3D11GpuRenderer.IsHdrOutputColorSpace(D3D11GpuRenderer.DxgiColorSpaceRgbFullG2084NoneP2020));
        Assert.False(D3D11GpuRenderer.IsHdrOutputColorSpace(99));

        var hdr = D3D11GpuRenderer.ResolveSwapChainFormat(outputSupportsHdr10: true);
        Assert.True(hdr.IsHdr10);
        Assert.Equal(24u, hdr.Format);
        Assert.Equal(12u, hdr.ColorSpace);
        Assert.Equal("R10G10B10A2_UNORM", hdr.FormatName);

        var sdr = D3D11GpuRenderer.ResolveSwapChainFormat(outputSupportsHdr10: false);
        Assert.False(sdr.IsHdr10);
        Assert.Equal(87u, sdr.Format);
        Assert.Equal(0u, sdr.ColorSpace);
        Assert.Equal("B8G8R8A8_UNORM", sdr.FormatName);

        Assert.Equal("R10G10B10A2_UNORM", D3D11GpuRenderer.FormatSwapChainFormat(24));
        Assert.Equal("B8G8R8A8_UNORM", D3D11GpuRenderer.FormatSwapChainFormat(87));
        Assert.Equal("none", D3D11GpuRenderer.FormatSwapChainFormat(0));
        Assert.Equal(152, D3D11GpuRenderer.DxgiOutputDesc1Size);
    }

    [Fact]
    public void MpvNative_DoctorJson_ReportsD3D11RenderApi()
    {
        using var stdout = new StringWriter();
        using var stderr = new StringWriter();
        string supportDir = Path.Combine(Path.GetTempPath(), $"scena-d3d11-doc-{Guid.NewGuid():N}");
        Directory.CreateDirectory(supportDir);
        try
        {
            _ = CliRunner.Execute(["--doctor", "--json", "--support-dir", supportDir], stdout, stderr);
            string json = stdout.ToString();
            Assert.Contains("\"d3d11RenderApiAvailable\"", json);
            Assert.Contains("\"renderBackend\"", json);
            if (OperatingSystem.IsWindows())
            {
                using var doc = System.Text.Json.JsonDocument.Parse(json);
                var pb = doc.RootElement.GetProperty("playbackBackend");
                Assert.True(pb.GetProperty("d3d11RenderApiAvailable").GetBoolean());
                bool mpvAvailable = pb.GetProperty("mpvAvailable").GetBoolean();
                string? backend = pb.GetProperty("renderBackend").GetString();
                Assert.Equal(mpvAvailable ? "d3d11-available" : "none", backend);
                Assert.Equal(System.Text.Json.JsonValueKind.Null, pb.GetProperty("activeMpvRenderer").ValueKind);
            }
        }
        finally
        {
            try { Directory.Delete(supportDir, recursive: true); } catch { }
        }
    }
}

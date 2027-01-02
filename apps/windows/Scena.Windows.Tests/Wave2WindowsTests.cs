using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using Scena.Windows.Models;
using Scena.Windows.Services;
using Xunit;

namespace Scena.Windows.Tests;

[CollectionDefinition("MpvProcessEnv", DisableParallelization = true)]
public sealed class MpvProcessEnvCollection;

[Collection("MpvProcessEnv")]
public sealed class Wave2WindowsTests : IDisposable
{
    private readonly string _tempDir = Path.Combine(Path.GetTempPath(), $"scena-w2-win-{Guid.NewGuid():N}");

    public Wave2WindowsTests()
    {
        Directory.CreateDirectory(_tempDir);
    }

    [Fact]
    public void RemovePlugin_DoesNotDeleteSiblingDirectoryWithSharedPrefix()
    {
        string supportDir = Path.Combine(_tempDir, "support");
        string pluginsDir = Path.Combine(supportDir, "Plugins");
        string siblingDir = Path.Combine(supportDir, "PluginsBackup");
        string victimDir = Path.Combine(siblingDir, "keep-me");
        Directory.CreateDirectory(pluginsDir);
        Directory.CreateDirectory(victimDir);
        string sentinelFile = Path.Combine(victimDir, "sentinel.txt");
        File.WriteAllText(sentinelFile, "do-not-delete");

        // Manifest inside PluginsBackup/keep-me shares the prefix "Plugins" with Plugins/.
        File.WriteAllText(Path.Combine(victimDir, "tool.sh"), "#!/bin/sh\n");
        File.WriteAllText(Path.Combine(victimDir, "plugin.json"), """
            {"id":"com.example.sibling","name":"Sibling Plugin","version":"1.0.0","kind":"external-stdio","capabilities":["urlResolver"],"executablePath":"tool.sh"}
            """);

        using var host = new ExternalStdioPluginHost(supportDir, pluginsDir);
        // Verify normal containment inside Plugins\ still removes safely.
        string legitDir = Path.Combine(pluginsDir, "legit");
        Directory.CreateDirectory(legitDir);
        File.WriteAllText(Path.Combine(legitDir, "tool.sh"), "#!/bin/sh\n");
        File.WriteAllText(Path.Combine(legitDir, "plugin.json"), """
            {"id":"com.example.legit","name":"Legit Plugin","version":"1.0.0","kind":"external-stdio","capabilities":["urlResolver"],"executablePath":"tool.sh"}
            """);
        host.Reload();
        Assert.Contains(host.DiscoveredPlugins, p => p.Id == "com.example.legit");
        Assert.True(host.RemovePlugin("com.example.legit", out string? err), err);
        Assert.False(Directory.Exists(legitDir));

        // Direct containment assertion catches sibling-dir prefix bugs (Plugins vs PluginsBackup) and self-deletion.
        Assert.False(ExternalStdioPluginHost.IsPathContainedInDirectory(victimDir, pluginsDir));
        Assert.False(ExternalStdioPluginHost.IsPathContainedInDirectory(siblingDir, pluginsDir));
        Assert.False(ExternalStdioPluginHost.IsPathContainedInDirectory(pluginsDir, pluginsDir));
        Assert.True(ExternalStdioPluginHost.IsPathContainedInDirectory(Path.Combine(pluginsDir, "legit"), pluginsDir));

        // Sibling directory with identical prefix MUST remain completely untouched.
        Assert.True(Directory.Exists(victimDir));
        Assert.True(File.Exists(sentinelFile));
    }

    [Fact]
    public void ExternalStdioPluginService_SanitizesChildEnvironment()
    {
        var psi = new ProcessStartInfo { FileName = "cmd.exe" };
        psi.Environment["OPENAI_API_KEY"] = "sk-secret";
        psi.Environment["SCENA_CORE_DLL"] = "C:\\evil.dll";
        psi.Environment["GITHUB_TOKEN"] = "ghp_secret";
        psi.Environment["LD_PRELOAD"] = "/tmp/evil.so";
        psi.Environment["PATH"] = "C:\\Windows\\System32";

        ExternalStdioPluginService.SanitizeChildEnvironment(psi);

        Assert.False(psi.Environment.ContainsKey("OPENAI_API_KEY"));
        Assert.False(psi.Environment.ContainsKey("SCENA_CORE_DLL"));
        Assert.False(psi.Environment.ContainsKey("GITHUB_TOKEN"));
        Assert.False(psi.Environment.ContainsKey("LD_PRELOAD"));
        Assert.True(psi.Environment.ContainsKey("PATH"));
    }

    [Fact]
    public void CoreKernel_UpdateAndBandwidthOps_WorkViaRustCore()
    {
        using var kernel = new CoreKernelService();
        Assert.True(kernel.IsAvailable, kernel.UnavailableReason ?? "Native Rust core DLL required.");

        Assert.Equal(-1, kernel.CompareSemver("0.2.1-linux", "0.2.1"));
        Assert.Equal(1, kernel.CompareSemver("0.3.0", "v0.2.9"));
        Assert.Equal(0, kernel.CompareSemver("0.2.1+build.1", "v0.2.1+build.2"));

        var valid = kernel.ValidateReleaseUrl("https://github.com/xiaolai/scena/releases/tag/v0.3.0");
        Assert.True(valid.Valid);
        Assert.Equal("https://github.com/xiaolai/scena/releases/tag/v0.3.0", valid.NormalizedUrl);

        var invalid = kernel.ValidateReleaseUrl("https://evil.example.com/xiaolai/scena/releases/tag/v0.3.0");
        Assert.False(invalid.Valid);
        Assert.False(string.IsNullOrWhiteSpace(invalid.Reason));

        var est = kernel.EstimateBandwidthBps(
            previousBps: 1_000_000.0,
            elapsedSeconds: 10.0,
            halfLifeSeconds: 10.0,
            sampleBytes: 375_000,
            sampleDurationSeconds: 1.0);
        Assert.InRange(est.SampleBps, 2_999_999, 3_000_001);
        Assert.InRange(est.Alpha, 0.499, 0.501);
        Assert.InRange(est.EstimatedBps, 1_999_999, 2_000_001);

        var rec1 = kernel.RecordBandwidthSample(
            samples: [],
            newSample: new BandwidthSampleInput(1_250_000, 1.0, 100.0),
            maxSamples: 32,
            halfLifeSeconds: 10.0);
        Assert.Equal(1, rec1.SampleCount);
        Assert.InRange(rec1.EwmaBps, 9_999_999, 10_000_001);

        var rec2 = kernel.RecordBandwidthSample(
            samples: rec1.Samples,
            newSample: new BandwidthSampleInput(2_500_000, 1.0, 110.0),
            maxSamples: 32,
            halfLifeSeconds: 10.0);
        Assert.Equal(2, rec2.SampleCount);
        Assert.InRange(rec2.EwmaBps, 14_999_999, 15_000_001);

        // Verify higher-level service wrappers call cleanly with core loaded.
        Assert.Equal(-1, UpdateCheckerService.CompareSemver("0.2.1-linux", "v0.2.1"));
        Assert.Equal(0, UpdateCheckerService.CompareSemver("not-a-version", "v0.2.1"));
        Assert.True(UpdateCheckerService.IsSafeReleaseUrl("https://github.com/xiaolai/scena/releases/latest"));
        Assert.False(UpdateCheckerService.IsSafeReleaseUrl("https://github.com/xiaolai/scena/releases/../evil"));

        string bwFile = Path.Combine(_tempDir, "bw-core.json");
        var bw = new BandwidthMemoryStore(bwFile);
        double t0 = 1_700_000_000.0;
        bw.RecordSample("cdn.test", 10_000_000, t0);
        bw.RecordSample("cdn.test", 20_000_000, t0 + 1);
        double? result = bw.GetEstimatedBitrateBps("cdn.test", t0 + 2);
        Assert.NotNull(result);
        Assert.InRange(result!.Value, 12_999_999, 13_000_001);
    }

    [Fact]
    public void WebChannelAudioPolicy_ExemptsAudioChannelsAndRespectsBackgroundAudioSetting()
    {
        string[] audioSlugs =
        [
            "spotify", "apple-music", "youtube-music", "soundcloud",
            "qq-music", "netease-music", "audible",
        ];
        foreach (string slug in audioSlugs)
        {
            var ch = MakeChannel($"com.scenaplayer.plugin.{slug}", slug, ChannelSection.Watching, category: "international");
            Assert.True(WebChannelAudioPolicy.IsAudioChannel(ch), $"Expected {slug} to be audio channel");
            Assert.False(WebChannelAudioPolicy.ShouldPauseOnSwitch(ch, allowBackgroundAudioForVideo: false));
            Assert.False(WebChannelAudioPolicy.ResolveEffectiveMute(userMuted: false, isActiveSession: false, ch, allowBackgroundAudioForVideo: false));
            Assert.True(WebChannelAudioPolicy.ResolveEffectiveMute(userMuted: true, isActiveSession: false, ch, allowBackgroundAudioForVideo: false));
        }

        // Ximalaya is classified by its manifest metadata (section: Listening, category: music, mediaKind: podcast).
        var ximalaya = MakeChannel("com.scenaplayer.plugin.ximalaya", "ximalaya", ChannelSection.Listening, category: "music");
        Assert.True(WebChannelAudioPolicy.IsAudioChannel(ximalaya), "Expected ximalaya (manifest Listening/music) to be audio channel");
        Assert.False(WebChannelAudioPolicy.ShouldPauseOnSwitch(ximalaya, allowBackgroundAudioForVideo: false));
        Assert.False(WebChannelAudioPolicy.ResolveEffectiveMute(userMuted: false, isActiveSession: false, ximalaya, allowBackgroundAudioForVideo: false));
        Assert.True(WebChannelAudioPolicy.ResolveEffectiveMute(userMuted: true, isActiveSession: false, ximalaya, allowBackgroundAudioForVideo: false));

        var video = MakeChannel("com.scenaplayer.plugin.youtube", "youtube", ChannelSection.Watching, category: "international");
        Assert.False(WebChannelAudioPolicy.IsAudioChannel(video));
        Assert.True(WebChannelAudioPolicy.ShouldPauseOnSwitch(video, allowBackgroundAudioForVideo: false));
        Assert.False(WebChannelAudioPolicy.ShouldPauseOnSwitch(video, allowBackgroundAudioForVideo: true));
        Assert.True(WebChannelAudioPolicy.ResolveEffectiveMute(userMuted: false, isActiveSession: false, video, allowBackgroundAudioForVideo: false));
        Assert.False(WebChannelAudioPolicy.ResolveEffectiveMute(userMuted: false, isActiveSession: false, video, allowBackgroundAudioForVideo: true));
    }

    [Fact]
    public void VideoWallFeedEntry_RaisesPropertyChanged()
    {
        var entry = new VideoWallFeedEntry();
        var changed = new List<string?>();
        entry.PropertyChanged += (_, args) => changed.Add(args.PropertyName);

        entry.Name = "Scenic";
        entry.QueryOrUrl = "https://example.com/feed";
        entry.Enabled = false;
        entry.Enabled = false; // Duplicate set should not emit redundant event.

        Assert.Equal(["Name", "QueryOrUrl", "Enabled"], changed);
    }

    [Fact]
    public void RotatingLogWriter_RotatesAtLimitAndRedactsSecrets()
    {
        string logPath = Path.Combine(_tempDir, "startup-error.log");
        string payload = new string('x', 200);
        RotatingLogWriter.AppendLine(payload, logPath, maxBytes: 300);
        RotatingLogWriter.AppendLine("Authorization: Bearer abc123SECRET token=xyz999", logPath, maxBytes: 300);

        Assert.True(File.Exists(logPath));
        Assert.True(File.Exists(logPath + ".1"));
        var tail = RotatingLogWriter.ReadRedactedTail(logPath, maxLines: 10);
        string joined = string.Join("\n", tail);
        Assert.DoesNotContain("abc123SECRET", joined);
        Assert.DoesNotContain("xyz999", joined);
        Assert.Contains("Bearer <REDACTED>", joined);
    }

    [Fact]
    public void MpvNative_GetCandidatePaths_UsesArchQualifiedSubdir()
    {
        string expectedArch = RuntimeInformation.ProcessArchitecture == Architecture.Arm64 ? "win-arm64" : "win-x64";
        var paths = MpvNative.GetCandidatePaths();
        foreach (string p in paths)
        {
            if (p.Contains(Path.Combine("deps", "libmpv"), StringComparison.OrdinalIgnoreCase)
                || p.Contains(Path.Combine("scena-deps", "libmpv"), StringComparison.OrdinalIgnoreCase))
            {
                Assert.Contains(Path.Combine("libmpv", expectedArch, "libmpv-2.dll"), p, StringComparison.OrdinalIgnoreCase);
            }
        }
    }

    [Fact]
    public void CliRunner_DiagnosticsExport_ReturnsRedactedJson()
    {
        string supportDir = Path.Combine(_tempDir, "diag-support");
        using var stdout = new StringWriter();
        using var stderr = new StringWriter();
        int exit = CliRunner.Execute(["diagnostics", "export", "--json"], stdout, stderr, supportDir);
        Assert.Equal(0, exit);
        using var doc = JsonDocument.Parse(stdout.ToString());
        var root = doc.RootElement;
        Assert.Equal("windows", root.GetProperty("platform").GetString());
        Assert.True(root.TryGetProperty("doctor", out var doctor));
        Assert.True(root.TryGetProperty("core", out _));
        Assert.True(root.TryGetProperty("companionTools", out _));
        Assert.True(root.TryGetProperty("recentLogTail", out _));
        // Honest doctor: when libmpv isn't loaded/confirmed active, never hardcode gpu-next.
        Assert.NotEqual("gpu-next", doctor.GetProperty("activeMpvRenderer").GetString());
    }

    [Fact]
    public void Libmpv_SyntheticMp4_SoftwareRender_WhenEnvConfigured()
    {
        bool requireRun = string.Equals(
            Environment.GetEnvironmentVariable("SCENA_REQUIRE_LIBMPV_PIXEL_TEST"),
            "1",
            StringComparison.Ordinal);
        string localDll = Path.Combine(AppContext.BaseDirectory, "libmpv-2.dll");
        string? envDll = Environment.GetEnvironmentVariable("SCENA_LIBMPV_DLL");
        if (!File.Exists(localDll) && (string.IsNullOrWhiteSpace(envDll) || !File.Exists(envDll)))
        {
            if (requireRun)
            {
                Assert.Fail("SCENA_REQUIRE_LIBMPV_PIXEL_TEST=1 but libmpv-2.dll was not found.");
            }
            Console.WriteLine("[LIBMPV_PIXEL_SKIP] libmpv-2.dll not found");
            return;
        }

        string? mp4Path = null;
        string? envMp4 = Environment.GetEnvironmentVariable("SCENA_TEST_MP4");
        if (!string.IsNullOrWhiteSpace(envMp4) && File.Exists(envMp4))
        {
            mp4Path = envMp4.Trim();
        }
        else
        {
            string? ffmpeg = ExternalStdioPluginService.LocateBinary("ffmpeg");
            if (ffmpeg is null)
            {
                if (requireRun)
                {
                    Assert.Fail("SCENA_REQUIRE_LIBMPV_PIXEL_TEST=1 but neither SCENA_TEST_MP4 nor ffmpeg was found.");
                }
                Console.WriteLine("[LIBMPV_PIXEL_SKIP] SCENA_TEST_MP4 and ffmpeg not found");
                return;
            }

            mp4Path = Path.Combine(_tempDir, "synthetic-test.mp4");
            var psi = new ProcessStartInfo
            {
                FileName = ffmpeg,
                RedirectStandardError = true,
                RedirectStandardOutput = true,
                UseShellExecute = false,
                CreateNoWindow = true,
            };
            foreach (string arg in new[] { "-y", "-f", "lavfi", "-i", "testsrc=size=320x180:rate=10:duration=1", "-c:v", "libx264", "-pix_fmt", "yuv420p", mp4Path })
            {
                psi.ArgumentList.Add(arg);
            }
            using (var gen = Process.Start(psi)!)
            {
                gen.WaitForExit(10_000);
                Assert.Equal(0, gen.ExitCode);
            }
        }

        string? prevForceSw = Environment.GetEnvironmentVariable("SCENA_FORCE_SW_RENDER");
        Environment.SetEnvironmentVariable("SCENA_FORCE_SW_RENDER", "1");
        try
        {
            using var player = new MpvPlayerService(MpvRenderMode.Video, 320, 180);
            Assert.True(player.IsAvailable, player.UnavailableReason);
            Assert.Equal(D3D11GpuRenderer.BackendSwDynamic, player.ActiveRenderBackend);

            using var frameReady = new ManualResetEventSlim(false);
            byte[] captured = [];
            int capW = 0;
            int capH = 0;
            int capStride = 0;
            object capLock = new();
            player.FrameAvailable += (_, _) =>
            {
                lock (capLock)
                {
                    if (capW > 0) return;
                    byte[] tmp = [];
                    if (player.TryCopyLatestFrame(ref tmp, out int w, out int h, out int stride) && w > 0 && h > 0)
                    {
                        captured = tmp;
                        capW = w;
                        capH = h;
                        capStride = stride;
                        frameReady.Set();
                    }
                }
            };

            Assert.True(player.Load(mp4Path, autoPlay: true));
            Assert.True(frameReady.Wait(TimeSpan.FromSeconds(10)), $"Expected at least 1 SW-rendered frame from '{mp4Path}' (frames={player.RenderedFrameCount}).");
            Assert.True(player.RenderedFrameCount >= 1);
            Assert.True(capW > 0 && capH > 0, $"Invalid frame dimensions: {capW}x{capH}");
            Assert.True(capStride >= capW * 4, $"Invalid stride: {capStride} for width {capW}");
            Assert.True(captured.Length >= capStride * capH, $"Frame buffer too small: {captured.Length}");

            int nonBlackPixels = 0;
            long sumLum = 0;
            long sumLumSq = 0;
            int sampled = 0;
            for (int y = 0; y < capH; y++)
            {
                int rowStart = y * capStride;
                for (int x = 0; x < capW; x++)
                {
                    int i = rowStart + (x * 4);
                    byte b = captured[i];
                    byte g = captured[i + 1];
                    byte r = captured[i + 2];
                    if (b > 8 || g > 8 || r > 8)
                    {
                        nonBlackPixels++;
                    }
                    long lum = ((r * 299) + (g * 587) + (b * 114)) / 1000;
                    sumLum += lum;
                    sumLumSq += lum * lum;
                    sampled++;
                }
            }
            double meanLum = (double)sumLum / sampled;
            double variance = ((double)sumLumSq / sampled) - (meanLum * meanLum);
            Assert.True(nonBlackPixels > sampled / 4, $"Expected substantial non-black decoded pixels, got {nonBlackPixels}/{sampled}.");
            Assert.True(variance > 1.0, $"Expected non-uniform pixels (variance > 1.0), got {variance:F2} (meanLum={meanLum:F2}).");
            Console.WriteLine($"[LIBMPV_PIXEL_PASS] {capW}x{capH} nonBlack={nonBlackPixels}/{sampled} variance={variance:F2}");
        }
        finally
        {
            Environment.SetEnvironmentVariable("SCENA_FORCE_SW_RENDER", prevForceSw);
        }
    }

    private static ChannelInfo MakeChannel(string pluginId, string slug, ChannelSection section, string category) =>
        new()
        {
            Slug = slug,
            Section = section,
            Descriptor = new WebChannelDescriptor
            {
                Id = pluginId,
                Name = slug,
                HomeURL = $"https://{slug}.example.com/",
                AllowedHosts = [$"{slug}.example.com"],
                Category = category,
            },
        };

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }
}

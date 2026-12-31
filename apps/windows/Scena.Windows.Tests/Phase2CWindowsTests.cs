using System.Text.Json;
using Scena.Windows.Models;
using Scena.Windows.Services;
using Xunit;

namespace Scena.Windows.Tests;

public sealed class Phase2CWindowsTests : IDisposable
{
    private readonly string _tempDir = Path.Combine(Path.GetTempPath(), $"scena-p2c-tests-{Guid.NewGuid():N}");

    public Phase2CWindowsTests()
    {
        Directory.CreateDirectory(_tempDir);
    }

    [Fact]
    public async Task ExternalStdioPluginService_ReadsLargeStdoutAndStderrConcurrently()
    {
        string fileName;
        string[] args;
        if (OperatingSystem.IsWindows())
        {
            fileName = "powershell.exe";
            args = ["-NoProfile", "-Command", "$s = 'A' * 32768; $e = 'B' * 32768; [Console]::Out.Write($s); [Console]::Error.Write($e)"];
        }
        else
        {
            fileName = "/bin/sh";
            args = ["-c", "head -c 32768 /dev/zero | tr '\\0' A; head -c 32768 /dev/zero | tr '\\0' B >&2"];
        }
        var res = await ExternalStdioPluginService.RunProcessCaptureAsync(fileName, args, TimeSpan.FromSeconds(10));
        Assert.Null(res.StartError);
        Assert.False(res.TimedOut);
        Assert.Equal(0, res.ExitCode);
        Assert.Equal(32768, res.Stdout.Length);
        Assert.Equal(32768, res.Stderr.Length);
    }

    [Fact]
    public void DeepLinkRouter_TreatsArgsAfterDoubleDashStrictlyAsTargets()
    {
        var optsUri = DeepLinkRouter.Parse(["--theme", "dark", "--", "scena://route/channel/youtube?theme=light"]);
        Assert.Equal("channel/youtube", optsUri.Route);
        Assert.Equal("youtube", optsUri.ChannelSlug);
        Assert.Equal("dark", optsUri.Theme);
        Assert.Null(optsUri.MediaPath);

        var optsMedia = DeepLinkRouter.Parse(["--", "--route"]);
        Assert.Equal("cinema", optsMedia.Route);
        Assert.Equal("--route", optsMedia.MediaPath);
    }

    [Fact]
    public void WallHeatDirector_SwitchesImmediatelyOnceMinHoldAndHeatMarginMet()
    {
        Assert.Equal(WallDirectorDecision.Hold, WallLayoutHelper.EvaluateDirectorDecision("smartHeat", 8, 12, 35, 0.2, 0.9));
        Assert.Equal(WallDirectorDecision.SwitchNow, WallLayoutHelper.EvaluateDirectorDecision("smartHeat", 12, 12, 35, 0.2, 0.9));
        Assert.Equal(WallDirectorDecision.MarkUpNext, WallLayoutHelper.EvaluateDirectorDecision("smartHeat", 32, 12, 35, 0.5, 0.52));
        Assert.Equal(WallDirectorDecision.SwitchNow, WallLayoutHelper.EvaluateDirectorDecision("randomCruise", 35, 12, 35, 0.1, 1.0));
    }

    [Fact]
    public void ExternalStdioPluginHost_DiscoversImportsTogglesAndFramesJsonRpc()
    {
        string srcRoot = Path.Combine(_tempDir, "src-plugins");
        string goodDir = Path.Combine(srcRoot, "demo-plugin");
        Directory.CreateDirectory(goodDir);
        File.WriteAllText(Path.Combine(goodDir, "run.sh"), "#!/bin/sh\necho ok\n");
        File.WriteAllText(Path.Combine(goodDir, "plugin.json"), """
            {"id":"com.example.demo","name":"Demo","version":"1.0.0","kind":"external-stdio","capabilities":["urlResolver"],"executablePath":"run.sh"}
            """);
        string badDir = Path.Combine(srcRoot, "bad-plugin");
        Directory.CreateDirectory(badDir);
        File.WriteAllText(Path.Combine(badDir, "plugin.json"), """
            {"id":"com.example.bad","name":"Bad","version":"1.0.0","kind":"external-stdio","capabilities":["urlResolver"],"executablePath":"../escape.sh"}
            """);

        string support = Path.Combine(_tempDir, "support");
        using var host = new ExternalStdioPluginHost(support);
        var imported = host.ImportPluginManifest(goodDir, out string? err);
        Assert.NotNull(imported);
        Assert.Null(err);
        Assert.Equal("com.example.demo", imported!.Id);
        Assert.True(host.SetPluginEnabled("com.example.demo", false, out _));
        Assert.False(host.DiscoveredPlugins.Single().Enabled);

        var (validList, errs) = ExternalStdioPluginService.DiscoverPlugins(srcRoot);
        Assert.Single(validList);
        Assert.Single(errs);
        Assert.Equal("executableOutsidePluginDir", errs[0].Code);

        string line = ExternalStdioPluginService.FrameJsonRpcLine(7, "url.resolve", new { url = "https://example.com" });
        Assert.EndsWith("\n", line);
        var parsed = ExternalStdioPluginService.ParseJsonRpcResponse("""{"jsonrpc":"2.0","id":7,"result":{"ok":true}}""", expectedId: 7);
        Assert.True(parsed.Ok);
        Assert.True(parsed.Result.GetProperty("ok").GetBoolean());
        Assert.True(host.RemovePlugin("com.example.demo", out _));
        Assert.Empty(host.DiscoveredPlugins);
    }

    [Fact]
    public void WallFeedScheduler_BuildsArgsPrunesAndBuildsSchtasksArgs()
    {
        var feed = new VideoWallFeedEntry { Id = "f1", Name = "Nature", QueryOrUrl = "nature 4k", DailyCount = 12, MaxHeight = 720, KeepDays = 7 };
        string outDir = Path.Combine(_tempDir, "wall-feeds");
        Directory.CreateDirectory(outDir);
        var built = WallFeedScheduler.BuildDownloadArgs(feed, outDir, out string? err);
        Assert.NotNull(built);
        Assert.Null(err);
        Assert.False(built!.IsUrl);
        Assert.Equal("ytsearch12:nature 4k", built.Target);
        Assert.Contains("--", built.Args);

        var bad = WallFeedScheduler.BuildDownloadArgs(new VideoWallFeedEntry { QueryOrUrl = "file:///etc/passwd" }, outDir, out string? badErr);
        Assert.Null(bad);
        Assert.NotNull(badErr);

        string oldFile = Path.Combine(outDir, "old.mp4");
        File.WriteAllBytes(oldFile, [1, 2, 3, 4, 5]);
        long future = DateTimeOffset.UtcNow.ToUnixTimeSeconds() + 10 * 86_400;
        var dry = WallFeedScheduler.PruneOldDownloads(outDir, 7, dryRun: true, nowEpoch: future);
        Assert.Single(dry.PlannedDelete);
        Assert.True(File.Exists(oldFile));
        var live = WallFeedScheduler.PruneOldDownloads(outDir, 7, dryRun: false, nowEpoch: future);
        Assert.Single(live.Deleted);
        Assert.False(File.Exists(oldFile));

        var schedArgs = WallFeedScheduler.BuildSchtasksCreateArgs(@"C:\Scena\Scena.Windows.exe", "04:30");
        Assert.Contains("Scena-WallFeeds", schedArgs);
        Assert.Contains("--run-wall-feeds", string.Join(" ", schedArgs));
    }

    [Fact]
    public void WallLayoutHelper_PaginatesShufflesAndScansFolder()
    {
        var page = WallLayoutHelper.Paginate(["a", "b", "c", "d", "e"], page: 1, pageSize: 2);
        Assert.Equal(["c", "d"], page.Items);
        Assert.Equal(3, page.TotalPages);
        Assert.True(page.HasPrev);
        Assert.True(page.HasNext);

        var s1 = WallLayoutHelper.ShuffleTiles([0, 1, 2, 3, 4], seed: 42);
        var s2 = WallLayoutHelper.ShuffleTiles([0, 1, 2, 3, 4], seed: 42);
        Assert.Equal(s1, s2);
        Assert.NotEqual([0, 1, 2, 3, 4], s1);

        string scanDir = Path.Combine(_tempDir, "wall-scan");
        string hiddenDir = Path.Combine(scanDir, "secret");
        Directory.CreateDirectory(hiddenDir);
        File.WriteAllBytes(Path.Combine(scanDir, "clip.mp4"), [1]);
        File.WriteAllBytes(Path.Combine(scanDir, "notes.txt"), [1]);
        File.WriteAllBytes(Path.Combine(hiddenDir, "skip.mp4"), [1]);
        var scanned = WallLayoutHelper.ScanWallFolder(scanDir, hiddenFolders: [hiddenDir]);
        Assert.Single(scanned);
        Assert.Equal("clip.mp4", scanned[0].FileName);
    }

    [Fact]
    public void SubtitlePngCompositor_CompositesPrimaryAndSecondaryLinesOntoPng()
    {
        int w = 320, h = 180;
        byte[] baseRgba = new byte[w * h * 4];
        for (int i = 0; i < baseRgba.Length; i += 4)
        {
            baseRgba[i] = 20; baseRgba[i + 1] = 30; baseRgba[i + 2] = 60; baseRgba[i + 3] = 255;
        }
        byte[] inputPng = SubtitlePngCompositor.EncodeRgbaToPng(w, h, baseRgba);
        var style = new SubtitleStyleSpec("Segoe UI", 24, 18, "semibold", "#FFE066", "translucentPill", "bottom", 8, true);
        byte[] outPng = SubtitlePngCompositor.CompositeSubtitlesOntoPngBytes(inputPng, "HELLO WORLD", "SECOND LINE", style);
        var (ow, oh, outRgba) = SubtitlePngCompositor.DecodePngToRgba(outPng);
        Assert.Equal(w, ow);
        Assert.Equal(h, oh);
        Assert.False(baseRgba.SequenceEqual(outRgba));
    }

    [Fact]
    public void WebChannelSessionPool_ExemptsAudioPlayingAndPinnedFromEviction()
    {
        var pool = new WebChannelSessionPool<string>(maxSessions: 3);
        pool.Put("a", "A");
        pool.Put("b", "B");
        pool.Put("c", "C");
        pool.SetSessionFlags("a", isAudioPlaying: true, pinned: false);
        var evicted = pool.Put("d", "D");
        Assert.Single(evicted);
        Assert.Equal("b", evicted[0].Key);
        Assert.Equal(3, pool.Count);
        Assert.True(pool.TryGet("a", out _));
    }

    [Fact]
    public void CliRunner_SupportsHelpAudioDevicesPluginAndDoctorJson()
    {
        string support = Path.Combine(_tempDir, "cli-support");
        using var helpOut = new StringWriter();
        using var helpErr = new StringWriter();
        Assert.Equal(0, CliRunner.Execute(["--help", "--json"], helpOut, helpErr, support));
        using var helpDoc = JsonDocument.Parse(helpOut.ToString());
        Assert.True(helpDoc.RootElement.GetProperty("ok").GetBoolean());

        using var audioOut = new StringWriter();
        using var audioErr = new StringWriter();
        Assert.Equal(0, CliRunner.Execute(["--audio-devices", "--json"], audioOut, audioErr, support));
        using var audioDoc = JsonDocument.Parse(audioOut.ToString());
        Assert.True(audioDoc.RootElement.TryGetProperty("devices", out _));

        string plugDir = Path.Combine(_tempDir, "cli-plug");
        Directory.CreateDirectory(plugDir);
        File.WriteAllText(Path.Combine(plugDir, "tool.sh"), "#!/bin/sh\n");
        File.WriteAllText(Path.Combine(plugDir, "plugin.json"), """
            {"id":"com.example.cli","name":"CliPlug","version":"1.0.0","kind":"external-stdio","capabilities":["urlResolver"],"executablePath":"tool.sh"}
            """);
        using var impOut = new StringWriter();
        using var impErr = new StringWriter();
        Assert.Equal(0, CliRunner.Execute(["--import-plugin", plugDir, "--json"], impOut, impErr, support));

        using var remOut = new StringWriter();
        using var remErr = new StringWriter();
        Assert.Equal(0, CliRunner.Execute(["--remove-plugin", "com.example.cli", "--json"], remOut, remErr, support));
        Assert.Contains("true", remOut.ToString());
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }
}

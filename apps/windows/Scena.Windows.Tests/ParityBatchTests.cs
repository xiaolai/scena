using System.Net;
using System.Text;
using Scena.Windows.Models;
using Scena.Windows.Services;
using Xunit;

namespace Scena.Windows.Tests;

public sealed class ParityBatchTests : IDisposable
{
    private readonly string _tempDir = Path.Combine(Path.GetTempPath(), $"scena-parity-win-{Guid.NewGuid():N}");

    public ParityBatchTests()
    {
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
            // Ignore temp cleanup failure.
        }
    }

    [Fact]
    public void P01_FavoritesStore_ExpandsTildePathsConsistently()
    {
        string defaultResolved = FavoritesStore.ResolveConfiguredDirectory("~/Movies/Scena/Favorites");
        Assert.DoesNotContain("~/", defaultResolved);
        Assert.Equal(FavoritesStore.DefaultPrimaryDirectory(), defaultResolved);

        var store = new FavoritesStore("~/Movies/Scena/Favorites", legacyDirectories: []);
        Assert.Equal(defaultResolved, store.PrimaryDirectory);
        Assert.DoesNotContain("~/", store.PrimaryDirectory);

        string custom = FavoritesStore.ResolveConfiguredDirectory("~/MyClips/Scena");
        string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        Assert.Equal(Path.Combine(home, "MyClips", "Scena"), custom);

        string explicitPath = Path.Combine(_tempDir, "ExplicitFavs");
        Assert.Equal(explicitPath, FavoritesStore.ResolveConfiguredDirectory(explicitPath));
    }

    [Fact]
    public void P05_VideoOutputRecoveryPolicy_BoundsRetriesToTwoPerLoad()
    {
        Assert.True(VideoOutputRecoveryPolicy.ShouldRecover(true, true, false, true, currentVid: 0, voConfigured: true, attemptsUsed: 0));
        Assert.True(VideoOutputRecoveryPolicy.ShouldRecover(true, true, false, true, currentVid: 1, voConfigured: false, attemptsUsed: 1));
        Assert.False(VideoOutputRecoveryPolicy.ShouldRecover(true, true, false, true, currentVid: 0, voConfigured: false, attemptsUsed: 2));
        Assert.False(VideoOutputRecoveryPolicy.ShouldRecover(true, true, false, true, currentVid: 1, voConfigured: true, attemptsUsed: 0));
        Assert.False(VideoOutputRecoveryPolicy.ShouldRecover(true, true, true, true, currentVid: 0, voConfigured: false, attemptsUsed: 0));
        Assert.False(VideoOutputRecoveryPolicy.ShouldRecover(true, false, false, true, currentVid: 0, voConfigured: false, attemptsUsed: 0));
        Assert.False(VideoOutputRecoveryPolicy.ShouldRecover(true, true, false, false, currentVid: 0, voConfigured: false, attemptsUsed: 0));
        Assert.False(VideoOutputRecoveryPolicy.ShouldRecover(false, true, false, true, currentVid: 0, voConfigured: false, attemptsUsed: 0));
    }

    [Fact]
    public void P08_AudioDeviceMonitor_AutoPausesOnlyOnDisconnectWhilePlaying()
    {
        var now = DateTimeOffset.UtcNow;
        var activeBtRemoved = new AudioDeviceChangeEvent(
            AudioDeviceChangeKind.Removed, "bt-headset-1", now,
            PreviousDeviceId: "bt-headset-1", PreviousTransport: AudioSessionTransports.Bluetooth);
        var unrelatedBtRemovedOnExplicitDac = new AudioDeviceChangeEvent(
            AudioDeviceChangeKind.Removed, "bt-headset-1", now,
            PreviousDeviceId: "other-dac", PreviousTransport: AudioSessionTransports.Usb);
        var unrelatedRemovedOnAuto = new AudioDeviceChangeEvent(
            AudioDeviceChangeKind.Removed, "usb-mic-other", now,
            PreviousDeviceId: "speakers-1", PreviousTransport: AudioSessionTransports.BuiltIn);
        var unplugged = new AudioDeviceChangeEvent(
            AudioDeviceChangeKind.StateChanged, "usb-dac-1", now, NewState: 0x8,
            PreviousDeviceId: "usb-dac-1", PreviousTransport: AudioSessionTransports.Usb);
        var active = new AudioDeviceChangeEvent(
            AudioDeviceChangeKind.StateChanged, "usb-dac-1", now, NewState: 0x1,
            PreviousDeviceId: "usb-dac-1", PreviousTransport: AudioSessionTransports.Usb);
        var added = new AudioDeviceChangeEvent(
            AudioDeviceChangeKind.Added, "bt-headset-2", now,
            PreviousDeviceId: "speakers-1", PreviousTransport: AudioSessionTransports.BuiltIn);
        var defaultEmptyFromBt = new AudioDeviceChangeEvent(
            AudioDeviceChangeKind.DefaultChanged, "", now,
            PreviousDeviceId: "bt-headset-1", PreviousTransport: AudioSessionTransports.Bluetooth,
            NewTransport: AudioSessionTransports.Unknown);
        var defaultBtToDisplay = new AudioDeviceChangeEvent(
            AudioDeviceChangeKind.DefaultChanged, "display-1", now,
            PreviousDeviceId: "bt-headset-1", PreviousTransport: AudioSessionTransports.Bluetooth,
            NewTransport: AudioSessionTransports.Display);
        var defaultBuiltInToUsb = new AudioDeviceChangeEvent(
            AudioDeviceChangeKind.DefaultChanged, "usb-dac-1", now,
            PreviousDeviceId: "speakers-1", PreviousTransport: AudioSessionTransports.BuiltIn,
            NewTransport: AudioSessionTransports.Usb);

        Assert.True(AudioDeviceMonitorService.ShouldAutoPauseOnDeviceChange(activeBtRemoved, isPlaying: true, "auto"));
        Assert.True(AudioDeviceMonitorService.ShouldAutoPauseOnDeviceChange(activeBtRemoved, isPlaying: true, "bt-headset-1"));
        Assert.False(AudioDeviceMonitorService.ShouldAutoPauseOnDeviceChange(unrelatedRemovedOnAuto, isPlaying: true, "auto"));
        Assert.False(AudioDeviceMonitorService.ShouldAutoPauseOnDeviceChange(unrelatedBtRemovedOnExplicitDac, isPlaying: true, "other-dac"));
        Assert.False(AudioDeviceMonitorService.ShouldAutoPauseOnDeviceChange(activeBtRemoved, isPlaying: false, "auto"));
        Assert.True(AudioDeviceMonitorService.ShouldAutoPauseOnDeviceChange(unplugged, isPlaying: true));
        Assert.False(AudioDeviceMonitorService.ShouldAutoPauseOnDeviceChange(active, isPlaying: true));
        Assert.False(AudioDeviceMonitorService.ShouldAutoPauseOnDeviceChange(added, isPlaying: true));
        Assert.True(AudioDeviceMonitorService.ShouldAutoPauseOnDeviceChange(defaultEmptyFromBt, isPlaying: true));
        Assert.True(AudioDeviceMonitorService.ShouldAutoPauseOnDeviceChange(defaultBtToDisplay, isPlaying: true));
        Assert.False(AudioDeviceMonitorService.ShouldAutoPauseOnDeviceChange(defaultBuiltInToUsb, isPlaying: true));
    }

    [Fact]
    public void P09_P10_SpeedAndAudioDelayClamps()
    {
        Assert.Equal(0.25, MpvPlayerService.ClampSpeed(0.1));
        Assert.Equal(0.25, MpvPlayerService.ClampSpeed(0.25));
        Assert.Equal(2.5, MpvPlayerService.ClampSpeed(2.5));
        Assert.Equal(4.0, MpvPlayerService.ClampSpeed(4.0));
        Assert.Equal(4.0, MpvPlayerService.ClampSpeed(8.0));
        Assert.Equal(1.0, MpvPlayerService.ClampSpeed(double.NaN));
        Assert.Equal(1.0, MpvPlayerService.ClampSpeed(double.PositiveInfinity));

        Assert.Equal(-5000, MpvPlayerService.ClampAudioDelayMs(-9000L));
        Assert.Equal(-5000, MpvPlayerService.ClampAudioDelayMs(-5000L));
        Assert.Equal(5000, MpvPlayerService.ClampAudioDelayMs(5000L));
        Assert.Equal(5000, MpvPlayerService.ClampAudioDelayMs(9000L));
        Assert.Equal(0.0, MpvPlayerService.ClampAudioDelayMs(double.NaN));
        Assert.Equal(3500.0, MpvPlayerService.ClampAudioDelayMs(3500.0));
    }

    [Fact]
    public void P11_SpotlightLayout_And_P17_PacingPresets()
    {
        var frames = WallLayoutHelper.ComputeFrames(3, "spotlight", 1000, 600, heroIndex: 1, gutter: 10);
        Assert.Equal(3, frames.Count);
        Assert.True(frames[1].IsHero);
        Assert.Equal(5, frames[1].ZIndex);
        Assert.Equal(980, frames[1].Rect.Width);
        Assert.Equal(580, frames[1].Rect.Height);
        Assert.False(frames[0].IsHero);
        Assert.Equal(0, frames[0].ZIndex);
        Assert.False(frames[2].IsHero);
        Assert.Equal(0, frames[2].ZIndex);

        var calm = WallDirectorPacing.GetTimings("calm");
        Assert.Equal((25.0, 60.0, 60.0), calm);
        Assert.Equal("calm", WallDirectorPacing.InferPreset(calm.MinHoldSec, calm.MaxHoldSec, calm.CooldownSec));

        var balanced = WallDirectorPacing.GetTimings("balanced");
        Assert.Equal((12.0, 35.0, 35.0), balanced);
        Assert.Equal("balanced", WallDirectorPacing.InferPreset(balanced.MinHoldSec, balanced.MaxHoldSec, balanced.CooldownSec));

        var energetic = WallDirectorPacing.GetTimings("energetic");
        Assert.Equal((6.0, 18.0, 15.0), energetic);
        Assert.Equal("energetic", WallDirectorPacing.InferPreset(energetic.MinHoldSec, energetic.MaxHoldSec, energetic.CooldownSec));
    }

    [Fact]
    public void P12_FeedConfigStore_PersistsLastFetchedAtAndCountsMetadataItems()
    {
        var prefs = new AppPreferencesStore(Path.Combine(_tempDir, "feed-prefs"));
        prefs.Load();
        var wall = new VideoWallService(prefs);
        var feeds = new FeedConfigStore(wall);

        var entry = feeds.AddOrUpdateFeed("Playlist", "https://example.org/playlist");
        Assert.NotNull(entry);
        string stamp = DateTimeOffset.UtcNow.ToString("O");
        Assert.True(feeds.MarkFeedFetched(entry!.Id, stamp));

        var reloadedWall = new VideoWallService(prefs);
        Assert.True(reloadedWall.Load());
        var reloadedFeeds = new FeedConfigStore(reloadedWall);
        var saved = Assert.Single(reloadedFeeds.Feeds);
        Assert.Equal(stamp, saved.LastFetchedAt);

        using var arrDoc = System.Text.Json.JsonDocument.Parse("[{}, {}, {}]");
        Assert.Equal(3, FeedConfigStore.CountMetadataItems(arrDoc));
        using var entriesDoc = System.Text.Json.JsonDocument.Parse("{\"entries\":[{},{}]}");
        Assert.Equal(2, FeedConfigStore.CountMetadataItems(entriesDoc));
        using var singleDoc = System.Text.Json.JsonDocument.Parse("{\"id\":\"abc\"}");
        Assert.Equal(1, FeedConfigStore.CountMetadataItems(singleDoc));
        using var emptyObj = System.Text.Json.JsonDocument.Parse("{\"playlist_count\":0}");
        Assert.Equal(0, FeedConfigStore.CountMetadataItems(emptyObj));
        Assert.Equal(0, FeedConfigStore.CountMetadataItems(null));
    }

    [Fact]
    public void P13_TrashUndoStack_And_ClipTrimWindow()
    {
        var stack = new WallTrashUndoStack(maxDepth: 2);
        stack.Push(new VideoWallTileEntry { Id = "a", Title = "A", FavoriteLevel = 2 }, 0);
        stack.Push(new VideoWallTileEntry { Id = "b", Title = "B" }, 1);
        stack.Push(new VideoWallTileEntry { Id = "c", Title = "C" }, 2);
        Assert.Equal(2, stack.Count);
        Assert.True(stack.TryPop(out var first));
        Assert.Equal("c", first!.Entry.Id);
        Assert.Equal(2, first.Index);
        Assert.True(stack.TryPop(out var second));
        Assert.Equal("b", second!.Entry.Id);
        Assert.False(stack.CanUndo);
        Assert.False(stack.TryPop(out _));

        var (start, dur) = VideoWallClipHelper.ComputeTrimWindow(currentSeconds: 10, totalDurationSeconds: 100, halfWindowSeconds: 30);
        Assert.Equal(0, start);
        Assert.Equal(40, dur);

        var (midStart, midDur) = VideoWallClipHelper.ComputeTrimWindow(currentSeconds: 100, totalDurationSeconds: 200, halfWindowSeconds: 60);
        Assert.Equal(40, midStart);
        Assert.Equal(120, midDur);

        var args = VideoWallClipHelper.BuildFfmpegTrimArguments("in.mp4", "out.mp4", 12.5, 60);
        Assert.Equal(["-y", "-ss", "12.5", "-i", "in.mp4", "-t", "60", "-c", "copy", "out.mp4"], args);
    }

    [Fact]
    public void P14_VideoWallService_PersistsSpotlightFavoritesAndInsertAt()
    {
        var prefs = new AppPreferencesStore(Path.Combine(_tempDir, "wall-prefs"));
        prefs.Load();
        var svc = new VideoWallService(prefs);
        Assert.True(svc.SetLayout("spotlight"));
        Assert.Equal("spotlight", svc.Document.Layout);

        var tile = svc.AddTile("Hero Clip", "https://example.org/video.mp4", "stream");
        Assert.NotNull(tile);
        Assert.Equal(1, svc.CycleTileFavoriteLevel(tile!.Id));
        Assert.Equal(2, svc.CycleTileFavoriteLevel(tile.Id));
        Assert.Equal(0, svc.CycleTileFavoriteLevel(tile.Id));
        Assert.True(svc.SetTileFavoriteLevel(tile.Id, 2));

        Assert.True(svc.RemoveTile(tile.Id));
        Assert.Empty(svc.Document.Tiles);
        Assert.True(svc.InsertTileAt(new VideoWallTileEntry { Id = tile.Id, Title = tile.Title, SourceUri = tile.SourceUri, Kind = tile.Kind, FavoriteLevel = 2 }, 0));
        Assert.Single(svc.Document.Tiles);
        Assert.Equal(2, svc.Document.Tiles[0].FavoriteLevel);
    }

    [Fact]
    public async Task P18_XiaoyuzhouResolver_ValidatesUrlRedirectLimitAndBridgeCall()
    {
        Assert.True(XiaoyuzhouEpisodeResolver.IsXiaoyuzhouEpisodeUrl("https://www.xiaoyuzhoufm.com/episode/65abc123def"));
        Assert.True(XiaoyuzhouEpisodeResolver.IsXiaoyuzhouEpisodeUrl("https://xiaoyuzhoufm.com/episode/abc"));
        Assert.False(XiaoyuzhouEpisodeResolver.IsXiaoyuzhouEpisodeUrl("http://www.xiaoyuzhoufm.com/episode/abc"));
        Assert.False(XiaoyuzhouEpisodeResolver.IsXiaoyuzhouEpisodeUrl("https://www.xiaoyuzhoufm.com/podcast/abc"));
        Assert.False(XiaoyuzhouEpisodeResolver.IsXiaoyuzhouEpisodeUrl("https://www.xiaoyuzhoufm.com/episode/"));
        Assert.False(XiaoyuzhouEpisodeResolver.IsXiaoyuzhouEpisodeUrl("https://evil.example/episode/abc"));
        Assert.False(XiaoyuzhouEpisodeResolver.IsXiaoyuzhouEpisodeUrl("https://user:pass@www.xiaoyuzhoufm.com/episode/abc"));

        Assert.True(XiaoyuzhouEpisodeResolver.IsAllowedHttpsRedirect(
            new Uri("https://www.xiaoyuzhoufm.com/episode/1"),
            new Uri("https://cdn.xiaoyuzhoufm.com/episode/1"),
            out _));
        Assert.False(XiaoyuzhouEpisodeResolver.IsAllowedHttpsRedirect(
            new Uri("https://www.xiaoyuzhoufm.com/episode/1"),
            new Uri("http://www.xiaoyuzhoufm.com/episode/1"),
            out _));

        string? capturedHtml = null;
        using var okClient = new HttpClient(new StubHandler(_ => new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent("<html><meta property=\"og:audio\" content=\"https://media.xyzcdn.net/ep.m4a\"></html>", Encoding.UTF8, "text/html"),
        }));
        var res = await StreamUrlResolver.ResolveAsync(
            "https://www.xiaoyuzhoufm.com/episode/65abc123",
            preferYtDlp: false,
            parseXiaoyuzhouHtml: html =>
            {
                capturedHtml = html;
                return new XiaoyuzhouEpisodeMeta
                {
                    AudioUrl = "https://media.xyzcdn.net/ep.m4a",
                    Title = "Demo Episode",
                    ImageUrl = "https://image.xyzcdn.net/cover.jpg",
                };
            },
            xiaoyuzhouHttpClient: okClient);

        Assert.True(res.Ok);
        Assert.Equal("https://media.xyzcdn.net/ep.m4a", res.StreamUrl);
        Assert.Equal("Demo Episode", res.Title);
        Assert.Contains("og:audio", capturedHtml);

        using var downgradeClient = new HttpClient(new StubHandler(_ =>
        {
            var r = new HttpResponseMessage(HttpStatusCode.Found);
            r.Headers.Location = new Uri("http://insecure.example/ep");
            return r;
        }));
        var blocked = await XiaoyuzhouEpisodeResolver.ResolveAsync(
            "https://www.xiaoyuzhoufm.com/episode/65abc123",
            _ => new XiaoyuzhouEpisodeMeta { AudioUrl = "https://media.xyzcdn.net/ep.m4a" },
            downgradeClient);
        Assert.False(blocked.Ok);
        Assert.Contains("non-HTTPS", blocked.Error, StringComparison.OrdinalIgnoreCase);

        byte[] oversized = new byte[XiaoyuzhouEpisodeResolver.MaxHtmlBytes + 1];
        using var bigClient = new HttpClient(new StubHandler(_ => new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new ByteArrayContent(oversized),
        }));
        var tooBig = await XiaoyuzhouEpisodeResolver.ResolveAsync(
            "https://www.xiaoyuzhoufm.com/episode/65abc123",
            _ => new XiaoyuzhouEpisodeMeta { AudioUrl = "https://media.xyzcdn.net/ep.m4a" },
            bigClient);
        Assert.False(tooBig.Ok);
        Assert.Contains("1 MB", tooBig.Error);
    }

    [Fact]
    public void P19_PodcastService_EpisodeQueueAdvancesAndClears()
    {
        var prefs = new AppPreferencesStore(Path.Combine(_tempDir, "pod-prefs"));
        prefs.Load();
        using var kernel = new CoreKernelService();
        var svc = new PodcastService(kernel, prefs);
        var eps = new List<PodcastEpisode>
        {
            new() { Id = "ep1", Title = "Ep 1", AudioUrl = "https://example.org/1.mp3" },
            new() { Id = "ep2", Title = "Ep 2", AudioUrl = "https://example.org/2.mp3" },
            new() { Id = "ep3", Title = "Ep 3", AudioUrl = "https://example.org/3.mp3" },
        };
        svc.SetActivePlayback(eps[1], "Show");
        svc.SetEpisodeQueue(eps, eps[1], "Show");

        Assert.True(svc.TryPeekNextEpisode(out var peeked));
        Assert.Equal("ep3", peeked!.Id);
        var advanced = svc.AdvanceToNextEpisode();
        Assert.NotNull(advanced);
        Assert.Equal("ep3", advanced!.Id);
        Assert.Equal("ep3", svc.ActiveEpisode!.Id);
        Assert.False(svc.TryPeekNextEpisode(out _));
        Assert.Null(svc.AdvanceToNextEpisode());

        svc.ClearActivePlayback();
        Assert.Empty(svc.EpisodeQueue);
        Assert.Equal(-1, svc.EpisodeQueueIndex);
    }

    [Fact]
    public void P21_AppPreferences_AutoCheckUpdatesDefaultsTrueAndPersists()
    {
        var prefs = new AppPreferencesStore(Path.Combine(_tempDir, "upd-prefs"));
        prefs.Load();
        Assert.True(prefs.Current.AutoCheckUpdates);

        Assert.True(prefs.Update(p => p.AutoCheckUpdates = false));
        var reloaded = new AppPreferencesStore(Path.Combine(_tempDir, "upd-prefs"));
        reloaded.Load();
        Assert.False(reloaded.Current.AutoCheckUpdates);
    }

    [Fact]
    public void P22_LocalizedStrings_LanguageOverrideSwitchesLiveAndRestoresSystem()
    {
        try
        {
            LocalizedStrings.SetLanguageOverride("zh-Hans");
            Assert.Equal("zh-Hans", LocalizedStrings.LanguageOverride);
            Assert.True(LocalizedStrings.IsChinese);
            Assert.Equal("语言", LocalizedStrings.Get("settings_language", "Language"));

            LocalizedStrings.SetLanguageOverride("en");
            Assert.Equal("en", LocalizedStrings.LanguageOverride);
            Assert.False(LocalizedStrings.IsChinese);
            Assert.Equal("Language", LocalizedStrings.Get("settings_language", "Language"));
            Assert.Equal("English", LocalizedStrings.Get("settings_languageEnglish", "English"));
            Assert.Equal("简体中文", LocalizedStrings.Get("settings_languageChineseSimplified", "简体中文"));

            Assert.Equal("zh-Hans", AppPreferences.NormalizeUiLanguage("zh_CN"));
            Assert.Equal("en", AppPreferences.NormalizeUiLanguage("en-US"));
            Assert.Equal("system", AppPreferences.NormalizeUiLanguage("zh-Hant"));
        }
        finally
        {
            LocalizedStrings.SetLanguageOverride("system");
            Assert.Equal("system", LocalizedStrings.LanguageOverride);
        }
    }

    private sealed class StubHandler(Func<HttpRequestMessage, HttpResponseMessage> handler) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            Task.FromResult(handler(request));
    }
}

using System.Text;
using Scena.Windows.Models;
using Scena.Windows.Services;
using Xunit;

namespace Scena.Windows.Tests;

public sealed class Wave2Tests : IDisposable
{
    private readonly string _tempDir = Path.Combine(Path.GetTempPath(), $"scena-w2-tests-{Guid.NewGuid():N}");

    public Wave2Tests()
    {
        Directory.CreateDirectory(_tempDir);
    }

    [Fact]
    public void PlaybackCoordinator_EnforcesStrictMutualExclusionAndTransportRouting()
    {
        var coord = new PlaybackCoordinator();
        int cinemaStops = 0;
        int podcastStops = 0;
        int webStops = 0;
        int wallStops = 0;
        int cinemaNext = 0;
        int podcastToggles = 0;

        coord.RegisterSource(new PlaybackSourceRegistration(
            PlaybackSourceKind.Cinema,
            pauseOrStop: () => cinemaStops++,
            next: () => cinemaNext++));
        coord.RegisterSource(new PlaybackSourceRegistration(
            PlaybackSourceKind.Podcast,
            pauseOrStop: () => podcastStops++,
            togglePlayPause: () => podcastToggles++));
        coord.RegisterSource(new PlaybackSourceRegistration(
            PlaybackSourceKind.WebChannel,
            pauseOrStop: () => webStops++));
        coord.RegisterSource(new PlaybackSourceRegistration(
            PlaybackSourceKind.VideoWall,
            pauseOrStop: () => wallStops++));

        coord.ActivateSource(PlaybackSourceKind.Cinema, "Dune", "4K HDR");
        Assert.Equal(PlaybackSourceKind.Cinema, coord.ActiveSource);
        Assert.Equal(0, cinemaStops);
        Assert.Equal(1, podcastStops);
        Assert.Equal(1, webStops);
        Assert.Equal(1, wallStops);

        Assert.True(coord.Next());
        Assert.Equal(1, cinemaNext);

        coord.ActivateSource(PlaybackSourceKind.Podcast, "Episode 1", "Tech Show");
        Assert.Equal(PlaybackSourceKind.Podcast, coord.ActiveSource);
        Assert.Equal(1, cinemaStops);
        Assert.Equal(1, podcastStops); // Not stopped when becoming active!
        Assert.Equal(2, webStops);
        Assert.Equal(2, wallStops);

        Assert.True(coord.TogglePlayPause());
        Assert.Equal(1, podcastToggles);

        coord.ActivateSource(PlaybackSourceKind.VideoWall, "Tile A", "2x2");
        Assert.Equal(PlaybackSourceKind.VideoWall, coord.ActiveSource);
        Assert.Equal(2, podcastStops);

        coord.UnregisterSource(PlaybackSourceKind.VideoWall);
        Assert.Equal(PlaybackSourceKind.None, coord.ActiveSource);
        Assert.False(coord.Snapshot.IsPlaying);
    }

    [Fact]
    public void SubtitleOverlayHelper_BinarySearchOverlappingCuesAndDiscovery()
    {
        var cues = new List<SubtitleCue>
        {
            new() { Id = 0, StartTime = 1.0, EndTime = 5.0, Text = "First line" },
            new() { Id = 1, StartTime = 3.0, EndTime = 6.0, Text = "Second overlapping" },
            new() { Id = 2, StartTime = 8.0, EndTime = 10.0, Text = "Later line" },
        };

        Assert.Null(SubtitleOverlayHelper.ActiveCueText(cues, 0.5));
        Assert.Equal("First line", SubtitleOverlayHelper.ActiveCueText(cues, 2.0));
        Assert.Equal("First line\nSecond overlapping", SubtitleOverlayHelper.ActiveCueText(cues, 4.0));
        Assert.Null(SubtitleOverlayHelper.ActiveCueText(cues, 6.5));
        Assert.Equal("Later line", SubtitleOverlayHelper.ActiveCueText(cues, 8.0));
        Assert.Null(SubtitleOverlayHelper.ActiveCueText(cues, 10.0));

        Assert.Equal("srt", SubtitleOverlayHelper.DetectFormat("film.en.SRT"));
        Assert.Equal("vtt", SubtitleOverlayHelper.DetectFormat("clip.vtt"));
        Assert.Equal("ass", SubtitleOverlayHelper.DetectFormat("anime.ass"));
        Assert.Null(SubtitleOverlayHelper.DetectFormat("movie.mp4"));

        Assert.Equal("01:05", SubtitleOverlayHelper.FormatTimestamp(65));
        Assert.Equal("01:01:05", SubtitleOverlayHelper.FormatTimestamp(3665));
        Assert.Equal("EN · SRT", SubtitleOverlayHelper.InferLabel(@"C:\Media\demo.en.srt"));
        Assert.Equal("ZH · VTT", SubtitleOverlayHelper.InferLabel(@"C:\Media\demo.zh.vtt"));
        Assert.Equal("SRT", SubtitleOverlayHelper.InferLabel(@"C:\Media\demo.srt"));

        string mediaDir = Path.Combine(_tempDir, "subs-discovery");
        Directory.CreateDirectory(mediaDir);
        string mediaFile = Path.Combine(mediaDir, "SampleFilm.mp4");
        File.WriteAllBytes(mediaFile, [0, 1]);
        File.WriteAllText(Path.Combine(mediaDir, "SampleFilm.srt"), "dummy");
        File.WriteAllText(Path.Combine(mediaDir, "SampleFilm.zh.vtt"), "dummy");
        File.WriteAllText(Path.Combine(mediaDir, "OtherFilm.srt"), "dummy");

        var found = SubtitleOverlayHelper.DiscoverSidecarSubtitles(mediaFile);
        Assert.Equal(2, found.Count);
        Assert.EndsWith("SampleFilm.srt", found[0]);
        Assert.EndsWith("SampleFilm.zh.vtt", found[1]);
    }

    [Fact]
    public void DeepLinkRouter_ParsesCinemaAndPodcastFixtureFlags()
    {
        var opts = DeepLinkRouter.Parse([
            "--route", "cinema",
            "--media", @"C:\Media\demo.mp4",
            "--sub", @"C:\Media\demo.en.srt",
            "--sub2", @"C:\Media\demo.zh.srt",
            "--podcast-xml", @"C:\Media\feed.xml",
        ]);
        Assert.Equal("cinema", opts.Route);
        Assert.Equal(@"C:\Media\demo.mp4", opts.MediaPath);
        Assert.Equal(@"C:\Media\demo.en.srt", opts.PrimarySubtitlePath);
        Assert.Equal(@"C:\Media\demo.zh.srt", opts.SecondarySubtitlePath);
        Assert.Equal(@"C:\Media\feed.xml", opts.PodcastXmlPath);
    }

    [Fact]
    public void RustCore_SubtitleAndPodcastFeedAndOpml_ParseCleanly()
    {
        using var kernel = new CoreKernelService();
        Assert.True(kernel.IsAvailable, kernel.UnavailableReason ?? "Native Rust core DLL required.");

        string srt = """
            1
            00:00:01,000 --> 00:00:04,500
            <i>Hello</i> Scena Cinema!

            2
            00:00:05,000 --> 00:00:08,000
            Second cue line.
            """;
        var srtCues = kernel.ParseSubtitles(Encoding.UTF8.GetBytes(srt), "srt");
        Assert.Equal(2, srtCues.Count);
        Assert.Equal("Hello Scena Cinema!", srtCues[0].Text);
        Assert.Equal(1.0, srtCues[0].StartTime, 3);
        Assert.Equal(4.5, srtCues[0].EndTime, 3);

        string vtt = """
            WEBVTT

            00:00:00.500 --> 00:00:03.000
            <v Host>Welcome back</v>
            """;
        var vttCues = kernel.ParseSubtitlesText(vtt, "vtt");
        Assert.Single(vttCues);
        Assert.Equal("Welcome back", vttCues[0].Text);

        string rss = """
            <?xml version="1.0" encoding="UTF-8"?>
            <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
              <channel>
                <title>Scena Audio Lab</title>
                <itunes:author>Scena Studio</itunes:author>
                <description>Local synthetic podcast fixture.</description>
                <item>
                  <guid>ep-001</guid>
                  <title>Opening Signal</title>
                  <description>Testing Rust RSS parsing.</description>
                  <itunes:duration>03:20</itunes:duration>
                  <enclosure url="https://example.org/ep1.mp3" type="audio/mpeg" length="1024" />
                </item>
              </channel>
            </rss>
            """;
        var show = kernel.ParsePodcastFeed(Encoding.UTF8.GetBytes(rss), "https://example.org/feed.xml");
        Assert.Equal("Scena Audio Lab", show.Title);
        Assert.Equal("Scena Studio", show.Author);
        Assert.Single(show.Episodes);
        Assert.Equal("Opening Signal", show.Episodes[0].Title);
        Assert.Equal("3:20", show.Episodes[0].DurationLabel);

        string opml = """
            <?xml version="1.0" encoding="utf-8"?>
            <opml version="2.0">
              <head><title>Subs</title></head>
              <body>
                <outline text="Show One" xmlUrl="https://example.org/one.xml" htmlUrl="https://example.org/" />
                <outline text="Insecure" xmlUrl="http://example.org/bad.xml" />
              </body>
            </opml>
            """;
        var subs = kernel.ParsePodcastOpml(Encoding.UTF8.GetBytes(opml));
        Assert.Single(subs);
        Assert.Equal("Show One", subs[0].Title);
        Assert.Equal("https://example.org/one.xml", subs[0].FeedUrl);
    }

    [Fact]
    public async Task PodcastService_PersistAtomic_CorruptJsonFailsClosed_AndOpmlRoundTrips()
    {
        using var kernel = new CoreKernelService();
        Assert.True(kernel.IsAvailable, kernel.UnavailableReason ?? "Native Rust core DLL required.");

        string supportDir = Path.Combine(_tempDir, "podcast-support");
        var prefs = new AppPreferencesStore(supportDir);
        prefs.Load();
        var svc = new PodcastService(kernel, prefs);
        Assert.True(svc.Load());

        string fixturePath = Path.Combine(_tempDir, "sample-feed.xml");
        string audioPath = Path.Combine(_tempDir, "sample.wav");
        File.WriteAllBytes(audioPath, [0, 1, 2, 3]);
        string audioUri = new Uri(audioPath).AbsoluteUri;
        string rss = $"""
            <?xml version="1.0" encoding="UTF-8"?>
            <rss version="2.0">
              <channel>
                <title>Local Fixture Pod</title>
                <description>Parsed with allowLocalFileURLs.</description>
                <item>
                  <guid>local-1</guid>
                  <title>Episode One</title>
                  <description>Local audio test.</description>
                  <enclosure url="{audioUri}" type="audio/wav" length="4" />
                </item>
              </channel>
            </rss>
            """;
        File.WriteAllText(fixturePath, rss, Encoding.UTF8);

        var loadedShow = svc.SubscribeFromFile(fixturePath);
        Assert.NotNull(loadedShow);
        Assert.Equal("Local Fixture Pod", loadedShow!.Title);

        // OPML import deduplicates & rejects http://
        string opml = """
            <?xml version="1.0" encoding="utf-8"?>
            <opml version="2.0">
              <body>
                <outline text="Alpha Feed" xmlUrl="https://example.org/alpha.xml" />
                <outline text="Alpha Dup" xmlUrl="https://example.org/alpha.xml" />
              </body>
            </opml>
            """;
        int imported = svc.ImportOpml(Encoding.UTF8.GetBytes(opml));
        Assert.Equal(1, imported);

        string exported = svc.ExportOpml();
        Assert.Contains("https://example.org/alpha.xml", exported);
        Assert.Contains("Local Fixture Pod", exported);

        // Honest OPML round-trip: re-import exported OPML into a brand-new empty store.
        // Rust core enforces HTTPS-only OPML outlines, so file:// fixtures are intentionally excluded.
        string roundTripDir = Path.Combine(_tempDir, "podcast-roundtrip");
        var roundTripPrefs = new AppPreferencesStore(roundTripDir);
        var roundTripSvc = new PodcastService(kernel, roundTripPrefs);
        Assert.True(roundTripSvc.Load());
        int reimported = roundTripSvc.ImportOpml(Encoding.UTF8.GetBytes(exported));
        Assert.Equal(1, reimported);
        Assert.Single(roundTripSvc.Document.Shows);
        Assert.Equal("https://example.org/alpha.xml", roundTripSvc.Document.Shows[0].FeedUrl);

        // UpsertShowIfSubscribed must NEVER resurrect a show the user unsubscribed mid-refresh.
        Assert.True(svc.Unsubscribe(loadedShow.Id));
        Assert.False(svc.UpsertShowIfSubscribed(loadedShow));
        Assert.DoesNotContain(svc.Document.Shows, s => s.Id == loadedShow.Id);

        // Launch-feed consumption guard ensures Back navigation or re-open won't re-add an unsubscribed fixture.
        Assert.True(svc.TryConsumeLaunchFeedPath(fixturePath));
        Assert.False(svc.TryConsumeLaunchFeedPath(fixturePath));

        // Locked write (mutex timeout) must fail closed and leave existing valid store bytes intact.
        byte[] validBeforeLock = File.ReadAllBytes(svc.StorePath);
        var lockedSvc = new PodcastService(kernel, prefs, mutexTimeout: TimeSpan.FromMilliseconds(100));
        Assert.True(lockedSvc.Load());
        using var held = new ManualResetEventSlim(false);
        using var release = new ManualResetEventSlim(false);
        var holder = Task.Run(() =>
        {
            using var m = new Mutex(false, lockedSvc.MutexName);
            Assert.True(m.WaitOne(TimeSpan.FromSeconds(5)));
            try
            {
                held.Set();
                release.Wait(TimeSpan.FromSeconds(5));
            }
            finally
            {
                m.ReleaseMutex();
            }
        });
        Assert.True(held.Wait(TimeSpan.FromSeconds(5)));
        try
        {
            Assert.False(lockedSvc.UpsertShow(loadedShow));
        }
        finally
        {
            release.Set();
            await holder;
        }
        Assert.Equal(validBeforeLock, File.ReadAllBytes(svc.StorePath));
        Assert.Empty(Directory.GetFiles(supportDir, "podcasts.json.*.tmp"));

        // Corrupt JSON must fail closed and preserve original bytes untouched!
        string corruptDir = Path.Combine(_tempDir, "podcast-corrupt");
        var corruptPrefs = new AppPreferencesStore(corruptDir);
        byte[] original = Encoding.UTF8.GetBytes("{invalid-json");
        File.WriteAllBytes(corruptPrefs.PodcastSubscriptionsPath, original);

        var corruptSvc = new PodcastService(kernel, corruptPrefs);
        Assert.False(corruptSvc.Load());
        Assert.True(corruptSvc.IsCorruptStore);
        Assert.False(corruptSvc.UpsertShow(loadedShow));
        Assert.Equal(original, File.ReadAllBytes(corruptPrefs.PodcastSubscriptionsPath));
    }

    [Fact]
    public void VideoWallService_SingleActiveAudio_AndCorruptJsonFailClosed()
    {
        string supportDir = Path.Combine(_tempDir, "wall-support");
        var prefs = new AppPreferencesStore(supportDir);
        prefs.Load();
        var wall = new VideoWallService(prefs);
        Assert.True(wall.Load());

        var tileA = wall.AddTile("Tile A", @"C:\Videos\a.mp4", "local")!;
        var tileB = wall.AddTile("Tile B", @"C:\Videos\b.mp4", "local")!;
        Assert.True(wall.IsTileAudioActive(tileA.Id));
        Assert.False(wall.IsTileAudioActive(tileB.Id));

        Assert.True(wall.SetActiveAudioTile(tileB.Id));
        Assert.False(wall.IsTileAudioActive(tileA.Id));
        Assert.True(wall.IsTileAudioActive(tileB.Id));

        Assert.True(wall.RemoveTile(tileB.Id));
        Assert.True(wall.IsTileAudioActive(tileA.Id));

        Assert.True(wall.SetLayout("2x3"));
        Assert.Equal("2x3", wall.Document.Layout);
        Assert.True(wall.SetLayout("invalid-layout"));
        Assert.Equal("2x2", wall.Document.Layout);

        // Corrupt JSON must fail closed
        string corruptDir = Path.Combine(_tempDir, "wall-corrupt");
        var corruptPrefs = new AppPreferencesStore(corruptDir);
        byte[] raw = Encoding.UTF8.GetBytes("null");
        File.WriteAllBytes(corruptPrefs.VideoWallLayoutPath, raw);
        var corruptWall = new VideoWallService(corruptPrefs);
        Assert.False(corruptWall.Load());
        Assert.True(corruptWall.IsCorruptStore);
        Assert.Null(corruptWall.AddTile("Nope", @"C:\Videos\c.mp4"));
        Assert.Equal(raw, File.ReadAllBytes(corruptPrefs.VideoWallLayoutPath));
    }

    [Fact]
    public async Task PlaybackCoordinator_TwoPhaseActivation_PausesBeforePublish_AndRejectsSuperseded()
    {
        var coord = new PlaybackCoordinator();
        var events = new List<string>();
        bool podcastActivated = false;
        int cinemaPauseCount = 0;
        int wallPauseCount = 0;
        var pauseEntered = new ManualResetEventSlim(false);
        var allowPauseFinish = new ManualResetEventSlim(false);

        coord.RegisterSource(new PlaybackSourceRegistration(
            PlaybackSourceKind.Cinema,
            pauseOrStop: () =>
            {
                int call = Interlocked.Increment(ref cinemaPauseCount);
                events.Add($"cinema:pause-{call}");
                if (call == 1)
                {
                    pauseEntered.Set();
                    allowPauseFinish.Wait(TimeSpan.FromSeconds(5));
                }
            },
            play: () => events.Add("cinema:play"),
            next: () => events.Add("cinema:next"),
            previous: () => events.Add("cinema:prev"),
            canNext: () => true,
            canPrevious: () => false));

        coord.RegisterSource(new PlaybackSourceRegistration(
            PlaybackSourceKind.Podcast,
            pauseOrStop: () => events.Add("podcast:pause"),
            play: () => events.Add("podcast:play")));

        coord.RegisterSource(new PlaybackSourceRegistration(
            PlaybackSourceKind.VideoWall,
            pauseOrStop: () =>
            {
                Interlocked.Increment(ref wallPauseCount);
                events.Add("wall:pause");
            },
            play: () => events.Add("wall:play")));

        Assert.True(coord.ActivateSource(PlaybackSourceKind.Cinema, "Film A", "HD"));
        Assert.True(coord.ActiveCapabilities.CanNext);
        Assert.False(coord.ActiveCapabilities.CanPrevious);

        // Start a delayed Podcast activation while Cinema pause #1 blocks in-flight.
        var podcastTask = Task.Run(() =>
        {
            podcastActivated = coord.ActivateSource(PlaybackSourceKind.Podcast, "Pod B", "Show");
        });
        Assert.True(pauseEntered.Wait(TimeSpan.FromSeconds(5)));

        // While Podcast is waiting on Cinema's pause, Podcast must NOT yet be published as active.
        Assert.NotEqual(PlaybackSourceKind.Podcast, coord.ActiveSource);
        Assert.False(coord.Snapshot.IsPlaying);

        // A newer VideoWall activation supersedes the in-flight Podcast activation deterministically
        // because Cinema pause #2 returns immediately while Podcast is still blocked in pause #1.
        bool wallWon = coord.ActivateSource(PlaybackSourceKind.VideoWall, "Tile C", "2x2");
        int wallPausesBeforeRelease = Volatile.Read(ref wallPauseCount);
        allowPauseFinish.Set();
        await podcastTask;

        Assert.True(wallWon);
        Assert.False(podcastActivated);
        Assert.Equal(PlaybackSourceKind.VideoWall, coord.ActiveSource);
        // Superseded Podcast activation must NEVER pause the winning VideoWall after it won!
        Assert.Equal(wallPausesBeforeRelease, Volatile.Read(ref wallPauseCount));
        Assert.False(coord.ActiveCapabilities.CanNext);
        Assert.False(coord.ActiveCapabilities.CanPrevious);

        Assert.True(coord.Pause());
        Assert.False(coord.Snapshot.IsPlaying);
        coord.ClearActiveSource(PlaybackSourceKind.VideoWall);
        Assert.Equal(PlaybackSourceKind.None, coord.ActiveSource);
    }

    [Fact]
    public void PlaylistHelper_AdvancesAndRewindsWithoutSelfClear()
    {
        var playlist = new List<string>();
        int idx = PlaylistHelper.ApplySelection(playlist, @"C:\Media\A.mp4", [@"C:\Media\A.mp4", @"C:\Media\B.mp4", @"C:\Media\C.mp4"]);
        Assert.Equal(0, idx);
        Assert.Equal(3, playlist.Count);

        // Passing the backing playlist instance itself must NEVER wipe items.
        idx = PlaylistHelper.ApplySelection(playlist, playlist[1], playlist);
        Assert.Equal(1, idx);
        Assert.Equal(3, playlist.Count);

        idx = PlaylistHelper.ApplySelection(playlist, playlist[2], incoming: null);
        Assert.Equal(2, idx);
        Assert.Equal(3, playlist.Count);

        idx = PlaylistHelper.ApplySelection(playlist, playlist[1], incoming: null);
        Assert.Equal(1, idx);
        Assert.Equal(3, playlist.Count);
    }

    [Fact]
    public void SingleEofOwner_AdvancesPlaylistExactlyOnceFromAToB()
    {
        var playlist = new List<string> { @"C:\Media\A.mp4", @"C:\Media\B.mp4", @"C:\Media\C.mp4" };
        int index = 0;
        int eofAdvanceCount = 0;
        var coord = new PlaybackCoordinator();
        coord.RegisterSource(new PlaybackSourceRegistration(
            PlaybackSourceKind.Cinema,
            pauseOrStop: () => { },
            next: () =>
            {
                eofAdvanceCount++;
                index++;
            },
            canNext: () => index + 1 < playlist.Count));

        Assert.True(coord.ActivateSource(PlaybackSourceKind.Cinema, "A", "HD", isPlaying: true, positionSeconds: 42));
        Func<bool> canNext = () => index + 1 < playlist.Count;
        Action nextHandler = () =>
        {
            eofAdvanceCount++;
            index++;
        };

        // Exercise the exact single-EOF helper called by AppServices.OnCinemaEof.
        Assert.True(PlaylistHelper.HandleCinemaEof(autoNextEpisode: true, canNext, nextHandler, coord));
        Assert.Equal(1, eofAdvanceCount);
        Assert.Equal(1, index); // Must land on B, never skip to C
        Assert.True(coord.Snapshot.IsPlaying);

        // When auto-next is disabled, EOF stops Cinema cleanly without advancing.
        Assert.False(PlaylistHelper.HandleCinemaEof(autoNextEpisode: false, canNext, nextHandler, coord));
        Assert.Equal(1, eofAdvanceCount);
        Assert.Equal(1, index);
        Assert.False(coord.Snapshot.IsPlaying);
        Assert.Equal(0, coord.Snapshot.PositionSeconds);

        // At end of playlist (canNext == false), EOF stops Cinema cleanly even with auto-next enabled.
        index = playlist.Count - 1;
        Assert.True(coord.ActivateSource(PlaybackSourceKind.Cinema, "C", "HD", isPlaying: true, positionSeconds: 99));
        Assert.False(PlaylistHelper.HandleCinemaEof(autoNextEpisode: true, canNext, nextHandler, coord));
        Assert.Equal(1, eofAdvanceCount);
        Assert.False(coord.Snapshot.IsPlaying);
        Assert.Equal(0, coord.Snapshot.PositionSeconds);
    }

    [Fact]
    public void AppPreferencesStore_NoLongerExposesUnusedSaveMethod()
    {
        var method = typeof(AppPreferencesStore).GetMethod("Save");
        Assert.Null(method);
    }

    [Fact]
    public void QuitProtectionPolicy_GuardsDoubleCtrlQAndAllowsMenuQuit()
    {
        var now = TimeSpan.FromSeconds(100);
        var policy = new QuitProtectionPolicy(TimeSpan.FromMilliseconds(1500), () => now);

        Assert.False(policy.IsArmed);
        Assert.Equal(QuitProtectionAction.HideToTrayAndArm, policy.HandleKeyboardQuit());
        Assert.True(policy.IsArmed);

        now += TimeSpan.FromMilliseconds(1200);
        Assert.Equal(QuitProtectionAction.QuitNow, policy.HandleKeyboardQuit());
        Assert.False(policy.IsArmed);

        Assert.Equal(QuitProtectionAction.HideToTrayAndArm, policy.HandleKeyboardQuit());
        now += TimeSpan.FromMilliseconds(1500);
        Assert.True(policy.IsArmed);
        now += TimeSpan.FromMilliseconds(1);
        Assert.False(policy.IsArmed);
        Assert.Equal(QuitProtectionAction.HideToTrayAndArm, policy.HandleKeyboardQuit());

        policy.Reset();
        Assert.False(policy.IsArmed);

        Assert.Equal(QuitProtectionAction.HideToTrayAndArm, policy.HandleKeyboardQuit());
        Assert.Equal(QuitProtectionAction.QuitNow, policy.HandleMenuQuit());
        Assert.False(policy.IsArmed);
    }

    [Fact]
    public void DockAnimationPreference_DefaultsTrueAndPersistsOptOut()
    {
        string dir = Path.Combine(_tempDir, "dock-anim-prefs");
        var store = new AppPreferencesStore(dir);
        store.Load();
        Assert.True(store.Current.DockAnimationEnabled);
        Assert.Equal("build_echo", store.Current.ResolveTrayAnimationStyle());

        // Legacy opt-out (without trayAnimationStyle) migrates cleanly to "off".
        Assert.True(store.Update(p =>
        {
            p.DockAnimationEnabled = false;
            p.TrayAnimationStyle = null;
        }));
        var reloaded = new AppPreferencesStore(dir);
        reloaded.Load();
        Assert.False(reloaded.Current.DockAnimationEnabled);
        Assert.Equal("off", reloaded.Current.ResolveTrayAnimationStyle());
        Assert.Equal("off", reloaded.Current.TrayAnimationStyle);

        // Explicit style selection persists and keeps DockAnimationEnabled synced.
        Assert.True(reloaded.Update(p =>
        {
            p.TrayAnimationStyle = "depth_shimmer";
            p.DockAnimationEnabled = true;
        }));
        var shimmerStore = new AppPreferencesStore(dir);
        shimmerStore.Load();
        Assert.Equal("depth_shimmer", shimmerStore.Current.TrayAnimationStyle);
        Assert.True(shimmerStore.Current.DockAnimationEnabled);
    }

    private static string? FindIconAssetPath(string fileName)
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir is not null)
        {
            string candidate = Path.Combine(dir.FullName, "Assets", "Icons", fileName);
            if (File.Exists(candidate))
            {
                return candidate;
            }
            string nested = Path.Combine(dir.FullName, "apps", "windows", "Assets", "Icons", fileName);
            if (File.Exists(nested))
            {
                return nested;
            }
            dir = dir.Parent;
        }
        return null;
    }

    [Fact]
    public void ReelFrameDecoder_DecodesBothCycle1AndCycle2TrayStrips()
    {
        string? cycle1Path = FindIconAssetPath("ScenaReelFrames.png");
        string? cycle2Path = FindIconAssetPath("ScenaTrayShimmerFrames.png");
        Assert.NotNull(cycle1Path);
        Assert.NotNull(cycle2Path);

        var cycle1Masks = ReelFrameDecoder.DecodeMaskFrames(File.ReadAllBytes(cycle1Path!), 32);
        var cycle2Masks = ReelFrameDecoder.DecodeMaskFrames(File.ReadAllBytes(cycle2Path!), 32);
        Assert.Equal(ReelFrameDecoder.FrameCount, cycle1Masks.Count);
        Assert.Equal(ReelFrameDecoder.FrameCount, cycle2Masks.Count);

        // Frame 0 of both strips must match (full B1 Solid Crisp 4-bar S).
        Assert.Equal(cycle1Masks[0], cycle2Masks[0]);

        foreach (var masks in new[] { cycle1Masks, cycle2Masks })
        {
            Assert.All(masks, m =>
            {
                Assert.Equal(32 * 32, m.Length);
                Assert.Contains(m, b => b > 0);
                // Top-left outer corner must stay transparent.
                Assert.Equal(0, m[0]);
            });

            var maskHashes = new HashSet<string>(StringComparer.Ordinal);
            foreach (var mask in masks)
            {
                maskHashes.Add(Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(mask)));
            }
            // Cycle 1 holds frames 19..23 at Solid Crisp (18 unique); Cycle 2 breathes symmetrically (13 unique).
            Assert.True(maskHashes.Count >= 8, $"Expected >= 8 distinct tray animation states, got {maskHashes.Count}");

            var trayDarkHashes = new HashSet<string>(StringComparer.Ordinal);
            var trayLightHashes = new HashSet<string>(StringComparer.Ordinal);
            foreach (int idx in new[] { 0, 6, 12, 18 })
            {
                byte[] trayDark = ReelFrameDecoder.RenderTrayBgra(masks[idx], 32, isDarkTheme: true);
                byte[] trayLight = ReelFrameDecoder.RenderTrayBgra(masks[idx], 32, isDarkTheme: false);
                Assert.Equal(32 * 32 * 4, trayDark.Length);
                Assert.Equal(0, trayDark[3]);
                Assert.Equal(0, trayLight[3]);
                Assert.False(trayDark.SequenceEqual(trayLight));
                trayDarkHashes.Add(Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(trayDark)));
                trayLightHashes.Add(Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(trayLight)));
            }
            Assert.True(trayDarkHashes.Count >= 2);
            Assert.True(trayLightHashes.Count >= 2);
        }
    }

    private sealed class StubHttpMessageHandler(Func<HttpRequestMessage, HttpResponseMessage> handler) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            Task.FromResult(handler(request));
    }

    [Fact]
    public async Task UpdateCheckerService_ComparesSemverValidatesUrlAndParsesRelease()
    {
        Assert.Equal(0, UpdateCheckerService.CompareSemver("0.1.2", "v0.1.2"));
        Assert.Equal(-1, UpdateCheckerService.CompareSemver("0.1.2", "v0.1.3"));
        Assert.Equal(-1, UpdateCheckerService.CompareSemver("0.1.2", "0.2.0"));
        Assert.Equal(1, UpdateCheckerService.CompareSemver("0.1.10", "0.1.9"));
        Assert.Equal(0, UpdateCheckerService.CompareSemver("bad", "v0.2.0"));
        Assert.Equal(-1, UpdateCheckerService.CompareSemver("0.1.2-win", "v0.1.2"));

        Assert.True(UpdateCheckerService.IsSafeReleaseUrl("https://github.com/xiaolai/scena/releases/tag/v0.2.0"));
        Assert.False(UpdateCheckerService.IsSafeReleaseUrl("http://github.com/xiaolai/scena/releases/tag/v0.2.0"));
        Assert.False(UpdateCheckerService.IsSafeReleaseUrl("https://evil.example.com/xiaolai/scena/releases/tag/v0.2.0"));
        Assert.False(UpdateCheckerService.IsSafeReleaseUrl("https://github.com/xiaolai/scena/releases/../evil"));
        Assert.False(UpdateCheckerService.IsSafeReleaseUrl("https://user:pass@github.com/xiaolai/scena/releases/tag/v0.2.0"));

        using var newerClient = new HttpClient(new StubHttpMessageHandler(_ =>
            new HttpResponseMessage(System.Net.HttpStatusCode.OK)
            {
                Content = new StringContent("""{"tag_name":"v0.2.0","html_url":"https://github.com/xiaolai/scena/releases/tag/v0.2.0"}"""),
            }));
        var newer = await UpdateCheckerService.CheckLatestReleaseAsync("0.1.2", "https://api.example.test/latest", newerClient);
        Assert.True(newer.Succeeded);
        Assert.True(newer.HasUpdate);
        Assert.Equal("v0.2.0", newer.TagName);

        using var sameClient = new HttpClient(new StubHttpMessageHandler(_ =>
            new HttpResponseMessage(System.Net.HttpStatusCode.OK)
            {
                Content = new StringContent("""{"tag_name":"v0.1.2","html_url":"https://github.com/xiaolai/scena/releases/tag/v0.1.2"}"""),
            }));
        var same = await UpdateCheckerService.CheckLatestReleaseAsync("0.1.2", "https://api.example.test/latest", sameClient);
        Assert.True(same.Succeeded);
        Assert.False(same.HasUpdate);

        using var evilClient = new HttpClient(new StubHttpMessageHandler(_ =>
            new HttpResponseMessage(System.Net.HttpStatusCode.OK)
            {
                Content = new StringContent("""{"tag_name":"v9.9.9","html_url":"https://evil.example.com/scena"}"""),
            }));
        var evil = await UpdateCheckerService.CheckLatestReleaseAsync("0.1.2", "https://api.example.test/latest", evilClient);
        Assert.False(evil.Succeeded);
    }

    [Fact]
    public void StreamStartupPolicyAndBandwidthMemoryWorkAcrossProfiles()
    {
        var localPlan = StreamStartupPolicy.Resolve(@"C:\media\movie.mp4", isShortForm: false, estimatedBitrateBps: 20_000_000);
        Assert.Equal(StreamStartupProfile.LocalFile, localPlan.Profile);
        Assert.False(localPlan.WaitToMinimizeStalling);
        Assert.Equal(0, localPlan.InitialCachePauseWaitSeconds);
        Assert.Equal(0, localPlan.PreferredForwardBufferSeconds);
        Assert.False(localPlan.MpvCacheEnabled);
        Assert.Equal("max", localPlan.MpvHlsBitrate);
        Assert.Equal(
            [("cache", "no"), ("cache-pause-initial", "no")],
            StreamStartupPolicy.GetMpvProperties(localPlan));

        var shortCold = StreamStartupPolicy.Resolve("https://cdn.example.com/a.m3u8", isShortForm: true, estimatedBitrateBps: null);
        Assert.Equal(StreamStartupProfile.RemoteShortForm, shortCold.Profile);
        Assert.False(shortCold.WaitToMinimizeStalling);
        Assert.Equal(0, shortCold.InitialCachePauseWaitSeconds);
        Assert.Equal(2.0, shortCold.PreferredForwardBufferSeconds);
        Assert.True(shortCold.MpvCacheEnabled);
        Assert.Equal("max", shortCold.MpvHlsBitrate);
        Assert.Equal("2500000", StreamStartupPolicy.Resolve("https://cdn.example.com/a.m3u8", isShortForm: true, 500_000).MpvHlsBitrate);
        Assert.Equal("7000000", StreamStartupPolicy.Resolve("https://cdn.example.com/a.m3u8", isShortForm: true, 10_000_000).MpvHlsBitrate);
        Assert.Equal("35000000", StreamStartupPolicy.Resolve("https://cdn.example.com/a.m3u8", isShortForm: true, 100_000_000).MpvHlsBitrate);

        var longCold = StreamStartupPolicy.Resolve("https://cdn.example.com/movie.m3u8", isShortForm: false, estimatedBitrateBps: null);
        Assert.Equal("max", longCold.MpvHlsBitrate);
        var longMid = StreamStartupPolicy.Resolve("https://cdn.example.com/movie.m3u8", isShortForm: false, 10_000_000);
        Assert.Equal(StreamStartupProfile.RemoteLongForm, longMid.Profile);
        Assert.True(longMid.WaitToMinimizeStalling);
        Assert.Equal(StreamStartupPolicy.StartupWaitCapSeconds, longMid.InitialCachePauseWaitSeconds);
        Assert.Equal(6.0, longMid.PreferredForwardBufferSeconds);
        Assert.Equal("7000000", longMid.MpvHlsBitrate);

        var longHigh = StreamStartupPolicy.Resolve("https://cdn.example.com/movie.m3u8", isShortForm: false, 20_000_000);
        Assert.Equal("max", longHigh.MpvHlsBitrate);
        Assert.Equal(
            [
                ("cache", "yes"),
                ("cache-secs", "15"),
                ("demuxer-readahead-secs", "10"),
                ("demuxer-max-bytes", "64MiB"),
                ("cache-pause", "yes"),
                ("cache-pause-initial", "yes"),
                ("cache-pause-wait", "1.2"),
                ("hls-bitrate", "max"),
            ],
            StreamStartupPolicy.GetMpvProperties(longHigh));

        string bwPath = Path.Combine(_tempDir, "bw-memory.json");
        var store = new BandwidthMemoryStore(bwPath);
        double t0 = 1_700_000_000.0;

        foreach (double bad in new[] { 0.0, -500.0, double.NaN, double.PositiveInfinity, 2_500_000_000.0 })
        {
            store.RecordSample("cdn.example.com", bad, t0, isPrivate: false);
        }
        store.RecordSample("cdn.example.com", 50_000_000, t0, isPrivate: true);
        Assert.Null(store.GetEstimatedBitrateBps("cdn.example.com", t0));

        // Steady-state throttled cache-speed filtering + 1.2s wall-clock release helper
        Assert.False(StreamStartupPolicy.ShouldRecordCacheSpeedSample(pausedForCache: false, hasObservedBufferState: true, bufferPercent: 100, bitsPerSecond: 5_000_000));
        Assert.False(StreamStartupPolicy.ShouldRecordCacheSpeedSample(pausedForCache: false, hasObservedBufferState: false, bufferPercent: 0, bitsPerSecond: 5_000_000));
        Assert.True(StreamStartupPolicy.ShouldRecordCacheSpeedSample(pausedForCache: true, hasObservedBufferState: true, bufferPercent: 100, bitsPerSecond: 5_000_000));
        Assert.True(StreamStartupPolicy.ShouldRecordCacheSpeedSample(pausedForCache: false, hasObservedBufferState: true, bufferPercent: 60, bitsPerSecond: 5_000_000));
        Assert.False(StreamStartupPolicy.ShouldReleaseStartupBufferWait(0.8, isRemote: true, hasRenderedFrame: false, pausedForCache: true, alreadyReleased: false));
        Assert.True(StreamStartupPolicy.ShouldReleaseStartupBufferWait(1.2, isRemote: true, hasRenderedFrame: false, pausedForCache: true, alreadyReleased: false));
        Assert.False(StreamStartupPolicy.ShouldReleaseStartupBufferWait(1.5, isRemote: true, hasRenderedFrame: true, pausedForCache: false, alreadyReleased: false));
        Assert.False(StreamStartupPolicy.ShouldReleaseStartupBufferWait(1.5, isRemote: true, hasRenderedFrame: false, pausedForCache: true, alreadyReleased: true));
        Assert.Equal(
            [("cache-pause-wait", "0"), ("cache-pause-initial", "no")],
            StreamStartupPolicy.StartupDeadlineReleaseProperties);

        store.RecordSample("CDN.Example.COM", 10_000_000, t0, isPrivate: false);
        store.RecordSample("cdn.example.com", 20_000_000, t0 + 2, isPrivate: false);
        Assert.Equal(1, store.PersistWriteCount);
        store.Flush(t0 + 3);
        Assert.Equal(2, store.PersistWriteCount);
        double? hostEst = store.GetEstimatedBitrateBps("cdn.example.com", t0 + 20);
        Assert.NotNull(hostEst);
        Assert.InRange(hostEst!.Value, 12_999_999, 13_000_001);

        // Distinct second host differentiates host-specific vs global EWMA lookup.
        store.RecordSample("beta.example.org", 30_000_000, t0 + 10, isPrivate: false);
        double? betaEst = store.GetEstimatedBitrateBps("beta.example.org", t0 + 20);
        Assert.NotNull(betaEst);
        Assert.InRange(betaEst!.Value, 29_999_999, 30_000_001);
        double expectedGlobal = (0.30 * 30_000_000) + (0.70 * 13_000_000);
        double? globalEst = store.GetEstimatedBitrateBps("unknown.example.net", t0 + 20);
        Assert.NotNull(globalEst);
        Assert.InRange(globalEst!.Value, expectedGlobal - 1, expectedGlobal + 1);

        var reloaded = new BandwidthMemoryStore(bwPath);
        double? persisted = reloaded.GetEstimatedBitrateBps("cdn.example.com", t0 + 30);
        Assert.NotNull(persisted);
        Assert.InRange(persisted!.Value, 12_999_999, 13_000_001);

        double? afterHostTtl = reloaded.GetEstimatedBitrateBps("cdn.example.com", t0 + 2 + StreamStartupPolicy.BandwidthDecayTtlSeconds);
        Assert.NotNull(afterHostTtl);
        Assert.InRange(afterHostTtl!.Value, expectedGlobal - 1, expectedGlobal + 1);
        Assert.Null(reloaded.GetEstimatedBitrateBps("cdn.example.com", t0 + 10 + StreamStartupPolicy.BandwidthDecayTtlSeconds));
        Assert.Null(reloaded.GetEstimatedBitrateBps("unknown.example.net", t0 + 10 + StreamStartupPolicy.BandwidthDecayTtlSeconds));

        // Next-queue remote preconnect helper
        string[] queue = ["https://a.example.com/1.mp4", "https://b.example.com/2.mp4"];
        Assert.Null(StreamStartupPolicy.ResolveNextQueuePreconnectUrl(queue, 0, positionSeconds: 60, durationSeconds: 100, isPrivate: false));
        Assert.Equal("https://b.example.com/2.mp4", StreamStartupPolicy.ResolveNextQueuePreconnectUrl(queue, 0, positionSeconds: 72, durationSeconds: 100, isPrivate: false));
        Assert.Null(StreamStartupPolicy.ResolveNextQueuePreconnectUrl(queue, 0, positionSeconds: 80, durationSeconds: 100, isPrivate: true));
    }

    private sealed class StubBytesHandler(byte[] payload) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var resp = new HttpResponseMessage(System.Net.HttpStatusCode.OK)
            {
                Content = new ByteArrayContent(payload),
            };
            return Task.FromResult(resp);
        }
    }

    [Fact]
    public async Task PodcastOfflineMatching_StreamingDownload_AndRefreshPreservation()
    {
        var prefs = new AppPreferencesStore(Path.Combine(_tempDir, "pod-offline"));
        prefs.Load();
        using var kernel = new CoreKernelService();
        var service = new PodcastService(kernel, prefs);
        var ep1 = new PodcastEpisode
        {
            Id = "ep-1",
            ShowId = "show-1",
            Title = "Offline Ep",
            AudioUrl = "https://cdn.example.com/ep1.mp3",
            Duration = 120,
        };
        var ep2 = new PodcastEpisode
        {
            Id = "ep-2",
            ShowId = "show-1",
            Title = "Streaming Ep",
            AudioUrl = "https://cdn.example.com/ep2.mp3",
            Duration = 180,
        };
        string dlPath = service.GetEpisodeDownloadPath(ep1);
        Assert.True(service.MatchesEpisodeSource(ep1, ep1.AudioUrl));
        Assert.True(service.MatchesEpisodeSource(ep1, dlPath));
        Assert.True(service.MatchesEpisodeSource(ep1, dlPath.ToUpperInvariant()));
        Assert.True(service.MatchesEpisodeSource(ep1, new Uri(dlPath).AbsoluteUri));
        Assert.False(service.MatchesEpisodeSource(ep1, ep2.AudioUrl));

        byte[] sampleAudio = new byte[128 * 1024];
        Random.Shared.NextBytes(sampleAudio);
        using var http = new HttpClient(new StubBytesHandler(sampleAudio));
        var (ok, localPath, err) = await service.DownloadEpisodeAsync(ep1, CancellationToken.None, http);
        Assert.True(ok, err);
        Assert.Equal(dlPath, localPath);
        Assert.Equal(sampleAudio, File.ReadAllBytes(dlPath));
        Assert.Empty(Directory.GetFiles(service.DownloadsDirectory, "*.tmp"));

        var initialShow = new PodcastShow
        {
            Id = "show-1",
            FeedUrl = "https://cdn.example.com/feed.xml",
            Title = "Show One",
            PlaybackSpeedOverride = 1.75,
            Episodes = [ep1, ep2],
        };
        Assert.True(service.UpsertShow(initialShow));

        // Feed refresh drops ep1 and resets PlaybackSpeedOverride to null; user state + downloaded ep1 must survive.
        var refreshed = new PodcastShow
        {
            Id = "show-1",
            FeedUrl = "https://cdn.example.com/feed.xml",
            Title = "Show One Updated",
            PlaybackSpeedOverride = null,
            Episodes = [ep2],
        };
        Assert.True(service.UpsertShowIfSubscribed(refreshed));
        var stored = Assert.Single(service.Document.Shows);
        Assert.Equal(1.75, stored.PlaybackSpeedOverride);
        Assert.Contains(stored.Episodes, e => e.Id == "ep-1");
        Assert.Contains(stored.Episodes, e => e.Id == "ep-2");
    }

    [Fact]
    public void CinemaEof_SleepAtEndOfItem_TakesPrecedenceOverAutoNext()
    {
        var coord = new PlaybackCoordinator();
        int nextCalls = 0;
        int pauseCalls = 0;
        coord.RegisterSource(new PlaybackSourceRegistration(
            PlaybackSourceKind.Cinema,
            pauseOrStop: () => pauseCalls++,
            next: () => nextCalls++,
            canNext: () => true));
        Assert.True(coord.ActivateSource(PlaybackSourceKind.Cinema, "Ep 1", "HD", isPlaying: true, positionSeconds: 50));

        bool advanced = PlaylistHelper.HandleCinemaEof(
            autoNextEpisode: true,
            canNext: () => true,
            nextHandler: () => nextCalls++,
            playback: coord,
            sleepAtEndOfItem: true,
            pauseHandler: () => pauseCalls++);

        Assert.False(advanced);
        Assert.Equal(0, nextCalls);
        Assert.Equal(1, pauseCalls);
        Assert.False(coord.Snapshot.IsPlaying);
        Assert.Equal(0, coord.Snapshot.PositionSeconds);
    }

    [Fact]
    public void UpdateCheckerService_ComparesPreReleaseSemverAccurately()
    {
        Assert.Equal(-1, UpdateCheckerService.CompareSemver("0.1.4-beta", "0.1.4"));
        Assert.Equal(1, UpdateCheckerService.CompareSemver("0.1.4", "0.1.4-beta"));
        Assert.Equal(-1, UpdateCheckerService.CompareSemver("0.1.4-alpha", "0.1.4-beta"));
        Assert.Equal(-1, UpdateCheckerService.CompareSemver("0.1.4-alpha.1", "0.1.4-alpha.2"));
        Assert.Equal(-1, UpdateCheckerService.CompareSemver("0.1.4-alpha.2", "0.1.4-alpha.10"));
        Assert.Equal(-1, UpdateCheckerService.CompareSemver("0.1.4-1", "0.1.4-alpha"));
        Assert.Equal(0, UpdateCheckerService.CompareSemver("0.1.4+build.1", "0.1.4+build.2"));
        Assert.False(string.IsNullOrWhiteSpace(UpdateCheckerService.CurrentVersion));
        Assert.NotEqual("0.1.2", UpdateCheckerService.CurrentVersion);
    }

    [Fact]
    public void BandwidthMemoryStore_WritesAtomicallyWithNoLeftoverTempFiles()
    {
        string dir = Path.Combine(_tempDir, "bw-atomic");
        string path = Path.Combine(dir, "bandwidth-memory.json");
        var store = new BandwidthMemoryStore(path);
        store.RecordSample("cdn.example.net", 10_000_000, nowEpochSec: 1_700_000_000);
        store.Flush(1_700_000_001);

        Assert.True(File.Exists(path));
        Assert.Empty(Directory.GetFiles(dir, "*.tmp"));
        var reloaded = new BandwidthMemoryStore(path);
        Assert.Equal(10_000_000, reloaded.GetEstimatedBitrateBps("cdn.example.net", 1_700_000_005));
    }

    public void Dispose()
    {
        try
        {
            Directory.Delete(_tempDir, recursive: true);
        }
        catch
        {
            // Ignore temp cleanup errors.
        }
    }
}

using Scena.Windows.Models;
using Scena.Windows.Services;
using Xunit;

namespace Scena.Windows.Tests;

public sealed class CraftC2WindowsTests
{
    [Fact]
    public void StreamingProviderMapper_ResolvesAliases_DeepLinks_AndDeduplicatesByOfferRank()
    {
        var nf = StreamingProviderMapper.MapRawProvider("Netflix", "rent", "Dune: Part Two");
        Assert.Equal("com.scenaplayer.plugin.netflix", nf.ScenaChannelPluginId);
        Assert.Equal("netflix", nf.SymbolKey);
        Assert.Contains("netflix.com/search?q=Dune", nf.WebUrl);

        var bilibili = StreamingProviderMapper.MapRawProvider("哔哩哔哩", "free", "三体");
        Assert.Equal("com.scenaplayer.plugin.bilibili", bilibili.ScenaChannelPluginId);
        Assert.Equal("bilibili", bilibili.SymbolKey);

        var maxHit = StreamingProviderMapper.MapRawProvider("HBO Max", "buy", "Severance");
        Assert.Equal("com.scenaplayer.plugin.max", maxHit.ScenaChannelPluginId);

        // Word-boundary prevents false positive "max" inside "Maximilian"
        Assert.Null(StreamingProviderMapper.FindMapping("Maximilian Stream"));

        var deduped = StreamingProviderMapper.DeduplicateAndSort(
        [
            StreamingProviderMapper.MapRawProvider("Netflix", "buy", "Heat"),
            StreamingProviderMapper.MapRawProvider("Netflix", "subscription", "Heat"),
            StreamingProviderMapper.MapRawProvider("Prime Video", "rent", "Heat"),
        ]);
        Assert.Equal(2, deduped.Count);
        Assert.Equal("Netflix", deduped[0].Name);
        Assert.Equal("subscription", deduped[0].OfferKind);
        Assert.Equal("Prime Video", deduped[1].Name);
    }

    [Fact]
    public void TmdbAndImdbSuggestionParsers_ExtractCandidatesAndProviders()
    {
        const string tmdbSearchJson = """
            {"results":[{"id":693134,"title":"Dune: Part Two","release_date":"2024-02-27","poster_path":"/abc.jpg","vote_average":8.3}]}
            """;
        var candidates = TMDbClient.ParseSearchJson(tmdbSearchJson, "movie");
        Assert.Single(candidates);
        Assert.Equal(693134, candidates[0].TmdbId);
        Assert.Equal(2024, candidates[0].Year);
        Assert.Equal("https://image.tmdb.org/t/p/w342/abc.jpg", candidates[0].PosterUrl);

        const string providersJson = """
            {"results":{"US":{"link":"https://www.themoviedb.org/movie/693134/watch","flatrate":[{"provider_name":"Max"},{"provider_name":"Netflix"}],"rent":[{"provider_name":"Amazon Prime Video"}]}}}
            """;
        var providers = TMDbClient.ParseWatchProvidersJson(providersJson, "US", "Dune: Part Two");
        Assert.Equal(3, providers.Count);
        Assert.Contains(providers, p => p.Name == "Max" && p.OfferKind == "subscription");
        Assert.Contains(providers, p => p.Name == "Prime Video" && p.OfferKind == "rent");

        const string imdbJson = """
            {"d":[{"id":"tt15239678","l":"Dune: Part Two","y":2024,"qid":"movie","i":{"imageUrl":"https://m.media-amazon.com/images/dune.jpg"}}]}
            """;
        var imdbHits = IMDbSuggestionClient.ParseJson(imdbJson);
        Assert.Single(imdbHits);
        Assert.Equal("tt15239678", imdbHits[0].ImdbId);
        Assert.Equal("movie", imdbHits[0].MediaType);
    }

    [Fact]
    public void DoubanPoliteClient_ParsesSuggest_DetectsCaptcha_AndTripsBreaker()
    {
        Assert.True(DoubanPoliteClient.ContainsCaptchaMarker("https://sec.douban.com/challenge"));
        Assert.True(DoubanPoliteClient.ContainsCaptchaMarker("<title>登录</title>"));
        Assert.False(DoubanPoliteClient.ContainsCaptchaMarker("[{\"id\":\"1292052\",\"title\":\"Shawshank\"}]"));

        var parsed = DoubanPoliteClient.ParseSuggestJson(
            """[{"id":"1292052","title":"肖申克的救赎","rating":"9.7","votes":2900000}]""",
            "肖申克的救赎");
        Assert.NotNull(parsed);
        Assert.Equal("1292052", parsed!.Value.Id);
        Assert.Equal(9.7, parsed.Value.Rating);

        Assert.True(IMDbDatasetDownloader.IsWeeklyRefreshDue(null, exists: true));
        Assert.False(IMDbDatasetDownloader.IsWeeklyRefreshDue(
            DateTimeOffset.UtcNow.AddDays(-2).ToString("O"),
            exists: true));
        Assert.True(IMDbDatasetDownloader.IsWeeklyRefreshDue(
            DateTimeOffset.UtcNow.AddDays(-8).ToString("O"),
            exists: true));
    }

    [Fact]
    public void WebChannelMediaIdentityParser_ExtractsJsonLdAndFallbackTitle()
    {
        var ch = new ChannelInfo
        {
            Slug = "netflix",
            Category = "international",
            Section = ChannelSection.Watching,
            Descriptor = new WebChannelDescriptor { Name = "Netflix", HistoryPatterns = ["/watch/"] },
        };
        const string payload = """
            {
              "href": "https://www.netflix.com/watch/80057281",
              "jsonLDBlocks": ["{\"@type\":\"TVSeries\",\"name\":\"Stranger Things (2016)\",\"sameAs\":[\"https://www.imdb.com/title/tt4574334/\"]}"],
              "domWatchProviders": [{"name":"Netflix","offer":"subscription","href":"https://www.netflix.com/title/80057281"}]
            }
            """;
        var id = WebChannelMediaIdentityParser.Parse(payload, ch, "https://www.netflix.com/watch/80057281");
        Assert.NotNull(id);
        Assert.Equal("tv", id!.Kind);
        Assert.Equal("Stranger Things", id.Title);
        Assert.Equal(2016, id.Year);
        Assert.Equal("tt4574334", id.ImdbId);
        Assert.Single(id.WatchProviders);

        Assert.Equal("tt1375666", RatingsUrlHelper.ExtractImdbId("https://www.imdb.com/title/tt1375666/?ref_=nv"));
        Assert.Equal("1.4M", ContextualRatingState.FormatVoteCount(1_400_000));
        Assert.Equal("24.5K", ContextualRatingState.FormatVoteCount(24_500));
    }

    [Fact]
    public void WallLayoutHelper_ComputesTrue74x26StageRail_Crossfade_AndHeatmapPeaks()
    {
        var frames = WallLayoutHelper.ComputeFrames(4, "stageRail", canvasWidth: 1030, canvasHeight: 600, heroIndex: 0, gutter: 10);
        Assert.Equal(4, frames.Count);
        Assert.True(frames[0].IsHero);
        Assert.InRange(frames[0].Rect.Width / 1000.0, 0.739, 0.741);
        Assert.InRange(frames[1].Rect.Width / 1000.0, 0.259, 0.261);
        Assert.Equal(frames[1].Rect.X, frames[2].Rect.X);
        Assert.True(frames[2].Rect.Y > frames[1].Rect.Y);
        Assert.True(frames[3].Rect.Y > frames[2].Rect.Y);

        var (out0, in0) = WallLayoutHelper.ComputeCrossfadeVolumes(0.0, 100.0);
        var (outHalf, inHalf) = WallLayoutHelper.ComputeCrossfadeVolumes(0.5, 100.0);
        var (out1, in1) = WallLayoutHelper.ComputeCrossfadeVolumes(1.0, 100.0);
        Assert.Equal(100.0, out0);
        Assert.Equal(0.0, in0);
        Assert.InRange(outHalf, 70.0, 71.5);
        Assert.InRange(inHalf, 70.0, 71.5);
        Assert.Equal(0.0, out1);
        Assert.Equal(100.0, in1);

        const string infoJson = """
            {"heatmap":[{"start_time":0,"end_time":10,"value":0.2},{"start_time":10,"end_time":20,"value":0.85},{"start_time":20,"end_time":30,"value":0.4}]}
            """;
        var pts = WallLayoutHelper.ParseHeatmapJson(infoJson);
        Assert.Equal(3, pts.Count);
        Assert.Equal(10.0, WallLayoutHelper.FindFirstPeakSeconds(pts));
        Assert.Equal(10.0, WallLayoutHelper.PickRandomHeatPointSeconds(pts, seed: 42));
        var curve = WallLayoutHelper.BuildCurveCoordinates(pts, 200, 22);
        Assert.Equal(3, curve.Count);
        Assert.True(curve[1].Y < curve[0].Y);
    }

    [Fact]
    public void AudioDspPresets_Builds10BandCustomEqLavfiChain_AndClampsGains()
    {
        Assert.Equal(10, AudioDspPresets.Frequencies.Length);
        Assert.Equal(10, AudioDspPresets.FrequencyLabels.Length);
        Assert.Equal(string.Empty, AudioDspPresets.BuildCustomBandsFilterString([6, 3, 0, 0, 0, 0, 0, 0, 0, 0], enabled: false));

        double[] custom = [18.0, 0, 0, 0, 3.5, 0, 0, 0, 0, -20.0];
        string af = AudioDspPresets.BuildCustomBandsFilterString(custom, enabled: true);
        Assert.Contains("equalizer=f=31.25:t=q:w=1.414:g=12.0", af);
        Assert.Contains("equalizer=f=500:t=q:w=1.414:g=3.5", af);
        Assert.Contains("equalizer=f=16000:t=q:w=1.414:g=-12.0", af);
        Assert.DoesNotContain("f=62.5:", af);

        string presetAf = AudioDspPresets.BuildFilterString("cinema", enabled: true);
        Assert.Contains("equalizer=f=31.25:", presetAf);
        Assert.Contains("equalizer=f=16000:", presetAf);
    }

    [Fact]
    public void WebChannelSessionPool_EnforcesCap_EvictsLeastRecentlyUsed_AndParsesDarkTheme()
    {
        var pool = new WebChannelSessionPool<string>(maxSessions: 3);
        Assert.Empty(pool.Put("youtube", "s-yt"));
        Assert.Empty(pool.Put("netflix", "s-nf"));
        Assert.Empty(pool.Put("twitch", "s-tw"));
        Assert.Equal(3, pool.Count);

        // Touch youtube so netflix becomes LRU
        Assert.True(pool.TryGet("youtube", out var yt));
        Assert.Equal("s-yt", yt);
        Assert.Equal(["youtube", "twitch", "netflix"], pool.GetKeysMostRecentFirst());

        var evicted = pool.Put("bilibili", "s-bili");
        Assert.Single(evicted);
        Assert.Equal("netflix", evicted[0].Key);
        Assert.Equal("s-nf", evicted[0].Session);
        Assert.Equal(3, pool.Count);

        var drained = pool.DrainAll();
        Assert.Equal(3, drained.Count);
        Assert.Equal(0, pool.Count);

        const string manifest = """
            {"webChannel":{"darkTheme":{"colorScheme":"dark","localStorage":{"twilight.theme":"1"},"cookies":[{"name":"PREF","value":"f6=400","mergeSeparator":"&","skipIfContains":["f6="]}]}}}
            """;
        var spec = WebChannelDarkThemeHelper.ParseManifestJson(manifest);
        Assert.NotNull(spec);
        Assert.Equal("dark", spec!.ColorScheme);
        Assert.Equal("1", spec.LocalStorage["twilight.theme"]);
        Assert.Single(spec.Cookies);
        Assert.Contains("twilight.theme", WebChannelDarkThemeHelper.BuildInjectionScript(spec, isDarkTheme: true));
        Assert.Null(WebChannelDarkThemeHelper.BuildInjectionScript(spec, isDarkTheme: false));
    }

    [Fact]
    public void WallCrossfadeTracker_InterruptWithMuteAllOrSwitch_MutesSupersededTilesAndBlocksStaleComplete()
    {
        var tileA = new object();
        var tileB = new object();
        var tileC = new object();
        var tracker = new WallCrossfadeTracker<object>();

        long gen1 = tracker.Begin(tileA, tileB);
        Assert.True(tracker.IsActive);

        // Switching A->B then immediately to C (crossfade B->C) must return A to be muted right away.
        var toMuteForSwitch = tracker.CancelAndCollectSuperseded(keepUnmuted: tileB);
        Assert.Single(toMuteForSwitch);
        Assert.Same(tileA, toMuteForSwitch[0]);
        Assert.False(tracker.TryComplete(gen1));
        Assert.False(tracker.IsActive);

        // Interrupting B->C with Mute All (keepUnmuted: null) must return BOTH B and C.
        long gen2 = tracker.Begin(tileB, tileC);
        var toMuteForMuteAll = tracker.CancelAndCollectSuperseded(keepUnmuted: null);
        Assert.Equal(2, toMuteForMuteAll.Count);
        Assert.Contains(tileB, toMuteForMuteAll);
        Assert.Contains(tileC, toMuteForMuteAll);
        Assert.False(tracker.TryComplete(gen2));

        // Normal completion clears tracker cleanly.
        long gen3 = tracker.Begin(tileA, tileC);
        Assert.True(tracker.TryComplete(gen3));
        Assert.False(tracker.IsActive);
        Assert.Empty(tracker.CancelAndCollectSuperseded(keepUnmuted: null));
    }

    [Fact]
    public void WallTileHostReconciler_RejectsRecreatedTileWithSameId()
    {
        var oldTile = new object();
        var recreatedTile = new object();
        Assert.True(WallTileHostReconciler.CanReuseHost(oldTile, oldTile));
        Assert.False(WallTileHostReconciler.CanReuseHost(oldTile, recreatedTile));
        Assert.False(WallTileHostReconciler.CanReuseHost(null, recreatedTile));
    }

    [Fact]
    public void WebChannelSessionRatingState_IsolatesSessions_ClearsOnInvalidate_AndRejectsStaleResults()
    {
        var sessionA = new WebChannelSessionRatingState();
        var sessionB = new WebChannelSessionRatingState();

        var (genA1, ctsA1) = sessionA.BeginLookup();
        var (genB1, ctsB1) = sessionB.BeginLookup();

        // Starting a background lookup on session B must NOT cancel session A.
        Assert.False(ctsA1.IsCancellationRequested);
        Assert.True(sessionA.CanCommit(genA1, ctsA1));
        Assert.True(sessionB.CanCommit(genB1, ctsB1));

        // Navigating to an ineligible page on session A cancels pending lookup and rejects stale commit.
        sessionA.Invalidate();
        Assert.True(ctsA1.IsCancellationRequested);
        Assert.False(sessionA.CanCommit(genA1, ctsA1));
        Assert.True(sessionB.CanCommit(genB1, ctsB1));

        // Superseding lookup on session B invalidates genB1 cleanly.
        var (genB2, ctsB2) = sessionB.BeginLookup();
        Assert.True(ctsB1.IsCancellationRequested);
        Assert.False(sessionB.CanCommit(genB1, ctsB1));
        Assert.True(sessionB.CanCommit(genB2, ctsB2));
    }

    [Fact]
    public void WebChannelDarkThemeRegistration_ReplacesScriptIdsAndRejectsStaleAsyncCommit()
    {
        var reg = new WebChannelDarkThemeRegistration();

        var (g1, prev1) = reg.BeginReconcile();
        Assert.Null(prev1);
        Assert.True(reg.TryCommit(g1, "script-dark-1"));
        Assert.Equal("script-dark-1", reg.ScriptId);

        // Theme switch dark->light returns old ID so caller removes it.
        var (g2, prev2) = reg.BeginReconcile();
        Assert.Equal("script-dark-1", prev2);
        Assert.True(reg.TryCommit(g2, null));
        Assert.Null(reg.ScriptId);

        // Race: g3 starts, then g4 supersedes before g3 finishes registering.
        var (g3, _) = reg.BeginReconcile();
        var (g4, _) = reg.BeginReconcile();
        Assert.False(reg.TryCommit(g3, "script-stale"));
        Assert.True(reg.TryCommit(g4, "script-dark-4"));
        Assert.Equal("script-dark-4", reg.ScriptId);

        Assert.Equal("script-dark-4", reg.TakeForDispose());
        Assert.Null(reg.ScriptId);
    }

    [Fact]
    public void WebChannelAudioPolicy_EnforcesSingleAudibleSession()
    {
        Assert.True(WebChannelAudioPolicy.ShouldAllowPlaybackReport("com.scenaplayer.plugin.youtube", "com.scenaplayer.plugin.youtube"));
        Assert.False(WebChannelAudioPolicy.ShouldAllowPlaybackReport("com.scenaplayer.plugin.youtube", "com.scenaplayer.plugin.twitch"));
        Assert.False(WebChannelAudioPolicy.ShouldAllowPlaybackReport(null, "com.scenaplayer.plugin.twitch"));

        Assert.True(WebChannelAudioPolicy.ResolveEffectiveMute(userMuted: false, isActiveSession: false));
        Assert.True(WebChannelAudioPolicy.ResolveEffectiveMute(userMuted: true, isActiveSession: true));
        Assert.False(WebChannelAudioPolicy.ResolveEffectiveMute(userMuted: false, isActiveSession: true));
    }

    [Fact]
    public void WebChannelSignOutScope_PrefersLivePooledProfileModeOverChangedPreferences()
    {
        // Live session on SharedDefault, then user toggled Isolated ON in Settings before recreation -> MUST stay domain-scoped shared clear!
        Assert.True(WebChannelSignOutScope.ResolveIsShared(
            WebChannelProfileMode.SharedDefault, prefIsSecret: false, prefIsIsolated: true));
        // Live session on SharedSecret, then user toggled Isolated ON -> MUST stay domain-scoped shared clear!
        Assert.True(WebChannelSignOutScope.ResolveIsShared(
            WebChannelProfileMode.SharedSecret, prefIsSecret: false, prefIsIsolated: true));
        // Live session on Isolated, then user toggled Isolated OFF -> MUST wipe the live isolated profile!
        Assert.False(WebChannelSignOutScope.ResolveIsShared(
            WebChannelProfileMode.Isolated, prefIsSecret: false, prefIsIsolated: false));
        // Unpooled (null live mode) uses current preferences.
        Assert.False(WebChannelSignOutScope.ResolveIsShared(null, prefIsSecret: false, prefIsIsolated: true));
        Assert.True(WebChannelSignOutScope.ResolveIsShared(null, prefIsSecret: true, prefIsIsolated: false));
        Assert.True(WebChannelSignOutScope.ResolveIsShared(null, prefIsSecret: false, prefIsIsolated: false));
    }
}

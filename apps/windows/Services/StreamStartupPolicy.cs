using System.Globalization;

namespace Scena.Windows.Services;

public enum StreamStartupProfile
{
    LocalFile,
    RemoteShortForm,
    RemoteLongForm,
}

public sealed record StreamStartupPlan(
    StreamStartupProfile Profile,
    bool WaitToMinimizeStalling,
    double InitialCachePauseWaitSeconds,
    double PreferredForwardBufferSeconds,
    bool MpvCacheEnabled,
    string MpvHlsBitrate,
    double? WarmStartBitrateBps);

public static class VideoOutputRecoveryPolicy
{
    public const int MaxRecoveryAttemptsPerLoad = 2;

    public static bool ShouldRecover(
        bool isVideoMode,
        bool isLoaded,
        bool isPaused,
        bool hasRenderContext,
        long currentVid,
        bool voConfigured,
        int attemptsUsed)
    {
        if (!isVideoMode || !isLoaded || isPaused || !hasRenderContext)
        {
            return false;
        }
        if (attemptsUsed >= MaxRecoveryAttemptsPerLoad)
        {
            return false;
        }
        return currentVid <= 0 || !voConfigured;
    }
}

public static class StreamStartupPolicy
{
    public const double StartupWaitCapSeconds = 1.2;
    public const int SpinnerDelayMilliseconds = 400;
    public const double BandwidthDecayTtlSeconds = 86_400.0;
    public const double EwmaAlpha = 0.30;
    public const double WarmStartSafetyFactor = 0.70;
    public const double MinWarmStartBitrateBps = 2_500_000.0;
    public const double MaxWarmStartBitrateBps = 35_000_000.0;
    public const double MaxValidSampleBitrateBps = 2_000_000_000.0;
    public const double HighBitrateMaxThresholdBps = 12_000_000.0;
    public const double NextQueuePreconnectLeadSeconds = 30.0;
    public const double BandwidthPersistIntervalSeconds = 5.0;
    public const string GlobalBandwidthKey = "__global__";

    public static bool ShouldRecordCacheSpeedSample(bool pausedForCache, bool hasObservedBufferState, int bufferPercent, double bitsPerSecond)
    {
        if (!double.IsFinite(bitsPerSecond) || bitsPerSecond <= 0 || bitsPerSecond > MaxValidSampleBitrateBps)
        {
            return false;
        }
        return pausedForCache || (hasObservedBufferState && bufferPercent < 100);
    }

    public static bool ShouldReleaseStartupBufferWait(double elapsedSeconds, bool isRemote, bool hasRenderedFrame, bool pausedForCache, bool alreadyReleased)
    {
        if (!isRemote || alreadyReleased || !double.IsFinite(elapsedSeconds) || elapsedSeconds < StartupWaitCapSeconds)
        {
            return false;
        }
        return pausedForCache || !hasRenderedFrame;
    }

    public static IReadOnlyList<(string Name, string Value)> StartupDeadlineReleaseProperties { get; } =
    [
        ("cache-pause-wait", "0"),
        ("cache-pause-initial", "no"),
    ];

    public static string? ResolveNextQueuePreconnectUrl(
        IReadOnlyList<string> playlist,
        int playlistIndex,
        double positionSeconds,
        double durationSeconds,
        bool isPrivate)
    {
        if (isPrivate
            || durationSeconds <= 0
            || !double.IsFinite(positionSeconds)
            || !double.IsFinite(durationSeconds)
            || (durationSeconds - positionSeconds) > NextQueuePreconnectLeadSeconds
            || playlistIndex < 0
            || playlistIndex + 1 >= playlist.Count)
        {
            return null;
        }
        string next = playlist[playlistIndex + 1];
        return IsRemoteHttpUri(next) ? next.Trim() : null;
    }

    public static bool IsRemoteHttpUri(string? pathOrUri)
    {
        if (string.IsNullOrWhiteSpace(pathOrUri))
        {
            return false;
        }
        string trimmed = pathOrUri.Trim();
        return trimmed.StartsWith("http://", StringComparison.OrdinalIgnoreCase)
            || trimmed.StartsWith("https://", StringComparison.OrdinalIgnoreCase);
    }

    public static string? ExtractHost(string? pathOrUri)
    {
        if (!IsRemoteHttpUri(pathOrUri))
        {
            return null;
        }
        return Uri.TryCreate(pathOrUri!.Trim(), UriKind.Absolute, out Uri? uri)
            ? NormalizeHost(uri.Host)
            : null;
    }

    public static double? ComputeWarmStartBitrate(double? estimatedBitrateBps)
    {
        if (estimatedBitrateBps is not { } est || !double.IsFinite(est) || est <= 0)
        {
            return null;
        }
        double scaled = est * WarmStartSafetyFactor;
        return Math.Clamp(scaled, MinWarmStartBitrateBps, MaxWarmStartBitrateBps);
    }

    public static StreamStartupPlan Resolve(string? pathOrUri, bool isShortForm = false, double? estimatedBitrateBps = null)
    {
        if (!IsRemoteHttpUri(pathOrUri))
        {
            return new StreamStartupPlan(
                StreamStartupProfile.LocalFile,
                WaitToMinimizeStalling: false,
                InitialCachePauseWaitSeconds: 0,
                PreferredForwardBufferSeconds: 0,
                MpvCacheEnabled: false,
                MpvHlsBitrate: "max",
                WarmStartBitrateBps: null);
        }

        double? warmStart = ComputeWarmStartBitrate(estimatedBitrateBps);
        if (isShortForm)
        {
            string hls = warmStart is { } sw
                ? ((long)Math.Round(sw)).ToString(CultureInfo.InvariantCulture)
                : "max";
            return new StreamStartupPlan(
                StreamStartupProfile.RemoteShortForm,
                WaitToMinimizeStalling: false,
                InitialCachePauseWaitSeconds: 0,
                PreferredForwardBufferSeconds: 2.0,
                MpvCacheEnabled: true,
                MpvHlsBitrate: hls,
                WarmStartBitrateBps: warmStart);
        }

        string longHls = warmStart is { } lw
            ? (lw >= HighBitrateMaxThresholdBps ? "max" : ((long)Math.Round(lw)).ToString(CultureInfo.InvariantCulture))
            : "max";
        return new StreamStartupPlan(
            StreamStartupProfile.RemoteLongForm,
            WaitToMinimizeStalling: true,
            InitialCachePauseWaitSeconds: StartupWaitCapSeconds,
            PreferredForwardBufferSeconds: 6.0,
            MpvCacheEnabled: true,
            MpvHlsBitrate: longHls,
            WarmStartBitrateBps: warmStart);
    }

    public static IReadOnlyList<(string Name, string Value)> GetMpvProperties(StreamStartupPlan plan)
    {
        if (!plan.MpvCacheEnabled)
        {
            return
            [
                ("cache", "no"),
                ("cache-pause-initial", "no"),
            ];
        }
        string waitStr = Math.Max(0, plan.InitialCachePauseWaitSeconds).ToString("0.0", CultureInfo.InvariantCulture);
        return
        [
            ("cache", "yes"),
            ("cache-secs", "15"),
            ("demuxer-readahead-secs", "10"),
            ("demuxer-max-bytes", "64MiB"),
            ("cache-pause", "yes"),
            ("cache-pause-initial", "yes"),
            ("cache-pause-wait", waitStr),
            ("hls-bitrate", plan.MpvHlsBitrate),
        ];
    }

    internal static string? NormalizeHost(string? host)
    {
        if (string.IsNullOrWhiteSpace(host))
        {
            return null;
        }
        string norm = host.Trim().ToLowerInvariant();
        return norm.Length == 0 ? null : norm;
    }
}

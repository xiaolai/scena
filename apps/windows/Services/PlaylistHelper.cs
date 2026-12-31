using Scena.Windows.Models;

namespace Scena.Windows.Services;

/// <summary>
/// Pure helper guarding playlist updates against self-clearing when callers pass the active list back in.
/// </summary>
public static class PlaylistHelper
{
    public static int ApplySelection(
        List<string> playlist,
        string mediaPath,
        IReadOnlyList<string>? incoming)
    {
        if (incoming is not null && incoming.Count > 0 && !ReferenceEquals(incoming, playlist))
        {
            var copy = incoming.ToList();
            playlist.Clear();
            playlist.AddRange(copy);
            int idx = playlist.FindIndex(p => string.Equals(p, mediaPath, StringComparison.OrdinalIgnoreCase));
            if (idx < 0)
            {
                playlist.Insert(0, mediaPath);
                return 0;
            }
            return idx;
        }

        int existingIdx = playlist.FindIndex(p => string.Equals(p, mediaPath, StringComparison.OrdinalIgnoreCase));
        if (existingIdx >= 0)
        {
            return existingIdx;
        }

        playlist.Clear();
        playlist.Add(mediaPath);
        return 0;
    }

    /// <summary>
    /// Single EOF owner dispatch for Cinema playback: sleep-at-end always takes precedence over
    /// auto-next; otherwise advances to the next episode when enabled and available, or stops Cinema.
    /// </summary>
    internal static bool HandleCinemaEof(
        bool autoNextEpisode,
        Func<bool>? canNext,
        Action? nextHandler,
        PlaybackCoordinator playback,
        bool sleepAtEndOfItem = false,
        Action? pauseHandler = null)
    {
        bool canAdvance = autoNextEpisode && nextHandler is not null && (canNext?.Invoke() ?? false);
        var kernel = CoreKernelService.Shared;
        string action;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("playback.handle_eof", new
            {
                sleepAtEndOfItem,
                autoNextEpisode = canAdvance,
                loopEnabled = false,
                playlistLength = canAdvance ? 2 : 1,
                currentIndex = 0,
            });
            action = data.GetProperty("action").GetString() ?? "stop";
        }
        else
        {
            action = sleepAtEndOfItem ? "sleepPause" : (canAdvance ? "advance" : "stop");
        }
        if (action == "sleepPause")
        {
            pauseHandler?.Invoke();
            playback.ReportStopped(PlaybackSourceKind.Cinema);
            return false;
        }
        if (action == "advance" && nextHandler is not null)
        {
            nextHandler();
            return true;
        }
        playback.ReportStopped(PlaybackSourceKind.Cinema);
        return false;
    }

    public static (double EffectiveFadeSec, double WaitBeforeFadeSec, double[] Steps) ComputeSleepFade(
        double totalSeconds,
        double initialVolume,
        double fadeDurationSeconds = 5.0,
        int fadeSteps = 20)
    {
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("playback.sleep_fade", new
            {
                totalSeconds,
                initialVolume,
                fadeDurationSeconds,
                fadeSteps,
                shouldFade = true,
            });
            return (
                data.GetProperty("effectiveFadeSeconds").GetDouble(),
                data.GetProperty("waitBeforeFadeSeconds").GetDouble(),
                [.. data.GetProperty("steps").EnumerateArray().Select(e => e.GetDouble())]);
        }
        double eff = totalSeconds >= fadeDurationSeconds * 2 ? fadeDurationSeconds : Math.Min(fadeDurationSeconds, totalSeconds * 0.5);
        double wait = Math.Max(0, totalSeconds - eff);
        double[] steps = [.. Enumerable.Range(1, Math.Max(1, fadeSteps)).Select(i => Math.Max(0, initialVolume * (1.0 - (double)i / Math.Max(1, fadeSteps))))];
        return (eff, wait, steps);
    }
}

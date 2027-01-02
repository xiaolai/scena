using Scena.Windows.Models;

namespace Scena.Windows.Services;

public sealed class PlaybackSourceRegistration
{
    public PlaybackSourceKind Kind { get; }
    public Action PauseOrStop { get; }
    public Action? Play { get; }
    public Action? TogglePlayPause { get; }
    public Action? Next { get; }
    public Action? Previous { get; }
    public Func<bool>? CanNext { get; }
    public Func<bool>? CanPrevious { get; }

    public PlaybackSourceRegistration(
        PlaybackSourceKind kind,
        Action pauseOrStop,
        Action? play = null,
        Action? togglePlayPause = null,
        Action? next = null,
        Action? previous = null,
        Func<bool>? canNext = null,
        Func<bool>? canPrevious = null)
    {
        Kind = kind;
        PauseOrStop = pauseOrStop;
        Play = play;
        TogglePlayPause = togglePlayPause;
        Next = next;
        Previous = previous;
        CanNext = canNext;
        CanPrevious = canPrevious;
    }
}

public readonly record struct PlaybackCapabilities(
    bool CanPlay,
    bool CanPause,
    bool CanNext,
    bool CanPrevious);

/// <summary>
/// Thread-safe strict mutual-exclusion coordinator across Cinema, Podcast, WebChannel, and VideoWall.
/// Uses two-phase activation so every other source finishes pausing before the new source is published,
/// and superseded concurrent activations fail closed without hijacking playback state.
/// </summary>
public sealed class PlaybackCoordinator
{
    private readonly object _gate = new();
    private readonly Dictionary<PlaybackSourceKind, PlaybackSourceRegistration> _sources = [];
    private long _activationGeneration;
    private PlaybackSnapshot _snapshot = new(
        SourceKind: PlaybackSourceKind.None,
        Title: "Scena",
        Subtitle: "Nothing playing",
        ArtworkUri: null,
        IsPlaying: false,
        PositionSeconds: 0,
        DurationSeconds: 0,
        VolumePercent: 100,
        Speed: 1.0);

    public event EventHandler<PlaybackSnapshot>? StateChanged;
    public event EventHandler<PlaybackSourceKind>? ActiveSourceChanged;
    public Func<bool>? ShouldAutoPauseOthers { get; set; }

    public PlaybackSnapshot Snapshot
    {
        get
        {
            lock (_gate)
            {
                return _snapshot;
            }
        }
    }

    public PlaybackSourceKind ActiveSource
    {
        get
        {
            lock (_gate)
            {
                return _snapshot.SourceKind;
            }
        }
    }

    public PlaybackCapabilities ActiveCapabilities
    {
        get
        {
            lock (_gate)
            {
                if (_snapshot.SourceKind == PlaybackSourceKind.None
                    || !_sources.TryGetValue(_snapshot.SourceKind, out var reg))
                {
                    return new PlaybackCapabilities(false, false, false, false);
                }
                bool canPlay = reg.Play is not null || reg.TogglePlayPause is not null;
                bool canNext = reg.Next is not null && (reg.CanNext?.Invoke() ?? true);
                bool canPrev = reg.Previous is not null && (reg.CanPrevious?.Invoke() ?? true);
                return new PlaybackCapabilities(canPlay, true, canNext, canPrev);
            }
        }
    }

    public void RegisterSource(PlaybackSourceRegistration registration)
    {
        if (registration.Kind == PlaybackSourceKind.None)
        {
            return;
        }
        PlaybackSnapshot snap;
        bool isActive;
        lock (_gate)
        {
            _sources[registration.Kind] = registration;
            isActive = _snapshot.SourceKind == registration.Kind;
            snap = _snapshot;
        }
        if (isActive)
        {
            StateChanged?.Invoke(this, snap);
        }
    }

    public void UnregisterSource(PlaybackSourceKind kind)
    {
        PlaybackSnapshot? notifyStopped = null;
        lock (_gate)
        {
            _sources.Remove(kind);
            if (_snapshot.SourceKind == kind)
            {
                Interlocked.Increment(ref _activationGeneration);
                _snapshot = BuildEmptySnapshot(_snapshot);
                notifyStopped = _snapshot;
            }
        }
        if (notifyStopped is not null)
        {
            ActiveSourceChanged?.Invoke(this, PlaybackSourceKind.None);
            StateChanged?.Invoke(this, notifyStopped);
        }
    }

    /// <summary>
    /// Clears active media metadata when the active source deletes or permanently unloads its content.
    /// </summary>
    public void ClearActiveSource(PlaybackSourceKind kind)
    {
        PlaybackSnapshot? notifyCleared = null;
        lock (_gate)
        {
            if (_snapshot.SourceKind != kind)
            {
                return;
            }
            Interlocked.Increment(ref _activationGeneration);
            _snapshot = BuildEmptySnapshot(_snapshot);
            notifyCleared = _snapshot;
        }
        ActiveSourceChanged?.Invoke(this, PlaybackSourceKind.None);
        StateChanged?.Invoke(this, notifyCleared);
    }

    /// <summary>
    /// Two-phase strict mutual exclusion:
    /// 1. Reserve a monotonic activation generation and snapshot all other registered sources to pause.
    /// 2. Synchronously invoke every other source's <c>PauseOrStop</c> callback outside the lock.
    /// 3. Re-acquire lock; only publish <paramref name="kind"/> if no newer activation superseded it.
    /// Callers must only start playback when this method returns <c>true</c>.
    /// </summary>
    public bool ActivateSource(
        PlaybackSourceKind kind,
        string title,
        string? subtitle = null,
        string? artworkUri = null,
        bool isPlaying = true,
        double positionSeconds = 0,
        double durationSeconds = 0,
        double? volumePercent = null,
        double? speed = null)
    {
        if (kind == PlaybackSourceKind.None)
        {
            return false;
        }

        long gen;
        bool autoPauseOthers = ShouldAutoPauseOthers?.Invoke() ?? true;
        List<Action> toStop = [];
        lock (_gate)
        {
            gen = Interlocked.Increment(ref _activationGeneration);
            if (autoPauseOthers)
            {
                foreach (var (otherKind, reg) in _sources)
                {
                    if (otherKind != kind)
                    {
                        toStop.Add(reg.PauseOrStop);
                    }
                }
                // Mark outgoing source paused immediately before invoking external callbacks.
                if (_snapshot.SourceKind != kind && _snapshot.IsPlaying)
                {
                    _snapshot = _snapshot with { IsPlaying = false };
                }
            }
        }

        foreach (var stop in toStop)
        {
            // Abort immediately if superseded so a late activation never pauses the new winner.
            if (Volatile.Read(ref _activationGeneration) != gen)
            {
                return false;
            }
            try
            {
                stop();
            }
            catch
            {
                // Keep mutual exclusion resilient even if one source tears down late.
            }
        }

        PlaybackSnapshot nextSnapshot;
        bool sourceChanged;
        lock (_gate)
        {
            if (Volatile.Read(ref _activationGeneration) != gen)
            {
                return false;
            }

            sourceChanged = _snapshot.SourceKind != kind;
            _snapshot = new PlaybackSnapshot(
                SourceKind: kind,
                Title: string.IsNullOrWhiteSpace(title) ? "Scena" : title,
                Subtitle: subtitle ?? string.Empty,
                ArtworkUri: artworkUri,
                IsPlaying: isPlaying,
                PositionSeconds: Math.Max(0, double.IsFinite(positionSeconds) ? positionSeconds : 0),
                DurationSeconds: Math.Max(0, double.IsFinite(durationSeconds) ? durationSeconds : 0),
                VolumePercent: volumePercent.HasValue && double.IsFinite(volumePercent.Value)
                    ? Math.Clamp(volumePercent.Value, 0, 200)
                    : _snapshot.VolumePercent,
                Speed: speed.HasValue && double.IsFinite(speed.Value)
                    ? Math.Clamp(speed.Value, MpvPlayerService.MinSpeed, MpvPlayerService.MaxSpeed)
                    : _snapshot.Speed);
            nextSnapshot = _snapshot;
        }

        if (sourceChanged)
        {
            ActiveSourceChanged?.Invoke(this, kind);
        }
        StateChanged?.Invoke(this, nextSnapshot);
        return true;
    }

    public void UpdateState(
        PlaybackSourceKind kind,
        bool? isPlaying = null,
        string? title = null,
        string? subtitle = null,
        string? artworkUri = null,
        double? positionSeconds = null,
        double? durationSeconds = null,
        double? volumePercent = null,
        double? speed = null)
    {
        PlaybackSnapshot? updated = null;
        lock (_gate)
        {
            if (_snapshot.SourceKind != kind)
            {
                return;
            }
            _snapshot = _snapshot with
            {
                IsPlaying = isPlaying ?? _snapshot.IsPlaying,
                Title = title is not null ? (string.IsNullOrWhiteSpace(title) ? _snapshot.Title : title) : _snapshot.Title,
                Subtitle = subtitle ?? _snapshot.Subtitle,
                ArtworkUri = artworkUri ?? _snapshot.ArtworkUri,
                PositionSeconds = positionSeconds.HasValue && double.IsFinite(positionSeconds.Value)
                    ? Math.Max(0, positionSeconds.Value)
                    : _snapshot.PositionSeconds,
                DurationSeconds = durationSeconds.HasValue && double.IsFinite(durationSeconds.Value)
                    ? Math.Max(0, durationSeconds.Value)
                    : _snapshot.DurationSeconds,
                VolumePercent = volumePercent.HasValue && double.IsFinite(volumePercent.Value)
                    ? Math.Clamp(volumePercent.Value, 0, 200)
                    : _snapshot.VolumePercent,
                Speed = speed.HasValue && double.IsFinite(speed.Value)
                    ? Math.Clamp(speed.Value, MpvPlayerService.MinSpeed, MpvPlayerService.MaxSpeed)
                    : _snapshot.Speed,
            };
            updated = _snapshot;
        }

        StateChanged?.Invoke(this, updated);
    }

    public void ReportPaused(PlaybackSourceKind kind)
    {
        UpdateState(kind, isPlaying: false);
    }

    public void ReportStopped(PlaybackSourceKind kind)
    {
        PlaybackSnapshot? updated = null;
        lock (_gate)
        {
            if (_snapshot.SourceKind != kind)
            {
                return;
            }
            _snapshot = _snapshot with
            {
                IsPlaying = false,
                PositionSeconds = 0,
            };
            updated = _snapshot;
        }
        StateChanged?.Invoke(this, updated);
    }

    public void PauseAll()
    {
        List<Action> stops;
        PlaybackSnapshot updated;
        lock (_gate)
        {
            Interlocked.Increment(ref _activationGeneration);
            stops = _sources.Values.Select(v => v.PauseOrStop).ToList();
            _snapshot = _snapshot with { IsPlaying = false };
            updated = _snapshot;
        }
        foreach (var stop in stops)
        {
            try
            {
                stop();
            }
            catch
            {
                // Ignore teardown failure.
            }
        }
        StateChanged?.Invoke(this, updated);
    }

    public bool TogglePlayPause()
    {
        PlaybackSourceRegistration? reg;
        bool isPlaying;
        PlaybackSourceKind active;
        lock (_gate)
        {
            active = _snapshot.SourceKind;
            if (!_sources.TryGetValue(active, out reg))
            {
                return false;
            }
            isPlaying = _snapshot.IsPlaying;
        }

        if (reg.TogglePlayPause is not null)
        {
            reg.TogglePlayPause();
            return true;
        }
        if (isPlaying)
        {
            return Pause();
        }
        if (reg.Play is not null)
        {
            return Play();
        }
        return false;
    }

    public bool Play()
    {
        PlaybackSourceRegistration? reg;
        PlaybackSourceKind active;
        PlaybackSnapshot? updated = null;
        lock (_gate)
        {
            active = _snapshot.SourceKind;
            if (!_sources.TryGetValue(active, out reg) || reg.Play is null)
            {
                return false;
            }
        }
        reg.Play();
        lock (_gate)
        {
            if (_snapshot.SourceKind == active)
            {
                _snapshot = _snapshot with { IsPlaying = true };
                updated = _snapshot;
            }
        }
        if (updated is not null)
        {
            StateChanged?.Invoke(this, updated);
        }
        return true;
    }

    public bool Pause()
    {
        PlaybackSourceRegistration? reg;
        PlaybackSourceKind active;
        PlaybackSnapshot? updated = null;
        lock (_gate)
        {
            active = _snapshot.SourceKind;
            if (!_sources.TryGetValue(active, out reg))
            {
                return false;
            }
        }
        reg.PauseOrStop();
        lock (_gate)
        {
            if (_snapshot.SourceKind == active)
            {
                _snapshot = _snapshot with { IsPlaying = false };
                updated = _snapshot;
            }
        }
        if (updated is not null)
        {
            StateChanged?.Invoke(this, updated);
        }
        return true;
    }

    public bool Next()
    {
        PlaybackSourceRegistration? reg;
        lock (_gate)
        {
            if (!_sources.TryGetValue(_snapshot.SourceKind, out reg)
                || reg.Next is null
                || (reg.CanNext is not null && !reg.CanNext()))
            {
                return false;
            }
        }
        reg.Next();
        return true;
    }

    public bool Previous()
    {
        PlaybackSourceRegistration? reg;
        lock (_gate)
        {
            if (!_sources.TryGetValue(_snapshot.SourceKind, out reg)
                || reg.Previous is null
                || (reg.CanPrevious is not null && !reg.CanPrevious()))
            {
                return false;
            }
        }
        reg.Previous();
        return true;
    }

    private static PlaybackSnapshot BuildEmptySnapshot(PlaybackSnapshot current) => new(
        SourceKind: PlaybackSourceKind.None,
        Title: "Scena",
        Subtitle: "Nothing playing",
        ArtworkUri: null,
        IsPlaying: false,
        PositionSeconds: 0,
        DurationSeconds: 0,
        VolumePercent: current.VolumePercent,
        Speed: current.Speed);
}

public readonly record struct SmtcResolvedTarget(
    bool ShouldClear,
    PlaybackSourceKind EffectiveSourceKind,
    bool EffectiveIsPlaying);

/// <summary>
/// Thin pure helper delegating OS Now Playing / SMTC ownership arbitration to Rust core
/// <c>audio_session.arbitrate_now_playing</c>.
/// </summary>
public static class NowPlayingArbitrationHelper
{
    internal static ArbitrateNowPlayingResponse ArbitrateWithoutCore(ArbitrateNowPlayingRequest request)
    {
        // Keep Cinema SMTC functional under -AllowMissingCore (#64).
        if (request.CinemaIsPlaying)
        {
            return new ArbitrateNowPlayingResponse(
                Owner: AudioSessionNowPlayingOwners.Cinema,
                OwnerChannelId: null,
                PlaybackState: AudioSessionPlaybackStates.Playing,
                ShouldClearNativeCenter: false);
        }
        if (request.CinemaHasItem && !request.WebChannelAudiblePlaying && !request.WallAudiblePlaying)
        {
            return new ArbitrateNowPlayingResponse(
                Owner: AudioSessionNowPlayingOwners.Cinema,
                OwnerChannelId: null,
                PlaybackState: AudioSessionPlaybackStates.Paused,
                ShouldClearNativeCenter: false);
        }
        return new ArbitrateNowPlayingResponse(
            Owner: AudioSessionNowPlayingOwners.None,
            OwnerChannelId: null,
            PlaybackState: AudioSessionPlaybackStates.Stopped,
            ShouldClearNativeCenter: true);
    }

    public static ArbitrateNowPlayingResponse Arbitrate(
        ArbitrateNowPlayingRequest request,
        AudioSessionCoreClient? client = null)
    {
        if (client is null)
        {
            if (!CoreKernelService.Shared.IsAvailable)
            {
                return ArbitrateWithoutCore(request);
            }
            client = new AudioSessionCoreClient(CoreKernelService.Shared);
        }
        return client.ArbitrateNowPlaying(request);
    }

    /// <summary>
    /// Preserves native SMTC ownership for active (or uncontested paused) Podcast playback
    /// because Rust <c>arbitrate_now_playing</c> does not model the Podcast source directly.
    /// </summary>
    public static bool ShouldClearNativeCenter(
        PlaybackSnapshot snapshot,
        ArbitrateNowPlayingResponse arbitration)
    {
        if (!arbitration.ShouldClearNativeCenter)
        {
            return false;
        }

        if (snapshot.SourceKind == PlaybackSourceKind.Podcast)
        {
            bool competingSourcePlaying =
                arbitration.PlaybackState == AudioSessionPlaybackStates.Playing
                && arbitration.Owner is AudioSessionNowPlayingOwners.WebChannel or AudioSessionNowPlayingOwners.Wall;
            return competingSourcePlaying;
        }

        return true;
    }

    /// <summary>
    /// Honors Rust arbitration owner/state so SMTC does not publish a stale Podcast or WebChannel snapshot
    /// when arbitration selected Cinema (#54, #63).
    /// </summary>
    public static SmtcResolvedTarget ResolveSmtcTarget(
        PlaybackSnapshot snapshot,
        ArbitrateNowPlayingResponse arbitration)
    {
        if (ShouldClearNativeCenter(snapshot, arbitration))
        {
            return new SmtcResolvedTarget(true, PlaybackSourceKind.None, false);
        }

        if (arbitration.Owner == AudioSessionNowPlayingOwners.Cinema
            && !arbitration.ShouldClearNativeCenter)
        {
            return new SmtcResolvedTarget(
                ShouldClear: false,
                EffectiveSourceKind: PlaybackSourceKind.Cinema,
                EffectiveIsPlaying: arbitration.PlaybackState == AudioSessionPlaybackStates.Playing);
        }

        return new SmtcResolvedTarget(
            ShouldClear: false,
            EffectiveSourceKind: snapshot.SourceKind,
            EffectiveIsPlaying: snapshot.IsPlaying);
    }
}

using Microsoft.UI.Dispatching;
using Scena.Windows.Models;
using Windows.Media;

namespace Scena.Windows.Services;

/// <summary>
/// Integrates Scena's active playback source with Windows 11 SystemMediaTransportControls (SMTC)
/// for unpackaged WinUI 3 apps via <see cref="SystemMediaTransportControlsInterop.GetForWindow"/>.
/// </summary>
public sealed class SmtcService : IDisposable
{
    private readonly PlaybackCoordinator _coordinator;
    private readonly DispatcherQueue? _dispatcherQueue;
    private readonly Func<ArbitrateNowPlayingRequest>? _getArbitrationInput;
    private readonly AudioSessionCoreClient? _audioSessionClient;
    private SystemMediaTransportControls? _controls;
    private string? _lastThumbnailUri;
    private bool _disposed;

    public bool IsActive => _controls is not null;

    public SmtcService(
        IntPtr hwnd,
        PlaybackCoordinator coordinator,
        DispatcherQueue? dispatcherQueue = null,
        Func<ArbitrateNowPlayingRequest>? getArbitrationInput = null,
        AudioSessionCoreClient? audioSessionClient = null)
    {
        _coordinator = coordinator;
        _dispatcherQueue = dispatcherQueue;
        _getArbitrationInput = getArbitrationInput;
        _audioSessionClient = audioSessionClient;

        try
        {
            _controls = SystemMediaTransportControlsInterop.GetForWindow(hwnd);
            if (_controls is not null)
            {
                _controls.IsEnabled = true;
                _controls.IsPlayEnabled = false;
                _controls.IsPauseEnabled = false;
                _controls.IsNextEnabled = false;
                _controls.IsPreviousEnabled = false;
                _controls.PlaybackStatus = MediaPlaybackStatus.Stopped;
                _controls.ButtonPressed += OnButtonPressed;
                _controls.PlaybackPositionChangeRequested += OnSeekRequested;
                _coordinator.StateChanged += OnPlaybackStateChanged;
                ApplySnapshot(_coordinator.Snapshot);
            }
        }
        catch (Exception ex)
        {
            System.Diagnostics.Debug.WriteLine($"SMTC init skipped: {ex.Message}");
            _controls = null;
        }
    }

    private void OnSeekRequested(SystemMediaTransportControls sender, PlaybackPositionChangeRequestedEventArgs args)
    {
        double targetSeconds = args.RequestedPlaybackPosition.TotalSeconds;
        if (!double.IsFinite(targetSeconds) || targetSeconds < 0) return;
        void Dispatch()
        {
            switch (_coordinator.Snapshot.SourceKind)
            {
                case PlaybackSourceKind.Cinema:
                    App.Services.CinemaPlayer.Seek(targetSeconds);
                    break;
                case PlaybackSourceKind.Podcast:
                    App.Services.PodcastPlayer.Seek(targetSeconds);
                    break;
            }
        }
        if (_dispatcherQueue is not null && !_dispatcherQueue.HasThreadAccess)
            _dispatcherQueue.TryEnqueue(Dispatch);
        else
            Dispatch();
    }

    private void OnButtonPressed(SystemMediaTransportControls sender, SystemMediaTransportControlsButtonPressedEventArgs args)
    {
        void Dispatch()
        {
            switch (args.Button)
            {
                case SystemMediaTransportControlsButton.Play:
                    _coordinator.Play();
                    break;
                case SystemMediaTransportControlsButton.Pause:
                    _coordinator.Pause();
                    break;
                case SystemMediaTransportControlsButton.Next:
                    _coordinator.Next();
                    break;
                case SystemMediaTransportControlsButton.Previous:
                    _coordinator.Previous();
                    break;
            }
        }

        if (_dispatcherQueue is not null && !_dispatcherQueue.HasThreadAccess)
        {
            _dispatcherQueue.TryEnqueue(Dispatch);
        }
        else
        {
            Dispatch();
        }
    }

    private void OnPlaybackStateChanged(object? sender, PlaybackSnapshot snapshot)
    {
        if (_disposed || _controls is null)
        {
            return;
        }

        if (_dispatcherQueue is not null && !_dispatcherQueue.HasThreadAccess)
        {
            _dispatcherQueue.TryEnqueue(() => ApplySnapshot(snapshot));
        }
        else
        {
            ApplySnapshot(snapshot);
        }
    }

    public void Refresh()
    {
        if (_disposed || _controls is null)
        {
            return;
        }
        var snapshot = _coordinator.Snapshot;
        if (_dispatcherQueue is not null && !_dispatcherQueue.HasThreadAccess)
        {
            _dispatcherQueue.TryEnqueue(() => ApplySnapshot(snapshot));
        }
        else
        {
            ApplySnapshot(snapshot);
        }
    }

    private void ApplySnapshot(PlaybackSnapshot snapshot)
    {
        if (_controls is null || _disposed)
        {
            return;
        }

        try
        {
            var updater = _controls.DisplayUpdater;
            if (_getArbitrationInput is not null)
            {
                var arb = NowPlayingArbitrationHelper.Arbitrate(_getArbitrationInput(), _audioSessionClient);
                if (NowPlayingArbitrationHelper.ShouldClearNativeCenter(snapshot, arb))
                {
                    _controls.IsPlayEnabled = false;
                    _controls.IsPauseEnabled = false;
                    _controls.IsNextEnabled = false;
                    _controls.IsPreviousEnabled = false;
                    _controls.PlaybackStatus = MediaPlaybackStatus.Stopped;
                    updater.ClearAll();
                    updater.Update();
                    _lastThumbnailUri = null;
                    return;
                }
            }

            var caps = _coordinator.ActiveCapabilities;
            _controls.IsPlayEnabled = caps.CanPlay;
            _controls.IsPauseEnabled = caps.CanPause;
            _controls.IsNextEnabled = caps.CanNext;
            _controls.IsPreviousEnabled = caps.CanPrevious;

            _controls.PlaybackStatus = snapshot.SourceKind == PlaybackSourceKind.None
                ? MediaPlaybackStatus.Stopped
                : (snapshot.IsPlaying ? MediaPlaybackStatus.Playing : MediaPlaybackStatus.Paused);
            if (snapshot.SourceKind == PlaybackSourceKind.Podcast)
            {
                updater.Type = MediaPlaybackType.Music;
                updater.MusicProperties.Title = snapshot.Title;
                updater.MusicProperties.Artist = snapshot.Subtitle;
            }
            else if (snapshot.SourceKind != PlaybackSourceKind.None)
            {
                updater.Type = MediaPlaybackType.Video;
                updater.VideoProperties.Title = snapshot.Title;
                updater.VideoProperties.Subtitle = snapshot.Subtitle;
            }
            else
            {
                updater.ClearAll();
                _lastThumbnailUri = null;
            }

            if (snapshot.SourceKind != PlaybackSourceKind.None
                && !string.Equals(snapshot.ArtworkUri, _lastThumbnailUri, StringComparison.OrdinalIgnoreCase))
            {
                string? art = snapshot.ArtworkUri;
                _lastThumbnailUri = art;
                if (!string.IsNullOrWhiteSpace(art)
                    && Uri.TryCreate(art, UriKind.Absolute, out var artUri)
                    && string.Equals(artUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
                {
                    updater.Thumbnail = global::Windows.Storage.Streams.RandomAccessStreamReference.CreateFromUri(artUri);
                }
                else if (!string.IsNullOrWhiteSpace(art) && File.Exists(art))
                {
                    updater.Thumbnail = null;
                    _ = ApplyLocalThumbnailAsync(art);
                }
                else
                {
                    updater.Thumbnail = null;
                }
            }
            updater.Update();

            if (snapshot.DurationSeconds > 0 && double.IsFinite(snapshot.DurationSeconds))
            {
                var timeline = new SystemMediaTransportControlsTimelineProperties
                {
                    StartTime = TimeSpan.Zero,
                    MinSeekTime = TimeSpan.Zero,
                    Position = TimeSpan.FromSeconds(Math.Clamp(snapshot.PositionSeconds, 0, snapshot.DurationSeconds)),
                    EndTime = TimeSpan.FromSeconds(snapshot.DurationSeconds),
                    MaxSeekTime = TimeSpan.FromSeconds(snapshot.DurationSeconds),
                };
                _controls.UpdateTimelineProperties(timeline);
            }
        }
        catch
        {
            // Ignore transient WinRT media metadata update errors during shutdown.
        }
    }

    private async Task ApplyLocalThumbnailAsync(string filePath)
    {
        try
        {
            string fullPath = Path.GetFullPath(filePath);
            var file = await global::Windows.Storage.StorageFile.GetFileFromPathAsync(fullPath);
            var thumb = global::Windows.Storage.Streams.RandomAccessStreamReference.CreateFromFile(file);

            void Apply()
            {
                if (_disposed || _controls is null) return;
                if (!string.Equals(_lastThumbnailUri, filePath, StringComparison.OrdinalIgnoreCase)) return;
                try
                {
                    _controls.DisplayUpdater.Thumbnail = thumb;
                    _controls.DisplayUpdater.Update();
                }
                catch { }
            }

            if (_dispatcherQueue is not null && !_dispatcherQueue.HasThreadAccess)
                _dispatcherQueue.TryEnqueue(Apply);
            else
                Apply();
        }
        catch
        {
            // Ignore unreadable or transient local artwork files.
        }
    }

    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }
        _disposed = true;
        _coordinator.StateChanged -= OnPlaybackStateChanged;
        if (_controls is not null)
        {
            _controls.ButtonPressed -= OnButtonPressed;
            _controls.PlaybackPositionChangeRequested -= OnSeekRequested;
            _controls.IsEnabled = false;
            _controls = null;
        }
    }
}

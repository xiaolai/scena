using System.Diagnostics;
using System.Globalization;

namespace Scena.Windows.Services;

/// <summary>
/// Bounded LRU scrub-bar frame thumbnail extractor running in the background via <c>ffmpeg</c>.
/// Throttles rapid hover events and fails closed to <c>null</c> (timestamp-only bubble) when
/// <c>ffmpeg</c> is absent, the source is remote/unreadable, or extraction times out.
/// </summary>
public sealed class ScrubThumbnailService : IDisposable
{
    public const int DefaultMaxCacheEntries = 64;
    public const int DefaultThrottleMs = 120;
    public const int DefaultWidthPx = 160;
    public const int MaxThumbnailBytes = 2 * 1024 * 1024;

    private sealed record CacheKey(string MediaPath, int BucketSeconds);

    private readonly int _maxEntries;
    private readonly int _throttleMs;
    private readonly Func<string, double, CancellationToken, Task<byte[]?>> _extractor;
    private readonly object _cacheLock = new();
    private readonly Dictionary<CacheKey, LinkedListNode<(CacheKey Key, byte[] Bytes)>> _map = new();
    private readonly LinkedList<(CacheKey Key, byte[] Bytes)> _lru = new();
    private readonly SemaphoreSlim _workerGate = new(1, 1);

    private CancellationTokenSource? _pendingCts;
    private bool _disposed;

    public int CachedCount
    {
        get
        {
            lock (_cacheLock)
            {
                return _map.Count;
            }
        }
    }

    public ScrubThumbnailService(
        int maxEntries = DefaultMaxCacheEntries,
        int throttleMs = DefaultThrottleMs,
        Func<string, double, CancellationToken, Task<byte[]?>>? extractorOverride = null)
    {
        _maxEntries = Math.Max(4, maxEntries);
        _throttleMs = Math.Max(0, throttleMs);
        _extractor = extractorOverride ?? ExtractJpegViaFfmpegAsync;
    }

    public static int ComputeBucketSeconds(double positionSeconds, double durationSeconds)
    {
        if (!double.IsFinite(positionSeconds) || positionSeconds < 0)
        {
            return 0;
        }
        double step = durationSeconds > 0 && double.IsFinite(durationSeconds)
            ? Math.Max(2.0, Math.Round(durationSeconds / 120.0))
            : 2.0;
        int idx = (int)Math.Floor(positionSeconds / step);
        return (int)Math.Round(idx * step);
    }

    public bool TryGetCached(string mediaPath, int bucketSeconds, out byte[]? jpegBytes)
    {
        jpegBytes = null;
        if (string.IsNullOrWhiteSpace(mediaPath))
        {
            return false;
        }
        var key = new CacheKey(NormalizeKey(mediaPath), bucketSeconds);
        lock (_cacheLock)
        {
            if (!_map.TryGetValue(key, out var node))
            {
                return false;
            }
            _lru.Remove(node);
            _lru.AddFirst(node);
            jpegBytes = node.Value.Bytes;
            return true;
        }
    }

    public async Task<byte[]?> RequestThumbnailAsync(
        string? mediaPath,
        double positionSeconds,
        double durationSeconds,
        CancellationToken externalCt = default)
    {
        if (_disposed || string.IsNullOrWhiteSpace(mediaPath) || !IsLocalFileSource(mediaPath))
        {
            return null;
        }

        int bucket = ComputeBucketSeconds(positionSeconds, durationSeconds);
        if (TryGetCached(mediaPath, bucket, out byte[]? cached))
        {
            return cached;
        }

        CancellationTokenSource? previous;
        CancellationTokenSource current = CancellationTokenSource.CreateLinkedTokenSource(externalCt);
        lock (_cacheLock)
        {
            previous = _pendingCts;
            _pendingCts = current;
        }
        if (previous is not null)
        {
            try { previous.Cancel(); } catch { }
            try { previous.Dispose(); } catch { }
        }

        try
        {
            if (_throttleMs > 0)
            {
                await Task.Delay(_throttleMs, current.Token).ConfigureAwait(false);
            }

            if (TryGetCached(mediaPath, bucket, out cached))
            {
                return cached;
            }

            await _workerGate.WaitAsync(current.Token).ConfigureAwait(false);
            try
            {
                if (current.Token.IsCancellationRequested || _disposed)
                {
                    return null;
                }
                if (TryGetCached(mediaPath, bucket, out cached))
                {
                    return cached;
                }

                byte[]? extracted = await _extractor(mediaPath, bucket, current.Token).ConfigureAwait(false);
                if (extracted is { Length: > 0 })
                {
                    StoreCached(mediaPath, bucket, extracted);
                }
                return extracted;
            }
            finally
            {
                _workerGate.Release();
            }
        }
        catch (OperationCanceledException)
        {
            return null;
        }
        catch
        {
            return null;
        }
    }

    public void StoreCached(string mediaPath, int bucketSeconds, byte[] bytes)
    {
        if (string.IsNullOrWhiteSpace(mediaPath) || bytes.Length == 0)
        {
            return;
        }
        var key = new CacheKey(NormalizeKey(mediaPath), bucketSeconds);
        lock (_cacheLock)
        {
            if (_map.TryGetValue(key, out var existing))
            {
                existing.Value = (key, bytes);
                _lru.Remove(existing);
                _lru.AddFirst(existing);
                return;
            }
            var node = _lru.AddFirst((key, bytes));
            _map[key] = node;
            while (_lru.Count > _maxEntries)
            {
                var tail = _lru.Last;
                if (tail is null) break;
                _lru.RemoveLast();
                _map.Remove(tail.Value.Key);
            }
        }
    }

    public void Clear()
    {
        CancellationTokenSource? pending;
        lock (_cacheLock)
        {
            pending = _pendingCts;
            _pendingCts = null;
            _map.Clear();
            _lru.Clear();
        }
        if (pending is not null)
        {
            try { pending.Cancel(); } catch { }
            try { pending.Dispose(); } catch { }
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        Clear();
        _workerGate.Dispose();
    }

    private static string NormalizeKey(string path)
    {
        try
        {
            return Path.GetFullPath(path).ToLowerInvariant();
        }
        catch
        {
            return path.Trim().ToLowerInvariant();
        }
    }

    private static bool IsLocalFileSource(string path)
    {
        if (Uri.TryCreate(path, UriKind.Absolute, out var uri) && !uri.IsFile)
        {
            // Drive-letter paths on Windows parse with Scheme.Length == 1.
            return uri.Scheme.Length == 1 && File.Exists(path);
        }
        return File.Exists(path);
    }

    private static async Task<byte[]?> ExtractJpegViaFfmpegAsync(string mediaPath, double seconds, CancellationToken ct)
    {
        string? ffmpeg = ExternalStdioPluginService.LocateBinary("ffmpeg");
        if (ffmpeg is null || !File.Exists(mediaPath))
        {
            return null;
        }

        using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeoutCts.CancelAfter(TimeSpan.FromSeconds(3));

        var psi = new ProcessStartInfo
        {
            FileName = ffmpeg,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        psi.ArgumentList.Add("-hide_banner");
        psi.ArgumentList.Add("-loglevel");
        psi.ArgumentList.Add("error");
        psi.ArgumentList.Add("-protocol_whitelist");
        psi.ArgumentList.Add("file");
        psi.ArgumentList.Add("-ss");
        psi.ArgumentList.Add(seconds.ToString("0.###", CultureInfo.InvariantCulture));
        psi.ArgumentList.Add("-i");
        psi.ArgumentList.Add(mediaPath);
        psi.ArgumentList.Add("-frames:v");
        psi.ArgumentList.Add("1");
        psi.ArgumentList.Add("-vf");
        psi.ArgumentList.Add($"scale={DefaultWidthPx}:-1");
        psi.ArgumentList.Add("-q:v");
        psi.ArgumentList.Add("6");
        psi.ArgumentList.Add("-f");
        psi.ArgumentList.Add("image2pipe");
        psi.ArgumentList.Add("-vcodec");
        psi.ArgumentList.Add("mjpeg");
        psi.ArgumentList.Add("-");

        using var proc = Process.Start(psi);
        if (proc is null)
        {
            return null;
        }

        try
        {
            using var ms = new MemoryStream(16 * 1024);
            Task drainErr = DrainBoundedStderrAsync(proc.StandardError.BaseStream, timeoutCts.Token);
            byte[] buffer = new byte[8192];
            bool overflowed = false;
            while (true)
            {
                int read = await proc.StandardOutput.BaseStream.ReadAsync(buffer.AsMemory(), timeoutCts.Token).ConfigureAwait(false);
                if (read <= 0) break;
                if (ms.Length + read > MaxThumbnailBytes)
                {
                    overflowed = true;
                    break;
                }
                ms.Write(buffer, 0, read);
            }
            if (overflowed)
            {
                try { if (!proc.HasExited) proc.Kill(entireProcessTree: true); } catch { }
                return null;
            }
            await drainErr.ConfigureAwait(false);
            await proc.WaitForExitAsync(timeoutCts.Token).ConfigureAwait(false);
            return proc.ExitCode == 0 && ms.Length > 0 ? ms.ToArray() : null;
        }
        catch
        {
            try { if (!proc.HasExited) proc.Kill(entireProcessTree: true); } catch { }
            return null;
        }
    }

    private static async Task DrainBoundedStderrAsync(Stream stderr, CancellationToken ct)
    {
        byte[] discard = new byte[4096];
        while (await stderr.ReadAsync(discard.AsMemory(), ct).ConfigureAwait(false) > 0)
        {
            // Discard stderr bytes to avoid pipe-buffer deadlock without unbounded allocation.
        }
    }
}

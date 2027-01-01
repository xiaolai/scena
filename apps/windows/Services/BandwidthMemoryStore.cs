using System.Text.Json;
using System.Text.Json.Serialization;

namespace Scena.Windows.Services;

public sealed class BandwidthMemoryStore
{
    public sealed class Sample
    {
        [JsonPropertyName("ewmaBps")]
        public double EwmaBps { get; init; }

        [JsonPropertyName("updatedAtEpochSec")]
        public double UpdatedAtEpochSec { get; init; }

        [JsonPropertyName("samples")]
        [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
        public IReadOnlyList<BandwidthSampleInput>? Samples { get; init; }
    }

    private readonly object _lock = new();
    private readonly string? _filePath;
    private Dictionary<string, Sample> _samples = new(StringComparer.Ordinal);
    private bool _isDirty;
    private bool _hasPersistedOnce;
    private double _lastPersistEpochSec;
    private int _persistWriteCount;

    public int PersistWriteCount
    {
        get
        {
            lock (_lock)
            {
                return _persistWriteCount;
            }
        }
    }

    public static string? GetDefaultFilePath()
    {
        string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        if (string.IsNullOrWhiteSpace(localAppData))
        {
            return null;
        }
        return Path.Combine(localAppData, "Scena", "bandwidth-memory.json");
    }

    public BandwidthMemoryStore(string? filePath = null)
    {
        _filePath = string.IsNullOrWhiteSpace(filePath) ? null : filePath.Trim();
        LoadFromDisk();
    }

    public void RecordSample(string? host, double bitsPerSecond, double? nowEpochSec = null, bool isPrivate = false)
    {
        if (isPrivate)
        {
            return;
        }
        double now = nowEpochSec ?? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;
        if (!double.IsFinite(now)
            || !double.IsFinite(bitsPerSecond)
            || bitsPerSecond <= 0
            || bitsPerSecond > StreamStartupPolicy.MaxValidSampleBitrateBps)
        {
            return;
        }

        lock (_lock)
        {
            UpdateLocked(StreamStartupPolicy.GlobalBandwidthKey, bitsPerSecond, now);
            string? normHost = StreamStartupPolicy.NormalizeHost(host);
            if (normHost is not null)
            {
                UpdateLocked(normHost, bitsPerSecond, now);
            }
            _isDirty = true;
            if (!_hasPersistedOnce
                || now < _lastPersistEpochSec
                || (now - _lastPersistEpochSec) >= StreamStartupPolicy.BandwidthPersistIntervalSeconds)
            {
                PersistLocked(now);
            }
        }
    }

    public void Flush(double? nowEpochSec = null)
    {
        double now = nowEpochSec ?? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;
        lock (_lock)
        {
            if (_isDirty)
            {
                PersistLocked(now);
            }
        }
    }

    public double? GetEstimatedBitrateBps(string? host, double? nowEpochSec = null)
    {
        double now = nowEpochSec ?? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;
        if (!double.IsFinite(now))
        {
            return null;
        }
        lock (_lock)
        {
            string? normHost = StreamStartupPolicy.NormalizeHost(host);
            if (normHost is not null
                && _samples.TryGetValue(normHost, out Sample? hostSample)
                && IsFresh(hostSample, now))
            {
                return hostSample.EwmaBps;
            }
            if (_samples.TryGetValue(StreamStartupPolicy.GlobalBandwidthKey, out Sample? globalSample)
                && IsFresh(globalSample, now))
            {
                return globalSample.EwmaBps;
            }
            return null;
        }
    }

    private static readonly double FixedAlphaHalfLifeSeconds =
        -1.0 / Math.Log2(1.0 - StreamStartupPolicy.EwmaAlpha);

    private void UpdateLocked(string key, double sampleBps, double now)
    {
        double next = sampleBps;
        IReadOnlyList<BandwidthSampleInput>? updatedSamples = null;
        ulong sampleBytes = (ulong)Math.Round(sampleBps);

        var kernel = CoreKernelService.Shared;
        bool hasFresh = _samples.TryGetValue(key, out Sample? existing) && IsFresh(existing, now);
        if (kernel.IsAvailable)
        {
            try
            {
                if (hasFresh && (existing!.Samples is null || existing.Samples.Count == 0))
                {
                    // Migrate legacy persisted EWMA caches that predate rolling sample history.
                    var est = kernel.EstimateBandwidthBps(
                        previousBps: existing.EwmaBps,
                        elapsedSeconds: 1.0,
                        halfLifeSeconds: FixedAlphaHalfLifeSeconds,
                        sampleBytes: sampleBytes,
                        sampleDurationSeconds: 8.0);
                    next = est.EstimatedBps;
                    var seeded = kernel.RecordBandwidthSample(
                        samples: [],
                        newSample: new BandwidthSampleInput((ulong)Math.Round(next), 8.0, 0.0),
                        maxSamples: 32,
                        halfLifeSeconds: FixedAlphaHalfLifeSeconds);
                    updatedSamples = seeded.Samples;
                }
                else
                {
                    IReadOnlyList<BandwidthSampleInput> prior = hasFresh && existing!.Samples is not null
                        ? existing.Samples
                        : [];
                    // Advance per-sample index by 1.0s so record_sample applies exact fixed-alpha (0.30) EWMA
                    // while UpdatedAtEpochSec tracks wall-clock TTL expiry.
                    double stepTs = prior.Count > 0 ? prior[^1].TimestampEpochSeconds + 1.0 : 0.0;
                    var recorded = kernel.RecordBandwidthSample(
                        samples: prior,
                        newSample: new BandwidthSampleInput(sampleBytes, 8.0, stepTs),
                        maxSamples: 32,
                        halfLifeSeconds: FixedAlphaHalfLifeSeconds);
                    next = recorded.EwmaBps;
                    updatedSamples = recorded.Samples;
                }
            }
            catch (CoreKernelException)
            {
                // Persisted disk samples can contain corrupt fields; reset to a clean single-sample EWMA.
                next = hasFresh
                    ? (StreamStartupPolicy.EwmaAlpha * sampleBps) + ((1.0 - StreamStartupPolicy.EwmaAlpha) * existing!.EwmaBps)
                    : sampleBps;
                updatedSamples = null;
            }
        }
        else if (hasFresh)
        {
            next = (StreamStartupPolicy.EwmaAlpha * sampleBps) + ((1.0 - StreamStartupPolicy.EwmaAlpha) * existing!.EwmaBps);
        }

        _samples[key] = new Sample
        {
            EwmaBps = next,
            UpdatedAtEpochSec = now,
            Samples = updatedSamples,
        };
    }

    private void LoadFromDisk()
    {
        if (_filePath is null || !File.Exists(_filePath))
        {
            return;
        }
        try
        {
            string json = File.ReadAllText(_filePath);
            var decoded = JsonSerializer.Deserialize<Dictionary<string, Sample>>(json);
            if (decoded is not null)
            {
                _samples = decoded;
            }
        }
        catch
        {
            // Ignore unreadable cache file cleanly.
        }
    }

    private void PersistLocked(double now)
    {
        if (_filePath is null)
        {
            return;
        }
        string temp = $"{_filePath}.{Guid.NewGuid():N}.tmp";
        try
        {
            string? dir = Path.GetDirectoryName(_filePath);
            if (!string.IsNullOrEmpty(dir))
            {
                Directory.CreateDirectory(dir);
            }
            string json = JsonSerializer.Serialize(_samples);
            File.WriteAllText(temp, json);
            File.Move(temp, _filePath, overwrite: true);
            _isDirty = false;
            _hasPersistedOnce = true;
            _lastPersistEpochSec = now;
            _persistWriteCount++;
        }
        catch
        {
            try { if (File.Exists(temp)) File.Delete(temp); } catch { }
            // Ignore read-only/transient cache write errors cleanly.
        }
    }

    private static bool IsFresh(Sample sample, double now)
    {
        if (!double.IsFinite(sample.EwmaBps) || sample.EwmaBps <= 0 || !double.IsFinite(sample.UpdatedAtEpochSec))
        {
            return false;
        }
        double age = now - sample.UpdatedAtEpochSec;
        return age >= 0 && age < StreamStartupPolicy.BandwidthDecayTtlSeconds;
    }
}

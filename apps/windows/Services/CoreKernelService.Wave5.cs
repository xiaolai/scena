using System.Text.Json.Serialization;

namespace Scena.Windows.Services;

public sealed partial class CoreKernelService
{
    public BandwidthRecordSampleResult RecordBandwidthSample(
        IReadOnlyList<BandwidthSampleInput> samples,
        BandwidthSampleInput newSample,
        int maxSamples = 32,
        double halfLifeSeconds = 10.0)
    {
        return Dispatch<BandwidthRecordSampleResult>("bandwidth.record_sample", new
        {
            samples,
            newSample,
            maxSamples,
            halfLifeSeconds,
        });
    }
}

public sealed record BandwidthSampleInput(
    [property: JsonPropertyName("bytes")] ulong Bytes,
    [property: JsonPropertyName("durationSeconds")] double DurationSeconds,
    [property: JsonPropertyName("timestampEpochSeconds")] double TimestampEpochSeconds);

public sealed record BandwidthRecordSampleResult(
    [property: JsonPropertyName("samples")] IReadOnlyList<BandwidthSampleInput> Samples,
    [property: JsonPropertyName("sampleBps")] double SampleBps,
    [property: JsonPropertyName("ewmaBps")] double EwmaBps,
    [property: JsonPropertyName("sampleCount")] int SampleCount);

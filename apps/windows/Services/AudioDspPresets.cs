using System.Globalization;

namespace Scena.Windows.Services;

/// <summary>
/// Builds libmpv <c>af</c> filter chains for 10-band EQ presets, custom band sliders, and Podcast Voice Clarity.
/// Pure WinUI-free helper shared by Cinema, Podcasts, and unit tests.
/// </summary>
public static class AudioDspPresets
{
    public static readonly int[] Frequencies = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000];
    public static readonly string[] FrequencyLabels = ["31", "62", "125", "250", "500", "1K", "2K", "4K", "8K", "16K"];

    public static readonly IReadOnlyDictionary<string, double[]> Presets =
        new Dictionary<string, double[]>(StringComparer.OrdinalIgnoreCase)
        {
            ["flat"] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
            ["dialogue"] = [-2, -2, -1, 1, 3, 4, 3, 2, 0, -1],
            ["bassBoost"] = [6, 5, 4, 2, 0, 0, 0, 0, 0, 0],
            ["cinema"] = [4, 3, 1, 0, 1, 2, 1, 2, 3, 2],
            ["music"] = [3, 2, 0, -1, 0, 1, 2, 2, 3, 2],
            ["lateNight"] = [-3, -2, 0, 1, 2, 2, 1, 0, -2, -3],
            ["trebleLift"] = [-1, -1, 0, 0, 0, 1, 2, 3, 4, 5],
            ["voiceClarity"] = [-4, -3, -1, 1, 3, 5, 4, 2, 0, -1],
        };

    public static double[] GetBandsForPreset(string? preset)
    {
        string key = string.IsNullOrWhiteSpace(preset) ? "flat" : preset.Trim();
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("dsp.presets", new { preset = key });
            if (data.TryGetProperty("selectedBands", out var sb) && sb.ValueKind == System.Text.Json.JsonValueKind.Array)
            {
                return [.. sb.EnumerateArray().Select(e => e.GetDouble())];
            }
        }
        if (!Presets.TryGetValue(key, out double[]? gains))
        {
            gains = Presets["flat"];
        }
        return [.. gains];
    }

    public static string BuildFilterString(string? preset, bool enabled)
    {
        if (!enabled)
        {
            return string.Empty;
        }
        return BuildCustomBandsFilterString(GetBandsForPreset(preset), enabled: true);
    }

    public static string BuildCustomBandsFilterString(IReadOnlyList<double>? bands, bool enabled)
    {
        if (!enabled || bands is null || bands.Count == 0)
        {
            return string.Empty;
        }
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("dsp.build_lavfi", new
            {
                bands = bands.ToArray(),
                enabled = true,
                mode = "chained",
            });
            return data.GetProperty("filter").GetString() ?? string.Empty;
        }
        var filters = new List<string>(Frequencies.Length);
        int count = Math.Min(Frequencies.Length, bands.Count);
        for (int i = 0; i < count; i++)
        {
            double raw = bands[i];
            if (!double.IsFinite(raw)) continue;
            double g = Math.Clamp(raw, -12.0, 12.0);
            if (Math.Abs(g) < 0.05)
            {
                continue;
            }
            filters.Add(
                $"lavfi=[equalizer=f={Frequencies[i]}:t=q:w=1.414:g={g.ToString("0.0", CultureInfo.InvariantCulture)}]");
        }
        return string.Join(",", filters);
    }

    public static string BuildVoiceClarityFilter(bool enabled)
    {
        if (!enabled) return string.Empty;
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("dsp.build_lavfi", new
            {
                bands = new double[10],
                enabled = false,
                mode = "chained",
                voiceClarity = true,
            });
            return data.GetProperty("filter").GetString() ?? string.Empty;
        }
        return "lavfi=[highpass=f=90],lavfi=[equalizer=f=1800:t=q:w=1.2:g=4.0],lavfi=[acompressor=threshold=-20dB:ratio=3:attack=10:release=120]";
    }
}

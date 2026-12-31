using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Scena.Windows.Models;

namespace Scena.Windows.Services;

public sealed class AppPreferencesStore
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNameCaseInsensitive = true,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
    };

    private readonly string _mutexName;
    private readonly TimeSpan _mutexTimeout;

    public string SupportDirectory { get; }
    public string PreferencesPath { get; }
    public string WatchHistoryPath { get; }
    public string PodcastSubscriptionsPath { get; }
    public string VideoWallLayoutPath { get; }
    public string ImdbDatabasePath { get; }
    public string RatingsCachePath { get; }
    public string WebChannelsRootPath { get; }
    public AppPreferences Current { get; private set; } = new();
    public string MutexName => _mutexName;

    public AppPreferencesStore(string? supportDirOverride = null, TimeSpan? mutexTimeout = null)
    {
        string defaultBase = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Scena");
        SupportDirectory = string.IsNullOrWhiteSpace(supportDirOverride)
            ? defaultBase
            : supportDirOverride;
        Directory.CreateDirectory(SupportDirectory);

        PreferencesPath = Path.Combine(SupportDirectory, "preferences.json");
        WatchHistoryPath = Path.Combine(SupportDirectory, "watch-history.json");
        PodcastSubscriptionsPath = Path.Combine(SupportDirectory, "podcasts.json");
        VideoWallLayoutPath = Path.Combine(SupportDirectory, "video-wall.json");
        ImdbDatabasePath = Path.Combine(SupportDirectory, "imdb_ratings.sqlite");
        RatingsCachePath = Path.Combine(SupportDirectory, "ratings_cache.sqlite");
        WebChannelsRootPath = Path.Combine(SupportDirectory, "WebChannels");
        Directory.CreateDirectory(WebChannelsRootPath);

        _mutexTimeout = mutexTimeout ?? TimeSpan.FromSeconds(5);
        _mutexName = BuildScopedMutexName("Scena.Preferences", PreferencesPath);
    }

    internal static string BuildScopedMutexName(string prefixName, string filePath)
    {
        string normalized = Path.GetFullPath(filePath)
            .TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar)
            .ToLowerInvariant();
        byte[] hash = SHA256.HashData(Encoding.UTF8.GetBytes(normalized));
        string shortHash = Convert.ToHexString(hash)[..16];
        return OperatingSystem.IsWindows()
            ? $"Local\\{prefixName}.{shortHash}"
            : $"{prefixName}.{shortHash}";
    }

    private bool WithPreferencesMutex(Func<bool> action)
    {
        using var mutex = new Mutex(false, _mutexName);
        bool acquired = false;
        try
        {
            try
            {
                acquired = mutex.WaitOne(_mutexTimeout);
            }
            catch (AbandonedMutexException)
            {
                acquired = true;
            }
            if (!acquired)
            {
                return false;
            }
            return action();
        }
        finally
        {
            if (acquired)
            {
                mutex.ReleaseMutex();
            }
        }
    }

    private bool TryReadFromDiskUnlocked(out AppPreferences preferences)
    {
        preferences = new AppPreferences();
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            try
            {
                var data = kernel.DispatchData("preferences.load", new { filePath = PreferencesPath });
                if (data.TryGetProperty("corrupt", out var corrupt) && corrupt.GetBoolean())
                {
                    return false;
                }
                if (!data.TryGetProperty("exists", out var exists) || !exists.GetBoolean())
                {
                    preferences = new AppPreferences();
                    return true;
                }
                if (data.TryGetProperty("preferences", out var prefsEl) && prefsEl.ValueKind == JsonValueKind.Object)
                {
                    var decoded = prefsEl.Deserialize<AppPreferences>(JsonOptions);
                    if (decoded is null) return false;
                    preferences = decoded;
                    return true;
                }
                return false;
            }
            catch
            {
                return false;
            }
        }

        try
        {
            string raw = File.ReadAllText(PreferencesPath);
            var parsed = JsonSerializer.Deserialize<AppPreferences>(raw, JsonOptions);
            if (parsed is null)
            {
                return false;
            }
            preferences = parsed;
            return true;
        }
        catch (Exception ex) when (ex is FileNotFoundException or DirectoryNotFoundException)
        {
            preferences = new AppPreferences();
            return true;
        }
        catch
        {
            return false;
        }
    }

    private bool WriteToDiskUnlocked(AppPreferences value)
    {
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            try
            {
                value.TrayAnimationStyle = value.ResolveTrayAnimationStyle();
                value.DockAnimationEnabled = !string.Equals(value.TrayAnimationStyle, "off", StringComparison.OrdinalIgnoreCase);
                var node = JsonSerializer.SerializeToNode(value, JsonOptions);
                var validated = kernel.DispatchData("preferences.validate", new { preferences = node });
                var normalized = validated.TryGetProperty("normalized", out var normEl)
                    ? normEl
                    : (object?)node;
                var data = kernel.DispatchData("preferences.save", new
                {
                    filePath = PreferencesPath,
                    preferences = normalized,
                });
                return data.TryGetProperty("saved", out var saved) && saved.GetBoolean();
            }
            catch
            {
                return false;
            }
        }

        Directory.CreateDirectory(SupportDirectory);
        string temp = $"{PreferencesPath}.{Guid.NewGuid():N}.tmp";
        try
        {
            string json = JsonSerializer.Serialize(value, JsonOptions);
            File.WriteAllText(temp, json);
            File.Move(temp, PreferencesPath, overwrite: true);
            return true;
        }
        catch
        {
            try
            {
                if (File.Exists(temp))
                {
                    File.Delete(temp);
                }
            }
            catch
            {
                // Ignore temp cleanup failure.
            }
            return false;
        }
    }

    public void Load(string? themeOverride = null)
    {
        AppPreferences loaded = new();
        bool ok = WithPreferencesMutex(() => TryReadFromDiskUnlocked(out loaded));
        if (ok)
        {
            loaded.TrayAnimationStyle = loaded.ResolveTrayAnimationStyle();
            loaded.DockAnimationEnabled = !string.Equals(loaded.TrayAnimationStyle, "off", StringComparison.OrdinalIgnoreCase);
            Current = loaded;
        }
        if (themeOverride is "dark" or "light" or "system")
        {
            Current.Theme = themeOverride;
        }
    }

    public bool Update(Action<AppPreferences> mutate)
    {
        return WithPreferencesMutex(() =>
        {
            if (!TryReadFromDiskUnlocked(out var latest))
            {
                return false;
            }
            mutate(latest);
            if (!WriteToDiskUnlocked(latest))
            {
                return false;
            }
            Current = latest;
            return true;
        });
    }

    public bool IsChannelEnabled(string pluginId) =>
        !Current.DisabledPluginIds.Contains(pluginId, StringComparer.OrdinalIgnoreCase);

    public bool SetChannelEnabled(string pluginId, bool enabled)
    {
        return Update(p =>
        {
            p.DisabledPluginIds.RemoveAll(id => string.Equals(id, pluginId, StringComparison.OrdinalIgnoreCase));
            if (!enabled)
            {
                p.DisabledPluginIds.Add(pluginId);
            }
        });
    }

    public string? GetSelectedRegion(string pluginId, string? fallback) =>
        Current.SelectedChannelRegions.TryGetValue(pluginId, out var r) && !string.IsNullOrWhiteSpace(r)
            ? r
            : fallback;

    public bool SetSelectedRegion(string pluginId, string regionId)
    {
        return Update(p => p.SelectedChannelRegions[pluginId] = regionId);
    }

    public IReadOnlyList<string> GetExtraAllowedHosts(string pluginId) =>
        Current.ExtraAllowedHosts.TryGetValue(pluginId, out var list) ? list : [];

    public bool IsChannelIsolated(string pluginId) =>
        Current.IsolatedProfilePluginIds.Contains(pluginId, StringComparer.OrdinalIgnoreCase);

    public bool SetChannelIsolated(string pluginId, bool isolated)
    {
        return Update(p =>
        {
            p.IsolatedProfilePluginIds.RemoveAll(id => string.Equals(id, pluginId, StringComparison.OrdinalIgnoreCase));
            if (isolated)
            {
                p.IsolatedProfilePluginIds.Add(pluginId);
            }
        });
    }

    public bool IsChannelSecret(string pluginId) =>
        Current.SecretPluginIds.Contains(pluginId, StringComparer.OrdinalIgnoreCase);

    public bool SetChannelSecret(string pluginId, bool secret)
    {
        return Update(p =>
        {
            p.SecretPluginIds.RemoveAll(id => string.Equals(id, pluginId, StringComparison.OrdinalIgnoreCase));
            if (secret)
            {
                p.SecretPluginIds.Add(pluginId);
            }
        });
    }

    public bool RemoveExtraAllowedHost(string pluginId, string host)
    {
        string normalized = host.Trim().ToLowerInvariant();
        if (string.IsNullOrEmpty(normalized))
        {
            return false;
        }
        return Update(p =>
        {
            if (p.ExtraAllowedHosts.TryGetValue(pluginId, out var list))
            {
                list.RemoveAll(h => string.Equals(h, normalized, StringComparison.OrdinalIgnoreCase));
                if (list.Count == 0)
                {
                    p.ExtraAllowedHosts.Remove(pluginId);
                }
            }
        });
    }

    public bool AddExtraAllowedHost(string pluginId, string host)
    {
        string normalized = host.Trim().ToLowerInvariant();
        if (string.IsNullOrEmpty(normalized))
        {
            return false;
        }
        return Update(p =>
        {
            if (!p.ExtraAllowedHosts.TryGetValue(pluginId, out var list))
            {
                list = [];
                p.ExtraAllowedHosts[pluginId] = list;
            }
            if (!list.Contains(normalized, StringComparer.OrdinalIgnoreCase))
            {
                list.Add(normalized);
            }
        });
    }
}

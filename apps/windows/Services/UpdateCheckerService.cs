using System.Text.Json;

namespace Scena.Windows.Services;

public sealed record ReleaseCheckResult(
    bool Succeeded,
    bool HasUpdate,
    string? TagName,
    string? ReleaseUrl,
    string? ErrorMessage,
    bool NotModified = false,
    string? ETag = null);

/// <summary>
/// Lightweight GitHub Releases update checker matching Linux parity (no auto-install on Windows).
/// </summary>
public static class UpdateCheckerService
{
    public const string LatestReleaseApiUrl = "https://api.github.com/repos/xiaolai/scena/releases/latest";
    public const string ReleasesUrlPrefix = "https://github.com/xiaolai/scena/releases/";

    public static string CurrentVersion
    {
        get
        {
            var v = typeof(UpdateCheckerService).Assembly.GetName().Version;
            return v is null ? "0.3.2" : $"{v.Major}.{v.Minor}.{Math.Max(0, v.Build)}";
        }
    }

    private static bool TryParseSemver(string? raw, out (int Major, int Minor, int Patch, string[] PreRelease) version)
    {
        version = default;
        if (string.IsNullOrWhiteSpace(raw))
        {
            return false;
        }
        string s = raw.Trim();
        if (s.StartsWith('v') || s.StartsWith('V'))
        {
            s = s[1..];
        }
        int buildIdx = s.IndexOf('+');
        if (buildIdx >= 0)
        {
            s = s[..buildIdx];
        }
        string[] preRelease = [];
        int preIdx = s.IndexOf('-');
        if (preIdx >= 0)
        {
            string pre = s[(preIdx + 1)..];
            if (pre.Length == 0)
            {
                return false;
            }
            preRelease = pre.Split('.');
            if (preRelease.Any(id => id.Length == 0))
            {
                return false;
            }
            s = s[..preIdx];
        }
        if (s.Length == 0)
        {
            return false;
        }
        string[] parts = s.Split('.');
        if (parts.Length is < 1 or > 3)
        {
            return false;
        }
        int[] nums = new int[3];
        for (int i = 0; i < parts.Length; i++)
        {
            if (parts[i].Length == 0 || !int.TryParse(parts[i], System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out int n) || n < 0)
            {
                return false;
            }
            nums[i] = n;
        }
        version = (nums[0], nums[1], nums[2], preRelease);
        return true;
    }

    /// <summary>
    /// Returns -1 if <paramref name="current"/> &lt; <paramref name="latest"/>, 0 if equal (or invalid), and 1 if newer.
    /// Delegates to Rust <c>update.compare_semver</c> when the native core is loaded; falls back cleanly for headless non-DLL runs.
    /// Honors SemVer 2.0.0 pre-release precedence (e.g. <c>0.1.4-beta &lt; 0.1.4</c>).
    /// </summary>
    public static int CompareSemver(string? current, string? latest)
    {
        if (string.IsNullOrWhiteSpace(current) || string.IsNullOrWhiteSpace(latest))
        {
            return 0;
        }
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            try
            {
                return kernel.CompareSemver(current.Trim(), latest.Trim());
            }
            catch (CoreKernelException ex) when (string.Equals(ex.Code, "invalidSemver", StringComparison.OrdinalIgnoreCase))
            {
                return 0;
            }
            catch (CoreKernelException)
            {
                return 0;
            }
        }
        if (!TryParseSemver(current, out var a) || !TryParseSemver(latest, out var b))
        {
            return 0;
        }
        int c = a.Major.CompareTo(b.Major);
        if (c != 0) return c;
        c = a.Minor.CompareTo(b.Minor);
        if (c != 0) return c;
        c = a.Patch.CompareTo(b.Patch);
        if (c != 0) return c;

        bool aHasPre = a.PreRelease.Length > 0;
        bool bHasPre = b.PreRelease.Length > 0;
        if (!aHasPre && !bHasPre) return 0;
        if (aHasPre && !bHasPre) return -1;
        if (!aHasPre && bHasPre) return 1;

        int shared = Math.Min(a.PreRelease.Length, b.PreRelease.Length);
        for (int i = 0; i < shared; i++)
        {
            string pa = a.PreRelease[i];
            string pb = b.PreRelease[i];
            if (string.Equals(pa, pb, StringComparison.Ordinal))
            {
                continue;
            }
            bool aNum = long.TryParse(pa, System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out long na);
            bool bNum = long.TryParse(pb, System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out long nb);
            if (aNum && bNum) return na.CompareTo(nb);
            if (aNum) return -1;
            if (bNum) return 1;
            return string.CompareOrdinal(pa, pb);
        }
        return a.PreRelease.Length.CompareTo(b.PreRelease.Length);
    }

    public static bool IsSafeReleaseUrl(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return false;
        }
        string trimmed = raw.Trim();
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            try
            {
                return kernel.ValidateReleaseUrl(trimmed).Valid;
            }
            catch (CoreKernelException)
            {
                return false;
            }
        }
        if (!trimmed.StartsWith(ReleasesUrlPrefix, StringComparison.Ordinal))
        {
            return false;
        }
        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out var uri))
        {
            return false;
        }
        if (!string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)
            || !string.Equals(uri.Host, "github.com", StringComparison.OrdinalIgnoreCase)
            || !string.IsNullOrEmpty(uri.UserInfo))
        {
            return false;
        }
        return uri.AbsolutePath.StartsWith("/xiaolai/scena/releases/", StringComparison.Ordinal)
            && !uri.AbsolutePath.Contains("..", StringComparison.Ordinal);
    }

    public static async Task<ReleaseCheckResult> CheckLatestReleaseAsync(
        string? currentVersion = null,
        string? apiUrl = null,
        HttpClient? httpClient = null,
        CancellationToken cancellationToken = default,
        string? cachedETag = null,
        string? cachedTagName = null,
        string? cachedReleaseUrl = null)
    {
        string activeVersion = string.IsNullOrWhiteSpace(currentVersion) ? CurrentVersion : currentVersion.Trim();
        string endpoint = string.IsNullOrWhiteSpace(apiUrl) ? LatestReleaseApiUrl : apiUrl.Trim();
        bool ownsClient = httpClient is null;
        HttpClient client = httpClient ?? new HttpClient();
        try
        {
            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            timeoutCts.CancelAfter(TimeSpan.FromSeconds(10));

            using var req = new HttpRequestMessage(HttpMethod.Get, endpoint);
            req.Headers.Accept.ParseAdd("application/vnd.github+json");
            req.Headers.UserAgent.ParseAdd($"Scena/{activeVersion}");
            if (!string.IsNullOrWhiteSpace(cachedETag))
            {
                req.Headers.TryAddWithoutValidation("If-None-Match", cachedETag.Trim());
            }

            using var resp = await client.SendAsync(req, timeoutCts.Token).ConfigureAwait(false);
            if (resp.StatusCode == System.Net.HttpStatusCode.NotModified)
            {
                bool cachedSafe = IsSafeReleaseUrl(cachedReleaseUrl);
                bool cachedHasUpdate = cachedSafe
                    && !string.IsNullOrWhiteSpace(cachedTagName)
                    && CompareSemver(activeVersion, cachedTagName) < 0;
                return new ReleaseCheckResult(
                    Succeeded: true,
                    HasUpdate: cachedHasUpdate,
                    TagName: cachedTagName,
                    ReleaseUrl: cachedSafe ? cachedReleaseUrl : null,
                    ErrorMessage: null,
                    NotModified: true,
                    ETag: resp.Headers.ETag?.Tag ?? cachedETag);
            }
            if (!resp.IsSuccessStatusCode)
            {
                return new ReleaseCheckResult(false, false, null, null, $"HTTP {(int)resp.StatusCode}");
            }
            string json = await resp.Content.ReadAsStringAsync(timeoutCts.Token).ConfigureAwait(false);
            using var doc = JsonDocument.Parse(json);
            if (!doc.RootElement.TryGetProperty("tag_name", out var tagEl)
                || tagEl.ValueKind != JsonValueKind.String
                || string.IsNullOrWhiteSpace(tagEl.GetString()))
            {
                return new ReleaseCheckResult(false, false, null, null, "Missing tag_name");
            }
            string tag = tagEl.GetString()!.Trim();
            string? htmlUrl = doc.RootElement.TryGetProperty("html_url", out var urlEl) && urlEl.ValueKind == JsonValueKind.String
                ? urlEl.GetString()?.Trim()
                : null;
            if (!IsSafeReleaseUrl(htmlUrl))
            {
                return new ReleaseCheckResult(false, false, null, null, "Unsafe release URL");
            }
            string? etag = resp.Headers.ETag?.Tag;
            bool hasUpdate = CompareSemver(activeVersion, tag) < 0;
            return new ReleaseCheckResult(true, hasUpdate, tag, htmlUrl, null, NotModified: false, ETag: etag);
        }
        catch (Exception ex) when (ex is HttpRequestException or TaskCanceledException or JsonException or InvalidOperationException)
        {
            return new ReleaseCheckResult(false, false, null, null, ex.Message);
        }
        finally
        {
            if (ownsClient)
            {
                client.Dispose();
            }
        }
    }

    public static async Task<ReleaseCheckResult?> CheckInBackgroundIfDueAsync(
        string supportDir,
        TimeSpan? minInterval = null,
        string? currentVersion = null,
        string? apiUrl = null,
        HttpClient? httpClient = null,
        DateTimeOffset? nowUtcOverride = null,
        CancellationToken cancellationToken = default)
    {
        DateTimeOffset now = nowUtcOverride ?? DateTimeOffset.UtcNow;
        TimeSpan interval = minInterval ?? TimeSpan.FromHours(24);
        var cached = UpdateCheckCache.Load(supportDir);
        if (!UpdateCheckCache.IsDue(cached, now, interval))
        {
            return null;
        }

        var result = await CheckLatestReleaseAsync(
            currentVersion: currentVersion,
            apiUrl: apiUrl,
            httpClient: httpClient,
            cancellationToken: cancellationToken,
            cachedETag: cached?.ETag,
            cachedTagName: cached?.LastTagName,
            cachedReleaseUrl: cached?.LastReleaseUrl).ConfigureAwait(false);

        if (result.Succeeded)
        {
            UpdateCheckCache.Save(supportDir, new UpdateCheckCacheEntry
            {
                ETag = result.ETag ?? cached?.ETag,
                LastCheckedIso = now.ToString("O"),
                LastTagName = result.TagName ?? cached?.LastTagName,
                LastReleaseUrl = result.ReleaseUrl ?? cached?.LastReleaseUrl,
            });
        }
        return result;
    }
}

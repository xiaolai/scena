namespace Scena.Windows.Services;

public sealed record LaunchOptions(
    string Route,
    string? Theme,
    string? SupportDir,
    string? ChannelSlug,
    int? SettingsTabIndex,
    string? MediaPath = null,
    string? PrimarySubtitlePath = null,
    string? SecondarySubtitlePath = null,
    string? PodcastXmlPath = null);

/// <summary>
/// Pure parser for Windows CLI flags (<c>--route</c>, <c>--theme</c>, <c>--support-dir</c>)
/// and <c>scena://route/&lt;id&gt;</c> protocol URIs.
/// </summary>
public static class DeepLinkRouter
{
    public const string DefaultRoute = "recently-enjoyed";

    public static LaunchOptions Parse(IReadOnlyList<string> args)
    {
        string? rawRoute = null;
        string? theme = null;
        string? supportDir = null;
        string? mediaPath = null;
        string? subPath = null;
        string? sub2Path = null;
        string? podcastXmlPath = null;

        bool afterDelimiter = false;
        for (int i = 0; i < args.Count; i++)
        {
            string arg = args[i]?.Trim() ?? string.Empty;
            if (string.IsNullOrEmpty(arg))
            {
                continue;
            }

            if (!afterDelimiter && string.Equals(arg, "--", StringComparison.Ordinal))
            {
                afterDelimiter = true;
                continue;
            }

            if (afterDelimiter)
            {
                if (arg.StartsWith("scena://", StringComparison.OrdinalIgnoreCase))
                {
                    var uriOpts = ParseUri(arg);
                    rawRoute ??= uriOpts.Route;
                    theme ??= uriOpts.Theme;
                }
                else
                {
                    mediaPath ??= NormalizeSupportDir(arg);
                    rawRoute ??= "cinema";
                }
                continue;
            }

            if (string.Equals(arg, "--route", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Count)
            {
                rawRoute = args[++i];
            }
            else if (arg.StartsWith("--route=", StringComparison.OrdinalIgnoreCase))
            {
                rawRoute = arg["--route=".Length..];
            }
            else if (string.Equals(arg, "--theme", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Count)
            {
                theme = NormalizeTheme(args[++i]);
            }
            else if (arg.StartsWith("--theme=", StringComparison.OrdinalIgnoreCase))
            {
                theme = NormalizeTheme(arg["--theme=".Length..]);
            }
            else if (string.Equals(arg, "--support-dir", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Count)
            {
                supportDir = NormalizeSupportDir(args[++i]);
            }
            else if (arg.StartsWith("--support-dir=", StringComparison.OrdinalIgnoreCase))
            {
                supportDir = NormalizeSupportDir(arg["--support-dir=".Length..]);
            }
            else if (string.Equals(arg, "--media", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Count)
            {
                mediaPath = NormalizeSupportDir(args[++i]);
            }
            else if (arg.StartsWith("--media=", StringComparison.OrdinalIgnoreCase))
            {
                mediaPath = NormalizeSupportDir(arg["--media=".Length..]);
            }
            else if (string.Equals(arg, "--sub", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Count)
            {
                subPath = NormalizeSupportDir(args[++i]);
            }
            else if (arg.StartsWith("--sub=", StringComparison.OrdinalIgnoreCase))
            {
                subPath = NormalizeSupportDir(arg["--sub=".Length..]);
            }
            else if (string.Equals(arg, "--sub2", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Count)
            {
                sub2Path = NormalizeSupportDir(args[++i]);
            }
            else if (arg.StartsWith("--sub2=", StringComparison.OrdinalIgnoreCase))
            {
                sub2Path = NormalizeSupportDir(arg["--sub2=".Length..]);
            }
            else if (string.Equals(arg, "--podcast-xml", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Count)
            {
                podcastXmlPath = NormalizeSupportDir(args[++i]);
            }
            else if (arg.StartsWith("--podcast-xml=", StringComparison.OrdinalIgnoreCase))
            {
                podcastXmlPath = NormalizeSupportDir(arg["--podcast-xml=".Length..]);
            }
            else if (arg.StartsWith("scena://", StringComparison.OrdinalIgnoreCase))
            {
                var uriOpts = ParseUri(arg);
                rawRoute ??= uriOpts.Route;
                theme ??= uriOpts.Theme;
            }
        }

        var resolved = ResolveRoute(rawRoute);
        return new LaunchOptions(
            Route: resolved.Route,
            Theme: theme,
            SupportDir: supportDir,
            ChannelSlug: resolved.ChannelSlug,
            SettingsTabIndex: resolved.SettingsTabIndex,
            MediaPath: mediaPath,
            PrimarySubtitlePath: subPath,
            SecondarySubtitlePath: sub2Path,
            PodcastXmlPath: podcastXmlPath);
    }

    public static LaunchOptions ParseUri(string rawUri)
    {
        if (!Uri.TryCreate(rawUri.Trim(), UriKind.Absolute, out var uri)
            || !string.Equals(uri.Scheme, "scena", StringComparison.OrdinalIgnoreCase))
        {
            return new LaunchOptions(DefaultRoute, null, null, null, null);
        }

        string host = uri.Host.ToLowerInvariant();
        string path = uri.AbsolutePath.Trim('/');
        string? routeCandidate = host switch
        {
            "route" => path,
            "channel" => $"channel/{path}",
            "" => path,
            _ => string.IsNullOrEmpty(path) ? host : $"{host}/{path}",
        };

        string? theme = null;
        if (!string.IsNullOrEmpty(uri.Query))
        {
            foreach (string pair in uri.Query.TrimStart('?').Split('&', StringSplitOptions.RemoveEmptyEntries))
            {
                int eq = pair.IndexOf('=');
                if (eq <= 0)
                {
                    continue;
                }
                string k = Uri.UnescapeDataString(pair[..eq]);
                string v = Uri.UnescapeDataString(pair[(eq + 1)..]);
                if (string.Equals(k, "theme", StringComparison.OrdinalIgnoreCase))
                {
                    theme = NormalizeTheme(v);
                }
            }
        }

        var resolved = ResolveRoute(routeCandidate);
        return new LaunchOptions(
            Route: resolved.Route,
            Theme: theme,
            SupportDir: null,
            ChannelSlug: resolved.ChannelSlug,
            SettingsTabIndex: resolved.SettingsTabIndex);
    }

    public static (string Route, string? ChannelSlug, int? SettingsTabIndex) ResolveRoute(string? rawRoute)
    {
        if (string.IsNullOrWhiteSpace(rawRoute))
        {
            return (DefaultRoute, null, null);
        }
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("deeplink.parse", new { raw = rawRoute, tabLayout = "standard" });
            if (data.TryGetProperty("valid", out var valid) && valid.GetBoolean())
            {
                string route = data.GetProperty("route").GetString() ?? DefaultRoute;
                string? slug = data.TryGetProperty("channelSlug", out var s) && s.ValueKind == System.Text.Json.JsonValueKind.String
                    ? s.GetString()
                    : null;
                int? tabIdx = data.TryGetProperty("settingsTabIndex", out var t) && t.ValueKind == System.Text.Json.JsonValueKind.Number
                    ? t.GetInt32()
                    : null;
                if (route == "wall") route = "video-wall";
                if (tabIdx.HasValue) route = $"settings-tab-{tabIdx.Value + 1}";
                return (route, slug, tabIdx);
            }
            return (DefaultRoute, null, null);
        }

        string normalized = rawRoute.Trim().Trim('/').ToLowerInvariant();
        if (normalized.StartsWith("channel/", StringComparison.Ordinal))
        {
            string slug = normalized["channel/".Length..].Trim();
            if (!string.IsNullOrEmpty(slug) && IsSafeSlug(slug))
            {
                return ($"channel/{slug}", slug, null);
            }
            return (DefaultRoute, null, null);
        }

        return normalized switch
        {
            "main-shell" => ("recently-enjoyed", null, null),
            "recently-enjoyed" => ("recently-enjoyed", null, null),
            "library" => ("library", null, null),
            "cinema" => ("cinema", null, null),
            "video-wall" => ("video-wall", null, null),
            "podcasts" => ("podcasts", null, null),
            "settings" => ("settings-tab-1", null, 0),
            "settings-tab-1" => ("settings-tab-1", null, 0),
            "settings-tab-2" => ("settings-tab-2", null, 1),
            "settings-tab-3" => ("settings-tab-3", null, 2),
            "settings-tab-4" => ("settings-tab-4", null, 3),
            "settings-tab-5" => ("settings-tab-5", null, 4),
            "settings-tab-6" => ("settings-tab-6", null, 5),
            "settings/general" => ("settings-tab-1", null, 0),
            "settings/playback" => ("settings-tab-2", null, 1),
            "settings/channels" => ("settings-tab-3", null, 2),
            "settings/plugins" => ("settings-tab-4", null, 3),
            "settings/videowall" => ("settings-tab-5", null, 4),
            "settings/ratings" => ("settings-tab-6", null, 5),
            _ => (DefaultRoute, null, null),
        };
    }

    private static string? NormalizeTheme(string? raw)
    {
        return raw?.Trim().ToLowerInvariant() switch
        {
            "dark" => "dark",
            "light" => "light",
            "system" => "system",
            _ => null,
        };
    }

    private static string? NormalizeSupportDir(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return null;
        }
        return raw.Trim().Trim('"');
    }

    private static bool IsSafeSlug(string slug)
    {
        foreach (char c in slug)
        {
            if (!(char.IsAsciiLetterOrDigit(c) || c is '-' or '_'))
            {
                return false;
            }
        }
        return true;
    }
}

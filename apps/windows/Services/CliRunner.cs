using System.Runtime.InteropServices;
using System.Text.Json;
using Scena.Windows.Models;

namespace Scena.Windows.Services;

/// <summary>
/// Headless CLI command runner providing <c>--json</c> parity for Scena Windows.
/// Delegates argument parsing (<c>cli.parse_args</c>) and doctor envelope construction
/// (<c>cli.doctor_report</c>) to the shared Rust core kernel.
/// </summary>
public static class CliRunner
{
    private static readonly JsonSerializerOptions JsonOutOptions = new()
    {
        WriteIndented = true,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
    };

    private static readonly (string Id, string Name)[] BuiltInPlugins =
    [
        ("com.scenaplayer.plugin.library", "Local Media"),
        ("com.scenaplayer.plugin.podcasts", "Podcasts"),
        ("com.scenaplayer.plugin.tubewall", "Wall"),
    ];

    public static bool IsHeadlessCliInvocation(IReadOnlyList<string> args)
    {
        if (args.Count == 0) return false;
        string first = args[0].Trim().ToLowerInvariant();
        return first is "--version" or "-v" or "--help" or "-h" or "--doctor" or "--ratings"
            or "--library-scan" or "--podcasts-list" or "--add-channel" or "--audio-devices"
            or "--refresh-imdb-ratings" or "--subscribe-podcast" or "--import-opml"
            or "--import-plugin" or "--remove-plugin" or "--run-wall-feeds"
            or "plugin" or "channel" or "diagnostics";
    }

    private sealed record ParsedCliRequest(
        string Mode,
        bool WantsJson,
        string? Action,
        int? ExitCode,
        Dictionary<string, JsonElement> Options,
        List<string> Positional,
        List<string> Errors);

    private static ParsedCliRequest ParseArgs(IReadOnlyList<string> rawArgs)
    {
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("cli.parse_args", new { args = rawArgs, stripProgramName = false });
            var opts = new Dictionary<string, JsonElement>(StringComparer.OrdinalIgnoreCase);
            if (data.TryGetProperty("options", out var optObj) && optObj.ValueKind == JsonValueKind.Object)
            {
                foreach (var p in optObj.EnumerateObject()) opts[p.Name] = p.Value.Clone();
            }
            var positional = data.TryGetProperty("positional", out var posArr) && posArr.ValueKind == JsonValueKind.Array
                ? posArr.EnumerateArray().Select(e => e.GetString() ?? string.Empty).ToList()
                : [];
            var errors = data.TryGetProperty("errors", out var errArr) && errArr.ValueKind == JsonValueKind.Array
                ? errArr.EnumerateArray().Select(e => e.GetString() ?? string.Empty).ToList()
                : [];
            return new ParsedCliRequest(
                data.GetProperty("mode").GetString() ?? "gui",
                data.GetProperty("wantsJson").GetBoolean(),
                data.TryGetProperty("action", out var act) && act.ValueKind == JsonValueKind.String ? act.GetString() : null,
                data.TryGetProperty("exitCode", out var ec) && ec.ValueKind == JsonValueKind.Number ? ec.GetInt32() : null,
                opts,
                positional,
                errors);
        }

        // Cross-platform fallback when spina_kernel.dll is unavailable (e.g., macOS net9.0 unit tests).
        bool wantsJson = false;
        string? action = null;
        var fallbackOpts = new Dictionary<string, JsonElement>(StringComparer.OrdinalIgnoreCase);
        var pos = new List<string>();
        var errs = new List<string>();
        void SetStr(string k, string v) => fallbackOpts[k] = JsonSerializer.SerializeToElement(v);
        void SetBool(string k, bool v) => fallbackOpts[k] = JsonSerializer.SerializeToElement(v);
        string? Take(ref int i, string flag)
        {
            if (i + 1 < rawArgs.Count && !rawArgs[i + 1].StartsWith("--", StringComparison.Ordinal))
                return rawArgs[++i];
            errs.Add($"{flag} requires a value");
            return null;
        }
        for (int i = 0; i < rawArgs.Count; i++)
        {
            string a = rawArgs[i];
            switch (a)
            {
                case "--json": wantsJson = true; break;
                case "--version" or "-v": action = "version"; break;
                case "--help" or "-h": action = "help"; break;
                case "--doctor": action = "doctor"; break;
                case "--podcasts-list": action = "podcasts_list"; break;
                case "--audio-devices": action = "audio_devices"; break;
                case "--refresh-imdb-ratings": action = "refresh_imdb_ratings"; break;
                case "--force": SetBool("force", true); break;
                case "--ratings": action = "ratings"; if (Take(ref i, a) is { } rq) SetStr("query", rq); break;
                case "--year": if (Take(ref i, a) is { } ys && int.TryParse(ys, out int y)) fallbackOpts["year"] = JsonSerializer.SerializeToElement(y); break;
                case "--type": if (Take(ref i, a) is { } tp) SetStr("type", tp.ToLowerInvariant()); break;
                case "--library-scan": action = "library_scan"; if (Take(ref i, a) is { } dir) SetStr("dir", dir); break;
                case "--subscribe-podcast": action = "subscribe_podcast"; if (Take(ref i, a) is { } pu) SetStr("url", pu); break;
                case "--import-opml": action = "import_opml"; if (Take(ref i, a) is { } op) SetStr("path", op); break;
                case "--import-plugin": action = "import_plugin"; if (Take(ref i, a) is { } ip) SetStr("path", ip); break;
                case "--remove-plugin": action = "remove_plugin"; if (Take(ref i, a) is { } rp) SetStr("id", rp); break;
                case "--add-channel":
                    action = "add_channel";
                    if (i + 2 < rawArgs.Count && !rawArgs[i + 1].StartsWith("--", StringComparison.Ordinal) && !rawArgs[i + 2].StartsWith("--", StringComparison.Ordinal))
                    {
                        SetStr("name", rawArgs[i + 1]);
                        SetStr("homeUrl", rawArgs[i + 2]);
                        i += 2;
                    }
                    else errs.Add("--add-channel requires <name> <https-url>");
                    break;
                default: pos.Add(a); break;
            }
        }
        int? exitCode = errs.Count > 0 ? 2 : (action is "version" or "help" ? 0 : null);
        return new ParsedCliRequest(action is not null || errs.Count > 0 ? "headless" : "gui", wantsJson, action, exitCode, fallbackOpts, pos, errs);
    }

    public static int Execute(
        IReadOnlyList<string> args,
        TextWriter stdout,
        TextWriter stderr,
        string? supportDirOverride = null)
    {
        var stripped = new List<string>();
        string? supportDir = supportDirOverride;
        for (int i = 0; i < args.Count; i++)
        {
            string a = args[i];
            if (string.Equals(a, "--support-dir", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Count)
            {
                supportDir = args[++i];
                continue;
            }
            if (a.StartsWith("--support-dir=", StringComparison.OrdinalIgnoreCase))
            {
                supportDir = a["--support-dir=".Length..];
                continue;
            }
            stripped.Add(a);
        }

        if (stripped.Count == 0)
        {
            WriteError(stderr, stdout, false, "No CLI command supplied.");
            return 2;
        }

        // Open core before parsing so cli.parse_args executes in Rust when DLL is present.
        using var kernel = new CoreKernelService();
        var parsed = ParseArgs(stripped);
        bool asJson = parsed.WantsJson;

        if (parsed.Errors.Count > 0)
        {
            WriteError(stderr, stdout, asJson, string.Join("; ", parsed.Errors));
            return parsed.ExitCode ?? 2;
        }

        if (parsed.Action == "version")
        {
            var payload = new
            {
                app = "Scena",
                platform = "windows",
                version = typeof(CliRunner).Assembly.GetName().Version?.ToString() ?? "0.3.2",
            };
            WriteOutput(stdout, asJson, payload, $"{payload.app} ({payload.platform}) {payload.version}");
            return 0;
        }

        if (parsed.Action == "help")
        {
            string[] commands =
            [
                "--version", "--help", "--doctor", "--ratings <title> [--year <y>] [--type movie|tv]",
                "--refresh-imdb-ratings [--force]", "--library-scan <dir>", "--podcasts-list",
                "--subscribe-podcast <url>", "--import-opml <path>", "--import-plugin <path>",
                "--remove-plugin <id>", "--audio-devices", "--add-channel <name> <https-url>",
                "--run-wall-feeds", "plugin list|enable|disable|import|remove", "channel list|enable|disable|import|remove",
                "diagnostics export [--json]",
            ];
            WriteOutput(stdout, asJson, new { ok = true, commands }, string.Join(Environment.NewLine, commands));
            return 0;
        }

        var prefs = new AppPreferencesStore(supportDir);
        prefs.Load();
        var channelsState = new ChannelsStateService(kernel, prefs);
        if (kernel.IsAvailable) channelsState.Load();
        var catalog = new ChannelCatalogService(kernel);
        catalog.LoadCatalog(customChannels: channelsState.State.CustomChannels);
        using var pluginHost = new ExternalStdioPluginHost(prefs.SupportDirectory);

        if (parsed.Action is not null)
        {
            return parsed.Action switch
            {
                "doctor" => HandleDoctorCommand(kernel, prefs, channelsState, catalog, pluginHost, stdout, asJson),
                "ratings" => HandleRatingsCommand(parsed.Options, kernel, prefs, stdout, stderr, asJson),
                "refresh_imdb_ratings" => HandleRefreshImdbCommand(parsed.Options, kernel, prefs, stdout, stderr, asJson),
                "library_scan" => HandleLibraryScanCommand(parsed.Options, kernel, prefs, stdout, stderr, asJson),
                "podcasts_list" => HandlePodcastsListCommand(kernel, prefs, stdout, stderr, asJson),
                "subscribe_podcast" => HandleSubscribePodcastCommand(parsed.Options, kernel, prefs, stdout, stderr, asJson),
                "import_opml" => HandleImportOpmlCommand(parsed.Options, kernel, prefs, stdout, stderr, asJson),
                "import_plugin" => HandleImportPluginCommand(parsed.Options, pluginHost, stdout, stderr, asJson),
                "remove_plugin" => HandleRemovePluginCommand(parsed.Options, pluginHost, stdout, stderr, asJson),
                "audio_devices" => HandleAudioDevicesCommand(stdout, asJson),
                "add_channel" => HandleAddChannelCommand(parsed.Options, kernel, channelsState, catalog, stdout, stderr, asJson),
                _ => FailUnknown(stderr, stdout, asJson, parsed.Action),
            };
        }

        if (parsed.Positional.Count == 0)
        {
            WriteError(stderr, stdout, asJson, "No CLI command supplied.");
            return 2;
        }

        string cmd = parsed.Positional[0].ToLowerInvariant();
        return cmd switch
        {
            "--run-wall-feeds" => HandleRunWallFeedsCommand(prefs, stdout, stderr, asJson),
            "plugin" => HandlePluginCommand(parsed.Positional, prefs, pluginHost, stdout, stderr, asJson),
            "channel" => HandleChannelCommand(parsed.Positional, kernel, channelsState, catalog, stdout, stderr, asJson),
            "diagnostics" => HandleDiagnosticsCommand(parsed.Positional, kernel, prefs, channelsState, catalog, pluginHost, stdout, stderr, asJson),
            _ => FailUnknown(stderr, stdout, asJson, cmd),
        };
    }

    private static int FailUnknown(TextWriter stderr, TextWriter stdout, bool asJson, string cmd)
    {
        WriteError(stderr, stdout, asJson, $"Unknown CLI command: {cmd}");
        return 2;
    }

    private static (string RenderBackend, string? MpvRenderer, string? FallbackReason) ResolveDoctorRenderBackend(
        bool mpvOk,
        string? mpvErr,
        bool forceSw,
        D3D11CapabilityProbeResult d3dProbe)
    {
        if (!mpvOk)
        {
            return ("none", null, mpvErr ?? "libmpv-2.dll is unavailable.");
        }
        if (forceSw || !d3dProbe.Available)
        {
            var swDecision = D3D11GpuRenderer.ResolveBackendDecision(
                forceSw,
                d3dProbe.Available,
                activeMpvRenderer: null,
                d3d11Error: d3dProbe.Error);
            return (swDecision.BackendId, null, swDecision.FallbackReason);
        }
        // D3D11 device probe succeeded, but gpu-next vs gpu is only confirmed once mpv creates a render context.
        return ("d3d11-available", null, null);
    }

    private static int HandleDiagnosticsCommand(
        List<string> args,
        CoreKernelService kernel,
        AppPreferencesStore prefs,
        ChannelsStateService channelsState,
        ChannelCatalogService catalog,
        ExternalStdioPluginHost pluginHost,
        TextWriter stdout,
        TextWriter stderr,
        bool asJson)
    {
        string action = args.Count > 1 ? args[1].ToLowerInvariant() : "export";
        if (action != "export")
        {
            WriteError(stderr, stdout, asJson, $"Unknown diagnostics action: {action}. Expected: diagnostics export");
            return 2;
        }
        bool mpvOk = MpvNative.TryProbeAvailability(out ulong mpvApi, out string? mpvErr);
        bool forceSw = D3D11GpuRenderer.IsForceSoftwareRenderRequested();
        var d3dProbe = MpvNative.ProbeD3D11RenderAvailability();
        var (renderBackend, activeMpvRenderer, fallbackReason) = ResolveDoctorRenderBackend(mpvOk, mpvErr, forceSw, d3dProbe);
        string? ytdlp = ExternalStdioPluginService.LocateBinary("yt-dlp");
        string? ffmpeg = ExternalStdioPluginService.LocateBinary("ffmpeg");
        var imdb = kernel.IsAvailable ? new RatingsService(kernel, prefs).GetIMDbStatus() : new IMDbStatusResult();
        string version = typeof(CliRunner).Assembly.GetName().Version?.ToString() ?? "0.3.2";
        var payload = new
        {
            schemaVersion = 1,
            exportedAtUtc = DateTimeOffset.UtcNow.ToString("O"),
            app = "Scena",
            platform = "windows",
            version,
            architecture = RuntimeInformation.ProcessArchitecture.ToString(),
            osDescription = RuntimeInformation.OSDescription,
            doctor = new
            {
                healthy = kernel.IsAvailable && mpvOk,
                renderBackend,
                activeMpvRenderer,
                renderFallbackReason = fallbackReason is null ? null : RotatingLogWriter.RedactSensitiveText(fallbackReason),
                channelsCount = catalog.Channels.Count,
                masterChannelsEnabled = channelsState.MasterEnabled,
                pluginsRegistered = BuiltInPlugins.Length + pluginHost.DiscoveredPlugins.Count,
                pluginDiscoveryErrors = pluginHost.DiscoveryErrors.Count,
            },
            core = new
            {
                available = kernel.IsAvailable,
                abiVersion = kernel.AbiVersion,
                libraryFile = kernel.ResolvedLibraryPath is null ? null : Path.GetFileName(kernel.ResolvedLibraryPath),
                error = kernel.UnavailableReason is null ? null : RotatingLogWriter.RedactSensitiveText(kernel.UnavailableReason),
            },
            companionTools = new
            {
                libmpv = new
                {
                    available = mpvOk,
                    apiVersion = mpvApi,
                    libraryFile = MpvNative.ResolvedLibraryPath is null ? null : Path.GetFileName(MpvNative.ResolvedLibraryPath),
                    error = mpvErr is null ? null : RotatingLogWriter.RedactSensitiveText(mpvErr),
                },
                ytDlp = new { available = ytdlp is not null },
                ffmpeg = new { available = ffmpeg is not null },
                imdb = new { available = imdb.Exists && imdb.RowCount > 0, rowCount = imdb.RowCount },
            },
            d3d11 = new
            {
                available = d3dProbe.Available,
                featureLevel = D3D11GpuRenderer.FormatFeatureLevel(d3dProbe.FeatureLevel),
                isHardwareAdapter = d3dProbe.IsHardwareAdapter,
                hdrOutputSupported = d3dProbe.HdrOutputSupported,
                isHdrSwapChain = false,
                swapChainFormat = "none",
            },
            recentLogTail = RotatingLogWriter.ReadRedactedTail(maxLines: 40),
        };
        WriteOutput(stdout, true, payload, string.Empty);
        return 0;
    }

    private static int HandleDoctorCommand(
        CoreKernelService kernel,
        AppPreferencesStore prefs,
        ChannelsStateService channelsState,
        ChannelCatalogService catalog,
        ExternalStdioPluginHost pluginHost,
        TextWriter stdout,
        bool asJson)
    {
        bool mpvOk = MpvNative.TryProbeAvailability(out ulong mpvApi, out string? mpvErr);
        bool forceSw = D3D11GpuRenderer.IsForceSoftwareRenderRequested();
        var d3dProbe = MpvNative.ProbeD3D11RenderAvailability();
        var (renderBackend, activeMpvRenderer, fallbackReason) = ResolveDoctorRenderBackend(mpvOk, mpvErr, forceSw, d3dProbe);
        string? ytdlp = ExternalStdioPluginService.LocateBinary("yt-dlp");
        var imdb = kernel.IsAvailable ? new RatingsService(kernel, prefs).GetIMDbStatus() : new IMDbStatusResult();
        string version = typeof(CliRunner).Assembly.GetName().Version?.ToString() ?? "0.3.2";
        var pluginErrors = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (var pe in pluginHost.DiscoveryErrors)
        {
            pluginErrors[pe.PluginId ?? pe.Path] = pe.Message;
        }
        int registeredPlugins = BuiltInPlugins.Length + pluginHost.DiscoveredPlugins.Count;
        int enabledPlugins = BuiltInPlugins.Count(p => !prefs.Current.DisabledBuiltInPlugins.Contains(p.Id, StringComparer.OrdinalIgnoreCase))
            + pluginHost.DiscoveredPlugins.Count(p => p.Enabled);
        var playbackBackend = new
        {
            mpvAvailable = mpvOk,
            mpvApiVersion = mpvApi,
            mpvPath = MpvNative.ResolvedLibraryPath,
            mpvError = mpvErr,
            d3d11RenderApiAvailable = d3dProbe.Available,
            d3d11FeatureLevel = D3D11GpuRenderer.FormatFeatureLevel(d3dProbe.FeatureLevel),
            d3d11Adapter = d3dProbe.AdapterName,
            hdrOutputSupported = d3dProbe.HdrOutputSupported,
            isHdrSwapChain = false,
            swapChainFormat = "none",
            activeMpvRenderer,
            renderBackend,
            renderFallbackReason = fallbackReason,
        };
        var extras = new
        {
            ytDlpPath = ytdlp,
            channelsStatePath = channelsState.StatePath,
            channelsCount = catalog.Channels.Count,
            imdbInstalled = imdb.Exists && imdb.RowCount > 0,
            imdbRowCount = imdb.RowCount,
        };

        if (kernel.IsAvailable)
        {
            var envelope = kernel.DispatchData("cli.doctor_report", new
            {
                platform = "windows",
                app = "Scena",
                version,
                architecture = RuntimeInformation.ProcessArchitecture.ToString(),
                osVersion = RuntimeInformation.OSDescription,
                coreOk = kernel.IsAvailable,
                coreAbiVersion = kernel.AbiVersion,
                corePath = kernel.ResolvedLibraryPath,
                coreError = kernel.UnavailableReason,
                supportDirectory = prefs.SupportDirectory,
                pluginsDirectory = pluginHost.PluginsDirectory,
                registeredPlugins,
                enabledPlugins,
                pluginErrors,
                playbackBackend,
                extras,
            });
            if (asJson)
            {
                stdout.WriteLine(JsonSerializer.Serialize(envelope, JsonOutOptions));
            }
            else
            {
                stdout.WriteLine($"healthy={envelope.GetProperty("healthy").GetBoolean()} kernel={kernel.IsAvailable} abi={kernel.AbiVersion} mpv={mpvOk} render={renderBackend} channels={catalog.Channels.Count} imdb={imdb.RowCount}");
            }
            return 0;
        }

        var fallbackPayload = new
        {
            schemaVersion = 1,
            healthy = false,
            app = "Scena",
            platform = "windows",
            version,
            core = new { ok = false, abiVersion = kernel.AbiVersion, path = kernel.ResolvedLibraryPath, error = kernel.UnavailableReason },
            directories = new { support = prefs.SupportDirectory, plugins = pluginHost.PluginsDirectory },
            plugins = new { registered = registeredPlugins, enabled = enabledPlugins, errors = pluginErrors },
            playbackBackend,
            extras,
        };
        WriteOutput(stdout, asJson, fallbackPayload, $"healthy=false kernel=false mpv={mpvOk} render={renderBackend} channels={catalog.Channels.Count} imdb={imdb.RowCount}");
        return 1;
    }

    private static int HandleAudioDevicesCommand(TextWriter stdout, bool asJson)
    {
        var devices = new List<object>();
        bool mpvOk = MpvNative.TryProbeAvailability(out _, out string? mpvErr);
        if (mpvOk)
        {
            using var player = new MpvPlayerService(MpvRenderMode.AudioOnly);
            foreach (var (name, desc) in player.GetAudioDevices())
            {
                devices.Add(new { name, description = desc });
            }
        }
        var payload = new { ok = mpvOk, count = devices.Count, devices, error = mpvOk ? null : mpvErr };
        WriteOutput(stdout, asJson, payload,
            devices.Count > 0 ? string.Join(Environment.NewLine, devices.Select(d => d.ToString())) : (mpvErr ?? "No audio devices reported."));
        return 0;
    }

    private static int HandleRefreshImdbCommand(
        Dictionary<string, JsonElement> opts,
        CoreKernelService kernel,
        AppPreferencesStore prefs,
        TextWriter stdout,
        TextWriter stderr,
        bool asJson)
    {
        if (!kernel.IsAvailable)
        {
            WriteError(stderr, stdout, asJson, kernel.UnavailableReason ?? "Native Rust core unavailable.");
            return 1;
        }
        bool force = opts.TryGetValue("force", out var fEl) && fEl.ValueKind == JsonValueKind.True;
        var ratings = new RatingsService(kernel, prefs);
        var status = ratings.GetIMDbStatus();
        if (!force && status.Exists && !IMDbDatasetDownloader.IsWeeklyRefreshDue(prefs.Current.ImdbLastAutoRefreshCheckIso, status.Exists))
        {
            WriteOutput(stdout, asJson, new { ok = true, refreshed = false, rowCount = status.RowCount }, $"IMDb index up to date ({status.RowCount:N0} rows).");
            return 0;
        }
        var (ok, rows, err) = ratings.DownloadIMDbDatasetAsync().GetAwaiter().GetResult();
        if (!ok)
        {
            WriteError(stderr, stdout, asJson, err ?? "Failed to refresh IMDb dataset.");
            return 1;
        }
        WriteOutput(stdout, asJson, new { ok = true, refreshed = true, rowCount = rows }, $"Updated {rows:N0} IMDb ratings.");
        return 0;
    }

    private static int HandleSubscribePodcastCommand(
        Dictionary<string, JsonElement> opts,
        CoreKernelService kernel,
        AppPreferencesStore prefs,
        TextWriter stdout,
        TextWriter stderr,
        bool asJson)
    {
        string? url = GetStringOpt(opts, "url");
        if (string.IsNullOrWhiteSpace(url))
        {
            WriteError(stderr, stdout, asJson, "Usage: --subscribe-podcast <https-url-or-file>");
            return 2;
        }
        var podcasts = new PodcastService(kernel, prefs);
        podcasts.Load();
        var show = podcasts.SubscribeFromUrlAsync(url).GetAwaiter().GetResult();
        if (show is null)
        {
            WriteError(stderr, stdout, asJson, podcasts.StatusMessage ?? "Failed to subscribe to podcast.");
            return 1;
        }
        WriteOutput(stdout, asJson, new { ok = true, id = show.Id, title = show.Title, episodeCount = show.Episodes.Count }, $"Subscribed to {show.Title} ({show.Episodes.Count} episodes).");
        return 0;
    }

    private static int HandleImportOpmlCommand(
        Dictionary<string, JsonElement> opts,
        CoreKernelService kernel,
        AppPreferencesStore prefs,
        TextWriter stdout,
        TextWriter stderr,
        bool asJson)
    {
        string? path = GetStringOpt(opts, "path");
        if (string.IsNullOrWhiteSpace(path) || !File.Exists(path))
        {
            WriteError(stderr, stdout, asJson, "Usage: --import-opml <file.opml>");
            return 2;
        }
        var podcasts = new PodcastService(kernel, prefs);
        podcasts.Load();
        int added = podcasts.ImportOpml(File.ReadAllBytes(path));
        WriteOutput(stdout, asJson, new { ok = true, added, message = podcasts.StatusMessage }, podcasts.StatusMessage ?? $"Imported {added} podcast(s).");
        return 0;
    }

    private static int HandleImportPluginCommand(
        Dictionary<string, JsonElement> opts,
        ExternalStdioPluginHost pluginHost,
        TextWriter stdout,
        TextWriter stderr,
        bool asJson)
    {
        string? path = GetStringOpt(opts, "path");
        if (string.IsNullOrWhiteSpace(path))
        {
            WriteError(stderr, stdout, asJson, "Usage: --import-plugin <plugin-dir-or-plugin.json>");
            return 2;
        }
        var imported = pluginHost.ImportPluginManifest(path, out string? err);
        if (imported is null)
        {
            WriteError(stderr, stdout, asJson, err ?? "Failed to import plugin.");
            return 1;
        }
        WriteOutput(stdout, asJson, new { ok = true, id = imported.Id, name = imported.Name, version = imported.Version }, $"Imported plugin {imported.Name} ({imported.Id}).");
        return 0;
    }

    private static int HandleRemovePluginCommand(
        Dictionary<string, JsonElement> opts,
        ExternalStdioPluginHost pluginHost,
        TextWriter stdout,
        TextWriter stderr,
        bool asJson)
    {
        string? id = GetStringOpt(opts, "id");
        if (string.IsNullOrWhiteSpace(id))
        {
            WriteError(stderr, stdout, asJson, "Usage: --remove-plugin <pluginId>");
            return 2;
        }
        if (!pluginHost.RemovePlugin(id, out string? err))
        {
            WriteError(stderr, stdout, asJson, err ?? $"Failed to remove plugin '{id}'.");
            return 1;
        }
        WriteOutput(stdout, asJson, new { ok = true, id, removed = true }, $"Removed plugin {id}");
        return 0;
    }

    private static int HandleRunWallFeedsCommand(
        AppPreferencesStore prefs,
        TextWriter stdout,
        TextWriter stderr,
        bool asJson)
    {
        var wall = new VideoWallService(prefs);
        wall.Load();
        var feeds = new FeedConfigStore(wall);
        string downloadsDir = Path.Combine(prefs.SupportDirectory, "WallFeeds");
        var summary = WallFeedScheduler.RunFeedsAsync(feeds, downloadsDir).GetAwaiter().GetResult();
        if (summary.FeedsSucceeded == 0 && summary.Errors.Count > 0)
        {
            WriteError(stderr, stdout, asJson, string.Join("; ", summary.Errors));
            return 1;
        }
        WriteOutput(stdout, asJson, new { ok = true, summary }, $"Wall feeds: {summary.FeedsSucceeded}/{summary.FeedsAttempted} ok, {summary.TotalDownloaded} downloaded, {summary.TotalPruned} pruned.");
        return 0;
    }

    private static int HandlePluginCommand(
        List<string> args,
        AppPreferencesStore prefs,
        ExternalStdioPluginHost pluginHost,
        TextWriter stdout,
        TextWriter stderr,
        bool asJson)
    {
        string action = args.Count > 1 ? args[1].ToLowerInvariant() : "list";
        if (action == "list")
        {
            var builtins = BuiltInPlugins.Select(p => new
            {
                id = p.Id,
                name = p.Name,
                kind = "built-in",
                enabled = !prefs.Current.DisabledBuiltInPlugins.Contains(p.Id, StringComparer.OrdinalIgnoreCase),
            });
            var externals = pluginHost.DiscoveredPlugins.Select(p => new
            {
                id = p.Id,
                name = p.Name,
                kind = p.Kind,
                enabled = p.Enabled,
            });
            var list = builtins.Concat(externals).ToList();
            WriteOutput(stdout, asJson, new { plugins = list },
                string.Join(Environment.NewLine, list.Select(p => $"{p.id}\t{(p.enabled ? "enabled" : "disabled")}\t{p.kind}\t{p.name}")));
            return 0;
        }
        if (action == "import" && args.Count >= 3)
        {
            var opts = new Dictionary<string, JsonElement> { ["path"] = JsonSerializer.SerializeToElement(args[2]) };
            return HandleImportPluginCommand(opts, pluginHost, stdout, stderr, asJson);
        }
        if (action == "remove" && args.Count >= 3)
        {
            var opts = new Dictionary<string, JsonElement> { ["id"] = JsonSerializer.SerializeToElement(args[2]) };
            return HandleRemovePluginCommand(opts, pluginHost, stdout, stderr, asJson);
        }
        if (action is "enable" or "disable")
        {
            if (args.Count < 3) { WriteError(stderr, stdout, asJson, $"Usage: plugin {action} <pluginId>"); return 2; }
            string id = args[2].Trim();
            bool enable = action == "enable";
            if (pluginHost.DiscoveredPlugins.Any(p => string.Equals(p.Id, id, StringComparison.OrdinalIgnoreCase)))
            {
                if (!pluginHost.SetPluginEnabled(id, enable, out string? err)) { WriteError(stderr, stdout, asJson, err ?? "Failed saving plugin registry."); return 1; }
                WriteOutput(stdout, asJson, new { ok = true, id, enabled = enable }, $"{id}: {(enable ? "enabled" : "disabled")}");
                return 0;
            }
            bool ok = prefs.Update(p =>
            {
                p.DisabledBuiltInPlugins.RemoveAll(x => string.Equals(x, id, StringComparison.OrdinalIgnoreCase));
                if (!enable) p.DisabledBuiltInPlugins.Add(id);
            });
            if (!ok) { WriteError(stderr, stdout, asJson, $"Failed to persist plugin state for '{id}'."); return 1; }
            WriteOutput(stdout, asJson, new { ok = true, id, enabled = enable }, $"{id}: {(enable ? "enabled" : "disabled")}");
            return 0;
        }
        WriteError(stderr, stdout, asJson, $"Unknown plugin action: {action}");
        return 2;
    }

    private static int HandleChannelCommand(
        List<string> args, CoreKernelService kernel, ChannelsStateService state, ChannelCatalogService catalog,
        TextWriter stdout, TextWriter stderr, bool asJson)
    {
        if (!kernel.IsAvailable) { WriteError(stderr, stdout, asJson, kernel.UnavailableReason ?? "Native Rust core unavailable."); return 1; }
        string action = args.Count > 1 ? args[1].ToLowerInvariant() : "list";
        switch (action)
        {
            case "list":
                var items = state.OrderChannels(catalog.Channels).Select(c => new
                {
                    id = c.PluginId, slug = c.Slug, name = c.Name, section = c.Section.ToString().ToLowerInvariant(),
                    enabled = state.IsChannelEnabled(c.PluginId), secret = state.IsChannelSecret(c.PluginId),
                    pinned = state.IsChannelPinned(c.PluginId), custom = c.IsCustom,
                }).ToList();
                WriteOutput(stdout, asJson, new { masterEnabled = state.MasterEnabled, channels = items },
                    string.Join(Environment.NewLine, items.Select(c => $"{c.id}\t{(c.enabled ? "enabled" : "disabled")}\t{c.name}")));
                return 0;
            case "enable" or "disable":
                if (args.Count < 3) { WriteError(stderr, stdout, asJson, $"Usage: channel {action} <channelId>"); return 2; }
                string id = args[2].Trim();
                bool enable = action == "enable";
                if (!state.SetChannelEnabled(id, enable)) { WriteError(stderr, stdout, asJson, state.StatusMessage ?? $"Failed to update '{id}'."); return 1; }
                WriteOutput(stdout, asJson, new { ok = true, id, enabled = enable }, $"{id}: {(enable ? "enabled" : "disabled")}");
                return 0;
            case "import":
                if (args.Count < 3 || !File.Exists(args[2])) { WriteError(stderr, stdout, asJson, "Usage: channel import <manifest.json>"); return 2; }
                var desc = state.ImportCustomChannelJson(File.ReadAllText(args[2]), catalog.Channels.Select(c => c.PluginId).ToList(), catalog.Channels.Select(c => c.DataStoreUuid).ToList(), out string? err);
                if (desc is null) { WriteError(stderr, stdout, asJson, err ?? "Failed to import custom channel."); return 1; }
                WriteOutput(stdout, asJson, new { ok = true, id = desc.Id, name = desc.Name }, $"Imported {desc.Name} ({desc.Id})");
                return 0;
            case "remove":
                if (args.Count < 3) { WriteError(stderr, stdout, asJson, "Usage: channel remove <channelId>"); return 2; }
                string remId = args[2].Trim();
                if (!state.RemoveCustomChannel(remId)) { WriteError(stderr, stdout, asJson, state.StatusMessage ?? $"Failed to remove '{remId}'."); return 1; }
                WriteOutput(stdout, asJson, new { ok = true, id = remId, removed = true }, $"Removed {remId}");
                return 0;
            default:
                WriteError(stderr, stdout, asJson, $"Unknown channel action: {action}");
                return 2;
        }
    }

    private static int HandleRatingsCommand(
        Dictionary<string, JsonElement> opts, CoreKernelService kernel, AppPreferencesStore prefs,
        TextWriter stdout, TextWriter stderr, bool asJson)
    {
        string? title = GetStringOpt(opts, "query");
        if (string.IsNullOrWhiteSpace(title)) { WriteError(stderr, stdout, asJson, "Usage: --ratings <title> [--year <yyyy>] [--type movie|tv]"); return 2; }
        if (!kernel.IsAvailable) { WriteError(stderr, stdout, asJson, kernel.UnavailableReason ?? "Native Rust core unavailable."); return 1; }
        int? year = opts.TryGetValue("year", out var yEl) && yEl.ValueKind == JsonValueKind.Number ? yEl.GetInt32() : null;
        string kind = GetStringOpt(opts, "type") == "tv" ? "tv" : "movie";
        var state = new RatingsService(kernel, prefs).ResolveMediaRatingsAsync(title, year, kind).GetAwaiter().GetResult();
        var payload = new
        {
            ok = true, query = title, year, kind,
            found = state.ImdbRating is > 0 || state.DoubanRating is > 0 || !string.IsNullOrWhiteSpace(state.ImdbId),
            imdbId = state.ImdbId, imdbRating = state.ImdbRating, imdbVotes = state.ImdbVotes,
            doubanId = state.DoubanId, doubanRating = state.DoubanRating, doubanVotes = state.DoubanVotes, doubanSearchUrl = state.DoubanSearchUrl,
        };
        WriteOutput(stdout, asJson, payload, payload.found ? $"{title}: imdb={state.ImdbRating?.ToString("0.0") ?? "-"} douban={state.DoubanRating?.ToString("0.0") ?? "-"}" : $"{title}: no cached/offline ratings found");
        return 0;
    }

    private static int HandleLibraryScanCommand(
        Dictionary<string, JsonElement> opts, CoreKernelService kernel, AppPreferencesStore prefs,
        TextWriter stdout, TextWriter stderr, bool asJson)
    {
        string? dir = GetStringOpt(opts, "dir");
        if (string.IsNullOrWhiteSpace(dir)) { WriteError(stderr, stdout, asJson, "Usage: --library-scan <dir>"); return 2; }
        if (!Directory.Exists(dir)) { WriteError(stderr, stdout, asJson, $"Directory not found: {dir}"); return 1; }
        if (!kernel.IsAvailable) { WriteError(stderr, stdout, asJson, kernel.UnavailableReason ?? "Native Rust core unavailable."); return 1; }
        var projected = new LocalLibraryService(kernel, prefs).ScanDirectory(dir).Select(i => new
        {
            filePath = i.FilePath, fileName = i.FileName, title = i.DisplayTitle, kind = i.Kind, year = i.Year,
            season = i.Season, episode = i.Episode, imdbId = i.ImdbId, imdbRating = i.ImdbRating,
            posterPath = i.EffectiveArtworkPath, sizeBytes = i.FileSizeBytes,
        }).ToList();
        WriteOutput(stdout, asJson, new { ok = true, directory = Path.GetFullPath(dir), count = projected.Count, items = projected },
            string.Join(Environment.NewLine, projected.Select(p => $"{p.kind}\t{p.title}\t{p.filePath}")));
        return 0;
    }

    private static int HandlePodcastsListCommand(
        CoreKernelService kernel, AppPreferencesStore prefs, TextWriter stdout, TextWriter stderr, bool asJson)
    {
        var podcasts = new PodcastService(kernel, prefs);
        if (!podcasts.Load() && podcasts.IsCorruptStore) { WriteError(stderr, stdout, asJson, podcasts.StatusMessage ?? "Podcast store is corrupt."); return 1; }
        var shows = podcasts.Document.Shows.Select(s => new { id = s.Id, title = s.Title, feedUrl = s.FeedUrl, episodeCount = s.Episodes.Count }).ToList();
        WriteOutput(stdout, asJson, new { ok = true, count = shows.Count, shows }, string.Join(Environment.NewLine, shows.Select(s => $"{s.id}\t{s.episodeCount}\t{s.title}")));
        return 0;
    }

    private static int HandleAddChannelCommand(
        Dictionary<string, JsonElement> opts, CoreKernelService kernel, ChannelsStateService state, ChannelCatalogService catalog,
        TextWriter stdout, TextWriter stderr, bool asJson)
    {
        string? name = GetStringOpt(opts, "name");
        string? rawUrl = GetStringOpt(opts, "homeUrl");
        if (string.IsNullOrWhiteSpace(name) || string.IsNullOrWhiteSpace(rawUrl)) { WriteError(stderr, stdout, asJson, "Usage: --add-channel <name> <url>"); return 2; }
        if (!Uri.TryCreate(rawUrl.Trim(), UriKind.Absolute, out var uri) || !string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase) || string.IsNullOrWhiteSpace(uri.Host))
        {
            WriteError(stderr, stdout, asJson, "Channel URL must be a valid https:// URL.");
            return 2;
        }
        if (!kernel.IsAvailable) { WriteError(stderr, stdout, asJson, kernel.UnavailableReason ?? "Native Rust core unavailable."); return 1; }
        string slug = new string(name.ToLowerInvariant().Select(c => char.IsAsciiLetterOrDigit(c) ? c : '-').ToArray()).Trim('-');
        while (slug.Contains("--", StringComparison.Ordinal)) slug = slug.Replace("--", "-", StringComparison.Ordinal);
        if (string.IsNullOrEmpty(slug)) slug = $"site-{Guid.NewGuid():N}"[..13];
        var manifest = new { id = $"com.scenaplayer.plugin.custom.{slug}", name = name.Trim(), homeURL = uri.AbsoluteUri, allowedHosts = new[] { uri.Host }, category = "watching", isolatedDataStoreID = Guid.NewGuid().ToString("D") };
        var desc = state.ImportCustomChannelJson(JsonSerializer.Serialize(manifest), catalog.Channels.Select(c => c.PluginId).ToList(), catalog.Channels.Select(c => c.DataStoreUuid).ToList(), out string? err);
        if (desc is null) { WriteError(stderr, stdout, asJson, err ?? "Failed to add custom channel."); return 1; }
        WriteOutput(stdout, asJson, new { ok = true, id = desc.Id, name = desc.Name, homeUrl = desc.HomeURL }, $"Added {desc.Name} ({desc.Id})");
        return 0;
    }

    private static string? GetStringOpt(Dictionary<string, JsonElement> opts, string key) =>
        opts.TryGetValue(key, out var el) && el.ValueKind == JsonValueKind.String ? el.GetString() : null;

    private static void WriteOutput(TextWriter stdout, bool asJson, object payload, string textLine) =>
        stdout.WriteLine(asJson ? JsonSerializer.Serialize(payload, JsonOutOptions) : textLine);

    private static void WriteError(TextWriter stderr, TextWriter stdout, bool asJson, string message)
    {
        if (asJson) stdout.WriteLine(JsonSerializer.Serialize(new { ok = false, error = message }, JsonOutOptions));
        else stderr.WriteLine(message);
    }
}

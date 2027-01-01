using System.Diagnostics;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Scena.Windows.Services;

public sealed record YtDlpProbeResult(bool Available, string? BinaryPath, string? Version, string? Error);

public sealed class PluginRegistryDocument
{
    [JsonPropertyName("schemaVersion")]
    public int SchemaVersion { get; set; } = 1;

    [JsonPropertyName("disabledIds")]
    public List<string> DisabledIds { get; set; } = [];

    [JsonPropertyName("enabledIds")]
    public List<string> EnabledIds { get; set; } = [];

    [JsonPropertyName("paths")]
    public Dictionary<string, string> Paths { get; set; } = new(StringComparer.OrdinalIgnoreCase);

    [JsonPropertyName("updatedAt")]
    public string? UpdatedAt { get; set; }
}

public sealed record DiscoveredStdioPlugin(
    string Id,
    string Name,
    string Version,
    string Summary,
    string Kind,
    IReadOnlyList<string> Capabilities,
    IReadOnlyList<string> Permissions,
    string Author,
    string? ExecutablePath,
    string? ResolvedExecutablePath,
    string ManifestPath,
    string PluginDir,
    bool Enabled);

public sealed record StdioPluginDiscoveryError(string Path, string? PluginId, string Code, string Message);

public sealed record JsonRpcParseResult(bool Ok, JsonElement Id, JsonElement Result, int? ErrorCode, string? ErrorMessage);

public enum StdioPluginRuntimeStatus
{
    Stopped,
    Running,
    Error,
}

/// <summary>
/// Safe external stdio JSON-RPC / subprocess plugin runner and generic <c>plugin.json</c> lifecycle host.
/// Delegates discovery, registry persistence, and JSON-RPC framing/parsing to Rust <c>plugins.*</c> ops.
/// Strictly uses <see cref="ProcessStartInfo.ArgumentList"/> with zero shell interpolation.
/// </summary>
public static class ExternalStdioPluginService
{
    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        WriteIndented = true,
        PropertyNameCaseInsensitive = true,
    };

    public static string? LocateBinary(string baseName = "yt-dlp")
    {
        string pathEnv = Environment.GetEnvironmentVariable("PATH") ?? string.Empty;
        string[] names = OperatingSystem.IsWindows()
            ? [$"{baseName}.exe", $"{baseName}.cmd", baseName]
            : [baseName];
        foreach (string dir in pathEnv.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
        {
            foreach (string name in names)
            {
                try
                {
                    string candidate = Path.Combine(dir.Trim(), name);
                    if (File.Exists(candidate)) return candidate;
                }
                catch { }
            }
        }
        return null;
    }

    public static string GetRegistryPath(string supportDir) =>
        Path.Combine(supportDir, "plugins-registry.json");

    public static PluginRegistryDocument LoadRegistry(string filePath, out bool corrupt, out string? error)
    {
        corrupt = false;
        error = null;
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("plugins.registry_load", new { filePath });
            corrupt = data.TryGetProperty("corrupt", out var c) && c.GetBoolean();
            error = data.TryGetProperty("error", out var e) && e.ValueKind == JsonValueKind.String ? e.GetString() : null;
            if (data.TryGetProperty("registry", out var reg))
            {
                return reg.Deserialize<PluginRegistryDocument>(JsonOpts) ?? new PluginRegistryDocument();
            }
            return new PluginRegistryDocument();
        }
        if (!File.Exists(filePath)) return new PluginRegistryDocument();
        try
        {
            return JsonSerializer.Deserialize<PluginRegistryDocument>(File.ReadAllText(filePath), JsonOpts) ?? new PluginRegistryDocument();
        }
        catch (Exception ex)
        {
            corrupt = true;
            error = ex.Message;
            return new PluginRegistryDocument();
        }
    }

    public static bool SaveRegistry(string filePath, PluginRegistryDocument registry, out string? error)
    {
        error = null;
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            try
            {
                var data = kernel.DispatchData("plugins.registry_save", new { filePath, registry });
                return data.TryGetProperty("saved", out var s) && s.GetBoolean();
            }
            catch (Exception ex)
            {
                error = ex.Message;
                return false;
            }
        }
        try
        {
            string? dir = Path.GetDirectoryName(filePath);
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
            registry.UpdatedAt = DateTimeOffset.UtcNow.ToString("O");
            string tmp = $"{filePath}.{Guid.NewGuid():N}.tmp";
            File.WriteAllText(tmp, JsonSerializer.Serialize(registry, JsonOpts), Encoding.UTF8);
            File.Move(tmp, filePath, overwrite: true);
            return true;
        }
        catch (Exception ex)
        {
            error = ex.Message;
            return false;
        }
    }

    public static (IReadOnlyList<DiscoveredStdioPlugin> Plugins, IReadOnlyList<StdioPluginDiscoveryError> Errors) DiscoverPlugins(
        string pluginsDir,
        IReadOnlyList<string>? enabledIds = null,
        IReadOnlyList<string>? disabledIds = null)
    {
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("plugins.discover_stdio", new
            {
                pluginsDir,
                enabledIds,
                disabledIds = disabledIds ?? [],
            });
            var plugins = data.TryGetProperty("plugins", out var pArr) && pArr.ValueKind == JsonValueKind.Array
                ? pArr.Deserialize<List<DiscoveredStdioPlugin>>(JsonOpts) ?? []
                : [];
            var errors = data.TryGetProperty("errors", out var eArr) && eArr.ValueKind == JsonValueKind.Array
                ? eArr.Deserialize<List<StdioPluginDiscoveryError>>(JsonOpts) ?? []
                : [];
            return (plugins, errors);
        }

        // Cross-platform non-DLL fallback for headless macOS xUnit tests.
        var list = new List<DiscoveredStdioPlugin>();
        var errs = new List<StdioPluginDiscoveryError>();
        if (!Directory.Exists(pluginsDir)) return (list, errs);
        var disabled = new HashSet<string>(disabledIds ?? [], StringComparer.OrdinalIgnoreCase);
        var allowed = enabledIds is null ? null : new HashSet<string>(enabledIds, StringComparer.OrdinalIgnoreCase);
        foreach (string dir in Directory.EnumerateDirectories(pluginsDir).OrderBy(d => d, StringComparer.Ordinal))
        {
            string name = Path.GetFileName(dir);
            if (name.StartsWith('.')) continue;
            string manifestPath = Path.Combine(dir, "plugin.json");
            if (!File.Exists(manifestPath)) continue;
            try
            {
                using var doc = JsonDocument.Parse(File.ReadAllText(manifestPath));
                var root = doc.RootElement;
                string id = root.GetProperty("id").GetString() ?? string.Empty;
                string pName = root.GetProperty("name").GetString() ?? id;
                string ver = root.GetProperty("version").GetString() ?? "0.0.0";
                string kind = root.GetProperty("kind").GetString() ?? "external-stdio";
                string summary = root.TryGetProperty("summary", out var s) ? s.GetString() ?? "" : "";
                string author = root.TryGetProperty("author", out var a) ? a.GetString() ?? "Scena" : "Scena";
                string? execRel = root.TryGetProperty("executablePath", out var ep) ? ep.GetString() : null;
                if (!string.IsNullOrWhiteSpace(execRel) && (Path.IsPathRooted(execRel) || execRel.Contains("..", StringComparison.Ordinal)))
                {
                    errs.Add(new StdioPluginDiscoveryError(manifestPath, id, "executableOutsidePluginDir", "executablePath escapes plugin directory"));
                    continue;
                }
                string? execAbs = string.IsNullOrWhiteSpace(execRel) ? null : Path.Combine(dir, execRel);
                var caps = root.TryGetProperty("capabilities", out var ca) && ca.ValueKind == JsonValueKind.Array
                    ? ca.EnumerateArray().Select(e => e.GetString() ?? "").Where(x => x.Length > 0).ToList()
                    : [];
                var perms = root.TryGetProperty("permissions", out var pa) && pa.ValueKind == JsonValueKind.Array
                    ? pa.EnumerateArray().Select(e => e.GetString() ?? "").Where(x => x.Length > 0).ToList()
                    : [];
                bool enabled = !disabled.Contains(id) && (allowed is null || allowed.Contains(id));
                list.Add(new DiscoveredStdioPlugin(id, pName, ver, summary, kind, caps, perms, author, execRel, execAbs, manifestPath, dir, enabled));
            }
            catch (Exception ex)
            {
                errs.Add(new StdioPluginDiscoveryError(manifestPath, null, "invalidJson", ex.Message));
            }
        }
        return (list, errs);
    }

    public static string FrameJsonRpcLine(object id, string method, object? paramsObj = null)
    {
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("plugins.jsonrpc_frame", new
            {
                id,
                method,
                @params = paramsObj ?? new { },
            });
            return data.GetProperty("line").GetString() ?? throw new InvalidOperationException("Missing framed JSON-RPC line.");
        }
        return JsonSerializer.Serialize(new
        {
            jsonrpc = "2.0",
            id,
            method = method.Trim(),
            @params = paramsObj ?? new { },
        }) + "\n";
    }

    public static JsonRpcParseResult ParseJsonRpcResponse(string raw, object? expectedId = null)
    {
        var kernel = CoreKernelService.Shared;
        if (kernel.IsAvailable)
        {
            var data = kernel.DispatchData("plugins.jsonrpc_parse", new { raw, expectedId });
            bool ok = data.GetProperty("ok").GetBoolean();
            var id = data.GetProperty("id").Clone();
            var result = data.TryGetProperty("result", out var r) ? r.Clone() : default;
            int? errCode = null;
            string? errMsg = null;
            if (!ok && data.TryGetProperty("error", out var err) && err.ValueKind == JsonValueKind.Object)
            {
                errCode = err.TryGetProperty("code", out var c) ? c.GetInt32() : -32603;
                errMsg = err.TryGetProperty("message", out var m) ? m.GetString() : "Unknown JSON-RPC error";
            }
            return new JsonRpcParseResult(ok, id, result, errCode, errMsg);
        }

        using var doc = JsonDocument.Parse(raw.Trim());
        var root = doc.RootElement;
        if (!root.TryGetProperty("jsonrpc", out var jv) || jv.GetString() != "2.0")
            throw new InvalidDataException("Expected jsonrpc == \"2.0\".");
        var respId = root.TryGetProperty("id", out var idEl) ? idEl.Clone() : default;
        if (expectedId is not null && !string.Equals(respId.ToString(), expectedId.ToString(), StringComparison.Ordinal))
            throw new InvalidDataException("JSON-RPC response id mismatch.");
        bool hasRes = root.TryGetProperty("result", out var resEl);
        bool hasErr = root.TryGetProperty("error", out var errEl);
        if (hasRes == hasErr) throw new InvalidDataException("JSON-RPC response must contain exactly one of result or error.");
        if (hasErr)
        {
            return new JsonRpcParseResult(false, respId, default,
                errEl.TryGetProperty("code", out var ec) ? ec.GetInt32() : -32603,
                errEl.TryGetProperty("message", out var em) ? em.GetString() : "Unknown JSON-RPC error");
        }
        return new JsonRpcParseResult(true, respId, resEl.Clone(), null, null);
    }

    internal const int MaxCapturedStdoutBytes = 4 * 1024 * 1024;
    internal const int MaxCapturedStderrBytes = 256 * 1024;
    private const int MaxPluginStderrRingBytes = 64 * 1024;

    private static readonly HashSet<string> AllowedChildEnvVars = new(StringComparer.OrdinalIgnoreCase)
    {
        "PATH", "PATHEXT", "SYSTEMROOT", "WINDIR", "SYSTEMDRIVE", "COMSPEC",
        "TEMP", "TMP", "TMPDIR", "HOME", "USERPROFILE", "LOCALAPPDATA", "APPDATA",
        "PROGRAMDATA", "PROGRAMFILES", "PROGRAMFILES(X86)", "COMMONPROGRAMFILES",
        "COMMONPROGRAMFILES(X86)", "OS", "USERNAME", "USER",
        "LANG", "LC_ALL", "LC_CTYPE", "TERM",
        "NUMBER_OF_PROCESSORS", "PROCESSOR_ARCHITECTURE", "PROCESSOR_IDENTIFIER",
        "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME",
        "SSL_CERT_FILE", "SSL_CERT_DIR", "REQUESTS_CA_BUNDLE",
    };

    internal static void SanitizeChildEnvironment(ProcessStartInfo psi)
    {
        var keysToRemove = new List<string>();
        foreach (string key in psi.Environment.Keys)
        {
            if (!AllowedChildEnvVars.Contains(key))
            {
                keysToRemove.Add(key);
            }
        }
        foreach (string key in keysToRemove)
        {
            psi.Environment.Remove(key);
        }
    }

    private static async Task<(string Text, bool ExceededCap)> ReadBoundedStreamAsync(
        Stream stream,
        int maxBytes,
        CancellationToken ct)
    {
        byte[] chunk = new byte[8192];
        using var ms = new MemoryStream(Math.Min(maxBytes, 16 * 1024));
        bool exceeded = false;
        while (true)
        {
            int read = await stream.ReadAsync(chunk.AsMemory(), ct).ConfigureAwait(false);
            if (read <= 0) break;
            int remaining = maxBytes - (int)ms.Length;
            if (remaining > 0)
            {
                int toWrite = Math.Min(remaining, read);
                ms.Write(chunk, 0, toWrite);
                if (toWrite < read)
                {
                    exceeded = true;
                    break;
                }
            }
            else
            {
                exceeded = true;
                break;
            }
        }
        return (Encoding.UTF8.GetString(ms.GetBuffer(), 0, (int)ms.Length), exceeded);
    }

    internal static async Task<(int ExitCode, string Stdout, string Stderr, bool TimedOut, string? StartError)> RunProcessCaptureAsync(
        string fileName,
        IReadOnlyList<string> arguments,
        TimeSpan timeout,
        CancellationToken ct = default)
    {
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        cts.CancelAfter(timeout);
        var psi = new ProcessStartInfo
        {
            FileName = fileName,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        SanitizeChildEnvironment(psi);
        foreach (string arg in arguments) psi.ArgumentList.Add(arg);
        using var proc = Process.Start(psi);
        if (proc is null)
            return (-1, string.Empty, string.Empty, false, $"Failed to spawn {Path.GetFileName(fileName)} process.");
        try
        {
            Task<(string Text, bool ExceededCap)> stdoutTask =
                ReadBoundedStreamAsync(proc.StandardOutput.BaseStream, MaxCapturedStdoutBytes, cts.Token);
            Task<(string Text, bool ExceededCap)> stderrTask =
                ReadBoundedStreamAsync(proc.StandardError.BaseStream, MaxCapturedStderrBytes, cts.Token);
            await Task.WhenAll(stdoutTask, stderrTask).ConfigureAwait(false);
            var (stdout, stdoutExceeded) = stdoutTask.Result;
            var (stderr, _) = stderrTask.Result;
            if (stdoutExceeded)
            {
                try { if (!proc.HasExited) proc.Kill(entireProcessTree: true); } catch { }
                return (-1, string.Empty, stderr, false, $"Process stdout exceeded {MaxCapturedStdoutBytes / (1024 * 1024)} MiB cap.");
            }
            await proc.WaitForExitAsync(cts.Token).ConfigureAwait(false);
            return (proc.ExitCode, stdout, stderr, false, null);
        }
        catch (OperationCanceledException)
        {
            try { if (!proc.HasExited) proc.Kill(entireProcessTree: true); } catch { }
            return (-1, string.Empty, string.Empty, true, null);
        }
    }

    internal static int PluginStderrRingCapacityBytes => MaxPluginStderrRingBytes;

    public static async Task<YtDlpProbeResult> ProbeYtDlpAsync(CancellationToken ct = default)
    {
        string? bin = LocateBinary("yt-dlp");
        if (bin is null) return new YtDlpProbeResult(false, null, null, "yt-dlp binary not found on PATH.");
        try
        {
            var result = await RunProcessCaptureAsync(bin, ["--version"], TimeSpan.FromSeconds(5), ct);
            if (result.StartError is not null) return new YtDlpProbeResult(false, bin, null, result.StartError);
            if (result.TimedOut) return new YtDlpProbeResult(false, bin, null, "yt-dlp --version timed out.");
            return result.ExitCode == 0
                ? new YtDlpProbeResult(true, bin, result.Stdout.Trim(), null)
                : new YtDlpProbeResult(false, bin, null, string.IsNullOrWhiteSpace(result.Stderr) ? $"yt-dlp exited with code {result.ExitCode}." : result.Stderr.Trim());
        }
        catch (Exception ex) { return new YtDlpProbeResult(false, bin, null, ex.Message); }
    }

    public static async Task<(bool Ok, JsonDocument? Metadata, string? Error)> FetchMetadataJsonAsync(
        string pageUrl,
        TimeSpan? timeout = null,
        CancellationToken ct = default)
    {
        if (!Uri.TryCreate(pageUrl?.Trim(), UriKind.Absolute, out var uri)
            || !string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
            return (false, null, "yt-dlp extraction requires an https:// URL.");

        string? bin = LocateBinary("yt-dlp");
        if (bin is null) return (false, null, "yt-dlp is not installed on PATH.");
        try
        {
            var result = await RunProcessCaptureAsync(
                bin, ["--dump-single-json", "--no-warnings", "--no-playlist", "--", uri.AbsoluteUri], timeout ?? TimeSpan.FromSeconds(25), ct);
            if (result.StartError is not null) return (false, null, result.StartError);
            if (result.TimedOut) return (false, null, "yt-dlp metadata extraction timed out.");
            if (result.ExitCode != 0 || string.IsNullOrWhiteSpace(result.Stdout))
                return (false, null, string.IsNullOrWhiteSpace(result.Stderr) ? $"yt-dlp failed (exit {result.ExitCode})." : result.Stderr.Trim());
            return (true, JsonDocument.Parse(result.Stdout), null);
        }
        catch (Exception ex) { return (false, null, ex.Message); }
    }
}

/// <summary>
/// Manages discovered external stdio plugin processes (start, stop, restart, enable/disable,
/// import, remove, and serialized JSON-RPC 2.0 request/response calls).
/// </summary>
public sealed class ExternalStdioPluginHost : IDisposable
{
    private readonly string _pluginsDir;
    private readonly string _registryPath;
    private readonly object _gate = new();
    private sealed class BoundedStderrRing(int maxBytes)
    {
        private readonly object _lock = new();
        private readonly Queue<string> _lines = new();
        private int _totalBytes;

        public void Append(string line)
        {
            int bytes = Encoding.UTF8.GetByteCount(line) + 1;
            lock (_lock)
            {
                _lines.Enqueue(line);
                _totalBytes += bytes;
                while (_totalBytes > maxBytes && _lines.Count > 1)
                {
                    string oldest = _lines.Dequeue();
                    _totalBytes -= Encoding.UTF8.GetByteCount(oldest) + 1;
                }
            }
        }

        public string Snapshot()
        {
            lock (_lock)
            {
                return string.Join(Environment.NewLine, _lines);
            }
        }
    }

    private readonly Dictionary<string, Process> _processes = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<string, BoundedStderrRing> _stderrRings = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<string, SemaphoreSlim> _rpcLocks = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<string, (StdioPluginRuntimeStatus Status, string? Error)> _statuses = new(StringComparer.OrdinalIgnoreCase);
    private int _nextRpcId = 1;

    public string GetRecentStderr(string pluginId)
    {
        lock (_gate)
        {
            return _stderrRings.TryGetValue(pluginId, out var ring) ? ring.Snapshot() : string.Empty;
        }
    }

    public string PluginsDirectory => _pluginsDir;
    public string RegistryPath => _registryPath;
    public PluginRegistryDocument Registry { get; private set; } = new();
    public IReadOnlyList<DiscoveredStdioPlugin> DiscoveredPlugins { get; private set; } = [];
    public IReadOnlyList<StdioPluginDiscoveryError> DiscoveryErrors { get; private set; } = [];

    public ExternalStdioPluginHost(string supportDir, string? pluginsDirOverride = null)
    {
        _pluginsDir = string.IsNullOrWhiteSpace(pluginsDirOverride) ? Path.Combine(supportDir, "Plugins") : pluginsDirOverride;
        _registryPath = ExternalStdioPluginService.GetRegistryPath(supportDir);
        Reload();
    }

    public void Reload()
    {
        Registry = ExternalStdioPluginService.LoadRegistry(_registryPath, out _, out _);
        var (plugins, errors) = ExternalStdioPluginService.DiscoverPlugins(
            _pluginsDir,
            enabledIds: Registry.EnabledIds.Count > 0 ? Registry.EnabledIds : null,
            disabledIds: Registry.DisabledIds);
        DiscoveredPlugins = plugins;
        DiscoveryErrors = errors;
    }

    public (StdioPluginRuntimeStatus Status, string? Error) GetStatus(string pluginId)
    {
        lock (_gate)
        {
            if (_processes.TryGetValue(pluginId, out var proc) && !proc.HasExited)
                return (StdioPluginRuntimeStatus.Running, null);
            return _statuses.TryGetValue(pluginId, out var st) ? st : (StdioPluginRuntimeStatus.Stopped, null);
        }
    }

    public bool StartPlugin(string pluginId, out string? error)
    {
        error = null;
        var desc = DiscoveredPlugins.FirstOrDefault(p => string.Equals(p.Id, pluginId, StringComparison.OrdinalIgnoreCase));
        if (desc is null) { error = $"Plugin '{pluginId}' not found."; return false; }
        if (!desc.Enabled) { error = $"Plugin '{pluginId}' is disabled."; return false; }
        if (string.IsNullOrWhiteSpace(desc.ResolvedExecutablePath) || !File.Exists(desc.ResolvedExecutablePath))
        {
            error = $"Executable missing for plugin '{pluginId}'.";
            SetStatus(pluginId, StdioPluginRuntimeStatus.Error, error);
            return false;
        }
        lock (_gate)
        {
            if (_processes.TryGetValue(pluginId, out var existing) && !existing.HasExited) return true;
            try
            {
                var psi = new ProcessStartInfo
                {
                    FileName = desc.ResolvedExecutablePath,
                    WorkingDirectory = desc.PluginDir,
                    RedirectStandardInput = true,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true,
                    UseShellExecute = false,
                    CreateNoWindow = true,
                };
                ExternalStdioPluginService.SanitizeChildEnvironment(psi);
                var proc = Process.Start(psi);
                if (proc is null)
                {
                    error = $"Failed to start '{desc.Name}'.";
                    _statuses[pluginId] = (StdioPluginRuntimeStatus.Error, error);
                    return false;
                }
                var ring = new BoundedStderrRing(ExternalStdioPluginService.PluginStderrRingCapacityBytes);
                _stderrRings[pluginId] = ring;
                _processes[pluginId] = proc;
                _statuses[pluginId] = (StdioPluginRuntimeStatus.Running, null);
                _ = Task.Run(async () =>
                {
                    try
                    {
                        while (true)
                        {
                            string? line = await proc.StandardError.ReadLineAsync().ConfigureAwait(false);
                            if (line is null) break;
                            ring.Append(line);
                        }
                    }
                    catch
                    {
                        // Process exited or stderr closed.
                    }
                });
                return true;
            }
            catch (Exception ex)
            {
                error = ex.Message;
                _statuses[pluginId] = (StdioPluginRuntimeStatus.Error, error);
                return false;
            }
        }
    }

    public void StopPlugin(string pluginId)
    {
        Process? proc;
        lock (_gate)
        {
            if (!_processes.Remove(pluginId, out proc))
            {
                _statuses[pluginId] = (StdioPluginRuntimeStatus.Stopped, null);
                return;
            }
            _statuses[pluginId] = (StdioPluginRuntimeStatus.Stopped, null);
        }
        try { if (!proc.HasExited) proc.Kill(entireProcessTree: true); } catch { }
        try { proc.Dispose(); } catch { }
    }

    public bool RestartPlugin(string pluginId, out string? error)
    {
        StopPlugin(pluginId);
        return StartPlugin(pluginId, out error);
    }

    public bool SetPluginEnabled(string pluginId, bool enabled, out string? error)
    {
        error = null;
        Registry.DisabledIds.RemoveAll(id => string.Equals(id, pluginId, StringComparison.OrdinalIgnoreCase));
        Registry.EnabledIds.RemoveAll(id => string.Equals(id, pluginId, StringComparison.OrdinalIgnoreCase));
        if (enabled) Registry.EnabledIds.Add(pluginId);
        else { Registry.DisabledIds.Add(pluginId); StopPlugin(pluginId); }
        if (!ExternalStdioPluginService.SaveRegistry(_registryPath, Registry, out error)) return false;
        Reload();
        return true;
    }

    public DiscoveredStdioPlugin? ImportPluginManifest(string manifestOrDirPath, out string? error)
    {
        error = null;
        string manifestPath = Directory.Exists(manifestOrDirPath)
            ? Path.Combine(manifestOrDirPath, "plugin.json")
            : manifestOrDirPath;
        if (!File.Exists(manifestPath))
        {
            error = $"plugin.json not found at '{manifestPath}'.";
            return null;
        }
        string srcDir = Path.GetDirectoryName(Path.GetFullPath(manifestPath))!;
        var (precheck, preErrors) = ExternalStdioPluginService.DiscoverPlugins(Path.GetDirectoryName(srcDir)!);
        var match = precheck.FirstOrDefault(p => string.Equals(Path.GetFullPath(p.ManifestPath), Path.GetFullPath(manifestPath), StringComparison.OrdinalIgnoreCase));
        if (match is null)
        {
            error = preErrors.FirstOrDefault(e => string.Equals(Path.GetFullPath(e.Path), Path.GetFullPath(manifestPath), StringComparison.OrdinalIgnoreCase))?.Message
                ?? "Invalid plugin manifest.";
            return null;
        }
        Directory.CreateDirectory(_pluginsDir);
        string destDir = Path.Combine(_pluginsDir, Path.GetFileName(srcDir));
        if (!string.Equals(Path.GetFullPath(srcDir), Path.GetFullPath(destDir), StringComparison.OrdinalIgnoreCase))
        {
            CopyDirectoryRecursive(srcDir, destDir);
        }
        Registry.Paths[match.Id] = destDir;
        Registry.DisabledIds.RemoveAll(id => string.Equals(id, match.Id, StringComparison.OrdinalIgnoreCase));
        if (Registry.EnabledIds.Count > 0 && !Registry.EnabledIds.Contains(match.Id, StringComparer.OrdinalIgnoreCase))
            Registry.EnabledIds.Add(match.Id);
        if (!ExternalStdioPluginService.SaveRegistry(_registryPath, Registry, out error)) return null;
        Reload();
        return DiscoveredPlugins.FirstOrDefault(p => string.Equals(p.Id, match.Id, StringComparison.OrdinalIgnoreCase));
    }

    internal static bool IsPathContainedInDirectory(string candidateDir, string rootDir)
    {
        if (string.IsNullOrWhiteSpace(candidateDir) || string.IsNullOrWhiteSpace(rootDir))
            return false;
        string root = Path.GetFullPath(rootDir)
            .TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        string rootWithSep = root + Path.DirectorySeparatorChar;
        string candidate = Path.GetFullPath(candidateDir)
            .TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        return candidate.StartsWith(rootWithSep, StringComparison.OrdinalIgnoreCase);
    }

    public bool RemovePlugin(string pluginId, out string? error)
    {
        error = null;
        StopPlugin(pluginId);
        var desc = DiscoveredPlugins.FirstOrDefault(p => string.Equals(p.Id, pluginId, StringComparison.OrdinalIgnoreCase));
        Registry.Paths.Remove(pluginId);
        Registry.DisabledIds.RemoveAll(id => string.Equals(id, pluginId, StringComparison.OrdinalIgnoreCase));
        Registry.EnabledIds.RemoveAll(id => string.Equals(id, pluginId, StringComparison.OrdinalIgnoreCase));
        if (desc is not null && !string.IsNullOrWhiteSpace(desc.PluginDir))
        {
            string candidateDir = Path.GetFullPath(desc.PluginDir)
                .TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            if (IsPathContainedInDirectory(candidateDir, _pluginsDir) && Directory.Exists(candidateDir))
            {
                var attrs = File.GetAttributes(candidateDir);
                if ((attrs & FileAttributes.ReparsePoint) != 0)
                {
                    error = $"Refusing to delete symlink/reparse plugin directory '{candidateDir}'.";
                    return false;
                }
                try { Directory.Delete(candidateDir, recursive: true); } catch (Exception ex) { error = ex.Message; return false; }
            }
        }
        if (!ExternalStdioPluginService.SaveRegistry(_registryPath, Registry, out error)) return false;
        Reload();
        return true;
    }

    public async Task<JsonRpcParseResult?> InvokeJsonRpcAsync(
        string pluginId,
        string method,
        object? paramsObj = null,
        TimeSpan? timeout = null,
        CancellationToken ct = default)
    {
        Process? proc;
        SemaphoreSlim gate;
        lock (_gate)
        {
            if (!_processes.TryGetValue(pluginId, out proc) || proc.HasExited) return null;
            if (!_rpcLocks.TryGetValue(pluginId, out gate!))
            {
                gate = new SemaphoreSlim(1, 1);
                _rpcLocks[pluginId] = gate;
            }
        }
        int rpcId = Interlocked.Increment(ref _nextRpcId);
        string frame = ExternalStdioPluginService.FrameJsonRpcLine(rpcId, method, paramsObj);
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        cts.CancelAfter(timeout ?? TimeSpan.FromSeconds(15));
        await gate.WaitAsync(cts.Token).ConfigureAwait(false);
        try
        {
            await proc.StandardInput.WriteAsync(frame.AsMemory(), cts.Token).ConfigureAwait(false);
            await proc.StandardInput.FlushAsync(cts.Token).ConfigureAwait(false);
            string? line = await proc.StandardOutput.ReadLineAsync(cts.Token).ConfigureAwait(false);
            return string.IsNullOrWhiteSpace(line) ? null : ExternalStdioPluginService.ParseJsonRpcResponse(line, rpcId);
        }
        finally
        {
            gate.Release();
        }
    }

    private void SetStatus(string pluginId, StdioPluginRuntimeStatus status, string? error)
    {
        lock (_gate) _statuses[pluginId] = (status, error);
    }

    private static void CopyDirectoryRecursive(string sourceDir, string targetDir)
    {
        Directory.CreateDirectory(targetDir);
        foreach (string file in Directory.EnumerateFiles(sourceDir))
        {
            File.Copy(file, Path.Combine(targetDir, Path.GetFileName(file)), overwrite: true);
        }
        foreach (string sub in Directory.EnumerateDirectories(sourceDir))
        {
            CopyDirectoryRecursive(sub, Path.Combine(targetDir, Path.GetFileName(sub)));
        }
    }

    public void Dispose()
    {
        List<string> ids;
        lock (_gate) ids = _processes.Keys.ToList();
        foreach (string id in ids) StopPlugin(id);
    }
}

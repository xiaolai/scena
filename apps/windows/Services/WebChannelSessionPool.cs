using System.Text.Json;
using Scena.Windows.Models;

namespace Scena.Windows.Services;

/// <summary>
/// Pure WinUI-free LRU session pool tracker (default cap = 3 live WebView2 sessions).
/// Guarantees deterministic oldest-entry eviction and safe teardown callbacks.
/// </summary>
public sealed class WebChannelSessionPool<TSession> where TSession : class
{
    public const int DefaultMaxSessions = 3;

    private sealed class PoolEntry
    {
        public required string Key { get; init; }
        public required TSession Session { get; set; }
        public long LastUsedMs { get; set; }
        public bool IsAudioPlaying { get; set; }
        public bool Pinned { get; set; }
    }

    private readonly object _gate = new();
    private readonly int _maxSessions;
    private readonly Dictionary<string, PoolEntry> _entries = new(StringComparer.OrdinalIgnoreCase);
    private readonly List<string> _mruKeys = [];
    private long _clock;

    public int MaxSessions => _maxSessions;
    public int Count { get { lock (_gate) { return _entries.Count; } } }

    public WebChannelSessionPool(int maxSessions = DefaultMaxSessions)
    {
        _maxSessions = Math.Clamp(maxSessions, 1, 8);
    }

    public bool Any(Func<TSession, bool> predicate)
    {
        ArgumentNullException.ThrowIfNull(predicate);
        lock (_gate)
        {
            foreach (var entry in _entries.Values)
            {
                if (predicate(entry.Session))
                {
                    return true;
                }
            }
            return false;
        }
    }

    private object BuildSnapshotPayload() =>
        _entries.Values.Select(e => new
        {
            channelId = e.Key,
            lastUsedMs = e.LastUsedMs,
            isAudioPlaying = e.IsAudioPlaying,
            pinned = e.Pinned,
        }).ToList();

    private void SyncFromKernelResponse(JsonElement data, List<(string Key, TSession Session)> evictedOut)
    {
        var nextKeys = new List<string>();
        if (data.TryGetProperty("evictedIds", out var evArr) && evArr.ValueKind == JsonValueKind.Array)
        {
            foreach (var ev in evArr.EnumerateArray())
            {
                string? id = ev.GetString();
                if (!string.IsNullOrWhiteSpace(id) && _entries.Remove(id, out var removed))
                {
                    evictedOut.Add((removed.Key, removed.Session));
                }
            }
        }
        if (data.TryGetProperty("sessions", out var sArr) && sArr.ValueKind == JsonValueKind.Array)
        {
            foreach (var s in sArr.EnumerateArray())
            {
                string? id = s.TryGetProperty("channelId", out var cid) ? cid.GetString() : null;
                if (string.IsNullOrWhiteSpace(id) || !_entries.TryGetValue(id, out var entry)) continue;
                if (s.TryGetProperty("lastUsedMs", out var ts)) entry.LastUsedMs = ts.GetInt64();
                if (s.TryGetProperty("isAudioPlaying", out var ap)) entry.IsAudioPlaying = ap.GetBoolean();
                if (s.TryGetProperty("pinned", out var pn)) entry.Pinned = pn.GetBoolean();
                nextKeys.Add(entry.Key);
            }
        }
        _mruKeys.Clear();
        _mruKeys.AddRange(nextKeys);
    }

    public void SetSessionFlags(string key, bool isAudioPlaying, bool pinned)
    {
        lock (_gate)
        {
            if (!_entries.TryGetValue(key, out var entry)) return;
            entry.IsAudioPlaying = isAudioPlaying;
            entry.Pinned = pinned;
            var kernel = CoreKernelService.Shared;
            if (kernel.IsAvailable)
            {
                var data = kernel.DispatchData("webchannel_pool.update", new
                {
                    action = "touch",
                    sessions = BuildSnapshotPayload(),
                    channelId = entry.Key,
                    maxSessions = _maxSessions,
                    timestampMs = entry.LastUsedMs,
                    isAudioPlaying,
                    pinned,
                });
                SyncFromKernelResponse(data, []);
            }
        }
    }

    public bool TryGet(string key, out TSession? session)
    {
        lock (_gate)
        {
            if (!_entries.TryGetValue(key, out var entry))
            {
                session = null;
                return false;
            }
            long ts = Interlocked.Increment(ref _clock);
            var kernel = CoreKernelService.Shared;
            if (kernel.IsAvailable)
            {
                var data = kernel.DispatchData("webchannel_pool.update", new
                {
                    action = "touch",
                    sessions = BuildSnapshotPayload(),
                    channelId = entry.Key,
                    maxSessions = _maxSessions,
                    timestampMs = ts,
                    isAudioPlaying = entry.IsAudioPlaying,
                    pinned = entry.Pinned,
                });
                SyncFromKernelResponse(data, []);
            }
            else
            {
                entry.LastUsedMs = ts;
                _mruKeys.RemoveAll(k => string.Equals(k, entry.Key, StringComparison.OrdinalIgnoreCase));
                _mruKeys.Insert(0, entry.Key);
            }
            session = entry.Session;
            return true;
        }
    }

    /// <summary>
    /// Adds or replaces <paramref name="key"/> and returns any evicted sessions that exceeded <see cref="MaxSessions"/>.
    /// </summary>
    public IReadOnlyList<(string Key, TSession Session)> Put(string key, TSession session)
    {
        lock (_gate)
        {
            var evicted = new List<(string, TSession)>();
            long ts = Interlocked.Increment(ref _clock);
            bool isAudio = false;
            bool isPinned = false;
            if (_entries.TryGetValue(key, out var existing))
            {
                if (!ReferenceEquals(existing.Session, session))
                {
                    evicted.Add((key, existing.Session));
                }
                isAudio = existing.IsAudioPlaying;
                isPinned = existing.Pinned;
                existing.Session = session;
                existing.LastUsedMs = ts;
            }
            else
            {
                _entries[key] = new PoolEntry { Key = key, Session = session, LastUsedMs = ts };
            }

            var kernel = CoreKernelService.Shared;
            if (kernel.IsAvailable)
            {
                var data = kernel.DispatchData("webchannel_pool.update", new
                {
                    action = "touch",
                    sessions = BuildSnapshotPayload(),
                    channelId = key,
                    maxSessions = _maxSessions,
                    timestampMs = ts,
                    isAudioPlaying = isAudio,
                    pinned = isPinned,
                });
                SyncFromKernelResponse(data, evicted);
                return evicted;
            }

            _mruKeys.RemoveAll(k => string.Equals(k, key, StringComparison.OrdinalIgnoreCase));
            _mruKeys.Insert(0, key);
            while (_mruKeys.Count > _maxSessions)
            {
                int victimIdx = _mruKeys.FindLastIndex(k =>
                    _entries.TryGetValue(k, out var e) && !e.IsAudioPlaying && !e.Pinned);
                if (victimIdx < 0) break;
                string victimKey = _mruKeys[victimIdx];
                _mruKeys.RemoveAt(victimIdx);
                if (_entries.Remove(victimKey, out var oldEntry))
                {
                    evicted.Add((oldEntry.Key, oldEntry.Session));
                }
            }
            return evicted;
        }
    }

    public bool Remove(string key, out TSession? removed)
    {
        lock (_gate)
        {
            if (!_entries.TryGetValue(key, out var entry))
            {
                removed = null;
                return false;
            }
            var kernel = CoreKernelService.Shared;
            if (kernel.IsAvailable)
            {
                var data = kernel.DispatchData("webchannel_pool.update", new
                {
                    action = "remove",
                    sessions = BuildSnapshotPayload(),
                    channelId = entry.Key,
                    maxSessions = _maxSessions,
                });
                var removedList = new List<(string, TSession)>();
                SyncFromKernelResponse(data, removedList);
                if (removedList.Count > 0)
                {
                    removed = removedList[0].Item2;
                    return true;
                }
            }
            _entries.Remove(key);
            _mruKeys.RemoveAll(k => string.Equals(k, key, StringComparison.OrdinalIgnoreCase));
            removed = entry.Session;
            return true;
        }
    }

    public IReadOnlyList<string> GetKeysMostRecentFirst()
    {
        lock (_gate)
        {
            return _mruKeys.ToList();
        }
    }

    public IReadOnlyList<TSession> DrainAll()
    {
        lock (_gate)
        {
            var all = _entries.Values.Select(e => e.Session).ToList();
            _entries.Clear();
            _mruKeys.Clear();
            return all;
        }
    }
}

public sealed record DarkThemeCookieSpec(
    string Name,
    string Value,
    string? MergeSeparator,
    IReadOnlyList<string> SkipIfContains);

public sealed record DarkThemeConfigSpec(
    string? ColorScheme,
    IReadOnlyList<DarkThemeCookieSpec> Cookies,
    IReadOnlyDictionary<string, string> LocalStorage);

/// <summary>
/// Parses <c>webChannel.darkTheme</c> directly from a channel's <c>plugin.json</c> manifest
/// (zero edits to Rust <c>core/</c>) and synthesizes safe document-start WebView2 injection JS.
/// </summary>
public static class WebChannelDarkThemeHelper
{
    public static DarkThemeConfigSpec? LoadFromManifest(ChannelInfo? channel)
    {
        if (channel?.ManifestPath is null || !File.Exists(channel.ManifestPath))
        {
            return null;
        }
        try
        {
            return ParseManifestJson(File.ReadAllText(channel.ManifestPath));
        }
        catch
        {
            return null;
        }
    }

    public static DarkThemeConfigSpec? ParseManifestJson(string json)
    {
        try
        {
            using var doc = JsonDocument.Parse(json);
            if (!doc.RootElement.TryGetProperty("webChannel", out var wc)
                || !wc.TryGetProperty("darkTheme", out var dt)
                || dt.ValueKind != JsonValueKind.Object)
            {
                return null;
            }
            string? scheme = dt.TryGetProperty("colorScheme", out var cs) ? cs.GetString() : null;
            var cookies = new List<DarkThemeCookieSpec>();
            if (dt.TryGetProperty("cookies", out var cArr) && cArr.ValueKind == JsonValueKind.Array)
            {
                foreach (var el in cArr.EnumerateArray())
                {
                    string? name = el.TryGetProperty("name", out var n) ? n.GetString() : null;
                    string? value = el.TryGetProperty("value", out var v) ? v.GetString() : null;
                    if (string.IsNullOrWhiteSpace(name) || value is null) continue;
                    string? sep = el.TryGetProperty("mergeSeparator", out var ms) ? ms.GetString() : null;
                    var skips = new List<string>();
                    if (el.TryGetProperty("skipIfContains", out var sk) && sk.ValueKind == JsonValueKind.Array)
                    {
                        foreach (var s in sk.EnumerateArray())
                            if (s.GetString() is { Length: > 0 } str) skips.Add(str);
                    }
                    cookies.Add(new DarkThemeCookieSpec(name!, value, sep, skips));
                }
            }
            var storage = new Dictionary<string, string>(StringComparer.Ordinal);
            if (dt.TryGetProperty("localStorage", out var ls) && ls.ValueKind == JsonValueKind.Object)
            {
                foreach (var prop in ls.EnumerateObject())
                {
                    if (prop.Value.ValueKind == JsonValueKind.String && prop.Value.GetString() is { } val)
                    {
                        storage[prop.Name] = val;
                    }
                }
            }
            return new DarkThemeConfigSpec(scheme, cookies, storage);
        }
        catch
        {
            return null;
        }
    }

    public static string? BuildInjectionScript(DarkThemeConfigSpec? spec, bool isDarkTheme)
    {
        if (spec is null || !isDarkTheme) return null;
        string cookiesJson = JsonSerializer.Serialize(spec.Cookies.Select(c => new
        {
            name = c.Name,
            value = c.Value,
            mergeSeparator = c.MergeSeparator,
            skipIfContains = c.SkipIfContains,
        }));
        string storageJson = JsonSerializer.Serialize(spec.LocalStorage);
        string scheme = JsonSerializer.Serialize(string.IsNullOrWhiteSpace(spec.ColorScheme) ? "dark" : spec.ColorScheme);

        return $$"""
            (() => {
              try {
                const scheme = {{scheme}};
                if (scheme === 'dark' && document.documentElement) {
                  document.documentElement.style.colorScheme = 'dark';
                  const m = document.querySelector('meta[name="color-scheme"]') || document.createElement('meta');
                  m.name = 'color-scheme'; m.content = 'dark';
                  if (!m.parentNode && document.head) document.head.appendChild(m);
                }
                const storage = {{storageJson}};
                for (const [k, v] of Object.entries(storage)) {
                  try { if (localStorage.getItem(k) === null) localStorage.setItem(k, v); } catch (_) {}
                }
                const cookies = {{cookiesJson}};
                for (const spec of cookies) {
                  try {
                    const pairs = document.cookie ? document.cookie.split('; ') : [];
                    const prefix = spec.name + '=';
                    const existing = pairs.find(p => p.startsWith(prefix));
                    if (!existing) {
                      document.cookie = spec.name + '=' + spec.value + '; path=/; SameSite=Lax; Secure';
                    } else {
                      const val = existing.slice(prefix.length);
                      const skip = (spec.skipIfContains || []).some(tok => val.includes(tok));
                      if (!skip && spec.mergeSeparator) {
                        document.cookie = spec.name + '=' + val + spec.mergeSeparator + spec.value + '; path=/; SameSite=Lax; Secure';
                      }
                    }
                  } catch (_) {}
                }
              } catch (_) {}
            })();
            """;
    }
}

/// <summary>
/// Per-session rating lookup state enforcing session-scoped cancellation, generation gating,
/// and immediate invalidation on navigation or ineligible page identity.
/// </summary>
public sealed class WebChannelSessionRatingState
{
    private CancellationTokenSource? _cts;
    private long _generation;

    public long CurrentGeneration => Interlocked.Read(ref _generation);

    public (long Generation, CancellationTokenSource Cts) BeginLookup()
    {
        CancelPending();
        var cts = new CancellationTokenSource();
        _cts = cts;
        long gen = Interlocked.Increment(ref _generation);
        return (gen, cts);
    }

    public void Invalidate()
    {
        CancelPending();
        Interlocked.Increment(ref _generation);
    }

    public bool CanCommit(long generation, CancellationTokenSource cts) =>
        !cts.IsCancellationRequested
        && ReferenceEquals(_cts, cts)
        && Interlocked.Read(ref _generation) == generation;

    private void CancelPending()
    {
        var old = _cts;
        _cts = null;
        if (old is not null)
        {
            try { old.Cancel(); } catch { }
            try { old.Dispose(); } catch { }
        }
    }
}

/// <summary>
/// Tracks registered document-start dark-theme script ID per WebView2 session so theme changes
/// remove stale scripts and never stack duplicate registrations.
/// </summary>
public sealed class WebChannelDarkThemeRegistration
{
    private string? _scriptId;
    private long _generation;

    public string? ScriptId => _scriptId;

    public (long Generation, string? PreviousScriptId) BeginReconcile()
    {
        long gen = Interlocked.Increment(ref _generation);
        string? prev = _scriptId;
        _scriptId = null;
        return (gen, prev);
    }

    public bool TryCommit(long generation, string? newScriptId)
    {
        if (Interlocked.Read(ref _generation) != generation)
        {
            return false;
        }
        _scriptId = newScriptId;
        return true;
    }

    public string? TakeForDispose()
    {
        Interlocked.Increment(ref _generation);
        string? prev = _scriptId;
        _scriptId = null;
        return prev;
    }
}

/// <summary>
/// Pure helper enforcing single-audible-session semantics across pooled WebView2 channels.
/// Delegates audio-vs-video channel classification strictly to Rust core <c>audio_session.classify_channel</c>.
/// </summary>
public static class WebChannelAudioPolicy
{
    public static bool IsAudioChannel(ChannelInfo? channel, AudioSessionCoreClient? client = null)
    {
        if (channel is null) return false;
        if (client is null)
        {
            if (!CoreKernelService.Shared.IsAvailable) return false;
            client = new AudioSessionCoreClient(CoreKernelService.Shared);
        }
        return client.ClassifyChannel(new ClassifyChannelRequest(
            ChannelId: channel.PluginId,
            Slug: channel.Slug,
            Title: channel.Name,
            MediaKind: channel.Descriptor.RecentlyEnjoyed?.MediaKind,
            Category: channel.Descriptor.Category,
            IsAudioOnly: channel.Section == ChannelSection.Listening ? true : null)).IsAudioChannel;
    }

    public static bool ShouldAllowBackgroundPlayback(
        ChannelInfo? channel,
        bool allowBackgroundAudioForVideo,
        AudioSessionCoreClient? client = null) =>
        allowBackgroundAudioForVideo || IsAudioChannel(channel, client);

    public static bool ShouldPauseOnSwitch(
        ChannelInfo? otherChannel,
        bool allowBackgroundAudioForVideo,
        AudioSessionCoreClient? client = null) =>
        !ShouldAllowBackgroundPlayback(otherChannel, allowBackgroundAudioForVideo, client);

    public static bool ShouldAllowPlaybackReport(string? activeKey, string? reportingKey) =>
        !string.IsNullOrWhiteSpace(activeKey)
        && !string.IsNullOrWhiteSpace(reportingKey)
        && string.Equals(activeKey, reportingKey, StringComparison.OrdinalIgnoreCase);

    public static bool ShouldAllowPlaybackReport(
        string? activeKey,
        string? reportingKey,
        ChannelInfo? reportingChannel,
        bool allowBackgroundAudioForVideo,
        AudioSessionCoreClient? client = null) =>
        ShouldAllowPlaybackReport(activeKey, reportingKey)
        || ShouldAllowBackgroundPlayback(reportingChannel, allowBackgroundAudioForVideo, client);

    public static bool ResolveEffectiveMute(bool userMuted, bool isActiveSession) =>
        !isActiveSession || userMuted;

    public static bool ResolveEffectiveMute(
        bool userMuted,
        bool isActiveSession,
        ChannelInfo? channel,
        bool allowBackgroundAudioForVideo,
        AudioSessionCoreClient? client = null) =>
        userMuted || (!isActiveSession && !ShouldAllowBackgroundPlayback(channel, allowBackgroundAudioForVideo, client));
}

/// <summary>
/// Shared WebView2 JS payloads handling open Shadow DOM traversal, reachable iframe traversal,
/// <c>AudioContext</c> tracking/suspend/resume, and non-zero volume guards on unmute.
/// </summary>
public static class WebChannelAudioScripts
{
    public const string AudioContextPatchScript = """
        if (!window.__scenaAudioPatched) {
          window.__scenaAudioPatched = true;
          const tracked = window.__scenaAudioContexts || (window.__scenaAudioContexts = []);
          try {
            for (const name of ['AudioContext', 'webkitAudioContext']) {
              const Orig = window[name];
              if (!Orig) continue;
              const Wrapped = function(...args) {
                const ctx = new Orig(...args);
                try {
                  for (let i = tracked.length - 1; i >= 0; i--) {
                    if (!tracked[i] || tracked[i].state === 'closed') tracked.splice(i, 1);
                  }
                  tracked.push(ctx);
                } catch (_) {}
                return ctx;
              };
              Wrapped.prototype = Orig.prototype;
              Object.setPrototypeOf(Wrapped, Orig);
              window[name] = Wrapped;
            }
          } catch (_) {}
          window.__scenaCollectMediaElements = function(startWin) {
            const visited = new Set();
            const out = [];
            function walkRoot(root) {
              if (!root || visited.has(root)) return;
              visited.add(root);
              try {
                root.querySelectorAll('video,audio').forEach(el => out.push(el));
              } catch (_) {}
              try {
                root.querySelectorAll('*').forEach(el => {
                  try { if (el.shadowRoot) walkRoot(el.shadowRoot); } catch (_) {}
                });
              } catch (_) {}
              try {
                root.querySelectorAll('iframe,frame').forEach(fr => {
                  try { if (fr.contentWindow) walkWin(fr.contentWindow); } catch (_) {}
                });
              } catch (_) {}
            }
            function walkWin(win) {
              if (!win || visited.has(win)) return;
              visited.add(win);
              try { if (win.document) walkRoot(win.document); } catch (_) {}
            }
            walkWin(startWin || window);
            return out;
          };
          window.__scenaPauseLocalTree = function() {
            const visited = new Set();
            function walkRoot(root) {
              if (!root || visited.has(root)) return;
              visited.add(root);
              try {
                root.querySelectorAll('video,audio').forEach(el => { try { el.pause(); } catch (_) {} });
              } catch (_) {}
              try {
                root.querySelectorAll('*').forEach(el => {
                  try { if (el.shadowRoot) walkRoot(el.shadowRoot); } catch (_) {}
                });
              } catch (_) {}
              try {
                root.querySelectorAll('iframe,frame').forEach(fr => {
                  try {
                    if (fr.contentWindow) {
                      try { walkWin(fr.contentWindow); } catch (_) {}
                      try { fr.contentWindow.postMessage({ __scenaAudioCmd: 'pause' }, '*'); } catch (_) {}
                    }
                  } catch (_) {}
                });
              } catch (_) {}
            }
            function walkWin(win) {
              if (!win || visited.has(win)) return;
              visited.add(win);
              try {
                const ctxs = win.__scenaAudioContexts;
                if (Array.isArray(ctxs)) {
                  for (const ctx of ctxs) {
                    try {
                      if (ctx && ctx.state === 'running' && typeof ctx.suspend === 'function') {
                        const r = ctx.suspend();
                        if (r && typeof r.catch === 'function') r.catch(() => {});
                      }
                    } catch (_) {}
                  }
                }
              } catch (_) {}
              try { if (win.document) walkRoot(win.document); } catch (_) {}
            }
            walkWin(window);
          };
          window.__scenaResumeLocalTree = function() {
            const visited = new Set();
            function walkRoot(root) {
              if (!root || visited.has(root)) return;
              visited.add(root);
              try {
                root.querySelectorAll('*').forEach(el => {
                  try { if (el.shadowRoot) walkRoot(el.shadowRoot); } catch (_) {}
                });
              } catch (_) {}
              try {
                root.querySelectorAll('iframe,frame').forEach(fr => {
                  try {
                    if (fr.contentWindow) {
                      try { walkWin(fr.contentWindow); } catch (_) {}
                      try { fr.contentWindow.postMessage({ __scenaAudioCmd: 'resume' }, '*'); } catch (_) {}
                    }
                  } catch (_) {}
                });
              } catch (_) {}
            }
            function walkWin(win) {
              if (!win || visited.has(win)) return;
              visited.add(win);
              try {
                const ctxs = win.__scenaAudioContexts;
                if (Array.isArray(ctxs)) {
                  for (const ctx of ctxs) {
                    try {
                      if (ctx && ctx.state === 'suspended' && typeof ctx.resume === 'function') {
                        const r = ctx.resume();
                        if (r && typeof r.catch === 'function') r.catch(() => {});
                      }
                    } catch (_) {}
                  }
                }
              } catch (_) {}
              let doc;
              try { doc = win.document; } catch (_) { return; }
              if (doc) walkRoot(doc);
            }
            walkWin(window);
          };
          window.addEventListener('message', (ev) => {
            try {
              if (ev.source !== window.parent || !ev.data) return;
              if (ev.data.__scenaAudioCmd === 'pause') {
                window.__scenaPauseLocalTree();
              } else if (ev.data.__scenaAudioCmd === 'resume') {
                window.__scenaResumeLocalTree();
              }
            } catch (_) {}
          });
        }
        """;

    public const string PauseAllMediaScript = """
        (() => {
          const visited = new Set();
          function walkWin(win) {
            if (!win || visited.has(win)) return;
            visited.add(win);
            try {
              const ctxs = win.__scenaAudioContexts;
              if (Array.isArray(ctxs)) {
                for (const ctx of ctxs) {
                  try {
                    if (ctx && ctx.state === 'running' && typeof ctx.suspend === 'function') {
                      const r = ctx.suspend();
                      if (r && typeof r.catch === 'function') r.catch(() => {});
                    }
                  } catch (_) {}
                }
              }
            } catch (_) {}
            let doc;
            try { doc = win.document; } catch (_) { return; }
            if (doc) walkRoot(doc);
          }
          function walkRoot(root) {
            if (!root || visited.has(root)) return;
            visited.add(root);
            try {
              root.querySelectorAll('video,audio').forEach(el => {
                try { el.pause(); } catch (_) {}
              });
            } catch (_) {}
            try {
              root.querySelectorAll('*').forEach(el => {
                try { if (el.shadowRoot) walkRoot(el.shadowRoot); } catch (_) {}
              });
            } catch (_) {}
            try {
              root.querySelectorAll('iframe,frame').forEach(fr => {
                try {
                  if (fr.contentWindow) {
                    try { walkWin(fr.contentWindow); } catch (_) {}
                    try { fr.contentWindow.postMessage({ __scenaAudioCmd: 'pause' }, '*'); } catch (_) {}
                  }
                } catch (_) {}
              });
            } catch (_) {}
          }
          walkWin(window);
        })();
        """;

    public const string ResumeAudioContextScript = """
        (() => {
          const visited = new Set();
          function walkWin(win) {
            if (!win || visited.has(win)) return;
            visited.add(win);
            try {
              const ctxs = win.__scenaAudioContexts;
              if (Array.isArray(ctxs)) {
                for (const ctx of ctxs) {
                  try {
                    if (ctx && ctx.state === 'suspended' && typeof ctx.resume === 'function') {
                      const r = ctx.resume();
                      if (r && typeof r.catch === 'function') r.catch(() => {});
                    }
                  } catch (_) {}
                }
              }
            } catch (_) {}
            let doc;
            try { doc = win.document; } catch (_) { return; }
            if (doc) walkRoot(doc);
          }
          function walkRoot(root) {
            if (!root || visited.has(root)) return;
            visited.add(root);
            try {
              root.querySelectorAll('*').forEach(el => {
                try { if (el.shadowRoot) walkRoot(el.shadowRoot); } catch (_) {}
              });
            } catch (_) {}
            try {
              root.querySelectorAll('iframe,frame').forEach(fr => {
                try {
                  if (fr.contentWindow) {
                    try { walkWin(fr.contentWindow); } catch (_) {}
                    try { fr.contentWindow.postMessage({ __scenaAudioCmd: 'resume' }, '*'); } catch (_) {}
                  }
                } catch (_) {}
              });
            } catch (_) {}
          }
          walkWin(window);
        })();
        """;

    public static string BuildEnsureNonZeroVolumeScript(double fallbackVolume = 1.0)
    {
        double clamped = double.IsFinite(fallbackVolume) ? Math.Clamp(fallbackVolume, 0.05, 1.0) : 1.0;
        string literal = clamped.ToString("0.###", System.Globalization.CultureInfo.InvariantCulture);
        return $$"""
            (() => {
              const fallback = {{literal}};
              const els = window.__scenaCollectMediaElements
                ? window.__scenaCollectMediaElements(window)
                : Array.from(document.querySelectorAll('video,audio'));
              for (const el of els) {
                try {
                  if (typeof el.volume !== 'number' || el.volume <= 0) el.volume = fallback;
                  el.muted = false;
                } catch (_) {}
              }
            })();
            """;
    }

    public const string ResyncVolumeScript = """
        (() => {
          const els = window.__scenaCollectMediaElements
            ? window.__scenaCollectMediaElements(window)
            : Array.from(document.querySelectorAll('video,audio'));
          const token = (window.__scenaResyncToken || 0) + 1;
          window.__scenaResyncToken = token;
          window.__scenaResyncingVolume = true;
          const nudgedEls = [];
          for (const el of els) {
            try {
              if (!el.paused && !el.ended && typeof el.volume === 'number' && Number.isFinite(el.volume) && el.volume > 0) {
                const v = el.volume;
                const nudged = v > 0.01 ? Math.max(0.01, v - 0.001) : Math.min(1.0, v + 0.001);
                if (nudged !== v) {
                  el.__scenaResyncToken = token;
                  el.__scenaResyncingVolume = true;
                  nudgedEls.push(el);
                  el.volume = nudged;
                  el.volume = v;
                }
              }
            } catch (_) {}
          }
          setTimeout(() => {
            for (const el of nudgedEls) {
              try {
                if (el.__scenaResyncToken === token) el.__scenaResyncingVolume = false;
              } catch (_) {}
            }
            if (window.__scenaResyncToken === token) {
              window.__scenaResyncingVolume = false;
            }
          }, 0);
        })();
        """;
}

/// <summary>
/// Stateful controller bridging pooled WebChannel session lifecycle, mute authority, and volume events
/// through Rust core <c>audio_session.transition</c>.
/// </summary>
public sealed class WebChannelAudioSessionController
{
    public const string WebChannelPrefix = "webChannel:";

    private readonly object _gate = new();
    private readonly CoreKernelService? _explicitKernel;
    private readonly AudioSessionCoreClient? _explicitClient;
    private AudioSessionStateDto _state = AudioSessionStateDto.Empty;

    public WebChannelAudioSessionController(CoreKernelService? kernel = null)
    {
        _explicitKernel = kernel;
    }

    public WebChannelAudioSessionController(AudioSessionCoreClient client)
    {
        _explicitClient = client ?? throw new ArgumentNullException(nameof(client));
    }

    public AudioSessionStateDto State
    {
        get { lock (_gate) { return _state; } }
    }

    public static string SourceForChannel(string channelId) => $"{WebChannelPrefix}{channelId}";

    public static string? TryExtractChannelId(string? source)
    {
        if (string.IsNullOrWhiteSpace(source)) return null;
        return source.StartsWith(WebChannelPrefix, StringComparison.Ordinal)
            ? source[WebChannelPrefix.Length..]
            : null;
    }

    public bool IsChannelUserMuted(string channelId)
    {
        lock (_gate)
        {
            return _state.MutedChannelIds?.Any(id => string.Equals(id, channelId, StringComparison.OrdinalIgnoreCase)) == true;
        }
    }

    public IReadOnlyList<AudioSessionCommandDto> DispatchEvent(
        AudioSessionEventDto ev,
        bool allowBackgroundVideoAudio,
        bool autoPauseAudioFocus)
    {
        AudioSessionCoreClient? client = ResolveClient();
        if (client is null)
        {
            return [];
        }
        AudioSessionStateDto snapshot;
        lock (_gate)
        {
            _state = _state with
            {
                AllowBackgroundVideoAudio = allowBackgroundVideoAudio,
                AutoPauseAudioFocus = autoPauseAudioFocus,
            };
            snapshot = _state;
        }
        var response = client.Transition(new AudioSessionTransitionRequest(snapshot, ev));
        lock (_gate)
        {
            _state = response.State;
        }
        return response.Commands;
    }

    public IReadOnlyList<AudioSessionCommandDto> OnChannelActivated(
        string channelId, bool isAudioChannel, bool allowBackgroundVideoAudio, bool autoPauseAudioFocus) =>
        DispatchEvent(AudioSessionEventDto.ChannelActivated(channelId, isAudioChannel), allowBackgroundVideoAudio, autoPauseAudioFocus);

    public IReadOnlyList<AudioSessionCommandDto> OnChannelDeactivated(
        string channelId, bool isAudioChannel, bool allowBackgroundVideoAudio, bool autoPauseAudioFocus) =>
        DispatchEvent(AudioSessionEventDto.ChannelDeactivated(channelId, isAudioChannel), allowBackgroundVideoAudio, autoPauseAudioFocus);

    public IReadOnlyList<AudioSessionCommandDto> OnSourceStartedPlaying(
        string source, bool isAudioChannel, bool isAudible, bool allowBackgroundVideoAudio, bool autoPauseAudioFocus) =>
        DispatchEvent(AudioSessionEventDto.SourceStartedPlaying(source, isAudioChannel, isAudible), allowBackgroundVideoAudio, autoPauseAudioFocus);

    public IReadOnlyList<AudioSessionCommandDto> OnSourceStopped(
        string source, bool allowBackgroundVideoAudio, bool autoPauseAudioFocus) =>
        DispatchEvent(AudioSessionEventDto.SourceStopped(source), allowBackgroundVideoAudio, autoPauseAudioFocus);

    public IReadOnlyList<AudioSessionCommandDto> OnUserMuteToggled(
        string channelId, bool muted, bool allowBackgroundVideoAudio, bool autoPauseAudioFocus) =>
        DispatchEvent(AudioSessionEventDto.UserMuteToggled(channelId, muted), allowBackgroundVideoAudio, autoPauseAudioFocus);

    public IReadOnlyList<AudioSessionCommandDto> OnPageVolumeEvent(
        string channelId, bool muted, double volume, bool allowBackgroundVideoAudio, bool autoPauseAudioFocus) =>
        DispatchEvent(AudioSessionEventDto.PageVolumeEvent(channelId, muted, volume), allowBackgroundVideoAudio, autoPauseAudioFocus);

    private AudioSessionCoreClient? ResolveClient()
    {
        if (_explicitClient is not null) return _explicitClient;
        var kernel = _explicitKernel ?? CoreKernelService.Shared;
        return kernel.IsAvailable ? new AudioSessionCoreClient(kernel) : null;
    }
}

/// <summary>
/// Resolves whether Sign Out must perform domain-scoped cookie removal (shared SSO/secret profile)
/// or full profile wipe (isolated profile), always preferring the live pooled session's attached mode
/// over subsequently changed user preferences.
/// </summary>
public static class WebChannelSignOutScope
{
    public static bool ResolveIsShared(
        WebChannelProfileMode? liveSessionProfileMode,
        bool prefIsSecret,
        bool prefIsIsolated)
    {
        var effectiveMode = liveSessionProfileMode
            ?? WebChannelPolicyService.ResolveProfileMode(prefIsSecret, prefIsIsolated);
        return effectiveMode != WebChannelProfileMode.Isolated;
    }
}

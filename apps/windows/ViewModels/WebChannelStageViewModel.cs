using CommunityToolkit.Mvvm.ComponentModel;
using Scena.Windows.Models;
using Scena.Windows.Services;

namespace Scena.Windows.ViewModels;

public sealed class WebChannelSessionState
{
    public required ChannelInfo Channel { get; init; }
    public string? ProfileDir { get; set; }
    public WebChannelProfileMode ProfileMode { get; set; } = WebChannelProfileMode.SharedDefault;
    public string? RegionId { get; set; }
    public string LastRequestedUrl { get; set; } = string.Empty;
    public string LastObservedUrl { get; set; } = string.Empty;
    public bool Initialized { get; set; }
    public bool TornDown { get; set; }
    public bool IsMuted { get; set; }
    public bool IsPlaying { get; set; }
    public bool IsElementFullscreen { get; set; }
    public bool NeedsReinitOnRetry { get; set; }
    public double ZoomFactor { get; set; } = 1.0;
    public long NavSequence;
    public ContextualRatingState? CurrentRatings { get; set; }
    public WebChannelSessionRatingState RatingState { get; } = new();
    public WebChannelDarkThemeRegistration DarkThemeRegistration { get; } = new();
    public string PageInstanceId { get; } = Guid.NewGuid().ToString("N")[..8];

    public string EffectiveUrl =>
        !string.IsNullOrWhiteSpace(LastObservedUrl) ? LastObservedUrl : LastRequestedUrl;
}

public sealed class WebChannelStageViewModel : ObservableObject
{
    private readonly AppServices? _services;
    private readonly WebChannelAudioSessionController _audioController;
    private readonly WebChannelSessionPool<WebChannelSessionState> _pool =
        new(WebChannelSessionPool<WebChannelSessionState>.DefaultMaxSessions);

    private WebChannelSessionState? _activeSession;
    private string? _pendingBlockedUrl;
    private string? _pendingBlockedHost;
    private bool _isStageVisible;
    private bool _isLoading;
    private string _addressText = string.Empty;
    private string _isolationBadgeText = string.Empty;
    private bool _isLightsDown;
    private bool _isRuntimeInfoOpen;
    private string _runtimeInfoMessage = string.Empty;
    private bool _isRecoveryInfoOpen;
    private string _recoveryInfoTitle = string.Empty;
    private string _recoveryInfoMessage = string.Empty;
    private bool _isBlockedHostInfoOpen;
    private string _blockedHostMessage = string.Empty;
    private bool _showAllowHostButton;
    private bool _showOpenBlockedExternalButton;
    private bool _isLegacyProfileNoticeOpen;
    private string _legacyProfileNoticeMessage = string.Empty;
    private ContextualRatingState? _currentRatings;

    public WebChannelStageViewModel(AppServices? services)
    {
        _services = services;
        _audioController = new WebChannelAudioSessionController(services?.Kernel);
        _isLightsDown = services?.Preferences.Current.WebChannelLightsDown ?? true;
    }

    private AudioSessionCoreClient? AudioClient =>
        _services?.Kernel.IsAvailable == true ? new AudioSessionCoreClient(_services.Kernel) : null;

    private bool AllowBackgroundVideoAudio =>
        _services?.Preferences.Current.WebChannelBackgroundAudio ?? false;

    private bool AutoPauseAudioFocus =>
        _services?.Preferences.Current.AutoPauseAudioFocus ?? true;

    public bool IsAudioChannel(ChannelInfo? channel) =>
        WebChannelAudioPolicy.IsAudioChannel(channel, AudioClient);

    public bool HasAnyAudiblePlayingChannel() =>
        _pool.Any(s => s is { TornDown: false, IsPlaying: true, IsMuted: false });

    public string? GetNowPlayingChannelId()
    {
        if (_activeSession is { TornDown: false, IsPlaying: true, IsMuted: false } active)
        {
            return active.Channel.PluginId;
        }
        foreach (string key in _pool.GetKeysMostRecentFirst())
        {
            if (_pool.TryGet(key, out var s) && s is { TornDown: false, IsPlaying: true, IsMuted: false })
            {
                return s.Channel.PluginId;
            }
        }
        return null;
    }

    public WebChannelSessionState? ActiveSession
    {
        get => _activeSession;
        private set
        {
            if (SetProperty(ref _activeSession, value))
            {
                OnPropertyChanged(nameof(ActiveChannel));
            }
        }
    }

    public ChannelInfo? ActiveChannel => _activeSession?.Channel;
    public int PooledSessionCount => _pool.Count;
    public string? PendingBlockedUrl => _pendingBlockedUrl;
    public string? PendingBlockedHost => _pendingBlockedHost;

    public bool IsStageVisible
    {
        get => _isStageVisible;
        private set => SetProperty(ref _isStageVisible, value);
    }

    public bool IsLoading
    {
        get => _isLoading;
        set => SetProperty(ref _isLoading, value);
    }

    public string AddressText
    {
        get => _addressText;
        set => SetProperty(ref _addressText, value);
    }

    public string IsolationBadgeText
    {
        get => _isolationBadgeText;
        set => SetProperty(ref _isolationBadgeText, value);
    }

    public bool IsLightsDown
    {
        get => _isLightsDown;
        private set => SetProperty(ref _isLightsDown, value);
    }

    public bool IsRuntimeInfoOpen
    {
        get => _isRuntimeInfoOpen;
        set => SetProperty(ref _isRuntimeInfoOpen, value);
    }

    public string RuntimeInfoMessage
    {
        get => _runtimeInfoMessage;
        private set => SetProperty(ref _runtimeInfoMessage, value);
    }

    public bool IsRecoveryInfoOpen
    {
        get => _isRecoveryInfoOpen;
        set => SetProperty(ref _isRecoveryInfoOpen, value);
    }

    public string RecoveryInfoTitle
    {
        get => _recoveryInfoTitle;
        private set => SetProperty(ref _recoveryInfoTitle, value);
    }

    public string RecoveryInfoMessage
    {
        get => _recoveryInfoMessage;
        private set => SetProperty(ref _recoveryInfoMessage, value);
    }

    public bool IsBlockedHostInfoOpen
    {
        get => _isBlockedHostInfoOpen;
        set => SetProperty(ref _isBlockedHostInfoOpen, value);
    }

    public string BlockedHostMessage
    {
        get => _blockedHostMessage;
        private set => SetProperty(ref _blockedHostMessage, value);
    }

    public bool ShowAllowHostButton
    {
        get => _showAllowHostButton;
        private set => SetProperty(ref _showAllowHostButton, value);
    }

    public bool ShowOpenBlockedExternalButton
    {
        get => _showOpenBlockedExternalButton;
        private set => SetProperty(ref _showOpenBlockedExternalButton, value);
    }

    public bool IsLegacyProfileNoticeOpen
    {
        get => _isLegacyProfileNoticeOpen;
        set => SetProperty(ref _isLegacyProfileNoticeOpen, value);
    }

    public string LegacyProfileNoticeMessage
    {
        get => _legacyProfileNoticeMessage;
        private set => SetProperty(ref _legacyProfileNoticeMessage, value);
    }

    public ContextualRatingState? CurrentRatings
    {
        get => _currentRatings;
        private set => SetProperty(ref _currentRatings, value);
    }

    public bool TryGetSession(string pluginId, out WebChannelSessionState? session) =>
        _pool.TryGet(pluginId, out session);

    public IReadOnlyList<string> GetKeysMostRecentFirst() =>
        _pool.GetKeysMostRecentFirst();

    public bool IsChannelMuted(string pluginId) =>
        _pool.TryGet(pluginId, out var s) && s is { IsMuted: true };

    public bool IsChannelPlaying(string pluginId) =>
        _pool.TryGet(pluginId, out var s) && s is { IsPlaying: true };

    public string? GetActiveUrlForChannel(string pluginId) =>
        _pool.TryGet(pluginId, out var s) && s is not null ? s.EffectiveUrl : null;

    public WebChannelSessionState? ToggleMuteChannel(string pluginId) =>
        ToggleMuteChannelWithCommands(pluginId).Session;

    public (WebChannelSessionState? Session, IReadOnlyList<AudioSessionCommandDto> Commands) ToggleMuteChannelWithCommands(string pluginId)
    {
        if (!_pool.TryGet(pluginId, out var session) || session is null)
        {
            return (null, []);
        }
        bool targetMuted = !session.IsMuted;
        var commands = _audioController.OnUserMuteToggled(
            session.Channel.PluginId,
            targetMuted,
            AllowBackgroundVideoAudio,
            AutoPauseAudioFocus);
        session.IsMuted = AudioClient is not null
            ? _audioController.IsChannelUserMuted(session.Channel.PluginId)
            : targetMuted;
        return (session, commands);
    }

    public IReadOnlyList<AudioSessionCommandDto> NotifySourceStartedPlaying(WebChannelSessionState session, bool isAudible) =>
        _audioController.OnSourceStartedPlaying(
            WebChannelAudioSessionController.SourceForChannel(session.Channel.PluginId),
            IsAudioChannel(session.Channel),
            isAudible,
            AllowBackgroundVideoAudio,
            AutoPauseAudioFocus);

    public IReadOnlyList<AudioSessionCommandDto> NotifySourceStopped(WebChannelSessionState session) =>
        _audioController.OnSourceStopped(
            WebChannelAudioSessionController.SourceForChannel(session.Channel.PluginId),
            AllowBackgroundVideoAudio,
            AutoPauseAudioFocus);

    public IReadOnlyList<AudioSessionCommandDto> NotifyPageVolumeEvent(WebChannelSessionState session, bool muted, double volume) =>
        _audioController.OnPageVolumeEvent(
            session.Channel.PluginId,
            muted,
            volume,
            AllowBackgroundVideoAudio,
            AutoPauseAudioFocus);

    public bool SetStageVisible(bool visible, Action<IReadOnlyList<AudioSessionCommandDto>>? onAudioCommands = null)
    {
        bool wasVisible = IsStageVisible;
        IsStageVisible = visible;
        if (!visible && wasVisible && _activeSession is { TornDown: false } departing)
        {
            var commands = _audioController.OnChannelDeactivated(
                departing.Channel.PluginId,
                IsAudioChannel(departing.Channel),
                AllowBackgroundVideoAudio,
                AutoPauseAudioFocus);
            onAudioCommands?.Invoke(commands);
        }
        if (visible && _activeSession is { } s)
        {
            CurrentRatings = s.CurrentRatings;
            return true;
        }
        return false;
    }

    public void SetLightsDown(bool enabled)
    {
        _services?.Preferences.Update(p => p.WebChannelLightsDown = enabled);
        IsLightsDown = enabled;
    }

    public void ClearBannersForActivation()
    {
        IsBlockedHostInfoOpen = false;
        IsRecoveryInfoOpen = false;
        IsRuntimeInfoOpen = false;
    }

    public void ShowRuntimeMissing(string message)
    {
        RuntimeInfoMessage = message;
        IsRuntimeInfoOpen = true;
    }

    public bool ShowRecoveryBanner(WebChannelSessionState session, string title, string message, bool requiresReinit)
    {
        session.NeedsReinitOnRetry = requiresReinit;
        if (!ReferenceEquals(_activeSession, session))
        {
            return false;
        }
        RecoveryInfoTitle = title;
        RecoveryInfoMessage = message;
        IsRecoveryInfoOpen = true;
        IsLoading = false;
        return true;
    }

    public void ShowBlockedNavigation(string url, NavigationDecisionResult decision)
    {
        _pendingBlockedUrl = url;
        bool isHttpsExternal = decision.ShouldOpenExternally && RatingsUrlHelper.ValidateHttpsUrl(url) is not null;
        _pendingBlockedHost = isHttpsExternal && Uri.TryCreate(url, UriKind.Absolute, out var uri) ? uri.Host : null;
        ShowAllowHostButton = isHttpsExternal && !string.IsNullOrEmpty(_pendingBlockedHost);
        ShowOpenBlockedExternalButton = isHttpsExternal;
        BlockedHostMessage = isHttpsExternal
            ? $"Host '{_pendingBlockedHost ?? url}' is outside {ActiveChannel?.Name}'s allowlist."
            : (decision.Reason ?? $"Blocked navigation to {url}");
        IsBlockedHostInfoOpen = true;
    }

    public bool ClearSessionRatings(WebChannelSessionState session)
    {
        session.RatingState.Invalidate();
        session.CurrentRatings = null;
        if (_isStageVisible && ReferenceEquals(_activeSession, session))
        {
            CurrentRatings = null;
            return true;
        }
        return false;
    }

    public bool UpdateLegacyProfileNotice()
    {
        if (_services is null || _services.Preferences.Current.LegacyProfileNoticeDismissed)
        {
            IsLegacyProfileNoticeOpen = false;
            return false;
        }
        var isolatedSet = new HashSet<string>(_services.Preferences.Current.IsolatedProfilePluginIds, StringComparer.OrdinalIgnoreCase);
        if (WebChannelPolicyService.DetectLegacyPerChannelProfiles(
                _services.Preferences.WebChannelsRootPath,
                _services.Channels.Channels,
                isolatedSet))
        {
            LegacyProfileNoticeMessage = LocalizedStrings.Get(
                "settings_legacyProfilesNotice",
                "Legacy per-channel profiles were detected. Default channels now share one SSO profile, so a one-time sign-in may be needed.");
            IsLegacyProfileNoticeOpen = true;
            return true;
        }
        return false;
    }

    public void DismissLegacyProfileNotice()
    {
        _services?.Preferences.Update(p => p.LegacyProfileNoticeDismissed = true);
        IsLegacyProfileNoticeOpen = false;
    }

    public string ResolveIsolationBadge(ChannelInfo channel)
    {
        if (_services is null) return string.Empty;
        bool isSecret = _services.ChannelsState.IsChannelSecret(channel.PluginId);
        bool isIsolated = _services.Preferences.IsChannelIsolated(channel.PluginId);
        return WebChannelPolicyService.FormatProfileBadge(channel, isSecret, isIsolated);
    }

    public void SyncToolbarState(WebChannelSessionState session)
    {
        IsolationBadgeText = ResolveIsolationBadge(session.Channel);
        AddressText = session.EffectiveUrl;
    }

    public static string GetEffectiveHomeUrl(ChannelInfo channel, string? regionId)
    {
        if (!string.IsNullOrEmpty(regionId))
        {
            var match = channel.Descriptor.RegionPresets.FirstOrDefault(
                r => string.Equals(r.Id, regionId, StringComparison.OrdinalIgnoreCase));
            if (match is not null)
            {
                return match.HomeURL;
            }
        }
        return channel.Descriptor.HomeURL;
    }

    public bool SetSelectedRegion(WebChannelSessionState session, string regionId)
    {
        if (_services is null || !_services.Preferences.SetSelectedRegion(session.Channel.PluginId, regionId))
        {
            return false;
        }
        session.RegionId = regionId;
        return true;
    }

    public (bool Added, WebChannelSessionState? Session, string? PendingUrl) AddPendingAllowedHost()
    {
        if (_services is null || _activeSession is not { } session || string.IsNullOrEmpty(_pendingBlockedHost))
        {
            return (false, null, null);
        }
        if (!_services.ChannelsState.AddExtraAllowedHost(session.Channel.PluginId, _pendingBlockedHost))
        {
            return (false, session, null);
        }
        IsBlockedHostInfoOpen = false;
        return (true, session, _pendingBlockedUrl);
    }

    public WebChannelSessionState? AdjustZoom(double delta)
    {
        if (_activeSession is not { } session) return null;
        session.ZoomFactor = Math.Clamp(session.ZoomFactor + delta, 0.5, 2.5);
        return session;
    }

    public WebChannelSessionState? ResetZoom()
    {
        if (_activeSession is not { } session) return null;
        session.ZoomFactor = 1.0;
        return session;
    }

    public async Task ActivateChannelAsync(
        ChannelInfo channel,
        string? initialUrl,
        Action<string> pauseOthers,
        Action<WebChannelSessionState, string?> onReuseExisting,
        Action<WebChannelSessionState> onRegisterNewHost,
        Func<WebChannelSessionState, string, Task> initializeHostAsync,
        Action<WebChannelSessionState> disposeHost,
        Action<IReadOnlyList<AudioSessionCommandDto>>? onAudioCommands = null)
    {
        if (_services is null)
        {
            return;
        }

        var prevActive = _activeSession;
        SetStageVisible(true);
        ClearBannersForActivation();

        if (!_services.ChannelsState.IsChannelEnabled(channel.PluginId))
        {
            ShowRuntimeMissing($"Channel '{channel.Name}' is disabled. Enable it in Settings → Channels to open it.");
            return;
        }

        if (prevActive is { TornDown: false }
            && !string.Equals(prevActive.Channel.PluginId, channel.PluginId, StringComparison.OrdinalIgnoreCase))
        {
            var deactCmds = _audioController.OnChannelDeactivated(
                prevActive.Channel.PluginId,
                IsAudioChannel(prevActive.Channel),
                AllowBackgroundVideoAudio,
                AutoPauseAudioFocus);
            onAudioCommands?.Invoke(deactCmds);
        }

        pauseOthers(channel.PluginId);

        if (_pool.TryGet(channel.PluginId, out var existing) && existing is not null && !existing.TornDown)
        {
            ActiveSession = existing;
            SyncToolbarState(existing);
            CurrentRatings = existing.CurrentRatings;
            var actCmds = _audioController.OnChannelActivated(
                existing.Channel.PluginId,
                IsAudioChannel(existing.Channel),
                AllowBackgroundVideoAudio,
                AutoPauseAudioFocus);
            onAudioCommands?.Invoke(actCmds);
            onReuseExisting(existing, initialUrl);
            return;
        }

        var regionId = _services.Preferences.GetSelectedRegion(channel.PluginId, channel.Descriptor.DefaultRegionID);
        bool isSecret = _services.ChannelsState.IsChannelSecret(channel.PluginId);
        bool isIsolated = _services.Preferences.IsChannelIsolated(channel.PluginId);
        string homeUrl = !string.IsNullOrWhiteSpace(initialUrl) ? initialUrl! : GetEffectiveHomeUrl(channel, regionId);

        var session = new WebChannelSessionState
        {
            Channel = channel,
            RegionId = regionId,
            ProfileMode = WebChannelPolicyService.ResolveProfileMode(isSecret, isIsolated),
            LastRequestedUrl = homeUrl,
            LastObservedUrl = homeUrl,
            // Initialize from authoritative Rust mutedChannelIds so recreated sessions keep user mute (#68).
            IsMuted = _audioController.IsChannelUserMuted(channel.PluginId),
        };

        onRegisterNewHost(session);

        var evicted = _pool.Put(channel.PluginId, session);
        OnPropertyChanged(nameof(PooledSessionCount));
        foreach (var (_, oldSession) in evicted)
        {
            disposeHost(oldSession);
        }

        ActiveSession = session;
        SyncToolbarState(session);
        CurrentRatings = null;
        UpdateLegacyProfileNotice();
        await initializeHostAsync(session, homeUrl);
        if (session.Initialized && !session.TornDown && IsStageVisible && ReferenceEquals(ActiveSession, session))
        {
            var actCmds = _audioController.OnChannelActivated(
                session.Channel.PluginId,
                IsAudioChannel(session.Channel),
                AllowBackgroundVideoAudio,
                AutoPauseAudioFocus);
            onAudioCommands?.Invoke(actCmds);
        }
    }

    public async Task ResolveIdentityRatingsAsync(
        WebChannelSessionState session,
        WebChannelMediaIdentity identity,
        Action<WebChannelSessionState, ContextualRatingState> onResolved)
    {
        if (_services is null) return;
        var (gen, cts) = session.RatingState.BeginLookup();
        try
        {
            var resolved = await _services.Ratings.ResolveMediaRatingsAsync(
                title: identity.Title,
                year: identity.Year,
                kind: identity.Kind,
                knownImdbId: identity.ImdbId,
                knownDoubanId: identity.DoubanId,
                originalTitle: identity.OriginalTitle,
                domProviders: identity.WatchProviders,
                ct: cts.Token);
            if (session.TornDown || !session.RatingState.CanCommit(gen, cts)) return;
            session.CurrentRatings = resolved;
            if (_isStageVisible && ReferenceEquals(_activeSession, session))
            {
                CurrentRatings = resolved;
            }
            onResolved(session, resolved);
        }
        catch { }
    }

    public bool RemoveSession(string pluginId, out WebChannelSessionState? removed)
    {
        bool ok = _pool.Remove(pluginId, out removed);
        if (ok)
        {
            if (removed is not null)
            {
                _ = _audioController.OnSourceStopped(
                    WebChannelAudioSessionController.SourceForChannel(removed.Channel.PluginId),
                    AllowBackgroundVideoAudio,
                    AutoPauseAudioFocus);
            }
            if (ReferenceEquals(_activeSession, removed))
            {
                ActiveSession = null;
                CurrentRatings = null;
            }
            OnPropertyChanged(nameof(PooledSessionCount));
        }
        return ok;
    }

    public IReadOnlyList<WebChannelSessionState> DrainAllSessions()
    {
        var all = _pool.DrainAll();
        foreach (var s in all)
        {
            _ = _audioController.OnSourceStopped(
                WebChannelAudioSessionController.SourceForChannel(s.Channel.PluginId),
                AllowBackgroundVideoAudio,
                AutoPauseAudioFocus);
        }
        ActiveSession = null;
        CurrentRatings = null;
        OnPropertyChanged(nameof(PooledSessionCount));
        return all;
    }

    public string PrepareSessionProfileDirectory(WebChannelSessionState session)
    {
        bool isSecret = _services!.ChannelsState.IsChannelSecret(session.Channel.PluginId);
        bool isIsolated = _services.Preferences.IsChannelIsolated(session.Channel.PluginId);
        session.ProfileMode = WebChannelPolicyService.ResolveProfileMode(isSecret, isIsolated);
        string storeFolder = WebChannelPolicyService.ResolveProfileFolder(session.Channel, isSecret, isIsolated);
        string userDataDir = Path.Combine(_services.Preferences.WebChannelsRootPath, storeFolder);
        session.ProfileDir = userDataDir;
        return userDataDir;
    }

    public NavigationDecisionResult DecideNavigation(WebChannelSessionState session, string url, bool isMainFrame = true)
    {
        var extraHosts = _services!.ChannelsState.GetExtraAllowedHosts(session.Channel.PluginId);
        return _services.Kernel.DecideNavigation(
            url, session.Channel.Descriptor, session.RegionId,
            isMainFrame: isMainFrame, allowCommonAuthHosts: true, extraAllowedHosts: extraHosts);
    }

    public ChannelInfo? FindCrossPluginTarget(WebChannelSessionState session, string url) =>
        WebChannelPolicyService.FindCrossPluginTarget(
            url,
            session.Channel.PluginId,
            _services!.Channels.Channels,
            _services.ChannelsState.IsChannelEnabled,
            _services.ChannelsState.IsChannelSecret);

    public (bool IsSecret, bool IsIsolated) GetChannelPrivacyFlags(ChannelInfo channel) =>
        (_services!.ChannelsState.IsChannelSecret(channel.PluginId),
         _services.Preferences.IsChannelIsolated(channel.PluginId));
}

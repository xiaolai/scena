using System.Text.Json;
using System.Text.Json.Serialization;

namespace Scena.Windows.Services;

public static class AudioSessionTransports
{
    public const string Bluetooth = "bluetooth";
    public const string Usb = "usb";
    public const string Display = "display";
    public const string AirPlay = "airPlay";
    public const string BuiltIn = "builtIn";
    public const string Virtual = "virtual";
    public const string Unknown = "unknown";
}

public static class AudioSessionRouteEventKinds
{
    public const string DefaultChanged = "defaultChanged";
    public const string DeviceRemoved = "deviceRemoved";
    public const string ServiceRestarted = "serviceRestarted";
}

public static class AudioSessionNowPlayingOwners
{
    public const string Cinema = "cinema";
    public const string WebChannel = "webChannel";
    public const string Wall = "wall";
    public const string None = "none";
}

public static class AudioSessionPlaybackStates
{
    public const string Playing = "playing";
    public const string Paused = "paused";
    public const string Stopped = "stopped";
}

public sealed record ClassifyChannelRequest(
    [property: JsonPropertyName("channelId"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ChannelId = null,
    [property: JsonPropertyName("slug"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Slug = null,
    [property: JsonPropertyName("title"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Title = null,
    [property: JsonPropertyName("mediaKind"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? MediaKind = null,
    [property: JsonPropertyName("category"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Category = null,
    [property: JsonPropertyName("isAudioOnly"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? IsAudioOnly = null);

public sealed record ClassifyChannelResponse(
    [property: JsonPropertyName("kind")] string Kind,
    [property: JsonPropertyName("isAudioChannel")] bool IsAudioChannel,
    [property: JsonPropertyName("allowsBackgroundPlayback")] bool AllowsBackgroundPlayback,
    [property: JsonPropertyName("reason")] string Reason);

public sealed record AudioSessionStateDto(
    [property: JsonPropertyName("activeSource")] string? ActiveSource = null,
    [property: JsonPropertyName("playingSources")] IReadOnlyList<string>? PlayingSources = null,
    [property: JsonPropertyName("mutedChannelIds")] IReadOnlyList<string>? MutedChannelIds = null,
    [property: JsonPropertyName("pipOrExternalChannelIds")] IReadOnlyList<string>? PipOrExternalChannelIds = null,
    [property: JsonPropertyName("audioChannelIds")] IReadOnlyList<string>? AudioChannelIds = null,
    [property: JsonPropertyName("allowBackgroundVideoAudio")] bool AllowBackgroundVideoAudio = false,
    [property: JsonPropertyName("autoPauseAudioFocus")] bool AutoPauseAudioFocus = true)
{
    public static AudioSessionStateDto Empty { get; } = new(
        ActiveSource: null,
        PlayingSources: Array.Empty<string>(),
        MutedChannelIds: Array.Empty<string>(),
        PipOrExternalChannelIds: Array.Empty<string>(),
        AudioChannelIds: Array.Empty<string>(),
        AllowBackgroundVideoAudio: false,
        AutoPauseAudioFocus: true);
}

public sealed record AudioSessionEventDto(
    [property: JsonPropertyName("type")] string Type,
    [property: JsonPropertyName("channelId"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ChannelId = null,
    [property: JsonPropertyName("source"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Source = null,
    [property: JsonPropertyName("isAudioChannel"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? IsAudioChannel = null,
    [property: JsonPropertyName("isAudible"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? IsAudible = null,
    [property: JsonPropertyName("muted"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? Muted = null,
    [property: JsonPropertyName("volume"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? Volume = null)
{
    public static AudioSessionEventDto ChannelActivated(string channelId, bool? isAudioChannel = null) =>
        new("channelActivated", ChannelId: channelId, IsAudioChannel: isAudioChannel);

    public static AudioSessionEventDto ChannelDeactivated(string channelId, bool? isAudioChannel = null) =>
        new("channelDeactivated", ChannelId: channelId, IsAudioChannel: isAudioChannel);

    public static AudioSessionEventDto SourceStartedPlaying(string source, bool? isAudioChannel = null, bool? isAudible = null) =>
        new("sourceStartedPlaying", Source: source, IsAudioChannel: isAudioChannel, IsAudible: isAudible);

    public static AudioSessionEventDto SourceStopped(string source) =>
        new("sourceStopped", Source: source);

    public static AudioSessionEventDto UserMuteToggled(string channelId, bool muted) =>
        new("userMuteToggled", ChannelId: channelId, Muted: muted);

    public static AudioSessionEventDto PageVolumeEvent(string channelId, bool muted, double volume) =>
        new("pageVolumeEvent", ChannelId: channelId, Muted: muted, Volume: volume);
}

public sealed record AudioSessionCommandDto(
    [property: JsonPropertyName("type")] string Type,
    [property: JsonPropertyName("source")] string? Source = null,
    [property: JsonPropertyName("channelId")] string? ChannelId = null,
    [property: JsonPropertyName("suspended")] bool? Suspended = null,
    [property: JsonPropertyName("muted")] bool? Muted = null,
    [property: JsonPropertyName("fallbackVolume")] double? FallbackVolume = null,
    [property: JsonPropertyName("enabled")] bool? Enabled = null);

public sealed record AudioSessionTransitionRequest(
    [property: JsonPropertyName("state")] AudioSessionStateDto State,
    [property: JsonPropertyName("event")] AudioSessionEventDto Event);

public sealed record AudioSessionTransitionResponse(
    [property: JsonPropertyName("state")] AudioSessionStateDto State,
    [property: JsonPropertyName("commands")] IReadOnlyList<AudioSessionCommandDto> Commands);

public sealed record EvaluateRouteChangeRequest(
    [property: JsonPropertyName("eventKind")] string EventKind,
    [property: JsonPropertyName("prevDeviceUid")] string? PrevDeviceUid = null,
    [property: JsonPropertyName("prevTransport")] string PrevTransport = AudioSessionTransports.Unknown,
    [property: JsonPropertyName("newDeviceUid")] string? NewDeviceUid = null,
    [property: JsonPropertyName("newTransport")] string NewTransport = AudioSessionTransports.Unknown,
    [property: JsonPropertyName("selectedDeviceUid")] string? SelectedDeviceUid = null,
    [property: JsonPropertyName("selectedDeviceStillPresent"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] bool? SelectedDeviceStillPresent = null,
    [property: JsonPropertyName("affectedDeviceUid")] string? AffectedDeviceUid = null,
    [property: JsonPropertyName("isAnyMediaPlaying")] bool IsAnyMediaPlaying = false,
    [property: JsonPropertyName("activeWebChannelPlaying")] bool ActiveWebChannelPlaying = false,
    [property: JsonPropertyName("usingLibmpv")] bool UsingLibmpv = false);

public sealed record AudioRouteChangeCommandDto(
    [property: JsonPropertyName("type")] string Type);

public sealed record EvaluateRouteChangeResponse(
    [property: JsonPropertyName("shouldAutoPause")] bool ShouldAutoPause,
    [property: JsonPropertyName("reason")] string Reason,
    [property: JsonPropertyName("commands")] IReadOnlyList<AudioRouteChangeCommandDto> Commands);

public sealed record ArbitrateNowPlayingRequest(
    [property: JsonPropertyName("workspaceMode")] string WorkspaceMode,
    [property: JsonPropertyName("cinemaHasItem")] bool CinemaHasItem = false,
    [property: JsonPropertyName("cinemaIsPlaying")] bool CinemaIsPlaying = false,
    [property: JsonPropertyName("webChannelAudiblePlaying")] bool WebChannelAudiblePlaying = false,
    [property: JsonPropertyName("activeWebChannelId")] string? ActiveWebChannelId = null,
    [property: JsonPropertyName("wallAudiblePlaying")] bool WallAudiblePlaying = false);

public sealed record ArbitrateNowPlayingResponse(
    [property: JsonPropertyName("owner")] string Owner,
    [property: JsonPropertyName("ownerChannelId")] string? OwnerChannelId,
    [property: JsonPropertyName("playbackState")] string PlaybackState,
    [property: JsonPropertyName("shouldClearNativeCenter")] bool ShouldClearNativeCenter);

/// <summary>
/// Thin typed wrapper over Rust core <c>audio_session.*</c> ops via <see cref="CoreKernelService.DispatchData"/>.
/// </summary>
public sealed class AudioSessionCoreClient
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
    };

    private readonly CoreKernelService _kernel;

    public AudioSessionCoreClient()
        : this(CoreKernelService.Shared)
    {
    }

    public AudioSessionCoreClient(CoreKernelService kernel)
    {
        _kernel = kernel ?? throw new ArgumentNullException(nameof(kernel));
    }

    public ClassifyChannelResponse ClassifyChannel(ClassifyChannelRequest request) =>
        Dispatch<ClassifyChannelResponse>("audio_session.classify_channel", request);

    public AudioSessionTransitionResponse Transition(AudioSessionTransitionRequest request) =>
        Dispatch<AudioSessionTransitionResponse>("audio_session.transition", request);

    public EvaluateRouteChangeResponse EvaluateRouteChange(EvaluateRouteChangeRequest request) =>
        Dispatch<EvaluateRouteChangeResponse>("audio_session.evaluate_route_change", request);

    public ArbitrateNowPlayingResponse ArbitrateNowPlaying(ArbitrateNowPlayingRequest request) =>
        Dispatch<ArbitrateNowPlayingResponse>("audio_session.arbitrate_now_playing", request);

    private T Dispatch<T>(string op, object payload)
    {
        JsonElement data = _kernel.DispatchData(op, payload);
        return data.Deserialize<T>(JsonOptions)
            ?? throw new CoreKernelException("deserializeError", $"Null payload returned for '{op}'.");
    }
}

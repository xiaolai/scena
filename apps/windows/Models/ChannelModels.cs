using System.Text.Json.Serialization;

namespace Scena.Windows.Models;

public sealed class WebChannelCoverURLTemplate
{
    [JsonPropertyName("urlRegex")]
    public string UrlRegex { get; set; } = string.Empty;

    [JsonPropertyName("template")]
    public string Template { get; set; } = string.Empty;
}

public sealed class WebChannelDOMSelectors
{
    [JsonPropertyName("title")]
    public List<string> Title { get; set; } = [];

    [JsonPropertyName("subtitle")]
    public List<string> Subtitle { get; set; } = [];

    [JsonPropertyName("coverImage")]
    public List<string> CoverImage { get; set; } = [];
}

public sealed class WebChannelRecentlyEnjoyedConfig
{
    [JsonPropertyName("mediaKind")]
    public string MediaKind { get; set; } = "video";

    [JsonPropertyName("coverAspect")]
    public string CoverAspect { get; set; } = "landscape";

    [JsonPropertyName("drmProtected")]
    public bool DrmProtected { get; set; }

    [JsonPropertyName("coverStrategies")]
    public List<string> CoverStrategies { get; set; } = ["ogImage"];

    [JsonPropertyName("coverURLTemplates")]
    public List<WebChannelCoverURLTemplate> CoverURLTemplates { get; set; } = [];

    [JsonPropertyName("domSelectors")]
    public WebChannelDOMSelectors DomSelectors { get; set; } = new();

    [JsonPropertyName("carryCoverAcrossRoutes")]
    public bool CarryCoverAcrossRoutes { get; set; }

    [JsonPropertyName("refererPolicy")]
    public string RefererPolicy { get; set; } = "none";

    [JsonPropertyName("enrichment")]
    public string Enrichment { get; set; } = "none";
}

public sealed class WebChannelRegionPreset
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("label")]
    public string Label { get; set; } = string.Empty;

    [JsonPropertyName("homeURL")]
    public string HomeURL { get; set; } = string.Empty;

    [JsonPropertyName("allowedHosts")]
    public List<string> AllowedHosts { get; set; } = [];
}

public sealed class WebChannelDescriptor
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("name")]
    public string Name { get; set; } = string.Empty;

    [JsonPropertyName("systemImage")]
    public string SystemImage { get; set; } = "play.tv";

    [JsonPropertyName("homeURL")]
    public string HomeURL { get; set; } = string.Empty;

    [JsonPropertyName("allowedHosts")]
    public List<string> AllowedHosts { get; set; } = [];

    [JsonPropertyName("authHosts")]
    public List<string> AuthHosts { get; set; } = [];

    [JsonPropertyName("regionPresets")]
    public List<WebChannelRegionPreset> RegionPresets { get; set; } = [];

    [JsonPropertyName("defaultRegionID")]
    public string? DefaultRegionID { get; set; }

    [JsonPropertyName("userAgent")]
    public string? UserAgent { get; set; }

    [JsonPropertyName("isolatedDataStoreID")]
    public string? IsolatedDataStoreID { get; set; }

    [JsonPropertyName("userScriptPath")]
    public string? UserScriptPath { get; set; }

    [JsonPropertyName("customCSSPath")]
    public string? CustomCSSPath { get; set; }

    [JsonPropertyName("historyPatterns")]
    public List<string> HistoryPatterns { get; set; } = [];

    [JsonPropertyName("category")]
    public string? Category { get; set; }

    [JsonPropertyName("recentlyEnjoyed")]
    public WebChannelRecentlyEnjoyedConfig? RecentlyEnjoyed { get; set; }
}

public sealed class NavigationDecisionResult
{
    [JsonPropertyName("decision")]
    public string Decision { get; set; } = "block";

    [JsonPropertyName("reason")]
    public string? Reason { get; set; }

    [JsonIgnore]
    public bool IsAllowed => string.Equals(Decision, "allow", StringComparison.OrdinalIgnoreCase);

    [JsonIgnore]
    public bool ShouldOpenExternally => string.Equals(Decision, "openExternally", StringComparison.OrdinalIgnoreCase);
}

public sealed class ParsedWatchItem
{
    [JsonPropertyName("pluginID")]
    public string PluginID { get; set; } = string.Empty;

    [JsonPropertyName("contentID")]
    public string ContentID { get; set; } = string.Empty;

    [JsonPropertyName("canonicalURL")]
    public string CanonicalURL { get; set; } = string.Empty;

    [JsonPropertyName("title")]
    public string Title { get; set; } = string.Empty;

    [JsonPropertyName("subtitle")]
    public string? Subtitle { get; set; }

    [JsonPropertyName("channelName")]
    public string ChannelName { get; set; } = string.Empty;

    [JsonPropertyName("artworkURL")]
    public string? ArtworkURL { get; set; }

    [JsonPropertyName("artworkStrategy")]
    public string? ArtworkStrategy { get; set; }
}

public sealed class ResolvedCoverResult
{
    [JsonPropertyName("isKnownDRMHost")]
    public bool IsKnownDRMHost { get; set; }

    [JsonPropertyName("allowsWebViewSnapshot")]
    public bool AllowsWebViewSnapshot { get; set; }

    [JsonPropertyName("refererURL")]
    public string? RefererURL { get; set; }

    [JsonPropertyName("templateCoverURL")]
    public string? TemplateCoverURL { get; set; }
}

public enum ChannelSection
{
    Watching,
    Listening,
    Reading,
}

public sealed class ChannelInfo
{
    public string Slug { get; init; } = string.Empty;
    public string PluginId => Descriptor.Id;
    public string Name => Descriptor.Name;
    public string Summary { get; init; } = string.Empty;
    public string DataStoreUuid { get; init; } = string.Empty;
    public string? ManifestPath { get; init; }
    public bool IsBuiltIn { get; init; }
    public bool IsCustom { get; init; }
    public ChannelSection Section { get; init; }
    public string Category { get; init; } = "custom";
    public string MediaKind { get; init; } = "video";
    public string CoverAspect { get; init; } = "landscape";
    public bool DrmProtected { get; init; }
    public string Glyph { get; init; } = "\uE7F4";
    public WebChannelDescriptor Descriptor { get; init; } = new();
}

public sealed class ChannelsStateDocument
{
    [JsonPropertyName("schemaVersion")]
    public int SchemaVersion { get; set; } = 1;

    [JsonPropertyName("masterEnabled")]
    public bool MasterEnabled { get; set; } = true;

    [JsonPropertyName("enabledIds")]
    public List<string> EnabledIds { get; set; } = [];

    [JsonPropertyName("disabledIds")]
    public List<string> DisabledIds { get; set; } = [];

    [JsonPropertyName("secretIds")]
    public List<string> SecretIds { get; set; } = [];

    [JsonPropertyName("pinnedIds")]
    public List<string> PinnedIds { get; set; } = [];

    [JsonPropertyName("channelOrder")]
    public List<string> ChannelOrder { get; set; } = [];

    [JsonPropertyName("extraAllowedHosts")]
    public Dictionary<string, List<string>> ExtraAllowedHosts { get; set; } = [];

    [JsonPropertyName("customChannels")]
    public List<WebChannelDescriptor> CustomChannels { get; set; } = [];

    [JsonPropertyName("migratedFromPluginsState")]
    public bool MigratedFromPluginsState { get; set; }
}

public sealed class ChannelsStateLoadResult
{
    [JsonPropertyName("exists")]
    public bool Exists { get; set; }

    [JsonPropertyName("corrupt")]
    public bool Corrupt { get; set; }

    [JsonPropertyName("unsupportedFutureSchema")]
    public bool UnsupportedFutureSchema { get; set; }

    [JsonPropertyName("migratedNow")]
    public bool MigratedNow { get; set; }

    [JsonPropertyName("backupSucceeded")]
    public bool? BackupSucceeded { get; set; }

    [JsonPropertyName("backupPath")]
    public string? BackupPath { get; set; }

    [JsonPropertyName("error")]
    public string? Error { get; set; }

    [JsonPropertyName("state")]
    public ChannelsStateDocument State { get; set; } = new();
}

public sealed class ChannelsStateDelta
{
    [JsonPropertyName("masterEnabled")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public bool? MasterEnabled { get; set; }

    [JsonPropertyName("enableIds")]
    public List<string> EnableIds { get; set; } = [];

    [JsonPropertyName("disableIds")]
    public List<string> DisableIds { get; set; } = [];

    [JsonPropertyName("addSecretIds")]
    public List<string> AddSecretIds { get; set; } = [];

    [JsonPropertyName("removeSecretIds")]
    public List<string> RemoveSecretIds { get; set; } = [];

    [JsonPropertyName("pinIds")]
    public List<string> PinIds { get; set; } = [];

    [JsonPropertyName("unpinIds")]
    public List<string> UnpinIds { get; set; } = [];

    [JsonPropertyName("pinnedIds")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public List<string>? PinnedIds { get; set; }

    [JsonPropertyName("channelOrder")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public List<string>? ChannelOrder { get; set; }

    [JsonPropertyName("removeChannelIds")]
    public List<string> RemoveChannelIds { get; set; } = [];

    [JsonPropertyName("addExtraAllowedHosts")]
    public Dictionary<string, List<string>> AddExtraAllowedHosts { get; set; } = [];

    [JsonPropertyName("removeExtraAllowedHosts")]
    public Dictionary<string, List<string>> RemoveExtraAllowedHosts { get; set; } = [];

    [JsonPropertyName("upsertCustomChannels")]
    public List<WebChannelDescriptor> UpsertCustomChannels { get; set; } = [];

    [JsonPropertyName("removeCustomChannelIds")]
    public List<string> RemoveCustomChannelIds { get; set; } = [];

    [JsonPropertyName("migratedFromPluginsState")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public bool? MigratedFromPluginsState { get; set; }
}

public sealed class ChannelsStateMergeResult
{
    [JsonPropertyName("state")]
    public ChannelsStateDocument State { get; set; } = new();

    [JsonPropertyName("changed")]
    public bool Changed { get; set; }
}

public sealed class ChannelEffectiveEnabledResult
{
    [JsonPropertyName("channelId")]
    public string ChannelId { get; set; } = string.Empty;

    [JsonPropertyName("masterEnabled")]
    public bool MasterEnabled { get; set; }

    [JsonPropertyName("isDisabled")]
    public bool IsDisabled { get; set; }

    [JsonPropertyName("isSecret")]
    public bool IsSecret { get; set; }

    [JsonPropertyName("isPinned")]
    public bool IsPinned { get; set; }

    [JsonPropertyName("enabled")]
    public bool Enabled { get; set; }

    [JsonPropertyName("visible")]
    public bool Visible { get; set; }
}

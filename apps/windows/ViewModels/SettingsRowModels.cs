using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.ComponentModel;
using Scena.Windows.Models;
using Scena.Windows.Services;

namespace Scena.Windows.ViewModels;

public sealed class ChannelExtraHostItem
{
    public string PluginId { get; init; } = string.Empty;
    public string Host { get; init; } = string.Empty;
    public string RemoveA11yName => LocalizedStrings.Format("settings_removeAllowedHostA11y", "Remove allowed host {0}", Host);
}

public sealed class BuiltInPluginRow : ObservableObject
{
    private readonly AppServices _services;
    private readonly Action _onChanged;
    private readonly Action<string> _onError;
    private bool _isEnabled;

    public string PluginId { get; }
    public string Name { get; }
    public string Description { get; }
    public string EnableA11yName => LocalizedStrings.Format("settings_enableChannelA11y", "Enable {0}", Name);

    public bool IsEnabled
    {
        get => _isEnabled;
        set
        {
            if (_isEnabled == value) return;
            if (!_services.Preferences.Update(p =>
                {
                    p.DisabledBuiltInPlugins.RemoveAll(id => string.Equals(id, PluginId, StringComparison.OrdinalIgnoreCase));
                    if (!value) p.DisabledBuiltInPlugins.Add(PluginId);
                }))
            {
                _onError($"Failed to save plugin state for '{Name}'.");
                OnPropertyChanged();
                return;
            }
            _isEnabled = value;
            OnPropertyChanged();
            _onChanged();
        }
    }

    public BuiltInPluginRow(string pluginId, string name, string description, AppServices services, Action onChanged, Action<string> onError)
    {
        PluginId = pluginId;
        Name = name;
        Description = description;
        _services = services;
        _onChanged = onChanged;
        _onError = onError;
        _isEnabled = !services.Preferences.Current.DisabledBuiltInPlugins.Contains(pluginId, StringComparer.OrdinalIgnoreCase);
    }
}

public sealed class HiddenFolderRow
{
    public string Path { get; init; } = string.Empty;
    public string RemoveA11yName => LocalizedStrings.Format("settings_removeHiddenFolderA11y", "Remove hidden folder {0}", Path);
}

public sealed class ChannelToggleRow : ObservableObject
{
    private readonly AppServices _services;
    private readonly Action _onChanged;
    private readonly Action<string> _onError;
    private readonly Action<ChannelToggleRow, int> _onMove;
    private readonly Action<ChannelToggleRow> _onRemoveCustom;
    private readonly Action<string>? _onSessionInvalidated;
    private bool _isEnabled;
    private bool _useIsolatedProfile;
    private bool _isSecret;
    private bool _isPinned;

    public ObservableCollection<ChannelExtraHostItem> ExtraHosts { get; } = [];

    public ChannelInfo Info { get; }
    public string Slug => Info.Slug;
    public string FallbackGlyph => Info.Glyph;
    public string Name => Info.Name;
    public string CategoryLabel => Info.Section switch
    {
        ChannelSection.Listening => LocalizedStrings.Get("nav_sectionAudio", "Listening"),
        ChannelSection.Reading => LocalizedStrings.Get("nav_sectionReading", "Reading"),
        _ => LocalizedStrings.Get("nav_sectionVideo", "Watching"),
    };
    public string StoreUuidShort => Info.DataStoreUuid.Length >= 8 ? Info.DataStoreUuid[..8] : Info.DataStoreUuid;
    public string DrmLabel => Info.DrmProtected
        ? "PlayReady / Widevine DRM"
        : (LocalizedStrings.Get("settings_standardWeb", "Standard Web"));
    public string OriginLabel => Info.IsCustom
        ? (LocalizedStrings.Get("channels_categoryCustom", "Custom"))
        : (Info.IsBuiltIn
            ? (LocalizedStrings.Get("plugins_badgeBuiltIn", "Built-in"))
            : (LocalizedStrings.Get("settings_winSettingsviewmodelPlugin", "Plugin")));
    public string ToggleOnLabel => LocalizedStrings.Get("a11y_on", "On");
    public string ToggleOffLabel => LocalizedStrings.Get("a11y_off", "Off");
    public string ToggleIsoLabel => LocalizedStrings.Get("settings_winSettingsviewmodelIso", "Iso");
    public string ToggleSsoLabel => LocalizedStrings.Get("settings_winSettingsviewmodelSso", "SSO");
    public bool IsCustom => Info.IsCustom;
    public bool HasExtraHosts => ExtraHosts.Count > 0;
    public string IsolateAutomationName => LocalizedStrings.Format("settings_isolateChannelA11y", "Isolate profile for {0}", Name);
    public string EnableAutomationName => LocalizedStrings.Format("settings_enableChannelA11y", "Enable {0}", Name);
    public string SecretAutomationName => LocalizedStrings.Format("settings_secretChannelA11y", "Mark {0} as secret", Name);
    public string PinAutomationName => LocalizedStrings.Format("settings_pinChannelA11y", "Pin {0} to sidebar", Name);
    public string MoveUpAutomationName => LocalizedStrings.Format("settings_moveChannelUpA11y", "Move {0} up", Name);
    public string MoveDownAutomationName => LocalizedStrings.Format("settings_moveChannelDownA11y", "Move {0} down", Name);
    public string RemoveCustomAutomationName => LocalizedStrings.Format("settings_removeCustomChannelA11y", "Remove custom channel {0}", Name);
    public string ProfileBadgeLabel => WebChannelPolicyService.FormatProfileBadge(
        Info,
        _isSecret,
        _useIsolatedProfile);

    public bool IsEnabled
    {
        get => _isEnabled;
        set
        {
            if (_isEnabled == value) return;
            if (!_services.ChannelsState.SetChannelEnabled(Info.PluginId, value))
            {
                _onError(_services.ChannelsState.StatusMessage ?? $"Failed to save enabled state for '{Info.Name}'.");
                OnPropertyChanged();
                return;
            }
            _isEnabled = value;
            OnPropertyChanged();
            _onChanged();
        }
    }

    public bool UseIsolatedProfile
    {
        get => _useIsolatedProfile;
        set
        {
            if (_useIsolatedProfile == value) return;
            if (!_services.Preferences.SetChannelIsolated(Info.PluginId, value))
            {
                _onError($"Failed to save profile isolation preference for '{Info.Name}'.");
                OnPropertyChanged();
                return;
            }
            _useIsolatedProfile = value;
            _onSessionInvalidated?.Invoke(Info.PluginId);
            OnPropertyChanged();
            OnPropertyChanged(nameof(ProfileBadgeLabel));
        }
    }

    public bool IsSecret
    {
        get => _isSecret;
        set
        {
            if (_isSecret == value) return;
            if (!_services.ChannelsState.SetChannelSecret(Info.PluginId, value))
            {
                _onError(_services.ChannelsState.StatusMessage ?? LocalizedStrings.Format("settings_secretSaveFailedFormat", "Could not save secret setting for {0}.", Info.Name));
                OnPropertyChanged();
                return;
            }
            _isSecret = value;
            _onSessionInvalidated?.Invoke(Info.PluginId);
            OnPropertyChanged();
            OnPropertyChanged(nameof(ProfileBadgeLabel));
            _onChanged();
        }
    }

    public bool IsPinned
    {
        get => _isPinned;
        set
        {
            if (_isPinned == value) return;
            if (!_services.ChannelsState.SetChannelPinned(Info.PluginId, value))
            {
                _onError(_services.ChannelsState.StatusMessage ?? $"Could not update pin state for '{Info.Name}'.");
                OnPropertyChanged();
                return;
            }
            _isPinned = value;
            OnPropertyChanged();
            _onChanged();
        }
    }

    public void MoveUp() => _onMove(this, -1);
    public void MoveDown() => _onMove(this, 1);
    public void RequestRemoveCustom() => _onRemoveCustom(this);

    public void RemoveExtraHost(string host)
    {
        if (!_services.ChannelsState.RemoveExtraAllowedHost(Info.PluginId, host))
        {
            _onError(_services.ChannelsState.StatusMessage ?? $"Could not remove allowed host '{host}'.");
            return;
        }
        ReloadExtraHosts();
    }

    public void ReloadExtraHosts()
    {
        ExtraHosts.Clear();
        foreach (string h in _services.ChannelsState.GetExtraAllowedHosts(Info.PluginId))
        {
            ExtraHosts.Add(new ChannelExtraHostItem { PluginId = Info.PluginId, Host = h });
        }
        OnPropertyChanged(nameof(HasExtraHosts));
    }

    public ChannelToggleRow(
        ChannelInfo info,
        AppServices services,
        Action onChanged,
        Action<string> onError,
        Action<ChannelToggleRow, int> onMove,
        Action<ChannelToggleRow> onRemoveCustom,
        Action<string>? onSessionInvalidated = null)
    {
        Info = info;
        _services = services;
        _onChanged = onChanged;
        _onError = onError;
        _onMove = onMove;
        _onRemoveCustom = onRemoveCustom;
        _onSessionInvalidated = onSessionInvalidated;
        _isEnabled = services.ChannelsState.IsChannelEnabled(info.PluginId);
        _useIsolatedProfile = services.Preferences.IsChannelIsolated(info.PluginId);
        _isSecret = services.ChannelsState.IsChannelSecret(info.PluginId);
        _isPinned = services.ChannelsState.IsChannelPinned(info.PluginId);
        ReloadExtraHosts();
    }
}

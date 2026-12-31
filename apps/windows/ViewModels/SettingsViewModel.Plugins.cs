using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.ComponentModel;
using Scena.Windows.Services;

namespace Scena.Windows.ViewModels;

public sealed class ExternalPluginRow : ObservableObject
{
    private readonly AppServices _services;
    private readonly Action _onChanged;
    private readonly Action<string> _onError;
    private readonly Action<string> _onSuccess;
    private bool _isEnabled;

    public DiscoveredStdioPlugin Info { get; }
    public string Id => Info.Id;
    public string Name => Info.Name;
    public string VersionLabel => $"v{Info.Version} · {Info.Kind}";
    public string Summary => string.IsNullOrWhiteSpace(Info.Summary) ? Info.Id : Info.Summary;
    public string ToggleOnLabel => LocalizedStrings.Get("a11y_on", "On");
    public string ToggleOffLabel => LocalizedStrings.Get("a11y_off", "Off");
    public string EnableA11yName => LocalizedStrings.Format("settings_enableChannelA11y", "Enable {0}", Name);
    public string StartA11yName => $"Start {Name}";
    public string StopA11yName => $"Stop {Name}";
    public string RestartA11yName => $"Restart {Name}";
    public string RemoveA11yName => $"Remove {Name}";

    public string RuntimeStatusLabel
    {
        get
        {
            var (status, err) = _services.ExternalPlugins.GetStatus(Id);
            return status switch
            {
                StdioPluginRuntimeStatus.Running => LocalizedStrings.Get("plugins_statusRunning", "Running"),
                StdioPluginRuntimeStatus.Error => string.IsNullOrWhiteSpace(err) ? "Error" : $"Error: {err}",
                _ => LocalizedStrings.Get("plugins_statusStopped", "Stopped"),
            };
        }
    }

    public bool IsEnabled
    {
        get => _isEnabled;
        set
        {
            if (_isEnabled == value) return;
            if (!_services.ExternalPlugins.SetPluginEnabled(Id, value, out string? err))
            {
                _onError(err ?? $"Failed to update plugin '{Name}'.");
                OnPropertyChanged();
                return;
            }
            _isEnabled = value;
            OnPropertyChanged();
            OnPropertyChanged(nameof(RuntimeStatusLabel));
            _onChanged();
        }
    }

    public ExternalPluginRow(
        DiscoveredStdioPlugin info,
        AppServices services,
        Action onChanged,
        Action<string> onError,
        Action<string> onSuccess)
    {
        Info = info;
        _services = services;
        _onChanged = onChanged;
        _onError = onError;
        _onSuccess = onSuccess;
        _isEnabled = info.Enabled;
    }

    public void Start()
    {
        if (_services.ExternalPlugins.StartPlugin(Id, out string? err))
            _onSuccess($"Started {Name}.");
        else
            _onError(err ?? $"Failed to start {Name}.");
        OnPropertyChanged(nameof(RuntimeStatusLabel));
    }

    public void Stop()
    {
        _services.ExternalPlugins.StopPlugin(Id);
        _onSuccess($"Stopped {Name}.");
        OnPropertyChanged(nameof(RuntimeStatusLabel));
    }

    public void Restart()
    {
        if (_services.ExternalPlugins.RestartPlugin(Id, out string? err))
            _onSuccess($"Restarted {Name}.");
        else
            _onError(err ?? $"Failed to restart {Name}.");
        OnPropertyChanged(nameof(RuntimeStatusLabel));
    }

    public void Remove()
    {
        if (_services.ExternalPlugins.RemovePlugin(Id, out string? err))
        {
            _onSuccess($"Removed {Name}.");
            _onChanged();
        }
        else
        {
            _onError(err ?? $"Failed to remove {Name}.");
        }
    }
}

public sealed partial class SettingsViewModel
{
    public ObservableCollection<ExternalPluginRow> ExternalPluginRows { get; } = [];
    public bool HasExternalPlugins => ExternalPluginRows.Count > 0;
    public string ExternalPluginsDirectoryText => _services.ExternalPlugins.PluginsDirectory;

    public void RefreshExternalPlugins()
    {
        _services.ExternalPlugins.Reload();
        ExternalPluginRows.Clear();
        foreach (var plugin in _services.ExternalPlugins.DiscoveredPlugins)
        {
            ExternalPluginRows.Add(new ExternalPluginRow(
                plugin,
                _services,
                RefreshExternalPlugins,
                ReportError,
                ReportSuccess));
        }
        OnPropertyChanged(nameof(HasExternalPlugins));
    }

    public void ImportExternalPlugin(string manifestOrDirPath)
    {
        var imported = _services.ExternalPlugins.ImportPluginManifest(manifestOrDirPath, out string? err);
        if (imported is null)
        {
            ReportError(err ?? "Failed to import plugin manifest.");
            return;
        }
        RefreshExternalPlugins();
        ReportSuccess($"Imported plugin '{imported.Name}' ({imported.Id}).");
    }
}

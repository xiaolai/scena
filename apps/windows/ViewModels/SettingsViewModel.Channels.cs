using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.ComponentModel;
using Scena.Windows.Models;
using Scena.Windows.Services;

namespace Scena.Windows.ViewModels;

public sealed partial class SettingsViewModel
{
    public bool ShowLegacyProfileNotice
    {
        get => _showLegacyProfileNotice;
        private set => SetProperty(ref _showLegacyProfileNotice, value);
    }

    public string LegacyProfileNoticeText => LocalizedStrings.Get(
        "settings_legacyProfilesNotice",
        "Legacy per-channel profiles were detected. Default channels now share one SSO profile, so a one-time sign-in may be needed.");

    public bool WebChannelBackgroundAudio
    {
        get => _services.Preferences.Current.WebChannelBackgroundAudio;
        set
        {
            if (_services.Preferences.Current.WebChannelBackgroundAudio == value) return;
            if (!_services.Preferences.Update(p => p.WebChannelBackgroundAudio = value))
            {
                ReportError("Failed to save background audio preference.");
                OnPropertyChanged();
                return;
            }
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public string BuildCompanionToolsSummary()
    {
        string avail = LocalizedStrings.Get("settings_toolsHealthAvailable", "Available");
        string miss = LocalizedStrings.Get("settings_toolsHealthMissing", "Not Found");
        string mpv = $"{LocalizedStrings.Get("settings_toolsHealthLibmpv", "libmpv")}: {(_services.CinemaPlayer.IsAvailable ? avail : miss)}";
        string ffmpeg = $"{LocalizedStrings.Get("settings_toolsHealthFfmpeg", "ffmpeg")}: {(ExternalStdioPluginService.LocateBinary("ffmpeg") is not null ? avail : miss)}";
        string ytdlp = $"{LocalizedStrings.Get("settings_toolsHealthYtDlp", "yt-dlp")}: {(ExternalStdioPluginService.LocateBinary("yt-dlp") is not null ? avail : miss)}";
        var imdbStatus = _services.Ratings.GetIMDbStatus();
        string imdb = $"{LocalizedStrings.Get("settings_toolsHealthImdb", "IMDb Ratings Index")}: {(imdbStatus.Exists && imdbStatus.RowCount > 0 ? avail : miss)}";
        return $"{mpv} · {ffmpeg} · {ytdlp} · {imdb}";
    }

    public bool MasterChannelsEnabled
    {
        get => _masterChannelsEnabled;
        set
        {
            if (_masterChannelsEnabled == value) return;
            if (!_services.ChannelsState.SetMasterEnabled(value))
            {
                ReportError(_services.ChannelsState.StatusMessage ?? "Failed to update master Web Channels toggle.");
                OnPropertyChanged();
                return;
            }
            _masterChannelsEnabled = value;
            OnPropertyChanged();
            _onCatalogChanged();
        }
    }

    public bool IsHistoryPaused
    {
        get => _isHistoryPaused;
        set
        {
            if (_isHistoryPaused == value)
            {
                return;
            }
            if (!_services.WatchHistory.SetPaused(value))
            {
                ReportError(_services.WatchHistory.StatusMessage ?? "Failed to update Watch History pause state.");
                OnPropertyChanged();
                return;
            }
            _isHistoryPaused = value;
            OnPropertyChanged();
        }
    }

    public bool HasHiddenFolders => HiddenFolders.Count > 0;
    public bool HasNoHiddenFolders => HiddenFolders.Count == 0;

    public bool ImportCustomChannelJson(string manifestJson)
    {
        var existingIds = _services.Channels.Channels.Select(c => c.PluginId).ToList();
        var existingStores = _services.Channels.Channels.Select(c => c.DataStoreUuid).ToList();
        var desc = _services.ChannelsState.ImportCustomChannelJson(manifestJson, existingIds, existingStores, out string? err);
        if (desc is null)
        {
            ReportError(err ?? "Failed to validate custom channel manifest.");
            return false;
        }
        _services.Channels.LoadCatalog(customChannels: _services.ChannelsState.State.CustomChannels);
        PopulateChannels();
        _onCatalogChanged();
        ReportSuccess(LocalizedStrings.Format("settings_addedChannelFormat", "Added channel '{0}'.", desc.Name));
        return true;
    }

    private void MoveChannelRow(ChannelToggleRow row, int direction)
    {
        var ids = ChannelRows.Select(r => r.Info.PluginId).ToList();
        if (!_services.ChannelsState.MoveChannel(row.Info.PluginId, direction, ids))
        {
            ReportError(_services.ChannelsState.StatusMessage ?? "Failed to reorder channel.");
            return;
        }
        PopulateChannels();
        _onCatalogChanged();
    }

    private void RemoveCustomChannelRow(ChannelToggleRow row)
    {
        if (!row.Info.IsCustom)
        {
            return;
        }
        if (!_services.ChannelsState.RemoveCustomChannel(row.Info.PluginId))
        {
            ReportError(_services.ChannelsState.StatusMessage ?? $"Failed to remove custom channel '{row.Name}'.");
            return;
        }
        _services.Channels.LoadCatalog(customChannels: _services.ChannelsState.State.CustomChannels);
        PopulateChannels();
        _onCatalogChanged();
        ReportSuccess(LocalizedStrings.Format("settings_removedItemFormat", "Removed \"{0}\".", row.Name));
    }

    public void DismissLegacyProfileNotice()
    {
        if (!_services.Preferences.Update(p => p.LegacyProfileNoticeDismissed = true))
        {
            ReportError("Failed to save notice dismissal.");
            return;
        }
        ShowLegacyProfileNotice = false;
    }

    public void ClearWatchHistory()
    {
        if (_services.WatchHistory.ClearHistory())
        {
            ReportSuccess("Recently Watched history cleared. Hidden folders were kept.");
        }
        else
        {
            ReportError(_services.WatchHistory.StatusMessage ?? "Failed to clear watch history.");
        }
    }

    public void AddHiddenFolder(string folderPath)
    {
        if (_services.WatchHistory.AddHiddenFolder(folderPath))
        {
            ReloadHiddenFolders();
            ReportSuccess($"Hidden folder added: {folderPath}");
        }
        else
        {
            ReportError(_services.WatchHistory.StatusMessage ?? "Failed to add hidden folder.");
        }
    }

    public void RemoveHiddenFolder(string folderPath)
    {
        if (_services.WatchHistory.RemoveHiddenFolder(folderPath))
        {
            ReloadHiddenFolders();
        }
        else
        {
            ReportError(_services.WatchHistory.StatusMessage ?? "Failed to remove hidden folder.");
        }
    }

    private void ReloadHiddenFolders()
    {
        HiddenFolders.Clear();
        var merged = _services.Preferences.Current.HiddenFolders
            .Concat(_services.WatchHistory.Document.HiddenFolderPaths)
            .Where(f => !string.IsNullOrWhiteSpace(f))
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .OrderBy(f => f, StringComparer.OrdinalIgnoreCase);
        foreach (string folder in merged)
        {
            HiddenFolders.Add(new HiddenFolderRow { Path = folder });
        }
        OnPropertyChanged(nameof(HasHiddenFolders));
        OnPropertyChanged(nameof(HasNoHiddenFolders));
    }

    private void PopulateBuiltInPlugins()
    {
        BuiltInPluginRows.Clear();
        BuiltInPluginRows.Add(new BuiltInPluginRow(
            "com.scenaplayer.plugin.library",
            LocalizedStrings.Get("nav_localMedia", "Local Media"),
            LocalizedStrings.Get("settings_winSettingsviewmodelLocalFoldersNfoMetadata", "Local folders, NFO metadata, posters, and offline IMDb lookup."),
            _services, _onCatalogChanged, ReportError));
        BuiltInPluginRows.Add(new BuiltInPluginRow(
            "com.scenaplayer.plugin.podcasts",
            LocalizedStrings.Get("nav_podcasts", "Podcasts"),
            LocalizedStrings.Get("settings_winSettingsviewmodelRssAtomFeedsOpml", "RSS/Atom feeds, OPML sync, offline downloads, and Voice Clarity EQ."),
            _services, _onCatalogChanged, ReportError));
        BuiltInPluginRows.Add(new BuiltInPluginRow(
            "com.scenaplayer.plugin.tubewall",
            LocalizedStrings.Get("nav_tubeWall", "Wall"),
            LocalizedStrings.Get("settings_winSettingsviewmodelMultiTileWallWith", "Multi-tile wall with Stage+Rail, Heat Director, bookmarks, and Hero window."),
            _services, _onCatalogChanged, ReportError));
    }

    public void PopulateChannels()
    {
        ChannelRows.Clear();
        foreach (var ch in _services.ChannelsState.OrderChannels(_services.Channels.Channels))
        {
            ChannelRows.Add(new ChannelToggleRow(ch, _services, _onCatalogChanged, ReportError, MoveChannelRow, RemoveCustomChannelRow, _onChannelSessionInvalidated));
        }
    }
}

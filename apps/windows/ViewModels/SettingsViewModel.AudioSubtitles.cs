using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.ComponentModel;
using Scena.Windows.Models;
using Scena.Windows.Services;

namespace Scena.Windows.ViewModels;

public sealed partial class SettingsViewModel
{
    public string WindowAspectFitMode
    {
        get => _windowAspectFitMode;
        set
        {
            string normalized = WindowAspectFitModes.Normalize(value);
            if (string.Equals(_windowAspectFitMode, normalized, StringComparison.OrdinalIgnoreCase)) return;
            if (!_services.Preferences.Update(p => p.WindowAspectFitMode = normalized))
            {
                ReportError("Failed to save window aspect fit preference.");
                OnPropertyChanged();
                return;
            }
            _windowAspectFitMode = normalized;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public bool RestoreWindowOnLeaveVideo
    {
        get => _restoreWindowOnLeaveVideo;
        set
        {
            if (_restoreWindowOnLeaveVideo == value) return;
            if (!_services.Preferences.Update(p => p.RestoreWindowOnLeaveVideo = value))
            {
                ReportError("Failed to save restore window preference.");
                OnPropertyChanged();
                return;
            }
            _restoreWindowOnLeaveVideo = value;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public bool AutoCropBlackBars
    {
        get => _autoCropBlackBars;
        set
        {
            if (_autoCropBlackBars == value) return;
            if (!_services.Preferences.Update(p => p.AutoCropBlackBars = value))
            {
                ReportError("Failed to save auto-crop black bars preference.");
                OnPropertyChanged();
                return;
            }
            _autoCropBlackBars = value;
            _services.CinemaPlayer.SetAutoCropBlackBars(value);
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public bool AudioEQEnabled
    {
        get => _audioEQEnabled;
        set
        {
            if (_audioEQEnabled == value) return;
            if (!_services.Preferences.Update(p => p.AudioEQEnabled = value))
            {
                ReportError("Failed to save EQ preference.");
                OnPropertyChanged();
                return;
            }
            _audioEQEnabled = value;
            ApplyLiveAudioEq();
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public string AudioEQPreset
    {
        get => _audioEQPreset;
        set
        {
            if (_audioEQPreset == value) return;
            if (!_services.Preferences.Update(p => p.AudioEQPreset = value)) return;
            _audioEQPreset = value;
            ApplyLiveAudioEq();
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    private void ApplyLiveAudioEq()
    {
        double[] bands = string.Equals(_audioEQPreset, "custom", StringComparison.OrdinalIgnoreCase)
            ? _services.Preferences.Current.AudioEQCustomBands
            : AudioDspPresets.GetBandsForPreset(_audioEQPreset);
        _services.CinemaPlayer.SetAudioFilterChain(AudioDspPresets.BuildCustomBandsFilterString(bands, _audioEQEnabled));
    }

    public double AudioDelayMs
    {
        get => _audioDelayMs;
        set
        {
            double clamped = MpvPlayerService.ClampAudioDelayMs(value);
            if (Math.Abs(_audioDelayMs - clamped) < 0.5) return;
            if (!_services.Preferences.Update(p => p.AudioDelayMs = (long)Math.Round(clamped))) return;
            _audioDelayMs = clamped;
            _services.CinemaPlayer.SetAudioDelay(clamped / 1000.0);
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public double SubtitleFontSize
    {
        get => _subtitleFontSize;
        set
        {
            double clamped = double.IsFinite(value) ? Math.Clamp(value, 14, 72) : Spina.Generated.SpinaDefaults.SubtitleFontSize;
            if (Math.Abs(_subtitleFontSize - clamped) < 0.5) return;
            if (!_services.Preferences.Update(p => p.SubtitleFontSize = clamped)) return;
            _subtitleFontSize = clamped;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public string SubtitleFontFamily
    {
        get => _subtitleFontFamily;
        set
        {
            string normalized = string.IsNullOrWhiteSpace(value) ? "system" : value.Trim();
            if (string.Equals(_subtitleFontFamily, normalized, StringComparison.Ordinal)) return;
            if (!_services.Preferences.Update(p => p.SubtitleFontFamily = normalized)) return;
            _subtitleFontFamily = normalized;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public string SubtitleFontWeight
    {
        get => _subtitleFontWeight;
        set
        {
            string normalized = string.IsNullOrWhiteSpace(value) ? "semibold" : value.Trim().ToLowerInvariant();
            if (string.Equals(_subtitleFontWeight, normalized, StringComparison.OrdinalIgnoreCase)) return;
            if (!_services.Preferences.Update(p => p.SubtitleFontWeight = normalized)) return;
            _subtitleFontWeight = normalized;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public string SubtitleTextColor
    {
        get => _subtitleTextColor;
        set
        {
            string normalized = string.IsNullOrWhiteSpace(value) ? "white" : value.Trim().ToLowerInvariant();
            if (string.Equals(_subtitleTextColor, normalized, StringComparison.OrdinalIgnoreCase)) return;
            if (!_services.Preferences.Update(p => p.SubtitleTextColor = normalized)) return;
            _subtitleTextColor = normalized;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public string SubtitleBackdropStyle
    {
        get => _subtitleBackdropStyle;
        set
        {
            if (_subtitleBackdropStyle == value) return;
            if (!_services.Preferences.Update(p => p.SubtitleBackdropStyle = value)) return;
            _subtitleBackdropStyle = value;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public string SubtitleVerticalPosition
    {
        get => _subtitleVerticalPosition;
        set
        {
            if (_subtitleVerticalPosition == value) return;
            if (!_services.Preferences.Update(p => p.SubtitleVerticalPosition = value)) return;
            _subtitleVerticalPosition = value;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public double SubtitleVerticalMarginPercent
    {
        get => _subtitleVerticalMarginPercent;
        set
        {
            double clamped = double.IsFinite(value) ? Math.Clamp(value, 0, 30) : Spina.Generated.SpinaDefaults.SubtitleVerticalMarginPercent;
            if (Math.Abs(_subtitleVerticalMarginPercent - clamped) < 0.25) return;
            if (!_services.Preferences.Update(p => p.SubtitleVerticalMarginPercent = clamped)) return;
            _subtitleVerticalMarginPercent = clamped;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public bool SecondarySubtitleTopAnchored
    {
        get => _secondarySubtitleTopAnchored;
        set
        {
            if (_secondarySubtitleTopAnchored == value) return;
            if (!_services.Preferences.Update(p => p.SecondarySubtitleTopAnchored = value)) return;
            _secondarySubtitleTopAnchored = value;
            OnPropertyChanged();
            _services.NotifyPreferencesChanged();
        }
    }

    public bool ScreenshotIncludeSubtitles
    {
        get => _screenshotIncludeSubtitles;
        set
        {
            if (_screenshotIncludeSubtitles == value) return;
            if (!_services.Preferences.Update(p => p.ScreenshotIncludeSubtitles = value)) return;
            _screenshotIncludeSubtitles = value;
            OnPropertyChanged();
        }
    }

    public void ApplySubtitleSizePreset(double pointSize) => SubtitleFontSize = pointSize;

    public void ResetSubtitleStyle()
    {
        if (!_services.Preferences.Update(p =>
            {
                p.SubtitleFontFamily = Spina.Generated.SpinaDefaults.SubtitleFontFamily;
                p.SubtitleFontSize = Spina.Generated.SpinaDefaults.SubtitleFontSize;
                p.SubtitleFontWeight = Spina.Generated.SpinaDefaults.SubtitleFontWeight;
                p.SubtitleTextColor = Spina.Generated.SpinaDefaults.SubtitleTextColor;
                p.SubtitleBackdropStyle = Spina.Generated.SpinaDefaults.SubtitleBackdropStyle;
                p.SubtitleVerticalPosition = Spina.Generated.SpinaDefaults.SubtitleVerticalPosition;
                p.SubtitleVerticalMarginPercent = Spina.Generated.SpinaDefaults.SubtitleVerticalMarginPercent;
                p.SecondarySubtitleTopAnchored = Spina.Generated.SpinaDefaults.SecondarySubtitleTopAnchored;
            }))
        {
            ReportError("Failed to reset subtitle style.");
            return;
        }
        _subtitleFontFamily = Spina.Generated.SpinaDefaults.SubtitleFontFamily;
        _subtitleFontSize = Spina.Generated.SpinaDefaults.SubtitleFontSize;
        _subtitleFontWeight = Spina.Generated.SpinaDefaults.SubtitleFontWeight;
        _subtitleTextColor = Spina.Generated.SpinaDefaults.SubtitleTextColor;
        _subtitleBackdropStyle = Spina.Generated.SpinaDefaults.SubtitleBackdropStyle;
        _subtitleVerticalPosition = Spina.Generated.SpinaDefaults.SubtitleVerticalPosition;
        _subtitleVerticalMarginPercent = Spina.Generated.SpinaDefaults.SubtitleVerticalMarginPercent;
        _secondarySubtitleTopAnchored = Spina.Generated.SpinaDefaults.SecondarySubtitleTopAnchored;
        OnPropertyChanged(nameof(SubtitleFontFamily));
        OnPropertyChanged(nameof(SubtitleFontSize));
        OnPropertyChanged(nameof(SubtitleFontWeight));
        OnPropertyChanged(nameof(SubtitleTextColor));
        OnPropertyChanged(nameof(SubtitleBackdropStyle));
        OnPropertyChanged(nameof(SubtitleVerticalPosition));
        OnPropertyChanged(nameof(SubtitleVerticalMarginPercent));
        OnPropertyChanged(nameof(SecondarySubtitleTopAnchored));
        _services.NotifyPreferencesChanged();
    }
}

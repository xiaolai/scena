using System.Globalization;
using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Navigation;
using Scena.Windows.Models;
using Scena.Windows.Services;
using Scena.Windows.ViewModels;
using Windows.Storage.Pickers;
using Windows.System;
using WinRT.Interop;

namespace Scena.Windows.Views;

public sealed partial class CinemaStagePage
{
    private void Player_FrameAvailable(object? sender, EventArgs e)
    {
        if (!_isActive || App.Services.CinemaPlayer.IsGpuRenderActive || WindowHelper.MainWindow?.IsMiniPlayerOpen == true || Interlocked.Exchange(ref _frameDispatchPending, 1) == 1)
        {
            return;
        }

        _dispatcher.TryEnqueue(() =>
        {
            try
            {
                if (!_isActive)
                {
                    return;
                }
                if (App.Services.CinemaPlayer.TryCopyLatestFrame(ref _uiFrameBuffer, out int w, out int h, out _))
                {
                    if (_videoBitmap is null || _videoBitmap.PixelWidth != w || _videoBitmap.PixelHeight != h)
                    {
                        _videoBitmap = new WriteableBitmap(w, h);
                        VideoImage.Source = _videoBitmap;
                    }
                    using var stream = _videoBitmap.PixelBuffer.AsStream();
                    stream.Seek(0, SeekOrigin.Begin);
                    stream.Write(_uiFrameBuffer, 0, _uiFrameBuffer.Length);
                    _videoBitmap.Invalidate();
                    ViewModel.MarkFirstVideoFrameRendered();
                }
            }
            catch
            {
                // Ignore transient WriteableBitmap resize race.
            }
            finally
            {
                Interlocked.Exchange(ref _frameDispatchPending, 0);
            }
        });
    }

    private void Player_RenderTelemetryChanged(object? sender, EventArgs e)
    {
        if (!_isActive || App.Services.CinemaPlayer.RenderedFrameCount <= _framesAtAttach)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            if (_isActive)
            {
                ViewModel.MarkFirstVideoFrameRendered();
            }
        });
    }

    private void SyncStartupPosterImage()
    {
        string? uri = ViewModel.StartupPosterUri;
        if (string.Equals(_boundPosterUri, uri, StringComparison.Ordinal))
        {
            return;
        }
        _boundPosterUri = uri;
        if (string.IsNullOrWhiteSpace(uri))
        {
            StartupPosterImage.Source = null;
            return;
        }
        try
        {
            StartupPosterImage.Source = new BitmapImage(new Uri(uri, UriKind.RelativeOrAbsolute));
        }
        catch
        {
            StartupPosterImage.Source = null;
        }
    }

    private void Player_StateChanged(object? sender, MpvStateSnapshot snapshot)
    {
        if (!_isActive)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            if (!_isActive)
            {
                return;
            }
            _suppressSeekChange = true;
            ViewModel.ApplyPlayerState(snapshot);
            _suppressSeekChange = false;
            UpdateBufferingDebounce(snapshot.IsBuffering);
        });
    }

    private void UpdateBufferingDebounce(bool isBuffering)
    {
        if (!isBuffering)
        {
            _bufferingDelayTimer?.Stop();
            ViewModel.SetShowBufferingIndicator(false);
            return;
        }
        if (ViewModel.ShowBufferingIndicator || (_bufferingDelayTimer?.IsRunning == true))
        {
            return;
        }
        if (_bufferingDelayTimer is null)
        {
            _bufferingDelayTimer = _dispatcher.CreateTimer();
            _bufferingDelayTimer.Interval = TimeSpan.FromMilliseconds(StreamStartupPolicy.SpinnerDelayMilliseconds);
            _bufferingDelayTimer.IsRepeating = false;
            _bufferingDelayTimer.Tick += (_, _) =>
            {
                if (_isActive && ViewModel.IsBuffering)
                {
                    ViewModel.SetShowBufferingIndicator(true);
                }
            };
        }
        _bufferingDelayTimer.Start();
    }

    private void Player_TracksChanged(object? sender, EventArgs e)
    {
        if (!_isActive)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            if (!_isActive)
            {
                return;
            }
            ViewModel.RefreshTracks();
            var selectedAudio = ViewModel.AudioTracks.FirstOrDefault(t => t.IsSelected);
            if (selectedAudio is not null)
            {
                AudioTrackComboBox.SelectedItem = selectedAudio;
            }
        });
    }

    private void Player_FileLoaded(object? sender, string source)
    {
        if (!_isActive)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            if (_isActive)
            {
                ViewModel.OnFileLoaded(source);
                RenderScrubberOverlay();
                if (ViewModel.IsInspectorVisible) InspectorView.RefreshAll();
            }
        });
    }

    private void ViewModel_PropertyChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs e)
    {
        if (!_isActive)
        {
            return;
        }
        if (e.PropertyName == nameof(CinemaStageViewModel.StartupPosterUri))
        {
            SyncStartupPosterImage();
        }
        else if (e.PropertyName == nameof(CinemaStageViewModel.HasRenderedFirstFrame) && !ViewModel.HasRenderedFirstFrame)
        {
            _framesAtAttach = App.Services.CinemaPlayer.RenderedFrameCount;
            SyncStartupPosterImage();
        }
    }

    private void Player_EndOfFileReached(object? sender, string source)
    {
        if (!_isActive)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            if (_isActive)
            {
                UpdateBufferingDebounce(false);
                ViewModel.OnEndOfFile(source);
            }
        });
    }

    private void Player_PlaybackError(object? sender, string message)
    {
        if (!_isActive)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            UpdateBufferingDebounce(false);
            ViewModel.ShowStatus(message, "Error");
        });
    }

    private void Player_AudioDevicesChanged(object? sender, AudioDeviceChangeEvent ev)
    {
        if (!_isActive)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            if (!_isActive) return;
            if (ViewModel.IsInspectorVisible) InspectorView.RefreshAll();
            ShowOsd(AudioDeviceMonitorService.FormatOsdMessage(ev));
        });
    }

    private void OnAppPreferencesChanged(object? sender, EventArgs e)
    {
        if (!_isActive)
        {
            return;
        }
        _dispatcher.TryEnqueue(() =>
        {
            if (!_isActive)
            {
                return;
            }
            ViewModel.NotifySubtitleStyleChanged();
            ApplySubtitleStyle();
        });
    }
}

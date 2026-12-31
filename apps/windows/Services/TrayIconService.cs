using System.Runtime.InteropServices;
using Microsoft.UI.Dispatching;
using Scena.Windows.Models;

namespace Scena.Windows.Services;

/// <summary>
/// Rich localized Win32 system tray icon (<c>Shell_NotifyIconW</c>) with:
/// Now Playing header, Prev / Play-Pause / Next / Mute, Quick-Switch top channels,
/// Recents submenu, Settings, Show Scena, and Quit.
/// </summary>
public sealed class TrayIconService : IDisposable
{
    private const uint WmNull = 0x0000;
    private const uint WmAppTrayCallback = 0x8000 + 0x41;
    private const uint WmCommand = 0x0111;
    private const uint WmSettingChange = 0x001A;
    private const uint WmPowerBroadcast = 0x0218;
    private const uint WmWtsSessionChange = 0x02B1;
    private const uint WmLButtonUp = 0x0202;
    private const uint WmLButtonDblClk = 0x0203;
    private const uint WmRButtonUp = 0x0205;
    private const uint WmContextMenu = 0x007B;
    private const int WtsNotifyForThisSession = 0;
    private const int WtsSessionLock = 0x7;
    private const int WtsSessionUnlock = 0x8;
    private const int PbtApmSuspend = 0x4;
    private const int PbtApmResumeSuspend = 0x7;
    private const int PbtApmResumeAutomatic = 0x12;
    private const int PbtPowerSettingChange = 0x8013;
    private const uint SpiGetClientAreaAnimation = 0x1042;
    private const int AnimIconSize = 32;

    private const uint NimAdd = 0x00000000;
    private const uint NimModify = 0x00000001;
    private const uint NimDelete = 0x00000002;
    private const uint NifMessage = 0x00000001;
    private const uint NifIcon = 0x00000002;
    private const uint NifTip = 0x00000004;

    private const uint ImageIcon = 1;
    private const uint LrLoadFromFile = 0x0010;
    private const uint LrDefaultSize = 0x0040;

    private const uint MfString = 0x0000;
    private const uint MfPopup = 0x0010;
    private const uint MfSeparator = 0x0800;
    private const uint MfGrayed = 0x0001;
    private const uint MfDisabled = 0x0002;
    private const uint TpmRightButton = 0x0002;
    private const uint TpmReturnCmd = 0x0100;

    private const uint CmdPlayPause = 1001;
    private const uint CmdShowWindow = 1002;
    private const uint CmdQuit = 1003;
    private const uint CmdPrev = 1004;
    private const uint CmdNext = 1005;
    private const uint CmdMute = 1006;
    private const uint CmdSettings = 1007;
    private const uint CmdOpenFile = 1008;
    private const uint CmdChannelBase = 2000;
    private const uint CmdRecentBase = 3000;

    private const int GwlpWndProc = -4;

    private readonly IntPtr _ownerHwnd;
    private readonly PlaybackCoordinator _coordinator;
    private readonly DispatcherQueue _dispatcher;
    private readonly Action _onShowWindow;
    private readonly Action _onQuit;
    private readonly Action? _onOpenFile;
    private readonly Action? _onSettings;
    private readonly Action? _onToggleMute;
    private readonly Func<IReadOnlyList<(string PluginId, string Name)>>? _getQuickChannels;
    private readonly Action<string>? _onOpenChannel;
    private readonly Func<IReadOnlyList<(string Id, string Title)>>? _getRecents;
    private readonly Action<string>? _onOpenRecent;
    private readonly WndProcDelegate _wndProc;
    private readonly uint _taskbarCreatedMessage;

    private readonly List<string> _menuChannelIds = [];
    private readonly List<string> _menuRecentIds = [];

    private IntPtr _prevWndProc;
    private IntPtr _hIcon;
    private bool _isDarkTheme;
    private bool _animationEnabled;
    private string _animationStyle = "build_echo";
    private bool _isFullscreenSuspended;
    private bool _isSessionLocked;
    private bool _isSystemSuspended;
    private bool _reducedMotion;
    private bool _isBatterySaver;
    private bool _wtsRegistered;
    private bool _isPlaying;
    private string? _loadedSpriteFileName;
    private List<byte[]>? _maskFrames;
    private List<IntPtr> _trayAnimIcons = [];
    private DispatcherQueueTimer? _animTimer;
    private int _animFrame;
    private bool _isAnimating;
    private bool _staticIconsApplied = true;
    private bool _added;
    private bool _visible = true;
    private bool _stateSubscribed;
    private bool _disposed;
    private string _lastTip = "Scena";
    private string? _activeIconPath;

    public bool IsRegistered => _added;

    public static string NormalizeAnimationStyle(string? style, bool fallbackEnabled = true) => style?.Trim().ToLowerInvariant() switch
    {
        "build_echo" => "build_echo",
        "depth_shimmer" => "depth_shimmer",
        "off" => "off",
        _ => fallbackEnabled ? "build_echo" : "off",
    };

    private static string ResolveSpriteFileName(string style) =>
        string.Equals(style, "depth_shimmer", StringComparison.Ordinal)
            ? "ScenaTrayShimmerFrames.png"
            : "ScenaReelFrames.png";

    public TrayIconService(
        IntPtr ownerHwnd,
        PlaybackCoordinator coordinator,
        DispatcherQueue dispatcher,
        bool isDarkTheme,
        Action onShowWindow,
        Action onQuit,
        bool animationEnabled = true,
        Action? onSettings = null,
        Action? onToggleMute = null,
        Func<IReadOnlyList<(string PluginId, string Name)>>? getQuickChannels = null,
        Action<string>? onOpenChannel = null,
        Func<IReadOnlyList<(string Id, string Title)>>? getRecents = null,
        Action<string>? onOpenRecent = null,
        string? animationStyle = null,
        Action? onOpenFile = null,
        bool initiallyVisible = true)
    {
        _ownerHwnd = ownerHwnd;
        _coordinator = coordinator;
        _dispatcher = dispatcher;
        _isDarkTheme = isDarkTheme;
        _animationStyle = NormalizeAnimationStyle(animationStyle, animationEnabled);
        _animationEnabled = _animationStyle != "off";
        _onShowWindow = onShowWindow;
        _onQuit = onQuit;
        _onOpenFile = onOpenFile;
        _onSettings = onSettings;
        _onToggleMute = onToggleMute;
        _getQuickChannels = getQuickChannels;
        _onOpenChannel = onOpenChannel;
        _getRecents = getRecents;
        _onOpenRecent = onOpenRecent;
        _wndProc = WindowProc;
        _taskbarCreatedMessage = RegisterWindowMessageW("TaskbarCreated");

        try
        {
            string? iconPath = ResolveTrayIconPath(isDarkTheme);
            if (!string.IsNullOrEmpty(iconPath))
            {
                _hIcon = LoadImageW(IntPtr.Zero, iconPath, ImageIcon, 0, 0, LrLoadFromFile | LrDefaultSize);
                _activeIconPath = iconPath;
            }

            _prevWndProc = SetWindowLongPtrW(_ownerHwnd, GwlpWndProc, Marshal.GetFunctionPointerForDelegate(_wndProc));
            RefreshEnvironmentSuspensionFlags();
            if (OperatingSystem.IsWindows())
            {
                try
                {
                    _wtsRegistered = WTSRegisterSessionNotification(_ownerHwnd, WtsNotifyForThisSession);
                }
                catch
                {
                    _wtsRegistered = false;
                }
            }
            _visible = initiallyVisible;
            if (_visible)
            {
                AddNotifyIcon();
            }
        }
        catch (Exception ex)
        {
            System.Diagnostics.Debug.WriteLine($"Tray icon registration skipped: {ex.Message}");
            _added = false;
        }
    }

    private void AddNotifyIcon()
    {
        IntPtr icon = _isAnimating && _animFrame >= 0 && _animFrame < _trayAnimIcons.Count
            ? _trayAnimIcons[_animFrame]
            : _hIcon;
        var nid = new NotifyIconDataW
        {
            cbSize = (uint)Marshal.SizeOf<NotifyIconDataW>(),
            hWnd = _ownerHwnd,
            uID = 1,
            uFlags = NifMessage | NifTip | (icon != IntPtr.Zero ? NifIcon : 0u),
            uCallbackMessage = WmAppTrayCallback,
            hIcon = icon,
            szTip = _lastTip.Length > 120 ? _lastTip[..120] : _lastTip,
        };
        _added = Shell_NotifyIconW(NimAdd, ref nid);
        if (_added && !_stateSubscribed)
        {
            _coordinator.StateChanged += OnPlaybackStateChanged;
            _stateSubscribed = true;
        }
    }

    private static string? ResolveTrayIconPath(bool isDarkTheme)
    {
        string iconsDir = Path.Combine(AppContext.BaseDirectory, "Assets", "Icons");
        string preferred = isDarkTheme ? "tray-dark.ico" : "tray-light.ico";
        string[] candidates =
        [
            Path.Combine(iconsDir, preferred),
            Path.Combine(iconsDir, "tray.ico"),
            Path.Combine(iconsDir, "app.ico"),
        ];
        return candidates.FirstOrDefault(File.Exists);
    }

    public void UpdateThemeIcon(bool isDarkTheme)
    {
        if (!_added || _disposed) return;
        _dispatcher.TryEnqueue(() =>
        {
            if (!_added || _disposed) return;
            bool themeChanged = _isDarkTheme != isDarkTheme;
            _isDarkTheme = isDarkTheme;
            string? nextPath = ResolveTrayIconPath(isDarkTheme);
            if (!string.IsNullOrEmpty(nextPath) && !string.Equals(nextPath, _activeIconPath, StringComparison.OrdinalIgnoreCase))
            {
                IntPtr nextIcon = LoadImageW(IntPtr.Zero, nextPath, ImageIcon, 0, 0, LrLoadFromFile | LrDefaultSize);
                if (nextIcon != IntPtr.Zero)
                {
                    if (_animTimer?.IsRunning != true)
                    {
                        SetTrayIconHandle(nextIcon);
                    }
                    if (_hIcon != IntPtr.Zero) DestroyIcon(_hIcon);
                    _hIcon = nextIcon;
                    _activeIconPath = nextPath;
                }
            }
            if (themeChanged)
            {
                DestroyIconList(_trayAnimIcons);
                if (_animTimer?.IsRunning == true && EnsureAnimIconsLoaded())
                {
                    ApplyAnimFrame(_animFrame % _trayAnimIcons.Count);
                }
            }
        });
    }

    public void SetVisible(bool visible)
    {
        if (_disposed) return;
        _dispatcher.TryEnqueue(() =>
        {
            if (_disposed) return;
            _visible = visible;
            if (visible && !_added)
            {
                AddNotifyIcon();
                ReconcileAnimation();
            }
            else if (!visible && _added)
            {
                StopAnimationAndRestoreStatic();
                var nid = new NotifyIconDataW { cbSize = (uint)Marshal.SizeOf<NotifyIconDataW>(), hWnd = _ownerHwnd, uID = 1 };
                _ = Shell_NotifyIconW(NimDelete, ref nid);
                _added = false;
            }
        });
    }

    public void SetAnimationEnabled(bool enabled)
    {
        if (_disposed) return;
        string nextStyle = enabled
            ? (_animationStyle == "off" ? "build_echo" : _animationStyle)
            : "off";
        SetAnimationStyle(nextStyle);
    }

    public void SetAnimationStyle(string style)
    {
        if (_disposed) return;
        string normalized = NormalizeAnimationStyle(style, fallbackEnabled: true);
        _dispatcher.TryEnqueue(() =>
        {
            if (_disposed) return;
            bool styleChanged = !string.Equals(_animationStyle, normalized, StringComparison.Ordinal);
            _animationStyle = normalized;
            _animationEnabled = normalized != "off";
            if (styleChanged && normalized != "off")
            {
                string nextSprite = ResolveSpriteFileName(normalized);
                if (!string.Equals(_loadedSpriteFileName, nextSprite, StringComparison.Ordinal))
                {
                    _loadedSpriteFileName = null;
                    _maskFrames = null;
                    DestroyIconList(_trayAnimIcons);
                }
            }
            ReconcileAnimation();
            if (styleChanged && _isAnimating && _trayAnimIcons.Count > 0)
            {
                ApplyAnimFrame(_animFrame % _trayAnimIcons.Count);
            }
        });
    }

    public void SetFullscreenSuspended(bool suspended)
    {
        if (_disposed) return;
        _dispatcher.TryEnqueue(() =>
        {
            if (_disposed || _isFullscreenSuspended == suspended) return;
            _isFullscreenSuspended = suspended;
            ReconcileAnimation();
        });
    }

    private void OnPlaybackStateChanged(object? sender, PlaybackSnapshot snapshot)
    {
        if (!_added || _disposed) return;
        _dispatcher.TryEnqueue(() =>
        {
            if (!_added || _disposed) return;
            _isPlaying = snapshot.IsPlaying;
            ReconcileAnimation();
            string statusPrefix = snapshot.IsPlaying
                ? LocalizedStrings.Get("osd_play", "Playing")
                : LocalizedStrings.Get("osd_pause", "Paused");
            string tip = snapshot.SourceKind == PlaybackSourceKind.None
                ? LocalizedStrings.Get("app_name", "Scena")
                : $"{statusPrefix}: {snapshot.Title}";
            if (tip.Length > 120) tip = tip[..120];
            if (string.Equals(tip, _lastTip, StringComparison.Ordinal)) return;
            _lastTip = tip;
            var nid = new NotifyIconDataW
            {
                cbSize = (uint)Marshal.SizeOf<NotifyIconDataW>(),
                hWnd = _ownerHwnd,
                uID = 1,
                uFlags = NifTip,
                szTip = tip,
            };
            _ = Shell_NotifyIconW(NimModify, ref nid);
        });
    }

    private TrayAnimationSuspensionState CurrentSuspensionState => new(
        IsPlaying: _isPlaying,
        UserEnabled: _animationEnabled,
        IsFullscreen: _isFullscreenSuspended,
        IsSessionLocked: _isSessionLocked,
        IsSystemSuspended: _isSystemSuspended,
        ReducedMotion: _reducedMotion,
        IsBatterySaver: _isBatterySaver);

    private void RefreshEnvironmentSuspensionFlags()
    {
        if (!OperatingSystem.IsWindows()) return;
        try
        {
            bool clientAnimEnabled = true;
            if (SystemParametersInfoW(SpiGetClientAreaAnimation, 0, ref clientAnimEnabled, 0))
            {
                _reducedMotion = !clientAnimEnabled;
            }
        }
        catch
        {
            _reducedMotion = false;
        }
        try
        {
            if (GetSystemPowerStatus(out var status))
            {
                _isBatterySaver = status.SystemStatusFlag == 1;
            }
        }
        catch
        {
            _isBatterySaver = false;
        }
    }

    private void ReconcileAnimation()
    {
        if (!_added || _disposed) return;
        if (CurrentSuspensionState.ShouldAnimate)
        {
            if (!EnsureAnimIconsLoaded())
            {
                StopAnimationAndRestoreStatic();
                return;
            }
            if (_animTimer is null)
            {
                _animTimer = _dispatcher.CreateTimer();
                _animTimer.Interval = TimeSpan.FromMilliseconds(80);
                _animTimer.IsRepeating = true;
                _animTimer.Tick += (_, _) =>
                {
                    if (_disposed || !_added || !CurrentSuspensionState.ShouldAnimate || _trayAnimIcons.Count == 0)
                    {
                        StopAnimationAndRestoreStatic();
                        return;
                    }
                    _animFrame = (_animFrame + 1) % _trayAnimIcons.Count;
                    ApplyAnimFrame(_animFrame);
                };
            }
            if (!_animTimer.IsRunning)
            {
                _animFrame = 0;
                _isAnimating = true;
                _staticIconsApplied = false;
                ApplyAnimFrame(0);
                _animTimer.Start();
            }
        }
        else
        {
            StopAnimationAndRestoreStatic();
        }
    }

    private void StopAnimationAndRestoreStatic()
    {
        if (!_isAnimating && _staticIconsApplied && _animTimer?.IsRunning != true)
        {
            return;
        }
        _animTimer?.Stop();
        _isAnimating = false;
        _animFrame = 0;
        if (_hIcon != IntPtr.Zero)
        {
            SetTrayIconHandle(_hIcon);
        }
        // Strictly tray-only: keep taskbar icon pinned on static app.ico.
        _staticIconsApplied = true;
    }

    private void ApplyAnimFrame(int index)
    {
        // Strictly tray-only: animate Shell_NotifyIconW only; never mutate WM_SETICON.
        if (index >= 0 && index < _trayAnimIcons.Count && _trayAnimIcons[index] != IntPtr.Zero)
        {
            SetTrayIconHandle(_trayAnimIcons[index]);
        }
    }

    private void SetTrayIconHandle(IntPtr icon)
    {
        var nid = new NotifyIconDataW
        {
            cbSize = (uint)Marshal.SizeOf<NotifyIconDataW>(),
            hWnd = _ownerHwnd,
            uID = 1,
            uFlags = NifIcon,
            hIcon = icon,
        };
        _ = Shell_NotifyIconW(NimModify, ref nid);
    }

    private bool EnsureAnimIconsLoaded()
    {
        string spriteFileName = ResolveSpriteFileName(_animationStyle);
        if (!string.Equals(_loadedSpriteFileName, spriteFileName, StringComparison.Ordinal))
        {
            _loadedSpriteFileName = spriteFileName;
            _maskFrames = null;
            DestroyIconList(_trayAnimIcons);
            try
            {
                string spritePath = Path.Combine(AppContext.BaseDirectory, "Assets", "Icons", spriteFileName);
                if (File.Exists(spritePath))
                {
                    _maskFrames = ReelFrameDecoder.DecodeMaskFrames(File.ReadAllBytes(spritePath), AnimIconSize);
                }
            }
            catch
            {
                _maskFrames = null;
            }
        }
        if (_maskFrames is not { Count: ReelFrameDecoder.FrameCount })
        {
            return false;
        }
        if (_trayAnimIcons.Count != ReelFrameDecoder.FrameCount)
        {
            DestroyIconList(_trayAnimIcons);
            foreach (var mask in _maskFrames)
            {
                _trayAnimIcons.Add(CreateIconFromBgra(ReelFrameDecoder.RenderTrayBgra(mask, AnimIconSize, _isDarkTheme), AnimIconSize));
            }
        }
        return _trayAnimIcons.Count == ReelFrameDecoder.FrameCount;
    }

    private static IntPtr CreateIconFromBgra(byte[] bgra, int size)
    {
        var bmi = new BitmapInfoHeader
        {
            biSize = (uint)Marshal.SizeOf<BitmapInfoHeader>(),
            biWidth = size,
            biHeight = -size, // top-down DIB
            biPlanes = 1,
            biBitCount = 32,
            biCompression = 0, // BI_RGB
        };
        IntPtr colorBmp = IntPtr.Zero;
        IntPtr maskBmp = IntPtr.Zero;
        try
        {
            colorBmp = CreateDIBSection(IntPtr.Zero, ref bmi, 0, out IntPtr bits, IntPtr.Zero, 0);
            if (colorBmp == IntPtr.Zero || bits == IntPtr.Zero) return IntPtr.Zero;
            Marshal.Copy(bgra, 0, bits, bgra.Length);

            int maskBytesPerRow = ((size + 31) / 32) * 4;
            byte[] andMask = new byte[maskBytesPerRow * size];
            maskBmp = CreateBitmap(size, size, 1, 1, andMask);
            if (maskBmp == IntPtr.Zero) return IntPtr.Zero;

            var iconInfo = new IconInfo
            {
                fIcon = true,
                xHotspot = 0,
                yHotspot = 0,
                hbmMask = maskBmp,
                hbmColor = colorBmp,
            };
            return CreateIconIndirect(ref iconInfo);
        }
        finally
        {
            if (colorBmp != IntPtr.Zero) _ = DeleteObject(colorBmp);
            if (maskBmp != IntPtr.Zero) _ = DeleteObject(maskBmp);
        }
    }

    private static void DestroyIconList(List<IntPtr> list)
    {
        foreach (IntPtr h in list)
        {
            if (h != IntPtr.Zero) _ = DestroyIcon(h);
        }
        list.Clear();
    }

    private IntPtr WindowProc(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam)
    {
        if (_taskbarCreatedMessage != 0 && msg == _taskbarCreatedMessage && !_disposed)
        {
            if (_visible) AddNotifyIcon();
            return IntPtr.Zero;
        }
        if (msg == WmAppTrayCallback && !_disposed)
        {
            uint mouseMsg = (uint)(lParam.ToInt64() & 0xFFFF);
            if (mouseMsg is WmRButtonUp or WmContextMenu)
            {
                ShowContextMenu();
                return IntPtr.Zero;
            }
            if (mouseMsg is WmLButtonUp or WmLButtonDblClk)
            {
                _onShowWindow();
                return IntPtr.Zero;
            }
        }
        else if (msg == WmCommand && !_disposed)
        {
            uint cmd = (uint)(wParam.ToInt64() & 0xFFFF);
            if (HandleCommand(cmd)) return IntPtr.Zero;
        }
        else if (msg == WmWtsSessionChange && !_disposed)
        {
            int evt = (int)wParam.ToInt64();
            if (evt == WtsSessionLock)
            {
                _isSessionLocked = true;
                ReconcileAnimation();
            }
            else if (evt == WtsSessionUnlock)
            {
                _isSessionLocked = false;
                ReconcileAnimation();
            }
        }
        else if (msg == WmPowerBroadcast && !_disposed)
        {
            int evt = (int)wParam.ToInt64();
            if (evt == PbtApmSuspend)
            {
                _isSystemSuspended = true;
                ReconcileAnimation();
            }
            else if (evt is PbtApmResumeSuspend or PbtApmResumeAutomatic)
            {
                _isSystemSuspended = false;
                RefreshEnvironmentSuspensionFlags();
                ReconcileAnimation();
            }
            else if (evt == PbtPowerSettingChange)
            {
                RefreshEnvironmentSuspensionFlags();
                ReconcileAnimation();
            }
        }
        else if (msg == WmSettingChange && !_disposed)
        {
            RefreshEnvironmentSuspensionFlags();
            ReconcileAnimation();
        }
        return CallWindowProcW(_prevWndProc, hwnd, msg, wParam, lParam);
    }

    private void ShowContextMenu()
    {
        IntPtr menu = CreatePopupMenu();
        if (menu == IntPtr.Zero) return;
        IntPtr channelsSub = IntPtr.Zero;
        IntPtr recentsSub = IntPtr.Zero;
        _menuChannelIds.Clear();
        _menuRecentIds.Clear();

        try
        {
            var snap = _coordinator.Snapshot;
            bool hasSource = snap.SourceKind != PlaybackSourceKind.None;

            // Now Playing status line
            string nowLabel = hasSource
                ? $"{(snap.IsPlaying ? "▶" : "❚❚")}  {(snap.Title.Length > 36 ? snap.Title[..36] + "…" : snap.Title)}"
                : LocalizedStrings.Get("tray_nothingPlaying", "Nothing Playing");
            AppendMenuW(menu, MfString | MfGrayed | MfDisabled, 0, nowLabel);
            AppendMenuW(menu, MfSeparator, 0, null);

            uint transportFlags = MfString | (hasSource ? 0u : (MfGrayed | MfDisabled));
            AppendMenuW(menu, transportFlags, CmdPrev, LocalizedStrings.Get("tray_previousTrack", "Previous"));
            AppendMenuW(menu, transportFlags, CmdPlayPause, snap.IsPlaying ? LocalizedStrings.Get("osd_pause", "Pause") : LocalizedStrings.Get("osd_play", "Play"));
            AppendMenuW(menu, transportFlags, CmdNext, LocalizedStrings.Get("tray_nextTrack", "Next"));
            AppendMenuW(menu, transportFlags, CmdMute, LocalizedStrings.Get("nav_muteSource", "Toggle Mute"));
            AppendMenuW(menu, MfSeparator, 0, null);

            // Quick-Switch Top Channels submenu
            var quickChannels = _getQuickChannels?.Invoke() ?? [];
            if (quickChannels.Count > 0)
            {
                channelsSub = CreatePopupMenu();
                for (int i = 0; i < Math.Min(6, quickChannels.Count); i++)
                {
                    _menuChannelIds.Add(quickChannels[i].PluginId);
                    AppendMenuW(channelsSub, MfString, (nuint)(CmdChannelBase + i), quickChannels[i].Name);
                }
                AppendMenuW(menu, MfPopup, (nuint)channelsSub, LocalizedStrings.Get("tray_quickSwitch", "Quick-Switch Channels"));
            }

            // Recents submenu
            var recents = _getRecents?.Invoke() ?? [];
            if (recents.Count > 0)
            {
                recentsSub = CreatePopupMenu();
                for (int i = 0; i < Math.Min(5, recents.Count); i++)
                {
                    _menuRecentIds.Add(recents[i].Id);
                    string rTitle = recents[i].Title.Length > 40 ? recents[i].Title[..40] + "…" : recents[i].Title;
                    AppendMenuW(recentsSub, MfString, (nuint)(CmdRecentBase + i), rTitle);
                }
                AppendMenuW(menu, MfPopup, (nuint)recentsSub, LocalizedStrings.Get("tray_recentlyWatched", "Recents"));
            }

            AppendMenuW(menu, MfSeparator, 0, null);
            AppendMenuW(menu, MfString, CmdOpenFile, LocalizedStrings.Get("tray_openFile", "Open File…"));
            AppendMenuW(menu, MfString, CmdSettings, LocalizedStrings.SettingsTitle);
            AppendMenuW(menu, MfString, CmdShowWindow, LocalizedStrings.Get("tray_showWindow", "Show Scena"));
            AppendMenuW(menu, MfSeparator, 0, null);
            AppendMenuW(menu, MfString, CmdQuit, LocalizedStrings.Get("tray_quitShort", "Quit"));

            GetCursorPos(out var pt);
            SetForegroundWindow(_ownerHwnd);
            uint selected = TrackPopupMenu(menu, TpmRightButton | TpmReturnCmd, pt.X, pt.Y, 0, _ownerHwnd, IntPtr.Zero);
            _ = PostMessageW(_ownerHwnd, WmNull, IntPtr.Zero, IntPtr.Zero);
            if (selected != 0) HandleCommand(selected);
        }
        finally
        {
            DestroyMenu(menu);
        }
    }

    private bool HandleCommand(uint cmd)
    {
        if (cmd >= CmdChannelBase && cmd < CmdChannelBase + 100)
        {
            int idx = (int)(cmd - CmdChannelBase);
            if (idx < _menuChannelIds.Count) _onOpenChannel?.Invoke(_menuChannelIds[idx]);
            return true;
        }
        if (cmd >= CmdRecentBase && cmd < CmdRecentBase + 100)
        {
            int idx = (int)(cmd - CmdRecentBase);
            if (idx < _menuRecentIds.Count) _onOpenRecent?.Invoke(_menuRecentIds[idx]);
            return true;
        }
        switch (cmd)
        {
            case CmdPlayPause: _coordinator.TogglePlayPause(); return true;
            case CmdPrev: _coordinator.Previous(); return true;
            case CmdNext: _coordinator.Next(); return true;
            case CmdMute: _onToggleMute?.Invoke(); return true;
            case CmdOpenFile: _onOpenFile?.Invoke(); return true;
            case CmdSettings: _onSettings?.Invoke(); return true;
            case CmdShowWindow: _onShowWindow(); return true;
            case CmdQuit: _onQuit(); return true;
            default: return false;
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _animTimer?.Stop();
        _animTimer = null;
        if (_stateSubscribed)
        {
            _coordinator.StateChanged -= OnPlaybackStateChanged;
            _stateSubscribed = false;
        }
        if (_added)
        {
            var nid = new NotifyIconDataW { cbSize = (uint)Marshal.SizeOf<NotifyIconDataW>(), hWnd = _ownerHwnd, uID = 1 };
            _ = Shell_NotifyIconW(NimDelete, ref nid);
            _added = false;
        }
        if (_wtsRegistered && OperatingSystem.IsWindows())
        {
            try { _ = WTSUnRegisterSessionNotification(_ownerHwnd); } catch { }
            _wtsRegistered = false;
        }
        if (_prevWndProc != IntPtr.Zero)
        {
            SetWindowLongPtrW(_ownerHwnd, GwlpWndProc, _prevWndProc);
            _prevWndProc = IntPtr.Zero;
        }
        DestroyIconList(_trayAnimIcons);
        if (_hIcon != IntPtr.Zero)
        {
            DestroyIcon(_hIcon);
            _hIcon = IntPtr.Zero;
        }
    }

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate IntPtr WndProcDelegate(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    private struct PointStruct { public int X; public int Y; }

    [StructLayout(LayoutKind.Sequential)]
    private struct BitmapInfoHeader
    {
        public uint biSize;
        public int biWidth;
        public int biHeight;
        public ushort biPlanes;
        public ushort biBitCount;
        public uint biCompression;
        public uint biSizeImage;
        public int biXPelsPerMeter;
        public int biYPelsPerMeter;
        public uint biClrUsed;
        public uint biClrImportant;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct IconInfo
    {
        [MarshalAs(UnmanagedType.Bool)]
        public bool fIcon;
        public uint xHotspot;
        public uint yHotspot;
        public IntPtr hbmMask;
        public IntPtr hbmColor;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct NotifyIconDataW
    {
        public uint cbSize;
        public IntPtr hWnd;
        public uint uID;
        public uint uFlags;
        public uint uCallbackMessage;
        public IntPtr hIcon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string szTip;
        public uint dwState;
        public uint dwStateMask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
        public string szInfo;
        public uint uVersion;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)]
        public string szInfoTitle;
        public uint dwInfoFlags;
        public Guid guidItem;
        public IntPtr hBalloonIcon;
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool Shell_NotifyIconW(uint dwMessage, ref NotifyIconDataW lpData);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern uint RegisterWindowMessageW(string lpString);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr LoadImageW(IntPtr hInst, string lpszName, uint uType, int cxDesired, int cyDesired, uint fuLoad);
    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DestroyIcon(IntPtr hIcon);
    [DllImport("user32.dll")]
    private static extern IntPtr CreatePopupMenu();
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool AppendMenuW(IntPtr hMenu, uint uFlags, nuint uIDNewItem, string? lpNewItem);
    [DllImport("user32.dll")]
    private static extern uint TrackPopupMenu(IntPtr hMenu, uint uFlags, int x, int y, int nReserved, IntPtr hWnd, IntPtr prcRect);
    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DestroyMenu(IntPtr hMenu);
    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetCursorPos(out PointStruct lpPoint);
    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool PostMessageW(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")]
    private static extern IntPtr SetWindowLongPtrW(IntPtr hWnd, int nIndex, IntPtr dwNewLong);
    [DllImport("user32.dll", EntryPoint = "CallWindowProcW")]
    private static extern IntPtr CallWindowProcW(IntPtr lpPrevWndFunc, IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")]
    private static extern IntPtr CreateIconIndirect(ref IconInfo piconinfo);
    [DllImport("gdi32.dll")]
    private static extern IntPtr CreateDIBSection(IntPtr hdc, ref BitmapInfoHeader pbmi, uint usage, out IntPtr ppvBits, IntPtr hSection, uint offset);
    [DllImport("gdi32.dll")]
    private static extern IntPtr CreateBitmap(int nWidth, int nHeight, uint nPlanes, uint nBitCount, byte[] lpBits);
    [StructLayout(LayoutKind.Sequential)]
    private struct SystemPowerStatus
    {
        public byte ACLineStatus;
        public byte BatteryFlag;
        public byte BatteryLifePercent;
        public byte SystemStatusFlag;
        public uint BatteryLifeTime;
        public uint BatteryFullLifeTime;
    }

    [DllImport("wtsapi32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool WTSRegisterSessionNotification(IntPtr hWnd, int dwFlags);
    [DllImport("wtsapi32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool WTSUnRegisterSessionNotification(IntPtr hWnd);
    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SystemParametersInfoW(uint uiAction, uint uiParam, [MarshalAs(UnmanagedType.Bool)] ref bool pvParam, uint fWinIni);
    [DllImport("kernel32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetSystemPowerStatus(out SystemPowerStatus lpSystemPowerStatus);
    [DllImport("gdi32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DeleteObject(IntPtr ho);
}

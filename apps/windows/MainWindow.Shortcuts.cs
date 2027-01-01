using System.Runtime.InteropServices;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Navigation;
using Scena.Windows.Models;
using Scena.Windows.Services;
using Scena.Windows.ViewModels;
using Scena.Windows.Views;
using Windows.Graphics;
using Windows.System;
using WinRT.Interop;

namespace Scena.Windows;

public sealed partial class MainWindow
{
    private void RegisterKeyboardAccelerators()
    {
        var settingsAccel = new KeyboardAccelerator
        {
            Key = (global::Windows.System.VirtualKey)188, // VK_OEM_COMMA (Ctrl+,)
            Modifiers = global::Windows.System.VirtualKeyModifiers.Control,
        };
        settingsAccel.Invoked += SettingsAccelerator_Invoked;
        RootGrid.KeyboardAccelerators.Add(settingsAccel);

        // Secret Mode reveal/hide (Ctrl+Alt+Shift+H)
        var secretAccel = new KeyboardAccelerator
        {
            Key = VirtualKey.H,
            Modifiers = VirtualKeyModifiers.Control | VirtualKeyModifiers.Menu | VirtualKeyModifiers.Shift,
        };
        secretAccel.Invoked += (_, args) =>
        {
            ToggleSecretMode();
            args.Handled = true;
        };
        RootGrid.KeyboardAccelerators.Add(secretAccel);

        // Ctrl+1..9 quick sidebar navigation
        for (int i = 1; i <= 9; i++)
        {
            int idx = i - 1;
            var numAccel = new KeyboardAccelerator
            {
                Key = (VirtualKey)((int)VirtualKey.Number1 + idx),
                Modifiers = VirtualKeyModifiers.Control,
            };
            numAccel.Invoked += (_, args) =>
            {
                if (TryActivateNavIndex(idx)) args.Handled = true;
            };
            RootGrid.KeyboardAccelerators.Add(numAccel);
        }

        // Open Stream URL (Ctrl+U)
        var openStreamAccel = new KeyboardAccelerator
        {
            Key = VirtualKey.U,
            Modifiers = VirtualKeyModifiers.Control,
        };
        openStreamAccel.Invoked += async (_, args) =>
        {
            args.Handled = true;
            await ShowOpenStreamDialogAsync();
        };
        RootGrid.KeyboardAccelerators.Add(openStreamAccel);

        // Detached Mini-Player toggle (Ctrl+Shift+M, matching macOS)
        var miniPlayerAccel = new KeyboardAccelerator
        {
            Key = VirtualKey.M,
            Modifiers = VirtualKeyModifiers.Control | VirtualKeyModifiers.Shift,
        };
        miniPlayerAccel.Invoked += (_, args) =>
        {
            ToggleMiniPlayer();
            args.Handled = true;
        };
        RootGrid.KeyboardAccelerators.Add(miniPlayerAccel);

        // Fit Window to Video (Shift+F)
        var fitWindowAccel = new KeyboardAccelerator
        {
            Key = VirtualKey.F,
            Modifiers = VirtualKeyModifiers.Shift,
        };
        fitWindowAccel.Invoked += (_, args) =>
        {
            if (IsTextInputFocused() || !IsActiveCinemaStage()) return;
            TryFitWindowToVideo(WindowFitSizingPolicy.PreserveArea, force: true, showOsd: true);
            args.Handled = true;
        };
        RootGrid.KeyboardAccelerators.Add(fitWindowAccel);

        // Actual Video Size 100% (Ctrl+Alt+1)
        var actualSizeAccel = new KeyboardAccelerator
        {
            Key = VirtualKey.Number1,
            Modifiers = VirtualKeyModifiers.Control | VirtualKeyModifiers.Menu,
        };
        actualSizeAccel.Invoked += (_, args) =>
        {
            if (IsTextInputFocused() || !IsActiveCinemaStage()) return;
            TryFitWindowToVideo(WindowFitSizingPolicy.Scale1x, force: true, showOsd: true);
            args.Handled = true;
        };
        RootGrid.KeyboardAccelerators.Add(actualSizeAccel);

        // Double Video Size 200% (Ctrl+Alt+2)
        var doubleSizeAccel = new KeyboardAccelerator
        {
            Key = VirtualKey.Number2,
            Modifiers = VirtualKeyModifiers.Control | VirtualKeyModifiers.Menu,
        };
        doubleSizeAccel.Invoked += (_, args) =>
        {
            if (IsTextInputFocused() || !IsActiveCinemaStage()) return;
            TryFitWindowToVideo(WindowFitSizingPolicy.Scale2x, force: true, showOsd: true);
            args.Handled = true;
        };
        RootGrid.KeyboardAccelerators.Add(doubleSizeAccel);

        // Toggle Auto-Crop Black Bars (Shift+C)
        var autoCropAccel = new KeyboardAccelerator
        {
            Key = VirtualKey.C,
            Modifiers = VirtualKeyModifiers.Shift,
        };
        autoCropAccel.Invoked += (_, args) =>
        {
            if (IsTextInputFocused() || !IsActiveCinemaStage()) return;
            ToggleAutoCropBlackBarsFromShortcut();
            args.Handled = true;
        };
        RootGrid.KeyboardAccelerators.Add(autoCropAccel);
    }

    private bool IsTextInputFocused() =>
        FocusManager.GetFocusedElement(RootGrid.XamlRoot) is TextBox or AutoSuggestBox or ComboBox or PasswordBox;

    private void SearchAccelerator_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        if (IsWebStageVisible)
        {
            PersistentWebStage.FocusSearch();
            args.Handled = true;
            return;
        }
        if (ContentFrame.Content is IStagePageActions actions)
        {
            actions.FocusSearch();
            args.Handled = true;
        }
    }

    private void RefreshAccelerator_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        if (IsWebStageVisible)
        {
            PersistentWebStage.RefreshContent();
            args.Handled = true;
            return;
        }
        if (ContentFrame.Content is IStagePageActions actions)
        {
            actions.RefreshContent();
            args.Handled = true;
        }
    }

    private void BackAccelerator_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        HandleBack();
        args.Handled = true;
    }

    private void ForwardAccelerator_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        if (IsWebStageVisible)
        {
            if (PersistentWebStage.TryNavigateForward()) args.Handled = true;
            return;
        }
        if (ContentFrame.Content is IStagePageActions actions && actions.TryNavigateForward())
        {
            args.Handled = true;
        }
        else if (ContentFrame.CanGoForward)
        {
            ContentFrame.GoForward();
            args.Handled = true;
        }
    }

    private void SettingsAccelerator_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        NavigateToSettings(0);
        args.Handled = true;
    }

    private void HideToTrayAccelerator_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        CancelQuitArm(hideBanner: true);
        if (_trayIcon?.IsRegistered == true)
        {
            ShowWindow(WindowNative.GetWindowHandle(this), 0); // SW_HIDE
        }
        else
        {
            // Tray unavailable: minimize instead of closing so playback stays protected.
            ShowWindow(WindowNative.GetWindowHandle(this), 6); // SW_MINIMIZE
            ShowNotice(LocalizedStrings.Get("quitProtection_toastHint", "Press Ctrl+Q again to quit"));
        }
        args.Handled = true;
    }

    private void QuitShortcutAccelerator_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        if (_quitProtection.HandleKeyboardQuit() == QuitProtectionAction.QuitNow)
        {
            CancelQuitArm(hideBanner: true);
            _forceQuit = true;
            Close();
        }
        else
        {
            // Keep the window visible and focused during the 1.5s arm window so a second Ctrl+Q
            // reaches Scena instead of the window underneath; hide to tray only on timer expiry.
            ShowNotice(LocalizedStrings.Get("quitProtection_toastHint", "Press Ctrl+Q again to quit"));
            ScheduleQuitArmExpiry();
        }
        args.Handled = true;
    }

    private void RootGrid_PreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Space && !IsWebStageVisible && ContentFrame.Content is CinemaStagePage cinemaPage)
        {
            var focused = FocusManager.GetFocusedElement(RootGrid.XamlRoot);
            if (focused is TextBox or AutoSuggestBox or ComboBox)
            {
                return;
            }
            if (cinemaPage.TryToggleSpacePlayPause())
            {
                e.Handled = true;
            }
        }
    }

    private void EscapeAccelerator_Invoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        if (ViewModel.IsBannerOpen)
        {
            ViewModel.IsBannerOpen = false;
            args.Handled = true;
            return;
        }
        if (IsWebStageVisible)
        {
            PersistentWebStage.HandleEscape();
            args.Handled = true;
            return;
        }
        if (ContentFrame.Content is IStagePageActions actions)
        {
            actions.HandleEscape();
            args.Handled = true;
        }
    }
}

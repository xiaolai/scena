namespace Scena.Windows.Services;

/// <summary>
/// Result of applying a WebChannel HTML5 element-fullscreen or host-window presenter event.
/// </summary>
public readonly record struct WebChannelFullscreenTransition(
    bool ShouldEnterWindowFullscreen,
    bool ShouldExitWindowFullscreen,
    bool ShouldHideChrome,
    bool ShouldRestoreChrome,
    bool ShouldExitDocumentFullscreen,
    string? ReleasedOwnerKey)
{
    public static WebChannelFullscreenTransition None => default;
}

/// <summary>
/// Pure WinUI-free state machine coordinating HTML5 Element Fullscreen requests from WebView2
/// channels with the host window's FullScreen presenter and chrome visibility.
/// </summary>
public sealed class WebChannelFullscreenPolicy
{
    public bool IsWebChannelFullscreen { get; private set; }
    public bool DidEnterWindowFullscreenForWebChannel { get; private set; }
    public string? FullscreenOwnerKey { get; private set; }

    public WebChannelFullscreenTransition OnElementFullscreenChanged(
        string ownerKey,
        bool entersFullscreen,
        bool isWindowCurrentlyFullscreen)
    {
        if (string.IsNullOrEmpty(ownerKey))
        {
            return WebChannelFullscreenTransition.None;
        }

        if (entersFullscreen)
        {
            if (IsWebChannelFullscreen)
            {
                if (string.Equals(FullscreenOwnerKey, ownerKey, StringComparison.Ordinal))
                {
                    return WebChannelFullscreenTransition.None;
                }

                // Ownership transfers cleanly without losing track of whether we initiated window fullscreen.
                FullscreenOwnerKey = ownerKey;
                return new WebChannelFullscreenTransition(
                    ShouldEnterWindowFullscreen: false,
                    ShouldExitWindowFullscreen: false,
                    ShouldHideChrome: true,
                    ShouldRestoreChrome: false,
                    ShouldExitDocumentFullscreen: false,
                    ReleasedOwnerKey: null);
            }

            bool shouldEnterWindow = !isWindowCurrentlyFullscreen;
            IsWebChannelFullscreen = true;
            DidEnterWindowFullscreenForWebChannel = shouldEnterWindow;
            FullscreenOwnerKey = ownerKey;
            return new WebChannelFullscreenTransition(
                ShouldEnterWindowFullscreen: shouldEnterWindow,
                ShouldExitWindowFullscreen: false,
                ShouldHideChrome: true,
                ShouldRestoreChrome: false,
                ShouldExitDocumentFullscreen: false,
                ReleasedOwnerKey: null);
        }

        return ReleaseOwner(ownerKey, shouldExitDocumentFullscreen: false);
    }

    public WebChannelFullscreenTransition OnOwnerReleased(string ownerKey, bool requestDocumentExitFullscreen = true)
    {
        if (string.IsNullOrEmpty(ownerKey))
        {
            return WebChannelFullscreenTransition.None;
        }

        return ReleaseOwner(ownerKey, shouldExitDocumentFullscreen: requestDocumentExitFullscreen);
    }

    public WebChannelFullscreenTransition OnWindowPresenterChanged(bool isWindowNowFullscreen)
    {
        if (isWindowNowFullscreen || !IsWebChannelFullscreen)
        {
            return WebChannelFullscreenTransition.None;
        }

        string? ownerKey = FullscreenOwnerKey;
        IsWebChannelFullscreen = false;
        DidEnterWindowFullscreenForWebChannel = false;
        FullscreenOwnerKey = null;
        return new WebChannelFullscreenTransition(
            ShouldEnterWindowFullscreen: false,
            ShouldExitWindowFullscreen: false,
            ShouldHideChrome: false,
            ShouldRestoreChrome: true,
            ShouldExitDocumentFullscreen: true,
            ReleasedOwnerKey: ownerKey);
    }

    public void ClearWindowFullscreenOwnership()
    {
        DidEnterWindowFullscreenForWebChannel = false;
    }

    private WebChannelFullscreenTransition ReleaseOwner(string ownerKey, bool shouldExitDocumentFullscreen)
    {
        if (!IsWebChannelFullscreen
            || !string.Equals(FullscreenOwnerKey, ownerKey, StringComparison.Ordinal))
        {
            return WebChannelFullscreenTransition.None;
        }

        bool shouldExitWindow = DidEnterWindowFullscreenForWebChannel;
        IsWebChannelFullscreen = false;
        DidEnterWindowFullscreenForWebChannel = false;
        FullscreenOwnerKey = null;
        return new WebChannelFullscreenTransition(
            ShouldEnterWindowFullscreen: false,
            ShouldExitWindowFullscreen: shouldExitWindow,
            ShouldHideChrome: false,
            ShouldRestoreChrome: true,
            ShouldExitDocumentFullscreen: shouldExitDocumentFullscreen,
            ReleasedOwnerKey: ownerKey);
    }
}

using Scena.Windows.Services;
using Xunit;

namespace Scena.Windows.Tests;

public sealed class WebChannelFullscreenPolicyTests
{
    [Fact]
    public void EnterAndExit_FromOverlappedWindow_EntersAndRestoresFullscreenAndChrome()
    {
        var policy = new WebChannelFullscreenPolicy();

        var enter = policy.OnElementFullscreenChanged("sess-a", entersFullscreen: true, isWindowCurrentlyFullscreen: false);
        Assert.True(enter.ShouldEnterWindowFullscreen);
        Assert.False(enter.ShouldExitWindowFullscreen);
        Assert.True(enter.ShouldHideChrome);
        Assert.False(enter.ShouldRestoreChrome);
        Assert.False(enter.ShouldExitDocumentFullscreen);
        Assert.True(policy.IsWebChannelFullscreen);
        Assert.True(policy.DidEnterWindowFullscreenForWebChannel);
        Assert.Equal("sess-a", policy.FullscreenOwnerKey);

        // Duplicate enter for same owner is a no-op.
        var dup = policy.OnElementFullscreenChanged("sess-a", entersFullscreen: true, isWindowCurrentlyFullscreen: true);
        Assert.Equal(WebChannelFullscreenTransition.None, dup);
        Assert.True(policy.DidEnterWindowFullscreenForWebChannel);

        // Presenter change acknowledging FullScreen leaves state intact.
        var ack = policy.OnWindowPresenterChanged(isWindowNowFullscreen: true);
        Assert.Equal(WebChannelFullscreenTransition.None, ack);
        Assert.True(policy.IsWebChannelFullscreen);
        Assert.True(policy.DidEnterWindowFullscreenForWebChannel);

        var exit = policy.OnElementFullscreenChanged("sess-a", entersFullscreen: false, isWindowCurrentlyFullscreen: true);
        Assert.False(exit.ShouldEnterWindowFullscreen);
        Assert.True(exit.ShouldExitWindowFullscreen);
        Assert.False(exit.ShouldHideChrome);
        Assert.True(exit.ShouldRestoreChrome);
        Assert.False(exit.ShouldExitDocumentFullscreen);
        Assert.Equal("sess-a", exit.ReleasedOwnerKey);
        Assert.False(policy.IsWebChannelFullscreen);
        Assert.False(policy.DidEnterWindowFullscreenForWebChannel);
        Assert.Null(policy.FullscreenOwnerKey);
    }

    [Fact]
    public void EnterAndExit_WhenWindowAlreadyManuallyFullscreen_PreservesManualFullscreen()
    {
        var policy = new WebChannelFullscreenPolicy();

        var enter = policy.OnElementFullscreenChanged("sess-a", entersFullscreen: true, isWindowCurrentlyFullscreen: true);
        Assert.False(enter.ShouldEnterWindowFullscreen);
        Assert.True(enter.ShouldHideChrome);
        Assert.True(policy.IsWebChannelFullscreen);
        Assert.False(policy.DidEnterWindowFullscreenForWebChannel);

        var exit = policy.OnElementFullscreenChanged("sess-a", entersFullscreen: false, isWindowCurrentlyFullscreen: true);
        Assert.False(exit.ShouldExitWindowFullscreen);
        Assert.True(exit.ShouldRestoreChrome);
        Assert.False(policy.IsWebChannelFullscreen);
        Assert.False(policy.DidEnterWindowFullscreenForWebChannel);
    }

    [Fact]
    public void ExternalWindowExitFromFullscreen_RestoresChromeAndRequestsDocumentExit()
    {
        var policy = new WebChannelFullscreenPolicy();
        _ = policy.OnElementFullscreenChanged("sess-a", entersFullscreen: true, isWindowCurrentlyFullscreen: false);

        var externalExit = policy.OnWindowPresenterChanged(isWindowNowFullscreen: false);
        Assert.False(externalExit.ShouldExitWindowFullscreen);
        Assert.True(externalExit.ShouldRestoreChrome);
        Assert.True(externalExit.ShouldExitDocumentFullscreen);
        Assert.Equal("sess-a", externalExit.ReleasedOwnerKey);
        Assert.False(policy.IsWebChannelFullscreen);
        Assert.False(policy.DidEnterWindowFullscreenForWebChannel);
        Assert.Null(policy.FullscreenOwnerKey);

        // Follow-up WebView2 event after document.exitFullscreen() is a no-op.
        var followUp = policy.OnElementFullscreenChanged("sess-a", entersFullscreen: false, isWindowCurrentlyFullscreen: false);
        Assert.Equal(WebChannelFullscreenTransition.None, followUp);
    }

    [Fact]
    public void ExternalWindowExitFromManualFullscreen_WithWebChannelElementFullscreen_StillSyncsPlayer()
    {
        var policy = new WebChannelFullscreenPolicy();
        _ = policy.OnElementFullscreenChanged("sess-a", entersFullscreen: true, isWindowCurrentlyFullscreen: true);

        var externalExit = policy.OnWindowPresenterChanged(isWindowNowFullscreen: false);
        Assert.True(externalExit.ShouldRestoreChrome);
        Assert.True(externalExit.ShouldExitDocumentFullscreen);
        Assert.Equal("sess-a", externalExit.ReleasedOwnerKey);
        Assert.False(policy.IsWebChannelFullscreen);
    }

    [Fact]
    public void ManualWindowFullscreenExit_WithoutWebChannelOwner_IsIgnored()
    {
        var policy = new WebChannelFullscreenPolicy();
        var exit = policy.OnWindowPresenterChanged(isWindowNowFullscreen: false);
        Assert.Equal(WebChannelFullscreenTransition.None, exit);
    }

    [Fact]
    public void OwnerRelease_OnDetachOrChannelSwitch_RestoresChromeAndExitsOwnedWindowFullscreen()
    {
        var policy = new WebChannelFullscreenPolicy();
        _ = policy.OnElementFullscreenChanged("sess-a", entersFullscreen: true, isWindowCurrentlyFullscreen: false);

        // Stale exit from a different session must not tear down sess-a's fullscreen.
        Assert.Equal(
            WebChannelFullscreenTransition.None,
            policy.OnOwnerReleased("sess-stale", requestDocumentExitFullscreen: true));
        Assert.Equal(
            WebChannelFullscreenTransition.None,
            policy.OnElementFullscreenChanged("sess-stale", entersFullscreen: false, isWindowCurrentlyFullscreen: true));
        Assert.True(policy.IsWebChannelFullscreen);

        var release = policy.OnOwnerReleased("sess-a", requestDocumentExitFullscreen: true);
        Assert.True(release.ShouldExitWindowFullscreen);
        Assert.True(release.ShouldRestoreChrome);
        Assert.True(release.ShouldExitDocumentFullscreen);
        Assert.Equal("sess-a", release.ReleasedOwnerKey);
        Assert.False(policy.IsWebChannelFullscreen);
        Assert.False(policy.DidEnterWindowFullscreenForWebChannel);
    }

    [Fact]
    public void OwnershipTransfer_BetweenSessions_PreservesWindowFullscreenOwnership()
    {
        var policy = new WebChannelFullscreenPolicy();
        var enterA = policy.OnElementFullscreenChanged("sess-a", entersFullscreen: true, isWindowCurrentlyFullscreen: false);
        Assert.True(enterA.ShouldEnterWindowFullscreen);
        Assert.True(policy.DidEnterWindowFullscreenForWebChannel);

        // sess-b takes over while window is already fullscreen from sess-a.
        var enterB = policy.OnElementFullscreenChanged("sess-b", entersFullscreen: true, isWindowCurrentlyFullscreen: true);
        Assert.False(enterB.ShouldEnterWindowFullscreen);
        Assert.True(enterB.ShouldHideChrome);
        Assert.True(policy.DidEnterWindowFullscreenForWebChannel);
        Assert.Equal("sess-b", policy.FullscreenOwnerKey);

        // Delayed exit from sess-a must be ignored.
        Assert.Equal(
            WebChannelFullscreenTransition.None,
            policy.OnElementFullscreenChanged("sess-a", entersFullscreen: false, isWindowCurrentlyFullscreen: true));

        // Exiting sess-b restores chrome and exits window fullscreen because sess-a entered it.
        var exitB = policy.OnElementFullscreenChanged("sess-b", entersFullscreen: false, isWindowCurrentlyFullscreen: true);
        Assert.True(exitB.ShouldExitWindowFullscreen);
        Assert.True(exitB.ShouldRestoreChrome);
    }

    [Fact]
    public void ClearWindowFullscreenOwnership_AfterPresenterFailure_StillRestoresChromeOnExit()
    {
        var policy = new WebChannelFullscreenPolicy();
        _ = policy.OnElementFullscreenChanged("sess-a", entersFullscreen: true, isWindowCurrentlyFullscreen: false);
        policy.ClearWindowFullscreenOwnership();

        var exit = policy.OnElementFullscreenChanged("sess-a", entersFullscreen: false, isWindowCurrentlyFullscreen: false);
        Assert.False(exit.ShouldExitWindowFullscreen);
        Assert.True(exit.ShouldRestoreChrome);
        Assert.False(policy.IsWebChannelFullscreen);
    }

    [Fact]
    public void EmptyOwnerKey_IsIgnored()
    {
        var policy = new WebChannelFullscreenPolicy();
        Assert.Equal(
            WebChannelFullscreenTransition.None,
            policy.OnElementFullscreenChanged(string.Empty, entersFullscreen: true, isWindowCurrentlyFullscreen: false));
        Assert.Equal(
            WebChannelFullscreenTransition.None,
            policy.OnOwnerReleased(string.Empty));
        Assert.False(policy.IsWebChannelFullscreen);
    }
}

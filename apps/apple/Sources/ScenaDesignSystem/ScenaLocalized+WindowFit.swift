import Foundation

extension ScenaLocalized {
    // MARK: - Window Aspect-Ratio Fit & Auto-Crop
    public static var settingsWindowAspectFit: String {
        string("settings.windowAspectFit", fallback: "Fit Window to Video Aspect")
    }
    public static var settingsWindowAspectFitDesc: String {
        string(
            "settings.windowAspectFitDesc",
            fallback: "Automatically adapt the player window to match the active video aspect ratio."
        )
    }
    public static var settingsWindowAspectFitOff: String {
        string("settings.windowAspectFitOff", fallback: "Off")
    }
    public static var settingsWindowAspectFitOnVideoStart: String {
        string("settings.windowAspectFitOnVideoStart", fallback: "On Video Start")
    }
    public static var settingsWindowAspectFitAndLock: String {
        string("settings.windowAspectFitAndLock", fallback: "Fit and Lock")
    }
    public static var settingsRestoreWindowOnLeaveVideo: String {
        string("settings.restoreWindowOnLeaveVideo", fallback: "Restore window size when leaving video")
    }
    public static var settingsAutoCropBlackBars: String {
        string("settings.autoCropBlackBars", fallback: "Auto-crop black bars")
    }
    public static var settingsAutoCropBlackBarsDesc: String {
        string(
            "settings.autoCropBlackBarsDesc",
            fallback: "Detect baked-in black bars and fit the window to the active picture area."
        )
    }

    public static var menuFitWindowToVideo: String {
        string("menu.fitWindowToVideo", fallback: "Fit Window to Video")
    }
    public static var menuActualVideoSize: String {
        string("menu.actualVideoSize", fallback: "Actual Video Size (1×)")
    }
    public static var menuDoubleVideoSize: String {
        string("menu.doubleVideoSize", fallback: "Double Video Size (2×)")
    }
    public static var menuAutoCropBlackBars: String {
        string("menu.autoCropBlackBars", fallback: "Auto-Crop Black Bars")
    }

    public static var osdWindowFitted: String {
        string("osd.windowFitted", fallback: "Window Fitted")
    }
    public static var osdAutoCropOn: String {
        string("osd.autoCropOn", fallback: "Auto-Crop On")
    }
    public static var osdAutoCropOff: String {
        string("osd.autoCropOff", fallback: "Auto-Crop Off")
    }

    public static var shortcutsFitWindowToVideo: String {
        string("shortcuts.fitWindowToVideo", fallback: "Fit Window to Video")
    }
    public static var shortcutsActualVideoSize: String {
        string("shortcuts.actualVideoSize", fallback: "Actual Video Size (1×)")
    }
    public static var shortcutsDoubleVideoSize: String {
        string("shortcuts.doubleVideoSize", fallback: "Double Video Size (2×)")
    }
    public static var shortcutsAutoCropBlackBars: String {
        string("shortcuts.autoCropBlackBars", fallback: "Toggle Auto-Crop Black Bars")
    }
}

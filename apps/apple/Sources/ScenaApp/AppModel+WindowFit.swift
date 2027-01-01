import AppKit
import Foundation
import RatingsCore
import ScenaDesignSystem
import ScenaEngine

extension AppModel {
    public var isCompactCinemaStageAllowed: Bool {
        theaterRoute == .cinema
            && session.currentURL != nil
            && !session.isAudioOnly
            && !theaterChromeOutput.effectiveSidebarVisible
    }

    public var effectiveMainWindowMinSize: NSSize {
        let size = CinemaWindowAspectController.minimumStageSize(
            isCinemaVideoActive: theaterRoute == .cinema && session.currentURL != nil && !session.isAudioOnly,
            sidebarVisible: theaterChromeOutput.effectiveSidebarVisible
        )
        return NSSize(width: size.width, height: size.height)
    }

    public func makeWindowAspectSnapshot() -> CinemaWindowAspectController.StateSnapshot {
        let dims = session.effectiveDisplayDimensions
        let chrome = theaterChromeOutput
        return CinemaWindowAspectController.StateSnapshot(
            isCinema: theaterRoute == .cinema,
            hasMedia: session.currentURL != nil,
            isAudioOnly: session.isAudioOnly,
            displayWidth: dims?.width,
            displayHeight: dims?.height,
            aspectMode: session.videoTransform.aspect,
            quarterTurns: session.videoTransform.quarterTurns,
            sidebarVisible: chrome.effectiveSidebarVisible,
            inspectorVisible: inspectorVisible,
            sidebarWidth: ScenaTokens.Space.sidebarIdealWidth,
            inspectorWidth: ScenaTokens.Space.inspectorWidth,
            mode: windowAspectFitMode,
            restoreOnLeaveVideo: restoreWindowOnLeaveVideo,
            mediaIdentity: session.currentURL?.absoluteString
        )
    }

    public func syncWindowAspectState() {
        windowAspectController.updateState(makeWindowAspectSnapshot())
    }

    public func fitWindowToVideoWithOSD(policy: ScenaSizingPolicy, targetWindow: NSWindow? = nil) {
        let activeWindow = targetWindow ?? NSApp?.keyWindow
        if let activeWindow, ScenaAppDelegate.isMiniPlayerWindow(activeWindow) {
            guard session.currentURL != nil, !session.isAudioOnly else { return }
            NotificationCenter.default.post(
                name: Self.miniPlayerFitRequestNotification,
                object: nil,
                userInfo: ["policy": policy.rawValue]
            )
            let text: String = switch policy {
            case .scale1x: ScenaLocalized.menuActualVideoSize
            case .scale2x: ScenaLocalized.menuDoubleVideoSize
            case .preserveArea, .maxFit: ScenaLocalized.osdWindowFitted
            }
            showOSD(systemImage: "aspectratio", text: text)
            return
        }
        guard session.currentURL != nil, !session.isAudioOnly else { return }
        if windowAspectController.fitWindowToVideo(policy: policy, snapshot: makeWindowAspectSnapshot()) {
            let text: String = switch policy {
            case .scale1x: ScenaLocalized.menuActualVideoSize
            case .scale2x: ScenaLocalized.menuDoubleVideoSize
            case .preserveArea, .maxFit: ScenaLocalized.osdWindowFitted
            }
            showOSD(systemImage: "aspectratio", text: text)
        }
    }

    public func setAutoCropBlackBarsWithOSD(_ enabled: Bool) {
        guard autoCropBlackBars != enabled else { return }
        autoCropBlackBars = enabled
        showOSD(
            systemImage: enabled ? "crop" : "crop.rotate",
            text: enabled ? ScenaLocalized.osdAutoCropOn : ScenaLocalized.osdAutoCropOff
        )
    }

    public func toggleAutoCropBlackBarsWithOSD() {
        setAutoCropBlackBarsWithOSD(!autoCropBlackBars)
    }

    public static let miniPlayerFitRequestNotification = Notification.Name("ScenaMiniPlayerFitRequested")
}

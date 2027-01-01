import ScenaDesignSystem
import SwiftUI

private struct ShortcutEntry: Identifiable {
    let keys: String
    let label: String
    var id: String { "\(keys)::\(label)" }
}

private struct ShortcutGroup: Identifiable {
    let title: String
    let systemImage: String
    let entries: [ShortcutEntry]
    var id: String { title }
}

/// Pure-SwiftUI keyboard shortcut reference grouped by Playback, Subtitles, Navigation, Video Wall, and Audio/DSP.
public struct KeyboardShortcutsSheetView: View {
    let languageRevision: Int
    @Environment(\.dismiss) private var dismiss

    public init(languageRevision: Int = 0) {
        self.languageRevision = languageRevision
    }

    private var groups: [ShortcutGroup] {
        [
            ShortcutGroup(
                title: ScenaLocalized.shortcutsGroupPlayback,
                systemImage: "play.circle",
                entries: [
                    ShortcutEntry(keys: "Space / K", label: "\(ScenaLocalized.actionPlay) / \(ScenaLocalized.actionPause)"),
                    ShortcutEntry(keys: "← / → · J / L", label: "\(ScenaLocalized.actionSkipBack) / \(ScenaLocalized.actionSkipForward)"),
                    ShortcutEntry(keys: ", / .", label: "\(ScenaLocalized.playbackFrameBack) / \(ScenaLocalized.playbackFrameForward)"),
                    ShortcutEntry(keys: "[ / ]", label: ScenaLocalized.shortcutsAdjustSpeed),
                    ShortcutEntry(keys: "0–9", label: ScenaLocalized.shortcutsSeekPercent),
                    ShortcutEntry(keys: "F", label: ScenaLocalized.shortcutsToggleFullScreen),
                    ShortcutEntry(keys: "⇧F", label: ScenaLocalized.shortcutsFitWindowToVideo),
                    ShortcutEntry(keys: "⌥⌘1", label: ScenaLocalized.shortcutsActualVideoSize),
                    ShortcutEntry(keys: "⌥⌘2", label: ScenaLocalized.shortcutsDoubleVideoSize),
                    ShortcutEntry(keys: "⇧C", label: ScenaLocalized.shortcutsAutoCropBlackBars),
                    ShortcutEntry(keys: "⌘← / ⌘→", label: "\(ScenaLocalized.queuePrevious) / \(ScenaLocalized.queueNext)"),
                    ShortcutEntry(keys: "⇧[ / ⇧]", label: "\(ScenaLocalized.chaptersPrevious) / \(ScenaLocalized.chaptersNext)"),
                    ShortcutEntry(keys: "⇧A / ⇧B / ⇧X", label: "\(ScenaLocalized.abLoopSetA) / \(ScenaLocalized.abLoopSetB) / \(ScenaLocalized.abLoopClear)"),
                    ShortcutEntry(keys: "⌘O", label: ScenaLocalized.actionOpenFile),
                    ShortcutEntry(keys: "⌘U", label: ScenaLocalized.actionOpenURL),
                    ShortcutEntry(keys: "⇧⌘S", label: ScenaLocalized.screenshotSave),
                    ShortcutEntry(keys: "⌃⇧⌘S", label: ScenaLocalized.screenshotCopy),
                    ShortcutEntry(keys: "⇧⌘M", label: ScenaLocalized.navMiniPlayer)
                ]
            ),
            ShortcutGroup(
                title: ScenaLocalized.shortcutsGroupSubtitles,
                systemImage: "captions.bubble",
                entries: [
                    ShortcutEntry(keys: "S", label: ScenaLocalized.shortcutsToggleSubtitles),
                    ShortcutEntry(keys: "G / H", label: ScenaLocalized.shortcutsSubtitleDelay),
                    ShortcutEntry(keys: "⇧⌘T", label: ScenaLocalized.subtitleLoadFile),
                    ShortcutEntry(keys: "⌥⌘−", label: ScenaLocalized.subtitleSmallerText),
                    ShortcutEntry(keys: "⌥⌘+", label: ScenaLocalized.subtitleLargerText)
                ]
            ),
            ShortcutGroup(
                title: ScenaLocalized.shortcutsGroupNavigation,
                systemImage: "sidebar.left",
                entries: [
                    ShortcutEntry(keys: "⌘1–⌘9", label: ScenaLocalized.navLibrarySection),
                    ShortcutEntry(keys: "⇧⌘P", label: ScenaLocalized.navNowPlaying),
                    ShortcutEntry(keys: "⇧⌘0", label: ScenaLocalized.trayShowWindow),
                    ShortcutEntry(keys: "⌥⌘S", label: ScenaLocalized.navToggleSidebar),
                    ShortcutEntry(keys: "⌘I", label: ScenaLocalized.navInspector),
                    ShortcutEntry(keys: "⌘R", label: ScenaLocalized.webChannelReload),
                    ShortcutEntry(keys: "⌘[ / ⌘]", label: "\(ScenaLocalized.webChannelBack) / \(ScenaLocalized.webChannelForward)"),
                    ShortcutEntry(keys: "⌘F", label: ScenaLocalized.webChannelFindPlaceholder),
                    ShortcutEntry(keys: "⌘0", label: ScenaLocalized.menuActualSize),
                    ShortcutEntry(keys: "⌘⌥⇧H", label: ScenaLocalized.shortcutsToggleSecretPlugins),
                    ShortcutEntry(keys: "⌘W", label: ScenaLocalized.shortcutsHideToTray),
                    ShortcutEntry(keys: "⌘Q / ⌘Q ×2", label: ScenaLocalized.shortcutsDoubleQuit),
                    ShortcutEntry(keys: "⌘/", label: ScenaLocalized.shortcutsTitle)
                ]
            ),
            ShortcutGroup(
                title: ScenaLocalized.shortcutsGroupVideoWall,
                systemImage: "square.grid.3x3",
                entries: [
                    ShortcutEntry(keys: "N", label: ScenaLocalized.tubeWallNextCut),
                    ShortcutEntry(keys: "L", label: ScenaLocalized.tubeWallFavorite),
                    ShortcutEntry(keys: "B", label: ScenaLocalized.tubeWallBookmarkMoment),
                    ShortcutEntry(keys: "M", label: ScenaLocalized.actionMute),
                    ShortcutEntry(keys: "⌘Z", label: ScenaLocalized.shortcutsWallUndoTrash),
                    ShortcutEntry(keys: "⌘⌥⌫", label: ScenaLocalized.shortcutsWallTrashHero)
                ]
            ),
            ShortcutGroup(
                title: ScenaLocalized.shortcutsGroupAudioDSP,
                systemImage: "waveform",
                entries: [
                    ShortcutEntry(keys: "↑ / ↓", label: ScenaLocalized.settingsVolume),
                    ShortcutEntry(keys: "M", label: "\(ScenaLocalized.actionMute) / \(ScenaLocalized.actionUnmute)")
                ]
            )
        ]
    }

    public var body: some View {
        let _ = languageRevision
        VStack(spacing: ScenaTokens.Space.none) {
            HStack {
                Label(ScenaLocalized.shortcutsTitle, systemImage: "keyboard")
                    .font(.system(size: ScenaTokens.FontSize.headline, weight: .semibold))
                Spacer()
                Button(ScenaLocalized.pluginsDone) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .controlSize(.small)
            }
            .padding(.horizontal, ScenaTokens.Space.lg)
            .padding(.vertical, ScenaTokens.Space.md)

            Divider() // faber-allow: semantic-separator separate sheet header from scrollable shortcut groups

            ScrollView {
                LazyVStack(alignment: .leading, spacing: ScenaTokens.Space.base) {
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: ScenaTokens.Space.xs) {
                            Label(group.title, systemImage: group.systemImage)
                                .font(.system(size: ScenaTokens.FontSize.footnote, weight: .semibold))
                                .foregroundStyle(.secondary)

                            VStack(spacing: ScenaTokens.Space.none) {
                                ForEach(group.entries) { entry in
                                    HStack {
                                        Text(entry.label)
                                            .font(.system(size: ScenaTokens.FontSize.footnote))
                                            .foregroundStyle(.primary)
                                        Spacer(minLength: ScenaTokens.Space.md)
                                        Text(entry.keys)
                                            .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium).monospaced())
                                            .foregroundStyle(.primary)
                                            .padding(.horizontal, ScenaTokens.Space.sm)
                                            .padding(.vertical, ScenaTokens.Space.badgePadV)
                                            .background(
                                                Color.primary.opacity(ScenaTokens.Opacity.subtleFill),
                                                in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.xs, style: .continuous)
                                            )
                                    }
                                    .padding(.vertical, ScenaTokens.Space.badgePadV)
                                }
                            }
                            .padding(.horizontal, ScenaTokens.Space.md)
                            .padding(.vertical, ScenaTokens.Space.xs)
                            .background(
                                Color.primary.opacity(ScenaTokens.Opacity.subtleFill * 0.5),
                                in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.sm, style: .continuous)
                            )

                            if group.title == ScenaLocalized.shortcutsGroupAudioDSP {
                                Text(ScenaLocalized.shortcutsAudioHints)
                                    .font(.system(size: ScenaTokens.FontSize.caption))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, ScenaTokens.Space.xs)
                            }
                        }
                    }
                }
                .padding(ScenaTokens.Space.lg)
            }
        }
        .frame(
            minWidth: ScenaTokens.Space.shortcutsSheetWidth,
            idealWidth: ScenaTokens.Space.shortcutsSheetWidth,
            minHeight: ScenaTokens.Space.shortcutsSheetHeight,
            idealHeight: ScenaTokens.Space.shortcutsSheetHeight
        )
    }
}

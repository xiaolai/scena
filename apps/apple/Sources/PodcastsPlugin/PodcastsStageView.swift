import AppKit
import ScenaDesignSystem
import SwiftUI
import UniformTypeIdentifiers

public struct PodcastsStageView: View {
    @Bindable public var store: PodcastStore
    @Binding public var isAddFeedSheetPresented: Bool
    public let onPlayEpisode: (PodcastEpisode, PodcastShow) -> Void
    public let onApplyVoiceClarity: () -> Void
    public let onSelectShowSpeed: ((PodcastShow, Double?) -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @State private var localAddFeedPresented = false

    public init(
        store: PodcastStore,
        isAddFeedSheetPresented: Binding<Bool>? = nil,
        onPlayEpisode: @escaping (PodcastEpisode, PodcastShow) -> Void,
        onApplyVoiceClarity: @escaping () -> Void = {},
        onSelectShowSpeed: ((PodcastShow, Double?) -> Void)? = nil
    ) {
        self.store = store
        self._isAddFeedSheetPresented = isAddFeedSheetPresented ?? .constant(false)
        self.onPlayEpisode = onPlayEpisode
        self.onApplyVoiceClarity = onApplyVoiceClarity
        self.onSelectShowSpeed = onSelectShowSpeed
    }

    private var sheetPresentedBinding: Binding<Bool> {
        Binding(
            get: { isAddFeedSheetPresented || localAddFeedPresented },
            set: { value in
                isAddFeedSheetPresented = value
                localAddFeedPresented = value
            }
        )
    }

    public var body: some View {
        Group {
            if store.shows.isEmpty {
                emptyShowsView
            } else {
                HStack(spacing: ScenaTokens.Space.none) {
                    showsColumn
                        .frame(width: ScenaTokens.Space.podcastSidebarWidth)
                    Divider() // faber-allow: semantic-separator separate shows sidebar from episode list
                    episodesColumn
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .background(ScenaTokens.Palette.canvasBackground(for: colorScheme))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: sheetPresentedBinding) {
            AddPodcastFeedSheet(store: store) {
                sheetPresentedBinding.wrappedValue = false
            }
        }
    }

    private var emptyShowsView: some View {
        VStack(spacing: ScenaTokens.Space.lg) {
            ContentUnavailableView {
                Label(ScenaLocalized.podcastsEmptyShowsTitle, systemImage: "dot.radiowaves.left.and.right")
            } description: {
                Text(ScenaLocalized.podcastsEmptyShowsSubtitle)
            } actions: {
                HStack(spacing: ScenaTokens.Space.sm) {
                    Button(ScenaLocalized.podcastsAddFeed) {
                        sheetPresentedBinding.wrappedValue = true
                    }
                    .adaptiveGlassButton(prominent: true)

                    Button(ScenaLocalized.podcastsImportOPML) {
                        promptImportOPML()
                    }
                    .adaptiveGlassButton()
                }
            }

            if let error = store.lastError {
                Text(error)
                    .font(.system(size: ScenaTokens.FontSize.caption))
                    .foregroundStyle(.red)
                    .padding(.horizontal, ScenaTokens.Space.lg)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var showsColumn: some View {
        VStack(spacing: ScenaTokens.Space.none) {
            List(selection: $store.selectedShowID) {
                ForEach(store.shows) { show in
                    HStack(spacing: ScenaTokens.Space.sm) {
                        PodcastArtworkThumb(
                            urlString: show.artworkURL,
                            size: ScenaTokens.Space.podcastRowArtworkSize,
                            cornerRadius: ScenaTokens.Radius.sm,
                            allowLocalFixture: show.isLocalFixture
                        )
                        VStack(alignment: .leading, spacing: ScenaTokens.Space.none) {
                            Text(show.title)
                                .font(.system(size: ScenaTokens.FontSize.footnote, weight: .medium))
                                .lineLimit(1)
                            if !show.author.isEmpty {
                                Text(show.author)
                                    .font(.system(size: ScenaTokens.FontSize.caption))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: ScenaTokens.Space.none)
                        if show.unplayedCount > 0 {
                            Text("\(show.unplayedCount)")
                                .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, ScenaTokens.Space.badgePadV)
                    .tag(show.id)
                    .contextMenu {
                        Section {
                            Button(ScenaLocalized.podcastsRefreshAll) {
                                Task { await store.refresh(showID: show.id) }
                            }
                        }
                        Section {
                            Button(ScenaLocalized.podcastsUnsubscribe, role: .destructive) {
                                store.unsubscribe(showID: show.id)
                            }
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)

            HStack(spacing: ScenaTokens.Space.sm) {
                Button {
                    promptImportOPML()
                } label: {
                    Label(ScenaLocalized.podcastsImportShort, systemImage: "square.and.arrow.down")
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.borderless)
                .help(ScenaLocalized.podcastsImportOPML)
                .accessibilityLabel(ScenaLocalized.podcastsImportOPML)

                Spacer(minLength: ScenaTokens.Space.xs)

                Button {
                    promptExportOPML()
                } label: {
                    Label(ScenaLocalized.podcastsExportShort, systemImage: "square.and.arrow.up")
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.borderless)
                .help(ScenaLocalized.podcastsExportOPML)
                .accessibilityLabel(ScenaLocalized.podcastsExportOPML)
            }
            .padding(.horizontal, ScenaTokens.Space.md)
            .padding(.vertical, ScenaTokens.Space.sm)
        }
        .background(ScenaTokens.Palette.chromeBackground(for: colorScheme))
    }

    @ViewBuilder
    private var episodesColumn: some View {
        if let show = store.selectedShow {
            VStack(spacing: ScenaTokens.Space.none) {
                showHeader(show)

                filterBar

                let episodes = store.filteredEpisodesForSelectedShow
                if episodes.isEmpty {
                    ContentUnavailableView {
                        Label(ScenaLocalized.podcastsEmptyEpisodesTitle, systemImage: "waveform")
                    } description: {
                        Text(ScenaLocalized.podcastsEmptyEpisodesSubtitle)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(episodes) { episode in
                        PodcastEpisodeRow(
                            episode: episode,
                            show: show,
                            store: store,
                            onPlay: { onPlayEpisode(episode, show) }
                        )
                    }
                    .listStyle(.inset)
                    .scrollContentBackground(.hidden)
                }
            }
        } else {
            ContentUnavailableView {
                Label(ScenaLocalized.podcastsEmptyEpisodesTitle, systemImage: "waveform")
            } description: {
                Text(ScenaLocalized.podcastsEmptyEpisodesSubtitle)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func showHeader(_ show: PodcastShow) -> some View {
        HStack(alignment: .top, spacing: ScenaTokens.Space.base) {
            PodcastArtworkThumb(
                urlString: show.artworkURL,
                size: ScenaTokens.Space.podcastArtworkSize,
                cornerRadius: ScenaTokens.Radius.md,
                allowLocalFixture: show.isLocalFixture
            )
            VStack(alignment: .leading, spacing: ScenaTokens.Space.xs) {
                Text(show.title)
                    .font(.system(size: ScenaTokens.FontSize.title, weight: .semibold))
                    .lineLimit(1)
                if !show.author.isEmpty {
                    Text(show.author)
                        .font(.system(size: ScenaTokens.FontSize.footnote, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if !show.summary.isEmpty {
                    Text(show.summary)
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: ScenaTokens.Space.sm)

            VStack(alignment: .trailing, spacing: ScenaTokens.Space.xs) {
                HStack(spacing: ScenaTokens.Space.xs) {
                    Menu {
                        Section {
                            Button {
                                store.setPreferredPlaybackRate(nil, forShowID: show.id)
                                onSelectShowSpeed?(show, nil)
                            } label: {
                                if show.preferredPlaybackRate == nil {
                                    Label(ScenaLocalized.podcastsSpeedDefault, systemImage: "checkmark")
                                } else {
                                    Text(ScenaLocalized.podcastsSpeedDefault)
                                }
                            }
                        }
                        Section {
                            ForEach([0.75, 1.0, 1.25, 1.5, 1.75, 2.0], id: \.self) { rate in
                                let label = String(format: "%g×", rate)
                                Button {
                                    store.setPreferredPlaybackRate(rate, forShowID: show.id)
                                    onSelectShowSpeed?(show, rate)
                                } label: {
                                    if let saved = show.preferredPlaybackRate, abs(saved - rate) < 0.01 {
                                        Label(label, systemImage: "checkmark")
                                    } else {
                                        Text(label)
                                    }
                                }
                            }
                        }
                    } label: {
                        let speedTitle = show.preferredPlaybackRate.map { String(format: "%g×", $0) } ?? ScenaLocalized.podcastsSpeedDefault
                        Label(speedTitle, systemImage: "speedometer")
                            .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium).monospacedDigit())
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help(ScenaLocalized.podcastsPlaybackSpeed)
                    .accessibilityLabel(ScenaLocalized.podcastsPlaybackSpeed)

                    Button {
                        onApplyVoiceClarity()
                    } label: {
                        Label(ScenaLocalized.podcastsVoiceClarity, systemImage: "waveform.badge.mic")
                            .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium))
                    }
                    .controlSize(.small)
                }

                if let error = store.lastError {
                    Text(error)
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.red)
                        .lineLimit(1)
                } else if let notice = store.statusNotice {
                    Text(notice)
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(ScenaTokens.Space.base)
    }

    private var filterBar: some View {
        HStack(spacing: ScenaTokens.Space.md) {
            Picker("", selection: $store.filter) {
                Text(ScenaLocalized.podcastsFilterAll).tag(PodcastEpisodeFilter.all)
                Text(ScenaLocalized.podcastsFilterUnplayed).tag(PodcastEpisodeFilter.unplayed)
                Text(ScenaLocalized.podcastsFilterDownloaded).tag(PodcastEpisodeFilter.downloaded)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            Spacer()

            HStack(spacing: ScenaTokens.Space.xs) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: ScenaTokens.FontSize.caption))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(ScenaLocalized.podcastsSearchPlaceholder, text: $store.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: ScenaTokens.FontSize.footnote))
                    .frame(maxWidth: ScenaTokens.Space.podcastSidebarWidth)
            }
            .padding(.horizontal, ScenaTokens.Space.sm)
            .frame(height: ScenaTokens.Space.controlSm)
            .background(
                Color.primary.opacity(ScenaTokens.Opacity.subtleFill),
                in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.sm)
            )
        }
        .padding(.horizontal, ScenaTokens.Space.base)
        .padding(.vertical, ScenaTokens.Space.sm)
    }

    private func promptImportOPML() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let opmlType = UTType(filenameExtension: "opml") {
            panel.allowedContentTypes = [opmlType, .xml]
        } else {
            panel.allowedContentTypes = [.xml]
        }
        panel.prompt = ScenaLocalized.podcastsImportPrompt
        let currentStore = store
        DispatchQueue.main.async {
            NSApp?.activate(ignoringOtherApps: true)
            let handleSelection: @MainActor (NSApplication.ModalResponse, URL?) -> Void = { response, url in
                guard response == .OK, let url else { return }
                do {
                    _ = try currentStore.importOPML(from: url)
                    Task { await currentStore.refreshAll() }
                } catch {
                    currentStore.lastError = error.localizedDescription
                }
            }
            if let hostWindow = NSApp?.keyWindow ?? NSApp?.mainWindow,
               hostWindow.attachedSheet == nil {
                panel.beginSheetModal(for: hostWindow) { response in
                    let selectedURL = panel.url
                    Task { @MainActor in
                        handleSelection(response, selectedURL)
                    }
                }
            } else {
                handleSelection(panel.runModal(), panel.url)
            }
        }
    }

    private func promptExportOPML() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "scena-podcasts.opml"
        panel.allowedContentTypes = [.xml]
        if panel.runModal() == .OK, let url = panel.url {
            do {
                let xml = store.exportOPMLString()
                try Data(xml.utf8).write(to: url, options: .atomic)
                store.statusNotice = ScenaLocalized.podcastsExported(store.shows.count)
            } catch {
                store.lastError = error.localizedDescription
            }
        }
    }
}

private struct PodcastEpisodeRow: View {
    let episode: PodcastEpisode
    let show: PodcastShow
    @Bindable var store: PodcastStore
    let onPlay: () -> Void
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: ScenaTokens.Space.sm) {
            HStack(alignment: .center, spacing: ScenaTokens.Space.md) {
                PodcastArtworkThumb(
                    urlString: episode.artworkURL ?? show.artworkURL,
                    size: ScenaTokens.Space.podcastRowArtworkSize,
                    cornerRadius: ScenaTokens.Radius.sm,
                    allowLocalFixture: show.isLocalFixture
                )

                VStack(alignment: .leading, spacing: ScenaTokens.Space.badgePadV) {
                    HStack(spacing: ScenaTokens.Space.xs) {
                        if !episode.isPlayed {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: ScenaTokens.Space.curveMarkerDot, height: ScenaTokens.Space.curveMarkerDot)
                        }
                        Text(episode.title)
                            .font(.system(size: ScenaTokens.FontSize.body, weight: episode.isPlayed ? .regular : .semibold))
                            .lineLimit(1)
                    }

                    if !isExpanded && !episode.summary.isEmpty {
                        Text(episode.summary)
                            .font(.system(size: ScenaTokens.FontSize.caption))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    HStack(spacing: ScenaTokens.Space.sm) {
                        let dateStr = PodcastTimeFormatter.formatDate(episode.pubDate)
                        if !dateStr.isEmpty {
                            Text(dateStr)
                                .font(.system(size: ScenaTokens.FontSize.caption))
                                .foregroundStyle(.secondary)
                        }
                        let durStr = PodcastTimeFormatter.formatDuration(episode.duration)
                        if !durStr.isEmpty {
                            Text(durStr)
                                .font(.system(size: ScenaTokens.FontSize.caption).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        if episode.resumeSeconds > 5 && !episode.isPlayed {
                            Text("\(ScenaLocalized.podcastsResume) \(PodcastTimeFormatter.formatDuration(episode.resumeSeconds))")
                                .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium).monospacedDigit())
                                .foregroundStyle(Color.accentColor)
                        }
                        Button {
                            withAnimation(ScenaTokens.Motion.subtleSnap) {
                                isExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: ScenaTokens.Space.badgePadV) {
                                Text(isExpanded ? ScenaLocalized.podcastsHideShowNotes : ScenaLocalized.podcastsShowNotes)
                                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            }
                            .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium))
                            .foregroundStyle(isExpanded ? Color.accentColor : Color.secondary)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(isExpanded ? ScenaLocalized.podcastsHideShowNotes : ScenaLocalized.podcastsShowNotes)
                    }
                }

                Spacer(minLength: ScenaTokens.Space.sm)

                downloadControl

                Button(action: onPlay) {
                    Label(
                        episode.resumeSeconds > 5 && !episode.isPlayed ? ScenaLocalized.podcastsResume : ScenaLocalized.podcastsPlay,
                        systemImage: "play.fill"
                    )
                    .font(.system(size: ScenaTokens.FontSize.caption, weight: .semibold))
                }
                .controlSize(.small)
            }

            if isExpanded {
                showNotesDrawer
            }
        }
        .padding(.vertical, ScenaTokens.Space.rowPadV)
        .contextMenu {
            Button(isExpanded ? ScenaLocalized.podcastsHideShowNotes : ScenaLocalized.podcastsShowNotes) {
                withAnimation(ScenaTokens.Motion.subtleSnap) {
                    isExpanded.toggle()
                }
            }
            Button(episode.isPlayed ? ScenaLocalized.podcastsMarkUnplayed : ScenaLocalized.podcastsMarkPlayed) {
                store.markEpisodePlayed(!episode.isPlayed, episodeID: episode.id)
            }
            Button(ScenaLocalized.podcastsCopyEpisodeLink) {
                copyEpisodeLink()
            }
            if episode.isDownloadedLocally {
                Button(ScenaLocalized.podcastsRevealInFinder) {
                    store.revealDownloadInFinder(episodeID: episode.id)
                }
                Button(ScenaLocalized.podcastsDeleteDownload, role: .destructive) {
                    store.deleteDownload(episodeID: episode.id)
                }
            } else {
                Button(ScenaLocalized.podcastsDownload) {
                    store.downloadEpisode(episodeID: episode.id)
                }
            }
        }
    }

    private var showNotesDrawer: some View {
        let notes = episode.resolvedShowNotes
        let dateStr = PodcastTimeFormatter.formatDate(episode.pubDate)
        let durStr = PodcastTimeFormatter.formatDuration(episode.duration)
        let sizeStr = episode.isDownloadedLocally ? PodcastTimeFormatter.formatFileSize(episode.downloadedFileSizeBytes) : ""
        return VStack(alignment: .leading, spacing: ScenaTokens.Space.sm) {
            Text(notes.isEmpty ? ScenaLocalized.podcastsNoShowNotes : notes)
                .font(.system(size: ScenaTokens.FontSize.footnote))
                .foregroundStyle(notes.isEmpty ? .secondary : .primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: ScenaTokens.Space.xs) {
                Text(ScenaLocalized.podcastsChapters)
                    .font(.system(size: ScenaTokens.FontSize.caption, weight: .semibold))
                    .foregroundStyle(.secondary)
                if let chapters = episode.chapters, !chapters.isEmpty {
                    ForEach(chapters) { chapter in
                        HStack(spacing: ScenaTokens.Space.sm) {
                            Text(chapter.startSeconds.map { PodcastTimeFormatter.formatDuration($0) } ?? chapter.start)
                                .font(.system(size: ScenaTokens.FontSize.caption).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: ScenaTokens.Space.timeLabelWidth, alignment: .trailing)
                            Text(chapter.title)
                                .font(.system(size: ScenaTokens.FontSize.caption))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: ScenaTokens.Space.none)
                            if let href = chapter.href,
                               let validHref = PodcastFeedParser.validatedHTTPSURL(href) {
                                Link(destination: validHref) {
                                    Image(systemName: "arrow.up.right.square")
                                        .font(.system(size: ScenaTokens.FontSize.caption))
                                }
                                .accessibilityLabel(chapter.title)
                            }
                        }
                    }
                } else if let chaptersURL = episode.chaptersURL,
                          let validChaptersURL = PodcastFeedParser.validatedHTTPSURL(chaptersURL) {
                    Link(destination: validChaptersURL) {
                        Label(chaptersURL, systemImage: "list.bullet.rectangle")
                            .font(.system(size: ScenaTokens.FontSize.caption))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                } else {
                    Text(ScenaLocalized.podcastsNoChapters)
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: ScenaTokens.Space.md) {
                if !dateStr.isEmpty {
                    Label(dateStr, systemImage: "calendar")
                }
                if !durStr.isEmpty {
                    Label(durStr, systemImage: "clock")
                        .monospacedDigit()
                }
                if episode.isDownloadedLocally {
                    Label(
                        sizeStr.isEmpty ? ScenaLocalized.podcastsFilterDownloaded : ScenaLocalized.podcastsDownloadedWithSize(sizeStr),
                        systemImage: "arrow.down.circle.fill"
                    )
                    .foregroundStyle(Color.accentColor)
                } else if case .failed(let message) = episode.downloadState {
                    Label(message, systemImage: "exclamationmark.circle.fill")
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
            }
            .font(.system(size: ScenaTokens.FontSize.caption))
            .foregroundStyle(.secondary)

            HStack(spacing: ScenaTokens.Space.md) {
                Button {
                    store.markEpisodePlayed(!episode.isPlayed, episodeID: episode.id)
                } label: {
                    Label(
                        episode.isPlayed ? ScenaLocalized.podcastsMarkUnplayed : ScenaLocalized.podcastsMarkPlayed,
                        systemImage: episode.isPlayed ? "circle" : "checkmark.circle"
                    )
                }
                .controlSize(.small)

                Button {
                    copyEpisodeLink()
                } label: {
                    Label(ScenaLocalized.podcastsCopyEpisodeLink, systemImage: "link")
                }
                .controlSize(.small)

                if episode.isDownloadedLocally {
                    Button {
                        store.revealDownloadInFinder(episodeID: episode.id)
                    } label: {
                        Label(ScenaLocalized.podcastsRevealInFinder, systemImage: "folder")
                    }
                    .controlSize(.small)
                }

                Spacer(minLength: ScenaTokens.Space.none)
            }
        }
        .padding(ScenaTokens.Space.md)
        .background(
            Color.primary.opacity(ScenaTokens.Opacity.subtleFill * 0.6),
            in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.sm, style: .continuous)
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        .transition(.opacity)
    }

    private func copyEpisodeLink() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(episode.resolvedShareLinkURL, forType: .string)
        store.statusNotice = ScenaLocalized.podcastsCopiedEpisodeLink
    }

    @ViewBuilder
    private var downloadControl: some View {
        switch episode.downloadState {
        case .downloading(let progress):
            Button {
                store.cancelDownload(episodeID: episode.id)
            } label: {
                HStack(spacing: ScenaTokens.Space.xs) {
                    ProgressView(value: progress)
                        .controlSize(.small)
                        .frame(width: ScenaTokens.Space.timeLabelWidth)
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: ScenaTokens.FontSize.caption))
                }
            }
            .buttonStyle(.borderless)
            .help(ScenaLocalized.podcastsCancelDownload)
            .accessibilityLabel(ScenaLocalized.podcastsCancelDownload)
        case .downloaded:
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: ScenaTokens.FontSize.footnote))
                .foregroundStyle(Color.accentColor)
                .help(ScenaLocalized.podcastsFilterDownloaded)
        case .failed(let message):
            Button {
                store.downloadEpisode(episodeID: episode.id)
            } label: {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: ScenaTokens.FontSize.footnote))
                    .foregroundStyle(.orange)
            }
            .buttonStyle(.borderless)
            .disabled(PodcastFeedParser.validatedHTTPSURL(episode.audioURL) == nil)
            .help(ScenaLocalized.podcastsDownloadFailedRetry(message))
            .accessibilityLabel(ScenaLocalized.podcastsDownloadFailedRetry(message))
        case .notDownloaded:
            Button {
                store.downloadEpisode(episodeID: episode.id)
            } label: {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: ScenaTokens.FontSize.footnote))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .disabled(PodcastFeedParser.validatedHTTPSURL(episode.audioURL) == nil)
            .help(ScenaLocalized.podcastsDownload)
            .accessibilityLabel(ScenaLocalized.podcastsDownload)
        }
    }
}

private struct PodcastArtworkThumb: View {
    let urlString: String?
    let size: CGFloat
    let cornerRadius: CGFloat
    var allowLocalFixture: Bool = false

    var body: some View {
        Group {
            if allowLocalFixture,
               let urlString,
               let localURL = URL(string: urlString),
               localURL.isFileURL,
               let nsImage = NSImage(contentsOf: localURL) {
                Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFill()
            } else if let urlString, let url = PodcastFeedParser.validatedHTTPSURL(urlString) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFill()
                    default:
                        placeholder
                    }
                }
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    private var placeholder: some View {
        ZStack {
            Color.primary.opacity(ScenaTokens.Opacity.subtleFill)
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: ScenaTokens.FontSize.headline))
                .foregroundStyle(.secondary)
        }
    }
}

private struct AddPodcastFeedSheet: View {
    @Bindable var store: PodcastStore
    let onClose: () -> Void

    @State private var feedURLDraft = ""
    @State private var directoryQuery = ""
    @State private var errorMessage: String?
    @State private var isSubmitting = false

    var body: some View {
        VStack(alignment: .leading, spacing: ScenaTokens.Space.md) {
            Text(ScenaLocalized.podcastsAddFeedTitle)
                .font(.system(size: ScenaTokens.FontSize.headline, weight: .semibold))

            HStack(spacing: ScenaTokens.Space.sm) {
                TextField(ScenaLocalized.podcastsFeedURLPlaceholder, text: $feedURLDraft)
                    .textFieldStyle(.roundedBorder)
                Button(ScenaLocalized.podcastsSubscribe) {
                    subscribeDraft()
                }
                .disabled(feedURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmitting)
                .adaptiveGlassButton(prominent: true)
            }

            Toggle(isOn: $store.allowHttpPodcastFeeds) {
                VStack(alignment: .leading, spacing: ScenaTokens.Space.none) {
                    Text(ScenaLocalized.podcastsAllowHttpFeeds)
                        .font(.system(size: ScenaTokens.FontSize.footnote))
                    Text(ScenaLocalized.podcastsAllowHttpFeedsDesc)
                        .font(.system(size: ScenaTokens.FontSize.caption))
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: ScenaTokens.Space.sm) {
                TextField(ScenaLocalized.podcastsSearchPlaceholder, text: $directoryQuery)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        Task { await store.searchITunes(query: directoryQuery) }
                    }
                Button(ScenaLocalized.podcastsSearch) {
                    Task { await store.searchITunes(query: directoryQuery) }
                }
                .disabled(directoryQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.isSearching)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: ScenaTokens.FontSize.caption))
                    .foregroundStyle(.red)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: ScenaTokens.Space.sm) {
                    if !store.searchResults.isEmpty {
                        ForEach(store.searchResults) { item in
                            starterOrResultRow(
                                title: item.title,
                                subtitle: item.author,
                                feedURL: item.feedURL,
                                artworkURL: item.artworkURL
                            )
                        }
                    }

                    Text(ScenaLocalized.podcastsCurated)
                        .font(.system(size: ScenaTokens.FontSize.caption, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.top, ScenaTokens.Space.xs)

                    ForEach(PodcastStore.curatedStarterFeeds) { starter in
                        starterOrResultRow(
                            title: starter.title,
                            subtitle: "\(starter.author) · \(starter.category)",
                            feedURL: starter.feedURL,
                            artworkURL: nil
                        )
                    }
                }
            }

            HStack {
                Spacer()
                Button(ScenaLocalized.pluginsDone, action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(ScenaTokens.Space.lg)
        .frame(
            minWidth: ScenaTokens.Space.podcastSheetWidth,
            idealWidth: ScenaTokens.Space.podcastSheetWidth,
            minHeight: ScenaTokens.Space.podcastSheetHeight,
            idealHeight: ScenaTokens.Space.podcastSheetHeight
        )
    }

    private func starterOrResultRow(title: String, subtitle: String, feedURL: String, artworkURL: String?) -> some View {
        let subscribed = store.isSubscribed(feedURL: feedURL)
        return HStack(spacing: ScenaTokens.Space.sm) {
            PodcastArtworkThumb(
                urlString: artworkURL,
                size: ScenaTokens.Space.controlLg,
                cornerRadius: ScenaTokens.Radius.sm
            )
            VStack(alignment: .leading, spacing: ScenaTokens.Space.none) {
                Text(title)
                    .font(.system(size: ScenaTokens.FontSize.footnote, weight: .medium))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: ScenaTokens.FontSize.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if subscribed {
                Text(ScenaLocalized.podcastsSubscribed)
                    .font(.system(size: ScenaTokens.FontSize.caption, weight: .medium))
                    .foregroundStyle(.secondary)
            } else {
                Button(ScenaLocalized.podcastsSubscribe) {
                    subscribeURL(feedURL)
                }
                .controlSize(.small)
                .disabled(isSubmitting)
            }
        }
        .padding(.vertical, ScenaTokens.Space.badgePadV)
    }

    private func subscribeDraft() {
        subscribeURL(feedURLDraft.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func subscribeURL(_ raw: String) {
        errorMessage = nil
        isSubmitting = true
        Task {
            defer { isSubmitting = false }
            do {
                _ = try await store.subscribe(feedURL: raw)
                onClose()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

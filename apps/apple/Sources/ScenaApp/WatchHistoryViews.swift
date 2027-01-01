import AppKit
import AVFoundation
import ImageIO
import RatingsCore
import ScenaDesignSystem
import ScenaEngine
import SwiftUI
import UniformTypeIdentifiers
import WebChannelCore

/// Shared in-memory thumbnail cache preventing synchronous disk reads inside SwiftUI `body`.
@MainActor
final class WatchHistoryThumbnailCache {
    static let shared = WatchHistoryThumbnailCache()
    private let cache = NSCache<NSString, NSImage>()

    private init() {
        cache.countLimit = 128
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    func image(for url: URL, revision: Int) -> NSImage? {
        let key = "\(url.path)#\(revision)" as NSString
        return cache.object(forKey: key)
    }

    func loadImage(from url: URL, revision: Int) async -> NSImage? {
        let key = "\(url.path)#\(revision)" as NSString
        if let hit = cache.object(forKey: key) {
            return hit
        }
        let path = url.path
        let loaded = await Task.detached(priority: .utility) { () -> NSImage? in
            let fileURL = URL(fileURLWithPath: path)
            guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 480,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                    ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                return nil
            }
            return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        }.value
        if let loaded {
            let cost: Int
            if let rep = loaded.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
                cost = rep.pixelsWide * rep.pixelsHigh * 4
            } else {
                cost = max(1, Int(loaded.size.width * loaded.size.height * 4))
            }
            cache.setObject(loaded, forKey: key, cost: cost)
        }
        return loaded
    }

    func clear() {
        cache.removeAllObjects()
    }
}

extension WatchHistoryEntry {
    var localizedSourceBadgeLabel: String {
        switch sourceKind {
        case .local:
            return ScenaLocalized.historyLocalSource
        case .url:
            return ScenaLocalized.historyURLSource
        case .tubeWall:
            return ScenaLocalized.historyTubeWallSource
        case .webChannel:
            return sourceBadgeLabel
        }
    }
}

/// Pure off-main thumbnail helper generating PNG bytes from local media (video frame or embedded audio cover art).
enum WatchHistoryThumbnailer {
    nonisolated static let audioArtworkExtensions: Set<String> = ["mp3", "m4a", "m4b", "flac", "aac", "wav", "aiff", "caf", "alac"]

    nonisolated static func generatePNGData(url: URL, preferredSeconds: Double?) async -> Data? {
        guard url.isFileURL else { return nil }
        let asset = ScenaAVAssetFactory.makeAsset(url: url)
        let ext = url.pathExtension.lowercased()
        if audioArtworkExtensions.contains(ext) {
            if let art = await extractEmbeddedArtworkPNG(from: asset) {
                return art
            }
        }
        var targetSec = preferredSeconds ?? 2.0
        if let duration = try? await asset.load(.duration), duration.seconds.isFinite, duration.seconds > 0 {
            if let preferredSeconds, preferredSeconds > 1.0, preferredSeconds < duration.seconds - 0.5 {
                targetSec = preferredSeconds
            } else {
                targetSec = min(max(1.0, duration.seconds * 0.2), max(0.5, duration.seconds - 0.5))
            }
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 270)
        let cmTime = CMTime(seconds: max(0, targetSec), preferredTimescale: 600)
        let framePNG: Data? = await withCheckedContinuation { continuation in
            generator.generateCGImageAsynchronously(for: cmTime) { cgImage, _, _ in
                guard let cgImage else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: encodePNG(from: cgImage))
            }
        }
        if let framePNG {
            return framePNG
        }
        if let embedded = await extractEmbeddedArtworkPNG(from: asset) {
            return embedded
        }
        // Fall back to bounded local-file-only ffmpeg (-protocol_whitelist file) for MKV/WebM.
        return await FFmpegFrameExtractor.extractPNGData(
            fileURL: url,
            atSeconds: max(0, targetSec),
            maxWidth: 480
        )
    }

    nonisolated static func extractEmbeddedArtworkPNG(from asset: AVAsset) async -> Data? {
        if let common = try? await asset.load(.commonMetadata) {
            let items = AVMetadataItem.metadataItems(from: common, filteredByIdentifier: .commonIdentifierArtwork)
            for item in items {
                if let raw = try? await item.load(.dataValue), let png = transcodeArtworkToPNG(raw) {
                    return png
                }
            }
        }
        if let formats = try? await asset.load(.availableMetadataFormats) {
            for format in formats {
                guard let items = try? await asset.loadMetadata(for: format) else { continue }
                let artItems = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork)
                for item in artItems {
                    if let raw = try? await item.load(.dataValue), let png = transcodeArtworkToPNG(raw) {
                        return png
                    }
                }
            }
        }
        return nil
    }

    nonisolated static func transcodeArtworkToPNG(_ data: Data, maxPixelSize: Int = 480) -> Data? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize),
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        return encodePNG(from: cgImage)
    }

    nonisolated private static func encodePNG(from cgImage: CGImage) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            out,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            return nil
        }
        return out as Data
    }
}

public struct WatchHistoryShelfView: View {
    @Bindable var app: AppModel

    public init(app: AppModel) {
        self.app = app
    }

    public var body: some View {
        let items = Array(app.visibleWatchHistoryEntries.prefix(12))
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: ScenaTokens.Space.md) {
                HStack(alignment: .firstTextBaseline, spacing: ScenaTokens.Space.sm) {
                    Text(ScenaLocalized.navRecentlyWatched)
                        .font(.system(size: ScenaTokens.FontSize.title, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("\(app.visibleWatchHistoryEntries.count)")
                        .font(.system(size: ScenaTokens.FontSize.footnote).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: ScenaTokens.Space.base) {
                        ForEach(items) { entry in
                            WatchHistoryCardView(app: app, entry: entry, fixedCardWidth: true)
                        }
                    }
                    .padding(.vertical, ScenaTokens.Space.badgePadV)
                }
            }
        }
    }
}

public struct RecentlyWatchedView: View {
    @Bindable var app: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var searchQuery: String = ""
    @State private var isSearchPresented = false
    @State private var confirmClearHistory = false
    @State private var selectedDomain: EnjoyMediaDomain = .all

    public init(app: AppModel) {
        self.app = app
    }

    private let columns: [GridItem] = [
        GridItem(
            .adaptive(
                minimum: ScenaTokens.Space.cardMinWidth,
                maximum: ScenaTokens.Space.cardMaxWidth
            ),
            spacing: ScenaTokens.Space.base
        )
    ]

    private func domain(for entry: WatchHistoryEntry) -> EnjoyMediaDomain {
        let category = entry.sourceKind == .webChannel
            ? app.webChannelDescriptor(for: entry.sourcePluginID)?.resolvedCategory
            : nil
        return EnjoyMediaDomain.classify(entry: entry, channelCategory: category)
    }

    private var domainCounts: [EnjoyMediaDomain: Int] {
        let visible = app.visibleWatchHistoryEntries
        var counts: [EnjoyMediaDomain: Int] = [.all: visible.count]
        for entry in visible {
            counts[domain(for: entry), default: 0] += 1
        }
        return counts
    }

    private var filteredEntries: [WatchHistoryEntry] {
        let visible = app.visibleWatchHistoryEntries
        let scoped = selectedDomain == .all
            ? visible
            : visible.filter { domain(for: $0) == selectedDomain }
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return scoped }
        return scoped.filter { entry in
            entry.title.localizedCaseInsensitiveContains(trimmed)
                || (entry.subtitle?.localizedCaseInsensitiveContains(trimmed) == true)
                || entry.sourceBadgeLabel.localizedCaseInsensitiveContains(trimmed)
        }
    }

    public var body: some View {
        ZStack {
            ScenaTokens.Palette.canvasBackground(for: colorScheme)
                .ignoresSafeArea()

            if app.visibleWatchHistoryEntries.isEmpty {
                ContentUnavailableView {
                    Label(ScenaLocalized.historyEmptyTitle, systemImage: "clock.arrow.circlepath")
                } description: {
                    Text(ScenaLocalized.historyEmptySubtitle)
                } actions: {
                    Button(ScenaLocalized.actionOpenFile) {
                        app.promptOpenFile()
                    }
                    .adaptiveGlassButton(prominent: true)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: ScenaTokens.Space.none) {
                    EnjoyDomainFilterStrip(selectedDomain: $selectedDomain, counts: domainCounts)

                    if filteredEntries.isEmpty {
                        if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            ContentUnavailableView.search(text: searchQuery)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            ContentUnavailableView {
                                Label(
                                    ScenaLocalized.historyFilterEmpty(selectedDomain.title),
                                    systemImage: selectedDomain.systemImage
                                )
                            } actions: {
                                Button(ScenaLocalized.historyFilterAll) {
                                    selectedDomain = .all
                                }
                                .adaptiveGlassButton(prominent: true)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    } else {
                        ScrollView {
                            LazyVGrid(columns: columns, spacing: ScenaTokens.Space.base) {
                                ForEach(filteredEntries) { entry in
                                    WatchHistoryCardView(app: app, entry: entry, fixedCardWidth: false)
                                }
                            }
                            .padding(ScenaTokens.Space.lg)
                        }
                        .softTopScrollEdge()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .searchable(text: $searchQuery, isPresented: $isSearchPresented, placement: .toolbar, prompt: ScenaLocalized.historySearchPlaceholder)
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("ScenaFocusSearch"))) { _ in
            isSearchPresented = true
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(role: .destructive) {
                    confirmClearHistory = true
                } label: {
                    Label(ScenaLocalized.toolbarClearHistory, systemImage: "trash")
                }
                .disabled(app.visibleWatchHistoryEntries.isEmpty)
                .help(ScenaLocalized.settingsClearHistory)
                .accessibilityLabel(ScenaLocalized.settingsClearHistoryAction)
            }
        }
        .alert(ScenaLocalized.settingsClearHistoryConfirmTitle, isPresented: $confirmClearHistory) {
            Button(ScenaLocalized.settingsClearHistoryAction, role: .destructive) {
                WatchHistoryThumbnailCache.shared.clear()
                app.clearAllWatchHistory()
                app.libraryPlugin.store.refreshFromHost()
            }
            Button(ScenaLocalized.openURLCancel, role: .cancel) {}
        } message: {
            Text(ScenaLocalized.settingsClearHistoryConfirmMessage)
        }
    }
}

private struct WatchHistoryCardView: View {
    @Bindable var app: AppModel
    let entry: WatchHistoryEntry
    let fixedCardWidth: Bool
    @Environment(\.colorScheme) private var colorScheme
    @State private var loadedLocalImage: NSImage?
    @State private var isLocalFileMissing = false

    private var thumbnailCacheKey: String {
        let rev = app.watchHistoryStore.thumbnailRevision
        return "\(entry.id)|\(entry.artworkPathOrURL ?? "")|\(rev)"
    }

    var body: some View {
        Button {
            app.resumeHistoryEntry(entry)
        } label: {
            VStack(alignment: .leading, spacing: ScenaTokens.Space.sm) {
                posterContainer
                    .clipShape(RoundedRectangle(cornerRadius: ScenaTokens.Radius.md))

                VStack(alignment: .leading, spacing: ScenaTokens.Space.badgePadV) {
                    Text(entry.title)
                        .font(.system(size: ScenaTokens.FontSize.headline, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    HStack(spacing: ScenaTokens.Space.xs) {
                        Text(metadataLine)
                            .font(.system(size: ScenaTokens.FontSize.caption))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: ScenaTokens.Space.none)
                        Text(Self.compactRelativeTime(for: entry.lastWatchedAt))
                            .font(.system(size: ScenaTokens.FontSize.caption).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(ScenaTokens.Space.sm)
            .frame(width: fixedCardWidth ? ScenaTokens.Space.historyCardWidth : nil)
            .background(
                ScenaTokens.Palette.cardSurface(for: colorScheme),
                in: RoundedRectangle(cornerRadius: ScenaTokens.Radius.md)
            )
            .overlay(
                RoundedRectangle(cornerRadius: ScenaTokens.Radius.md)
                    .strokeBorder(
                        ScenaTokens.Palette.separator.opacity(ScenaTokens.Opacity.cardStroke),
                        lineWidth: ScenaTokens.Space.strokeThin
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task(id: entry.id) {
            await app.resolveHistoryEntryRatingAndPoster(for: entry)
        }
        .task(id: thumbnailCacheKey) {
            if entry.isLocalFile {
                let path = entry.resumeTarget
                let exists = await Task.detached(priority: .utility) {
                    FileManager.default.fileExists(atPath: path)
                }.value
                if !Task.isCancelled {
                    isLocalFileMissing = !exists
                }
            } else {
                isLocalFileMissing = false
            }
            let rev = app.watchHistoryStore.thumbnailRevision
            guard let url = app.watchHistoryStore.cachedThumbnailURL(for: entry) else {
                loadedLocalImage = nil
                return
            }
            if let hit = WatchHistoryThumbnailCache.shared.image(for: url, revision: rev) {
                loadedLocalImage = hit
                return
            }
            let image = await WatchHistoryThumbnailCache.shared.loadImage(from: url, revision: rev)
            if !Task.isCancelled {
                loadedLocalImage = image
            }
        }
        .contextMenu {
            Section {
                Button {
                    app.resumeHistoryEntry(entry)
                } label: {
                    Label(ScenaLocalized.historyResume, systemImage: "play.fill")
                }

                if entry.isLocalFile {
                    Button {
                        app.revealHistoryEntryInFinder(entry)
                    } label: {
                        Label(ScenaLocalized.historyRevealInFinder, systemImage: "folder")
                    }
                    .disabled(isLocalFileMissing)

                    Button {
                        app.hideFolderFromHistory(for: entry)
                    } label: {
                        Label(ScenaLocalized.historyHideFolder, systemImage: "eye.slash")
                    }
                }
            }

            Section {
                Button(role: .destructive) {
                    app.removeHistoryEntry(id: entry.id)
                } label: {
                    Label(ScenaLocalized.historyRemove, systemImage: "trash")
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(cardAccessibilityLabel)
    }

    private var cardAccessibilityLabel: String {
        if let rating = primaryHistoryRating {
            return "\(entry.title), \(entry.localizedSourceBadgeLabel), \(rating.label)"
        }
        return "\(entry.title), \(entry.localizedSourceBadgeLabel)"
    }

    private var primaryHistoryRating: RatingDisplayEntry? {
        guard let first = app.historyRatingsByEntryID[entry.id]?.orderedEntries.first(where: { !$0.isSearchFallback }),
              first.value != nil else {
            return nil
        }
        return first
    }

    private var cardPosterHeight: CGFloat {
        fixedCardWidth ? ScenaTokens.Space.historyCardHeight : ScenaTokens.Space.posterHeight
    }

    private var posterContainer: some View {
        Color.clear
            .frame(height: cardPosterHeight)
            .frame(maxWidth: .infinity)
            .overlay {
                posterArtwork
            }
            .overlay(alignment: .topLeading) {
                if entry.sourceKind != .webChannel {
                    Text(isLocalFileMissing ? ScenaLocalized.historyMissing : entry.localizedSourceBadgeLabel)
                        .font(.system(size: ScenaTokens.FontSize.wallMicro, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, ScenaTokens.Space.badgePadH)
                        .padding(.vertical, ScenaTokens.Space.badgePadV)
                        .background(
                            isLocalFileMissing ? Color.orange.opacity(ScenaTokens.Opacity.overlayBackdrop) : Color.black.opacity(ScenaTokens.Opacity.overlayBackdrop),
                            in: Capsule()
                        )
                        .padding(ScenaTokens.Space.sm)
                }
            }
            .overlay(alignment: .topTrailing) {
                historyRatingBadge
            }
            .overlay(alignment: .bottom) {
                posterBottomOverlay
            }
            .clipped()
    }

    @ViewBuilder
    private var historyRatingBadge: some View {
        if let rating = primaryHistoryRating, let value = rating.value {
            HStack(spacing: ScenaTokens.Space.xs) {
                if let image = ChannelSymbolLoader.shared.templateImage(
                    named: rating.source.rawValue,
                    side: ScenaTokens.Space.faviconSize
                ) {
                    Image(nsImage: image)
                        .renderingMode(.template)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: ScenaTokens.FontSize.osd, height: ScenaTokens.FontSize.osd)
                        .accessibilityHidden(true)
                }
                Text(String(format: "%.1f", value))
                    .font(.system(size: ScenaTokens.FontSize.caption, weight: .semibold).monospacedDigit())
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, ScenaTokens.Space.badgePadH)
            .padding(.vertical, ScenaTokens.Space.badgePadV)
            .background(
                Color.black.opacity(ScenaTokens.Opacity.overlayBackdrop),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        Color.white.opacity(ScenaTokens.Opacity.cardStroke),
                        lineWidth: ScenaTokens.Space.strokeHairline
                    )
            )
            .padding(ScenaTokens.Space.sm)
            .accessibilityLabel(rating.label)
        }
    }

    @ViewBuilder
    private var posterBottomOverlay: some View {
        if let progress = entry.progress {
            GeometryReader { proxy in
                let barWidth = max(ScenaTokens.Space.xs, proxy.size.width * progress)
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(Color.black.opacity(ScenaTokens.Opacity.overlayBackdrop))
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: barWidth)
                }
            }
            .frame(height: ScenaTokens.Space.xs)
        } else if entry.sourceKind == .webChannel {
            HStack {
                Text("\(ScenaLocalized.historyResumeOn) \(entry.localizedSourceBadgeLabel)")
                    .font(.system(size: ScenaTokens.FontSize.wallMicro, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, ScenaTokens.Space.badgePadH)
                    .padding(.vertical, ScenaTokens.Space.badgePadV)
                    .background(
                        Color.black.opacity(ScenaTokens.Opacity.overlayBackdrop),
                        in: Capsule()
                    )
                Spacer()
            }
            .padding(ScenaTokens.Space.sm)
        }
    }

    private var resolvedCoverAspect: WebChannelCoverAspect {
        if let raw = entry.coverAspect?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let parsed = WebChannelCoverAspect(rawValue: raw) {
            return parsed
        }
        if let descriptor = app.webChannelDescriptor(for: entry.sourcePluginID) {
            return descriptor.resolvedRecentlyEnjoyed.coverAspect
        }
        if let localImage = loadedLocalImage {
            if localImage.size.height > localImage.size.width * 1.15 {
                return .poster
            }
            if localImage.size.width > 0 && abs(localImage.size.width - localImage.size.height) / max(localImage.size.width, localImage.size.height) < 0.15 {
                return .square
            }
        }
        return .landscape
    }

    private func framedInsetArtwork(image: Image, ratio: CGFloat, cornerRadius: CGFloat) -> some View {
        ScenaTokens.Palette.cinemaStage
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                image
                    .resizable()
                    .scaledToFill()
                    .blur(radius: ScenaTokens.Shadow.md + ScenaTokens.Space.xs)
                    .opacity(ScenaTokens.Opacity.wallScrim)
            }
            .clipped()
            .overlay {
                Color.clear
                    .aspectRatio(ratio, contentMode: .fit)
                    .overlay {
                        image
                            .resizable()
                            .scaledToFill()
                    }
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius)
                            .strokeBorder(
                                Color.white.opacity(ScenaTokens.Opacity.cardStroke),
                                lineWidth: ScenaTokens.Space.strokeHairline
                            )
                    )
                    .shadow(
                        color: Color.black.opacity(ScenaTokens.Opacity.overlayBackdrop),
                        radius: ScenaTokens.Shadow.md,
                        y: ScenaTokens.Shadow.sm
                    )
                    .padding(.vertical, ScenaTokens.Space.xs)
            }
    }

    @ViewBuilder
    private func framedArtwork(image: Image, aspect: WebChannelCoverAspect) -> some View {
        switch aspect {
        case .landscape:
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    image
                        .resizable()
                        .scaledToFill()
                }
                .clipped()
        case .poster:
            framedInsetArtwork(
                image: image,
                ratio: 2.0 / 3.0,
                cornerRadius: ScenaTokens.Radius.xs
            )
        case .square:
            framedInsetArtwork(
                image: image,
                ratio: 1.0,
                cornerRadius: ScenaTokens.Radius.sm
            )
        }
    }

    @ViewBuilder
    private var posterArtwork: some View {
        let aspect = resolvedCoverAspect
        if let localImage = loadedLocalImage {
            framedArtwork(image: Image(nsImage: localImage), aspect: aspect)
        } else if let remoteURL = entry.remoteArtworkURL {
            AsyncImage(url: remoteURL) { phase in
                switch phase {
                case .success(let image):
                    framedArtwork(image: image, aspect: aspect)
                default:
                    monogramFallback
                }
            }
        } else {
            monogramFallback
        }
    }

    private var monogramFallback: some View {
        let descriptor = app.webChannelDescriptor(for: entry.sourcePluginID)
        let pluginDir = app.webChannelPluginDirectoryURL(for: entry.sourcePluginID)
        let channelSymbol = ChannelSymbolLoader.shared.symbol(
            forChannelID: descriptor?.id ?? entry.sourcePluginID,
            homeURL: descriptor?.homeURL,
            pluginDirectoryURL: pluginDir
        )

        return ZStack {
            LinearGradient(
                colors: [
                    ScenaTokens.Palette.obsidianChrome,
                    ScenaTokens.Palette.obsidianSurface,
                    ScenaTokens.Palette.cinemaStage
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [
                    Color.white.opacity(ScenaTokens.Opacity.subtleFill),
                    Color.white.opacity(ScenaTokens.Opacity.chromeHidden)
                ],
                center: .center,
                startRadius: ScenaTokens.Space.none,
                endRadius: fixedCardWidth ? ScenaTokens.Space.historyCardHeight : ScenaTokens.Space.posterHeight
            )
            if entry.sourceKind == .webChannel {
                ChannelIconBadge.history(
                    symbol: channelSymbol,
                    systemImage: descriptor?.systemImage ?? "play.tv"
                )
                .environment(\.colorScheme, .dark)
                .shadow(color: Color.black.opacity(ScenaTokens.Opacity.wallScrim), radius: ScenaTokens.Shadow.md, y: ScenaTokens.Shadow.sm)
            } else {
                Image(systemName: entry.sourceKind == .tubeWall ? "square.grid.3x3.fill" : (entry.sourceKind == .url ? "globe" : "play.rectangle.fill"))
                    .font(.system(size: ScenaTokens.Space.controlMd))
                    .foregroundStyle(Color.white.opacity(ScenaTokens.Opacity.wallMutedDim))
                    .accessibilityHidden(true)
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: ScenaTokens.Radius.md)
                .strokeBorder(
                    Color.white.opacity(ScenaTokens.Opacity.cardStroke),
                    lineWidth: ScenaTokens.Space.strokeHairline
                )
        )
        .onAppear {
            if entry.sourceKind == .webChannel {
                ChannelSymbolLoader.shared.ensureExternalSymbolLoaded(for: pluginDir)
            }
        }
    }

    private var metadataLine: String {
        if let pos = entry.positionSeconds, let dur = entry.durationSeconds, dur > 0 {
            return "\(TimeFormatter.clockString(pos)) / \(TimeFormatter.clockString(dur))"
        }
        if let sub = entry.subtitle, !sub.isEmpty {
            return sub
        }
        return entry.localizedSourceBadgeLabel
    }

    private static func compactRelativeTime(for date: Date, now: Date = Date()) -> String {
        let elapsed = max(0, Int(now.timeIntervalSince(date)))
        if elapsed < 60 {
            return ScenaLocalized.historyJustNow
        }
        let minutes = elapsed / 60
        if minutes < 60 {
            return ScenaLocalized.historyMinutesAgo(minutes)
        }
        let hours = minutes / 60
        if hours < 24 {
            return ScenaLocalized.historyHoursAgo(hours)
        }
        let days = hours / 24
        if days < 7 {
            return ScenaLocalized.historyDaysAgo(days)
        }
        let weeks = days / 7
        return ScenaLocalized.historyWeeksAgo(weeks)
    }
}

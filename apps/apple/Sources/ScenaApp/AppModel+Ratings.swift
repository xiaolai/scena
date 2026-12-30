import AppKit
import Foundation
import LibraryPlugin
import RatingsCore
import ScenaDesignSystem
import ScenaEngine
import ScenaPluginSDK
import StreamingChannelsPlugin
import WebChannelCore

public extension RatingDisplayPayload {
    func toPillItems(fallbackSearchLabel: String = ScenaLocalized.ratingsSearchOnDouban) -> [RatingPillItem] {
        orderedEntries.map { entry in
            RatingPillItem(
                id: entry.id,
                badgeText: entry.label,
                votesText: RatingPillItem.formattedVotes(entry.votes),
                url: entry.url,
                isFallback: entry.isSearchFallback,
                accessibilityText: entry.isSearchFallback ? fallbackSearchLabel : entry.label,
                symbolKey: entry.source.rawValue
            )
        }
    }
}

extension AppModel {
    public static let imdbPluginID = "com.scenaplayer.plugin.imdb"
    public static let imdbAutoRefreshWeeklyDefaultsKey = "ratings.imdbAutoRefreshWeekly"
    public static let doubanPoliteLookupDefaultsKey = "ratings.doubanPoliteLookupEnabled"
    public static let doubanEndpointDefaultsKey = "ratings.doubanAuthorizedEndpoint"
    public static let showDoubanInToolbarDefaultsKey = "ratings.showDoubanInToolbar"

    public var activeWebChannelRating: RatingDisplayPayload? {
        guard case .webChannel(let pluginID) = workspaceMode,
              !isChannelSecret(pluginID),
              let descriptor = activeWebChannelDescriptor,
              descriptor.resolvedCategory != .music,
              descriptor.resolvedCategory != .reading else {
            return nil
        }
        return webChannelRatingsByChannelID[pluginID]
    }

    public var activeWebChannelMediaIdentity: WebChannelMediaIdentity? {
        guard case .webChannel(let pluginID) = workspaceMode,
              !isChannelSecret(pluginID),
              let descriptor = activeWebChannelDescriptor,
              descriptor.resolvedCategory != .music,
              descriptor.resolvedCategory != .reading else {
            return nil
        }
        return activeWebChannelState?.mediaIdentity
    }

    public var activeWebChannelAvailability: WatchAvailabilityResult? {
        guard case .webChannel(let pluginID) = workspaceMode,
              let identity = activeWebChannelMediaIdentity else {
            return nil
        }
        let remote = webChannelAvailabilityByChannelID[pluginID]
            ?? WatchAvailabilityResult.empty()
        var merged = remote.providers
        if let localMatch = matchingLocalMediaItem(for: identity) {
            merged.insert(
                WatchAvailabilityProvider(
                    id: "local-\(localMatch.id)",
                    name: ScenaLocalized.availabilityLocalMedia,
                    offerKind: .local,
                    localItemID: localMatch.id
                ),
                at: 0
            )
        }
        let deduped = StreamingProviderMapper.deduplicateAndSort(merged)
        let source: String
        if deduped.contains(where: { $0.offerKind == .local }) && remote.source != "none" {
            source = "local+\(remote.source)"
        } else if deduped.contains(where: { $0.offerKind == .local }) {
            source = "local"
        } else {
            source = remote.source
        }
        return WatchAvailabilityResult(
            regionCode: remote.regionCode,
            providers: deduped,
            source: source,
            attribution: remote.attribution
        )
    }

    public var hasDoubanToken: Bool {
        _ = doubanTokenRevision
        return doubanSecretStore.get(account: KeychainSecretStore.doubanTokenAccount) != nil
    }

    public var isTMDbConfigured: Bool {
        _ = libraryPlugin.store.tmdbRevision
        return ratingsService.tmdbClient?.isConfigured == true || libraryPlugin.store.tmdbClientStatus != .disabled
    }

    func setupRatingsWiring() {
        libraryPlugin.store.ratingsService = ratingsService
        if let sharedTMDb = ratingsService.tmdbClient {
            libraryPlugin.store.tmdbClient = sharedTMDb
        }
        libraryPlugin.store.onOpenRatingURL = { [weak self] url in
            self?.openRatingURL(url)
        }
        libraryPlugin.store.onOpenAvailabilityProvider = { [weak self] provider in
            self?.openAvailabilityProvider(provider)
        }
        libraryPlugin.store.isChannelPluginEnabled = { [weak self] pluginID in
            self?.pluginManager.isEnabled(pluginID) == true
        }
        webChannelPool.onOpenIMDbIndexSettings = { [weak self] in
            self?.selectedSettingsTab = .general
            self?.shouldOpenSettingsOnLaunch = true
        }
        webChannelPool.onOpenPosterIMDb = { [weak self] url in
            self?.routeRatingURL(url)
        }
        webChannelPool.onMediaIdentityChanged = { [weak self] channelID, identity in
            self?.handleWebChannelMediaIdentity(channelID: channelID, identity: identity)
        }
        Task { [weak self] in
            await self?.refreshRatingsStatus()
            await self?.maybeAutoRefreshIMDbWeekly()
        }
    }

    public func setShowDoubanInToolbar(_ enabled: Bool) {
        showDoubanInToolbar = enabled
        userDefaults.set(enabled, forKey: Self.showDoubanInToolbarDefaultsKey)
    }

    public func openRatingURL(_ url: URL) {
        guard let safeURL = RatingPillView.validatedRatingURL(url) else { return }
        routeRatingURL(safeURL)
    }

    private func routeRatingURL(_ safeURL: URL) {
        if safeURL.host?.lowercased() == "www.imdb.com",
           isWebChannelsMasterEnabled,
           webChannelsPlugin.catalogStore.isChannelEnabled(Self.imdbPluginID),
           isChannelVisible(Self.imdbPluginID),
           let channel = webChannelsPlugin.catalogStore.channel(id: Self.imdbPluginID) {
            selectWebChannel(pluginID: channel.id)
            if webChannelPool.navigate(channelID: channel.descriptor.id, to: safeURL, descriptor: channel.descriptor) {
                return
            }
        }
        NSWorkspace.shared.open(safeURL)
    }

    public func openAvailabilityProvider(_ provider: WatchAvailabilityProvider) {
        if provider.offerKind == .local {
            guard let itemID = provider.localItemID,
                  let item = libraryPlugin.store.items.first(where: { $0.id == itemID }),
                  !watchHistoryStore.isPathHidden(item.url.path) else {
                return
            }
            libraryPlugin.store.openItem(item)
            return
        }
        if let pluginID = provider.scenaChannelPluginID,
           isWebChannelsMasterEnabled,
           webChannelsPlugin.catalogStore.isChannelEnabled(pluginID),
           isChannelVisible(pluginID),
           let channel = webChannelsPlugin.catalogStore.channel(id: pluginID) {
            let descriptor = channel.descriptor
            selectWebChannel(pluginID: pluginID)
            if let url = provider.webURL,
               webChannelPool.navigate(channelID: descriptor.id, to: url, descriptor: descriptor) {
                return
            }
            let title = activeWebChannelMediaIdentity?.showTitle ?? activeWebChannelMediaIdentity?.title
            if let searchURL = StreamingProviderMapper.searchURL(forChannelPluginID: pluginID, title: title),
               webChannelPool.navigate(channelID: descriptor.id, to: searchURL, descriptor: descriptor) {
                return
            }
            if let homeURL = descriptor.effectiveHomeURL(selectedRegionID: webChannelPool.state(for: descriptor).activeRegionID) {
                _ = webChannelPool.navigate(channelID: descriptor.id, to: homeURL, descriptor: descriptor)
            }
            return
        }
        if let safeURL = provider.webURL.flatMap({ MediaIdentityNormalizer.validatedHTTPSURL($0.absoluteString) }) {
            NSWorkspace.shared.open(safeURL)
        }
    }

    public func matchingLocalMediaItem(for identity: WebChannelMediaIdentity) -> LibraryVideoItem? {
        let items = libraryPlugin.store.items.filter { !watchHistoryStore.isPathHidden($0.url.path) }
        if let targetIMDb = identity.imdbID?.lowercased(), !targetIMDb.isEmpty {
            if let hit = items.first(where: { $0.imdbID?.lowercased() == targetIMDb }) {
                return hit
            }
        }
        let targetTitle = MediaIdentityNormalizer.normalize(identity.showTitle ?? identity.title)
        guard !targetTitle.isEmpty else { return nil }
        return items.first { item in
            let candidateTitle = MediaIdentityNormalizer.normalize(item.parsedKind == .episode ? (item.showTitle ?? item.displayTitle) : item.displayTitle)
            guard candidateTitle == targetTitle else { return false }
            if let targetYear = identity.year, let itemYear = item.year {
                return abs(targetYear - itemYear) <= 1
            }
            return true
        }
    }

    public func refreshRatingsStatus() async {
        let st = await ratingsService.imdbStatus()
        let breaker = await ratingsService.doubanBreakerUntil()
        imdbDatabaseStatus = st
        doubanBreakerUntil = breaker
    }

    public func refreshIMDbRatings(force: Bool = false) async {
        guard !isRefreshingIMDb else { return }
        isRefreshingIMDb = true
        imdbRefreshFeedback = nil
        imdbRefreshIsError = false
        defer { isRefreshingIMDb = false }
        do {
            let result = try await ratingsService.refreshIMDb(force: force)
            await refreshRatingsStatus()
            if result.status == .upToDate {
                imdbRefreshFeedback = ScenaLocalized.settingsRatingsIMDbUpToDate
            } else {
                imdbRefreshFeedback = ScenaLocalized.settingsRatingsIMDbUpdated(result.rowCount)
                await webChannelPool.refreshNetflixPosterRatings()
                // Re-resolve active channel rating immediately after index swap.
                if case .webChannel(let channelID) = workspaceMode,
                   let identity = activeWebChannelState?.mediaIdentity {
                    handleWebChannelMediaIdentity(channelID: channelID, identity: identity)
                }
                libraryPlugin.store.ratingsRevision += 1
            }
        } catch {
            imdbRefreshIsError = true
            imdbRefreshFeedback = error.localizedDescription
        }
    }

    public func maybeAutoRefreshIMDbWeekly() async {
        guard imdbAutoRefreshWeekly else { return }
        guard let result = try? await ratingsService.refreshIMDbIfAutoDue(enabled: true) else { return }
        await refreshRatingsStatus()
        if result.status == .updated {
            await webChannelPool.refreshNetflixPosterRatings()
            libraryPlugin.store.ratingsRevision += 1
        }
    }

    public func setIMDbAutoRefreshWeekly(_ enabled: Bool) {
        imdbAutoRefreshWeekly = enabled
        userDefaults.set(enabled, forKey: Self.imdbAutoRefreshWeeklyDefaultsKey)
    }

    public func setDoubanPoliteLookupEnabled(_ enabled: Bool) {
        doubanPoliteLookupEnabled = enabled
        userDefaults.set(enabled, forKey: Self.doubanPoliteLookupDefaultsKey)
        let endpoint = doubanEndpointURLString
        Task { [weak self] in
            await self?.ratingsService.configureDouban(isEnabled: enabled, customEndpointRaw: endpoint)
        }
    }

    @discardableResult
    public func saveDoubanEndpoint(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            doubanEndpointURLString = ""
            userDefaults.removeObject(forKey: Self.doubanEndpointDefaultsKey)
            let enabled = doubanPoliteLookupEnabled
            Task { [weak self] in
                await self?.ratingsService.configureDouban(isEnabled: enabled, customEndpointRaw: nil)
            }
            return true
        }
        guard let safe = MediaIdentityNormalizer.validatedHTTPSURL(trimmed) else {
            return false
        }
        doubanEndpointURLString = safe.absoluteString
        userDefaults.set(safe.absoluteString, forKey: Self.doubanEndpointDefaultsKey)
        let enabled = doubanPoliteLookupEnabled
        Task { [weak self] in
            await self?.ratingsService.configureDouban(isEnabled: enabled, customEndpointRaw: safe.absoluteString)
        }
        return true
    }

    public func saveDoubanToken(_ rawToken: String) throws {
        let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try doubanSecretStore.delete(account: KeychainSecretStore.doubanTokenAccount)
        } else {
            try doubanSecretStore.set(trimmed, account: KeychainSecretStore.doubanTokenAccount)
        }
        doubanTokenRevision += 1
    }

    public func deleteDoubanToken() throws {
        try doubanSecretStore.delete(account: KeychainSecretStore.doubanTokenAccount)
        doubanTokenRevision += 1
    }

    public static func ratingLookupKey(for identity: WebChannelMediaIdentity) -> String {
        "\(identity.canonicalURL.absoluteString)|\(identity.kind)|\(identity.showTitle ?? "")|\(identity.title)|\(identity.originalTitle ?? "")|\(identity.year ?? 0)|\(identity.imdbID ?? "")|\(identity.doubanID ?? "")"
    }

    public static func availabilityLookupKey(for identity: WebChannelMediaIdentity) -> String {
        let providersSig = identity.watchProviders
            .map { "\($0.name.lowercased()):\($0.offer)" }
            .joined(separator: ",")
        return "\(ratingLookupKey(for: identity))|\(providersSig)"
    }

    func clearWebChannelRatingsAndAvailability(for channelID: String) {
        webChannelRatingTasksByChannelID.removeValue(forKey: channelID)?.cancel()
        webChannelRatingsByChannelID.removeValue(forKey: channelID)
        webChannelRatingLookupKeys.removeValue(forKey: channelID)
        webChannelAvailabilityByChannelID.removeValue(forKey: channelID)
        webChannelAvailabilityLookupKeys.removeValue(forKey: channelID)
    }

    func handleWebChannelMediaIdentity(channelID: String, identity: WebChannelMediaIdentity?) {
        if isChannelSecret(channelID) {
            clearWebChannelRatingsAndAvailability(for: channelID)
            return
        }
        guard let identity else {
            clearWebChannelRatingsAndAvailability(for: channelID)
            return
        }
        if watchHistoryStore.isPathHidden(identity.canonicalURL.absoluteString) {
            clearWebChannelRatingsAndAvailability(for: channelID)
            return
        }
        let mediaType: RatingMediaType = identity.kind == "tv" ? .tv : .movie
        let titleForLookup = identity.showTitle ?? identity.title
        let ratingKey = Self.ratingLookupKey(for: identity)
        let availabilityKey = Self.availabilityLookupKey(for: identity)
        let needsRatings = webChannelRatingLookupKeys[channelID] != ratingKey || webChannelRatingsByChannelID[channelID] == nil
        let needsAvailability = webChannelAvailabilityLookupKeys[channelID] != availabilityKey || webChannelAvailabilityByChannelID[channelID] == nil
        guard needsRatings || needsAvailability else { return }

        let region = StreamingProviderMapper.defaultRegionCode()
        let domProviders = identity.watchProviders.map { raw -> WatchAvailabilityProvider in
            let kind = WatchOfferKind(rawValue: raw.offer) ?? .subscription
            return StreamingProviderMapper.mapRawProvider(
                name: raw.name,
                offerKind: kind,
                title: titleForLookup,
                rawURL: raw.href.flatMap { URL(string: $0) }
            )
        }
        let service = ratingsService

        if needsRatings {
            webChannelRatingTasksByChannelID.removeValue(forKey: channelID)?.cancel()
            webChannelRatingsByChannelID.removeValue(forKey: channelID)
            webChannelRatingLookupKeys[channelID] = ratingKey
            let query = RatingsQuery(
                subjectKey: "web:\(channelID):\(identity.imdbID ?? MediaIdentityNormalizer.normalize(titleForLookup))",
                title: titleForLookup,
                originalTitle: identity.originalTitle,
                year: identity.year,
                mediaType: mediaType,
                nfoIMDbID: identity.imdbID,
                nfoDoubanID: identity.doubanID,
                isCNChannel: identity.isCNChannel
            )
            webChannelRatingTasksByChannelID[channelID] = Task { [weak self] in
                let payload = await service.resolve(query, yearMayBeSeason: channelID == WebChannelCatalog.netflixID)
                guard !Task.isCancelled, let self, self.webChannelRatingLookupKeys[channelID] == ratingKey else { return }
                self.webChannelRatingTasksByChannelID.removeValue(forKey: channelID)
                self.webChannelRatingsByChannelID[channelID] = payload
                if channelID == WebChannelCatalog.netflixID, payload.imdbID != nil {
                    self.webChannelPool.recheckNetflixPosterRatings()
                }
                self.doubanBreakerUntil = await service.doubanBreakerUntil()
            }
        }

        if needsAvailability {
            webChannelAvailabilityLookupKeys[channelID] = availabilityKey
            let initialRemote = WatchAvailabilityResult(
                regionCode: region,
                providers: StreamingProviderMapper.deduplicateAndSort(domProviders),
                source: domProviders.isEmpty ? "none" : "imdb_dom",
                attribution: nil
            )
            webChannelAvailabilityByChannelID[channelID] = initialRemote
            Task { [weak self] in
                guard let tmdb = await service.resolveWatchAvailability(
                    title: titleForLookup,
                    originalTitle: identity.originalTitle,
                    year: identity.year,
                    mediaType: mediaType,
                    region: region
                ) else { return }
                guard let self, self.webChannelAvailabilityLookupKeys[channelID] == availabilityKey else { return }
                let merged = StreamingProviderMapper.deduplicateAndSort(domProviders + tmdb.providers)
                let source = domProviders.isEmpty ? tmdb.source : "imdb_dom+tmdb"
                self.webChannelAvailabilityByChannelID[channelID] = WatchAvailabilityResult(
                    regionCode: tmdb.regionCode,
                    providers: merged,
                    source: source,
                    attribution: tmdb.attribution
                )
            }
        }
    }

    private static let genericHistoryTitles: Set<String> = [
        "netflix", "prime video", "apple tv+", "disney+", "hulu",
        "max", "paramount+", "youtube", "bilibili", "home", "browse"
    ]

    public static func makeHistoryRatingsQuery(
        for entry: WatchHistoryEntry,
        channelName: String?,
        isCNChannel: Bool
    ) -> RatingsQuery? {
        let rawTitle: String
        let year: Int?
        let mediaType: RatingMediaType
        if entry.isLocalFile {
            let parsed = MediaFilenameParser.parse(fileURL: URL(fileURLWithPath: entry.resumeTarget))
            guard parsed.kind != .audio else { return nil }
            rawTitle = parsed.title
            year = parsed.year
            mediaType = parsed.kind == .episode ? .tv : .movie
        } else if entry.sourceKind == .webChannel {
            let cleaned = WebChannelMediaIdentityParser.stripStreamingTitleNoise(
                entry.title,
                channelName: channelName ?? entry.sourceBadgeLabel
            )
            let extracted = WebChannelMediaIdentityParser.extractTrailingYear(from: cleaned)
            rawTitle = extracted.title
            year = extracted.year
            mediaType = .movie
        } else {
            return nil
        }
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = title.lowercased()
        guard !title.isEmpty,
              !genericHistoryTitles.contains(lower),
              channelName.map({ lower != $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }) ?? true else {
            return nil
        }
        return RatingsQuery(
            subjectKey: entry.id,
            title: title,
            year: year,
            mediaType: mediaType,
            isCNChannel: isCNChannel
        )
    }

    static func shouldFetchCatalogPoster(
        for entry: WatchHistoryEntry,
        config: WebChannelRecentlyEnjoyedConfig,
        alreadyAttempted: Bool
    ) -> Bool {
        guard config.enrichment == .imdb, !alreadyAttempted else { return false }
        let currentArt = entry.artworkPathOrURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if currentArt.isEmpty { return true }
        let existingRank = WatchHistoryStore.effectiveCoverProvenanceRank(for: entry)
        let hasOfficialPoster = currentArt.hasPrefix("poster_")
            || existingRank >= WatchHistoryStore.coverProvenanceRank("official_poster")
        if config.drmProtected && !hasOfficialPoster {
            return true
        }
        if let catalogIdx = config.coverStrategies.firstIndex(of: .catalogEnrich),
           let snapshotIdx = config.coverStrategies.firstIndex(of: .snapshot),
           catalogIdx < snapshotIdx,
           existingRank <= WatchHistoryStore.coverProvenanceRank("snapshot") {
            return true
        }
        return false
    }

    public func clearHistoryAttemptCache(forEntryID entryID: String) {
        attemptedHistoryPosterIDs.remove(entryID)
        attemptedHistoryPosterIDs.remove("tpl:\(entryID)")
        attemptedHistoryPosterIDs.remove("native:\(entryID)")
        historyRatingsByEntryID.removeValue(forKey: entryID)
    }

    public func clearAllHistoryAttemptCaches() {
        attemptedHistoryPosterIDs.removeAll()
        historyRatingsByEntryID.removeAll()
    }

    public func removeHistoryEntry(id: String) {
        clearHistoryAttemptCache(forEntryID: id)
        watchHistoryStore.removeEntry(id: id)
    }

    public func clearAllWatchHistory() {
        clearAllHistoryAttemptCaches()
        watchHistoryStore.clearAllHistory()
    }

    public func resolveHistoryEntryRatingAndPoster(for entry: WatchHistoryEntry) async {
        let liveEntry = watchHistoryStore.entry(id: entry.id) ?? entry
        guard !watchHistoryStore.isPathHidden(liveEntry.resumeTarget),
              !inFlightHistoryRatingIDs.contains(liveEntry.id) else {
            return
        }
        inFlightHistoryRatingIDs.insert(liveEntry.id)
        defer { inFlightHistoryRatingIDs.remove(liveEntry.id) }

        if liveEntry.sourceKind != .webChannel {
            let hasCachedThumb = watchHistoryStore.cachedThumbnailURL(for: liveEntry) != nil
            let existingRank = WatchHistoryStore.effectiveCoverProvenanceRank(for: liveEntry)
            let nativeAttemptKey = "native:\(liveEntry.id)"
            let canUpgradeNativeCover = !hasCachedThumb
                || existingRank < WatchHistoryStore.coverProvenanceRank("official_poster")
            if canUpgradeNativeCover,
               !attemptedHistoryPosterIDs.contains(nativeAttemptKey),
               let plugin = pluginManager.plugin(id: liveEntry.sourcePluginID) {
                attemptedHistoryPosterIDs.insert(nativeAttemptKey)
                let request = HistoryCoverRequest(
                    entryID: liveEntry.id,
                    sourcePluginID: liveEntry.sourcePluginID,
                    resumeTarget: liveEntry.resumeTarget,
                    title: liveEntry.title,
                    subtitle: liveEntry.subtitle,
                    existingArtwork: liveEntry.artworkPathOrURL
                )
                let candidates = await plugin.resolveHistoryCovers(for: request)
                let didCancel = await applyHistoryCoverCandidates(
                    candidates,
                    for: liveEntry,
                    hasCachedThumb: hasCachedThumb,
                    existingRank: existingRank
                )
                if didCancel || Task.isCancelled {
                    attemptedHistoryPosterIDs.remove(nativeAttemptKey)
                }
            }
            guard EnjoyMediaDomain.classify(entry: liveEntry, channelCategory: nil) == .video,
                  historyRatingsByEntryID[liveEntry.id] == nil,
                  let query = Self.makeHistoryRatingsQuery(for: liveEntry, channelName: nil, isCNChannel: false) else {
                return
            }
            let payload = await ratingsService.resolve(query, includePoster: false)
            guard !Task.isCancelled else { return }
            historyRatingsByEntryID[liveEntry.id] = payload
            return
        }

        let descriptor = webChannelDescriptor(for: liveEntry.sourcePluginID)
        let coverConfig = descriptor?.resolvedRecentlyEnjoyed
        let referer = descriptor.flatMap { desc -> URL? in
            let activeRegion = webChannelPool.state(for: desc).activeRegionID
            return WebChannelCoverResolver.refererURL(
                for: desc,
                policy: desc.resolvedRecentlyEnjoyed.refererPolicy,
                selectedRegionID: activeRegion
            )
        }
        let targetURL = WebChannelNavigationPolicy.validatedHTTPSURL(liveEntry.resumeTarget)

        // Deterministic urlTemplate resolution works even for channels with enrichment == .none (YouTube, Kindle).
        let templateAttemptKey = "tpl:\(liveEntry.id)"
        let canUpgradeWithTemplate = watchHistoryStore.cachedThumbnailURL(for: liveEntry) == nil
            || WatchHistoryStore.effectiveCoverProvenanceRank(for: liveEntry) < WatchHistoryStore.coverProvenanceRank("url_template")
        if let coverConfig,
           coverConfig.coverStrategies.contains(.urlTemplate),
           let targetURL,
           canUpgradeWithTemplate,
           !attemptedHistoryPosterIDs.contains(templateAttemptKey),
           let templateURL = WebChannelCoverResolver.resolveTemplateCoverURL(
               for: targetURL,
               templates: coverConfig.coverURLTemplates
           ) {
            attemptedHistoryPosterIDs.insert(templateAttemptKey)
            let bounds = Self.thumbnailBounds(for: coverConfig.coverAspect)
            let config = historyPosterSessionConfigFactory()
            let rawData = await WebHistoryPosterFetcher.fetchImageData(
                from: templateURL,
                referer: referer,
                maxBytes: 8 * 1024 * 1024,
                timeoutSeconds: 10,
                configuration: config
            )
            if Task.isCancelled {
                attemptedHistoryPosterIDs.remove(templateAttemptKey)
                return
            }
            if let rawData {
                let png = await Task.detached(priority: .utility) { () -> Data? in
                    guard let cg = WebHistoryThumbnailValidator.decodeCGImage(from: rawData),
                          WebHistoryThumbnailValidator.isUsableThumbnail(cg) else {
                        return nil
                    }
                    return WebHistoryThumbnailValidator.encodeResizedPNG(
                        cg,
                        maxWidth: bounds.width,
                        maxHeight: bounds.height
                    )
                }.value
                if Task.isCancelled {
                    attemptedHistoryPosterIDs.remove(templateAttemptKey)
                    return
                }
                if let png, !watchHistoryStore.isPathHidden(liveEntry.resumeTarget) {
                    watchHistoryStore.saveThumbnailPNG(
                        png,
                        forEntryID: liveEntry.id,
                        localPath: nil,
                        coverAspect: coverConfig.coverAspect.rawValue,
                        coverProvenance: "url_template"
                    )
                }
            }
        }

        // Only run IMDb/Douban enrichment when explicitly opted in by the channel contract.
        guard let coverConfig, coverConfig.enrichment == .imdb else {
            return
        }
        let refreshedEntry = watchHistoryStore.entry(id: liveEntry.id) ?? liveEntry
        let needsPoster = Self.shouldFetchCatalogPoster(
            for: refreshedEntry,
            config: coverConfig,
            alreadyAttempted: attemptedHistoryPosterIDs.contains(refreshedEntry.id)
        )
        if historyRatingsByEntryID[refreshedEntry.id] != nil && !needsPoster {
            return
        }
        guard let query = Self.makeHistoryRatingsQuery(
            for: refreshedEntry,
            channelName: descriptor?.name,
            isCNChannel: descriptor?.resolvedCategory == .cn
        ) else {
            return
        }

        let payload = await ratingsService.resolve(query, includePoster: needsPoster)
        guard !Task.isCancelled else { return }
        historyRatingsByEntryID[refreshedEntry.id] = payload

        guard needsPoster else { return }
        attemptedHistoryPosterIDs.insert(refreshedEntry.id)
        guard let posterURL = payload.posterURL else { return }
        let config = historyPosterSessionConfigFactory()
        let rawData = await WebHistoryPosterFetcher.fetchImageData(
            from: posterURL,
            referer: referer,
            maxBytes: 8 * 1024 * 1024,
            timeoutSeconds: 10,
            configuration: config
        )
        if Task.isCancelled {
            attemptedHistoryPosterIDs.remove(refreshedEntry.id)
            return
        }
        guard let rawData else { return }
        let png = await Task.detached(priority: .utility) { () -> Data? in
            guard let transcoded = WatchHistoryThumbnailer.transcodeArtworkToPNG(rawData, maxPixelSize: 600),
                  let cg = WebHistoryThumbnailValidator.decodeCGImage(from: transcoded, maxPixelSize: 600),
                  WebHistoryThumbnailValidator.isUsableThumbnail(cg) else {
                return nil
            }
            return transcoded
        }.value
        if Task.isCancelled {
            attemptedHistoryPosterIDs.remove(refreshedEntry.id)
            return
        }
        guard let png, !watchHistoryStore.isPathHidden(refreshedEntry.resumeTarget) else {
            return
        }
        watchHistoryStore.attachOfficialPosterPNG(
            png,
            forEntryID: refreshedEntry.id,
            coverAspect: coverConfig.coverAspect.rawValue
        )
    }

    private func applyHistoryCoverCandidates(
        _ candidates: [HistoryCoverCandidate],
        for entry: WatchHistoryEntry,
        hasCachedThumb: Bool,
        existingRank: Int
    ) async -> Bool {
        for candidate in candidates.sorted(by: { $0.priority > $1.priority }) {
            let candidateRank = WatchHistoryStore.coverProvenanceRank(candidate.provenance)
            if hasCachedThumb && candidateRank <= existingRank {
                continue
            }
            let bounds = Self.thumbnailBounds(for: candidate.aspect)
            switch candidate.source {
            case .localFile(let fileURL):
                guard !watchHistoryStore.isPathHidden(fileURL.path) else { continue }
                let ext = fileURL.pathExtension.lowercased()
                let png: Data?
                if WatchHistoryThumbnailer.audioArtworkExtensions.contains(ext) {
                    png = await WatchHistoryThumbnailer.generatePNGData(url: fileURL, preferredSeconds: nil)
                } else {
                    png = await Task.detached(priority: .utility) { () -> Data? in
                        guard let raw = try? Data(contentsOf: fileURL),
                              let cg = WebHistoryThumbnailValidator.decodeCGImage(from: raw),
                              WebHistoryThumbnailValidator.isUsableThumbnail(cg) else {
                            return nil
                        }
                        return WebHistoryThumbnailValidator.encodeResizedPNG(
                            cg,
                            maxWidth: bounds.width,
                            maxHeight: bounds.height
                        )
                    }.value
                }
                if Task.isCancelled { return true }
                if let png {
                    guard !watchHistoryStore.isPathHidden(entry.resumeTarget),
                          watchHistoryStore.entry(id: entry.id) != nil else {
                        return false
                    }
                    if candidate.provenance == "official_poster" || candidate.provenance == "sidecar_poster" {
                        watchHistoryStore.attachOfficialPosterPNG(
                            png,
                            forEntryID: entry.id,
                            coverAspect: candidate.aspect.rawValue
                        )
                    } else {
                        watchHistoryStore.saveThumbnailPNG(
                            png,
                            forEntryID: entry.id,
                            localPath: entry.isLocalFile ? entry.resumeTarget : nil,
                            coverAspect: candidate.aspect.rawValue,
                            coverProvenance: candidate.provenance
                        )
                    }
                    return false
                }
            case .remoteHTTPS(let url, let referer):
                let config = historyPosterSessionConfigFactory()
                let rawData = await WebHistoryPosterFetcher.fetchImageData(
                    from: url,
                    referer: referer,
                    maxBytes: 8 * 1024 * 1024,
                    timeoutSeconds: 10,
                    configuration: config
                )
                if Task.isCancelled { return true }
                if let rawData {
                    let png = await Task.detached(priority: .utility) { () -> Data? in
                        guard let cg = WebHistoryThumbnailValidator.decodeCGImage(from: rawData),
                              WebHistoryThumbnailValidator.isUsableThumbnail(cg) else {
                            return nil
                        }
                        return WebHistoryThumbnailValidator.encodeResizedPNG(
                            cg,
                            maxWidth: bounds.width,
                            maxHeight: bounds.height
                        )
                    }.value
                    if Task.isCancelled { return true }
                    if let png {
                        guard !watchHistoryStore.isPathHidden(entry.resumeTarget),
                              watchHistoryStore.entry(id: entry.id) != nil else {
                            return false
                        }
                        watchHistoryStore.saveThumbnailPNG(
                            png,
                            forEntryID: entry.id,
                            localPath: entry.isLocalFile ? entry.resumeTarget : nil,
                            coverAspect: candidate.aspect.rawValue,
                            coverProvenance: candidate.provenance
                        )
                        return false
                    }
                }
            case .catalogLookup:
                continue
            }
        }
        return Task.isCancelled
    }
}

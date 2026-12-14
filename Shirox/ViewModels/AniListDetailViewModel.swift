import Foundation
import Combine

/// A source detail page can already hold the complete catalogue while Play
/// returns just one season (or only a direct episode). Keep its global numbers
/// for history and refreshes, but only when the playing episode is in that list.
struct DetailEpisodeSequence {
    let playing: EpisodeLink
    let episodes: [EpisodeLink]

    init(playing: EpisodeLink, displayed: [EpisodeLink], resolved: [EpisodeLink]) {
        if let index = EpisodeNavigator.index(matching: playing.href, in: displayed) {
            self.playing = displayed[index]
            episodes = displayed
        } else {
            self.playing = playing
            episodes = resolved.isEmpty ? [playing] : resolved
        }
    }

    /// Parse each route once instead of searching and parsing the entire
    /// catalogue for each row's saved position and watched badge.
    static func index(_ episodes: [EpisodeLink]) -> [Int: [Int: EpisodeLink]] {
        var result: [Int: [Int: EpisodeLink]] = [:]
        for episode in episodes {
            let season = ModuleSeasonRouting.seasonNumber(for: episode.href) ?? 1
            let number = ModuleSeasonRouting.episodeNumber(for: episode.href) ?? Int(episode.number)
            if result[season]?[number] == nil { result[season, default: [:]][number] = episode }
        }
        return result
    }

    /// Keep a tracked anime within its AniList/MAL entry. A source-only
    /// series can continue through the next season of the same show.
    static func next(after href: String?, number: Int, in episodes: [EpisodeLink],
                     trackedSeason: Bool, limit: Int? = nil) -> (episode: EpisodeLink, number: Int)? {
        guard let current = EpisodeNavigator.resolve(href: href, orNumber: number, in: episodes),
              let step = AutomaticPlaybackCoordinator.nextResumeEpisode(
                after: current.href, progressNumber: number, in: episodes, mayCrossSeason: !trackedSeason)
        else { return nil }
        if let limit, limit > 0, step.number > limit { return nil }
        return step
    }
}

@MainActor
final class AniListDetailViewModel: ObservableObject {
    @Published var media: Media?
    @Published var isLoading = true
    @Published var error: String?

    // Stream picker state
    @Published var showStreamPicker = false
    @Published var selectedEpisodeNumber: Int?

    // Stream results that bubble up from ModuleStreamPickerView
    @Published var pendingStreams: [StreamResult] = []
    @Published var showFinalStreamPicker = false
    @Published var selectedStream: StreamResult?
    @Published var showPlayer = false

    // Download stream picker state
    @Published var pendingDownloadStreams: [StreamResult] = []
    @Published var pendingDownloadEpisode: (EpisodeLink, Int)?
    @Published var pendingDownloadModule: ModuleDefinition?
    @Published var pendingDownloadMedia: Media?
    @Published var showDownloadStreamPicker = false

    /// Deferred streams waiting to be presented after a sheet fully dismisses.
    var pendingModuleStream: StreamResult?   // single-stream from ModuleStreamPickerView
    var pendingModuleStreamEpisodeHref: String?  // show/search-result href (used to re-fetch episodes)
    var pendingModuleStreamActualHref: String?   // the matched episode's own href (anchors Next Episode)
    var pendingModuleStreamAvailableCount: Int?  // episode count from module search result
    var pendingFinalStream: StreamResult?    // chosen stream from AniListStreamResultSheet
    var pendingFinalStreamEpisodeHref: String?  // show/search-result href (used to re-fetch episodes)
    var pendingFinalStreamActualHref: String?    // the matched episode's own href (anchors Next Episode)
    var pendingFinalStreamAvailableCount: Int?   // saved count for final picker

    /// Resume position if navigated from Continue Watching (only applies to the specific episode)
    var resumeWatchedSeconds: Double?
    var resumeEpisodeNumber: Int?

    func load(id: Int, preloaded: Media? = nil) async {
        guard media == nil else { return }
        if let preloaded { media = preloaded }
        isLoading = true
        error = nil
        do {
            media = try await ProviderManager.shared.call { try await $0.detail(id: id) }
            // MAL/Jikan has no banner art; reuse the already-cached TVDB fanart.
            if media?.provider == .mal, media?.bannerImage == nil {
                let artwork = await TVDBMappingService.shared.getArtwork(for: id, provider: .mal)
                if let fanart = artwork.fanart {
                    media?.bannerImage = fanart
                }
            }
        } catch {
            self.error = error.localizedDescription
        }
        isLoading = false
    }

    func watchEpisode(_ number: Int) {
        selectedEpisodeNumber = number
        #if os(iOS)
        guard let media else {
            showStreamPicker = true
            return
        }
        PlaybackPerformance.shared.begin(title: media.title.displayTitle, episode: number)
        let artwork = media.bannerImage ?? media.coverImage.extraLarge
            ?? media.coverImage.large ?? ""
        // Present immediately. The actual source search runs headlessly inside
        // the full-screen skeleton, then the existing selectStream() constructs
        // the normal player, next-episode loader, resume state and subtitles.
        PlayerPresenter.shared.presentResolvingPlayer(
            mediaId: media.id,
            title: media.title.searchTitle,
            episode: number,
            artwork: artwork,
            alternativeTitles: [media.title.english, media.title.romaji, media.title.native]
                .compactMap { $0 },
            onStreamsLoaded: { [weak self] streams, chosen, showHref, available, actualHref in
                guard let self, let stream = chosen ?? streams.first else { return }
                self.pendingStreams = streams
                self.selectStream(stream, searchResultHref: showHref,
                                  episodeActualHref: actualHref, availableEpisodes: available)
            },
            onChooseSource: { [weak self] in
                self?.showStreamPicker = true
            }
        )
        #else
        showStreamPicker = true
        #endif
    }

    func dismissModulePicker() {
        showStreamPicker = false
        selectedEpisodeNumber = nil
    }

    func dismissFinalPicker() {
        showFinalStreamPicker = false
        pendingStreams = []
        selectedEpisodeNumber = nil
    }

    func onStreamsLoaded(_ streams: [StreamResult], selectedStream: StreamResult? = nil, episodeHref: String? = nil, availableCount: Int? = nil, actualEpisodeHref: String? = nil) {
        let sorted = streams.sorted { $0.title < $1.title }
        if let selected = selectedStream {
            // User already picked from quality picker — auto-play, but keep all streams for in-player switching
            pendingStreams = sorted
            pendingModuleStream = selected
            pendingModuleStreamEpisodeHref = episodeHref
            pendingModuleStreamActualHref = actualEpisodeHref
            pendingModuleStreamAvailableCount = availableCount
        } else if sorted.count == 1 {
            // Store and let onDismiss present after the sheet fully clears.
            pendingStreams = sorted
            pendingModuleStream = sorted[0]
            pendingModuleStreamEpisodeHref = episodeHref
            pendingModuleStreamActualHref = actualEpisodeHref
            pendingModuleStreamAvailableCount = availableCount
        } else {
            pendingStreams = sorted
            pendingFinalStreamEpisodeHref = episodeHref
            pendingFinalStreamActualHref = actualEpisodeHref
            pendingFinalStreamAvailableCount = availableCount
            showFinalStreamPicker = true
        }
        showStreamPicker = false
    }

    func selectStream(_ stream: StreamResult, searchResultHref: String? = nil, episodeActualHref: String? = nil, availableEpisodes: Int? = nil, onSequelAdvanced: ((SequelNavigation) -> Void)? = nil) {
        selectedStream = stream
        guard let media else { return }
        let currentEpNum = selectedEpisodeNumber ?? 1
        let mediaTitle = media.title.displayTitle
        // availableEpisodes = how many are currently aired (may be < series total for ongoing shows)
        // Order of precedence:
        // 1. AniList's nextAiringEpisode (fallback airing count)
        // 2. The count passed from the module (best for accurate "caught up" tracking on a specific provider)
        // 3. AniList's total episodes (general fallback)
        // Only treat the aired count as an answer once it is positive — it is 0 for a season
        // whose first episode hasn't aired, which used to short-circuit the rest of this chain.
        let anilistAiring = media.nextAiringEpisode.flatMap { $0.episode - 1 > 0 ? $0.episode - 1 : nil }
        let availEps: Int? = anilistAiring ?? availableEpisodes ?? media.episodes
        // totalEpisodes = full series count (nil if unknown)
        let totalEpisodes: Int? = media.episodes
        let episodeThumbnail = TVDBMappingService.shared.getCachedEpisode(for: media.id, episodeNumber: currentEpNum)?.thumbnail
        let context = PlayerContext(
            mediaTitle: mediaTitle,
            episodeNumber: currentEpNum,
            episodeTitle: nil,
            imageUrl: media.coverImage.extraLarge ?? media.coverImage.large ?? "",
            aniListID: media.id,
            malID: media.idMal,
            moduleId: ModuleManager.shared.activeModule?.id,
            totalEpisodes: totalEpisodes,
            availableEpisodes: availEps,
            isAiring: media.status == "RELEASING",
            resumeFrom: resumeEpisodeNumber == currentEpNum
                ? resumeWatchedSeconds
                : ContinueWatchingManager.shared.episodeRecord(aniListID: media.id, moduleId: nil, mediaTitle: media.title.english ?? media.title.romaji ?? "", episodeNumber: currentEpNum)?.resumeSeconds,
            detailHref: searchResultHref,
            episodeHref: episodeActualHref,
            streamTitle: stream.title,
            workingDetailHref: searchResultHref,
            thumbnailUrl: episodeThumbnail
        )

        // Build next-episode loader using ModuleJSRunner (same path as ModuleStreamPickerView)
        let onWatchNext: WatchNextLoader? = {
            guard let module = ModuleManager.shared.activeModule, let resultHref = searchResultHref else {
                Logger.shared.log("[AniListDetailVM] No module or working href available", type: "Error")
                return nil
            }
            // A module may return multiple seasons in one list. The media's
            // episode count limits this AniList entry even on later Next taps.
            let limit = [anilistAiring, media.episodes].compactMap { $0 }.filter { $0 > 0 }.min()
            if let limit, currentEpNum >= limit { return nil }
            var currentHref = episodeActualHref
            return { number in
                do {
                    let runner = ModuleJSRunner()
                    runner.allowsVerificationPrompt = false
                    try await runner.load(module: module)
                    let season = currentHref.flatMap { ModuleSeasonRouting.seasonNumber(for: $0) }
                    let episodes = try await PlaybackDeadline.run(seconds: 25) {
                        try await runner.fetchEpisodes(url: resultHref, season: season)
                    }
                    guard let step = DetailEpisodeSequence.next(after: currentHref, number: number,
                        in: episodes, trackedSeason: true, limit: limit) else { return nil }
                    // The coordinator already sorts verified streams by language and latency.
                    let streams: [StreamResult]
                    if module.isLocalPlayback || module.isJellyfin {
                        streams = try await runner.fetchStreams(episodeUrl: step.episode.href)
                    } else {
                        streams = try await AutomaticPlaybackCoordinator.shared.streams(
                            runner: runner, episodeHref: step.episode.href, legacyModule: module,
                            preferredStreamTitle: stream.title, isResume: true)
                    }
                    try Task.checkCancellation()
                    guard !streams.isEmpty else { return nil }
                    currentHref = step.episode.href
                    return (streams: streams, episodeNumber: step.number, episodeHref: step.episode.href)
                } catch {
                    Logger.shared.log("[AniListDetailVM] Error loading next episode: \(error)", type: "Error")
                    return nil
                }
            }
        }()

        #if os(iOS)
        // Renew the episode currently on screen, even after several Next taps.
        // The prefetch cursor can already be pointing one episode ahead.
        let refresh: StreamRefetchLoader? = {
            guard let module = ModuleManager.shared.activeModule, let original = episodeActualHref,
                  SourceCatalogRouting.accepts(original, kind: .anime) else { return nil }
            return { _, href in
                guard let href, SourceCatalogRouting.accepts(href, kind: .anime),
                      PlaybackHistoryIdentity.show(href) == PlaybackHistoryIdentity.show(original) else { return [] }
                let runner = ModuleJSRunner()
                try await runner.load(module: module)
                return try await AutomaticPlaybackCoordinator.shared.streams(
                    runner: runner, episodeHref: href, legacyModule: module,
                    preferredStreamTitle: stream.title, isResume: true)
            }
        }()
        #endif

        let onSequelNeeded: SequelLoader? = {
            guard
                let sequelNode = media.relations?.edges.first(where: {
                    $0.relationType == "SEQUEL" && $0.node.type == "ANIME"
                })?.node,
                let module = ModuleManager.shared.activeModule
            else { return nil }
            let sequelTitle = sequelNode.title.displayTitle
            let sequelID = sequelNode.id
            return {
                let runner = ModuleJSRunner()
                try await runner.load(module: module)
                let items = try await SequelResolver.searchResults(title: sequelTitle, module: module, runner: runner)
                return (items: items, mediaID: sequelID)
            }
        }()

        #if os(iOS)
        PlayerPresenter.shared.presentPlayer(stream: stream, streams: pendingStreams, context: context,
            onWatchNext: onWatchNext, onStreamExpired: refresh, onSequelNeeded: onSequelNeeded, onSequelAdvanced: onSequelAdvanced)
        #elseif os(macOS)
        MacPlayerWindowManager.shared.open(stream: stream, streams: pendingStreams, context: context, onWatchNext: onWatchNext, onSequelNeeded: onSequelNeeded, onSequelAdvanced: onSequelAdvanced)
        #endif
        selectedEpisodeNumber = nil
    }

    func downloadWithSelectedStream(_ stream: StreamResult) {
        #if os(iOS)
        guard let (episodeLink, epNum) = pendingDownloadEpisode,
              let module = pendingDownloadModule,
              let media = pendingDownloadMedia else { return }

        let ctx = DownloadContext(
            mediaTitle: media.title.displayTitle,
            episodeNumber: epNum,
            episodeTitle: nil,
            imageUrl: media.coverImage.extraLarge ?? media.coverImage.large ?? "",
            aniListID: media.id,
            moduleId: module.id,
            detailHref: "https://anilist.co/anime/\(media.id)",
            episodeHref: episodeLink.href,
            streamTitle: stream.title,
            totalEpisodes: media.episodes
        )
        DownloadManager.shared.download(stream: stream, episodeHref: episodeLink.href, context: ctx)

        // Clear pending state
        showDownloadStreamPicker = false
        pendingDownloadStreams = []
        pendingDownloadEpisode = nil
        pendingDownloadModule = nil
        pendingDownloadMedia = nil
        #endif
    }
}

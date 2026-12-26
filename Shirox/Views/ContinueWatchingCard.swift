import SwiftUI
import Combine

// MARK: - Continue Watching context-menu navigation

/// Where a Continue Watching context-menu item wants to navigate.
enum ContinueWatchingNavTarget {
    case film(CatalogTitle)
    case detail(ContinueWatchingItem)
    case anilist(ContinueWatchingItem)
}

@ViewBuilder
private func cwNavDestination(_ target: ContinueWatchingNavTarget) -> some View {
    switch target {
    case .film(let title):
        CatalogDetailScreen(title: title)
    case .detail(let item):
        if let href = item.detailHref, let mid = item.moduleId {
            DetailView(
                item: SearchItem(title: item.mediaTitle, image: item.imageUrl, href: href),
                moduleId: mid,
                aniListID: item.aniListID
            )
        }
    case .anilist(let item):
        if let aid = item.aniListID {
            AniListDetailView(mediaId: aid, preloadedMedia: nil)
        }
    }
}

extension View {
    /// Drives Continue Watching context-menu navigation from HomeView. Attach outside the
    /// ScrollView. Uses `navigationDestinationCompat`, which pushes via a hidden
    /// `NavigationLink` on iOS (the app's `NavigationStack` is really a `NavigationView`,
    /// which ignores `navigationDestination(...)`).
    func continueWatchingNavigation(_ target: Binding<ContinueWatchingNavTarget?>) -> some View {
        self.navigationDestinationCompat(item: target) { cwNavDestination($0) }
    }
}

// MARK: - ContinueWatchingSection

struct ContinueWatchingSection: View {
    let items: [ContinueWatchingItem]
    /// Owned by HomeView so the driving NavigationLink lives outside the ScrollView.
    @Binding var navTarget: ContinueWatchingNavTarget?
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var cardWidth: CGFloat {
        sizeClass == .regular ? 260 : 210
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Weiterschauen")
                        .font(.title2.weight(.heavy))
                        .tracking(0.3)
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.primary)
                        .frame(width: 36, height: 3)
                }
                Spacer()
            }
            .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(items) { item in
                        itemView(for: item)
                            .frame(width: cardWidth)
                            .buttonStyle(.plain)
                            .contextMenu { contextMenuItems(for: item) }
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    // MARK: - Per-item interaction (mirrors AnimeSection pattern)

    @ViewBuilder
    private func itemView(for item: ContinueWatchingItem) -> some View {
        let info = ContinueWatchingCardInfo(item)
        let card = ContinueWatchingCardDisplay(item: item, info: info)
        if info.isCaughtUp {
            // A future episode has no stream yet. Open its series without autoplay.
            Button {
                if item.aniListID != nil {
                    navTarget = .anilist(item)
                } else if item.detailHref != nil, item.moduleId != nil {
                    navTarget = .detail(item)
                } else {
                    #if os(iOS)
                    ToastManager.shared.show(message: "Es ist noch keine neue Folge verfügbar.", type: .info)
                    #endif
                }
            } label: { card }
        } else if info.isFilm || item.sourceReferenceOnly == true || item.usesSourceResume {
            Button { AutomaticPlaybackCoordinator.shared.resume(item) } label: { card }
        } else if item.isPlaceholder, let aniListID = item.aniListID {
            // AniList Up Next — navigate to detail to pick episode
            NavigationLink {
                AniListDetailView(mediaId: aniListID, preloadedMedia: nil, resumeEpisodeNumber: item.episodeNumber, resumeWatchedSeconds: item.watchedSeconds)
            } label: { card }
        } else if item.isPlaceholder, let href = item.detailHref, let mid = item.moduleId {
            // Module Up Next — navigate to detail, activating the correct module first
            NavigationLink {
                DetailView(item: SearchItem(title: item.mediaTitle, image: item.imageUrl, href: href), resumeEpisodeNumber: item.episodeNumber, resumeWatchedSeconds: item.watchedSeconds, moduleId: mid, aniListID: item.aniListID)
            } label: { card }
        } else {
            // In-progress item — resume directly with stored URL; PlayerView re-fetches if expired
            Button { resume(item) } label: { card }
        }
    }

    private func resume(_ item: ContinueWatchingItem) {
        #if os(iOS)
        // Local file: resume from our persistent copy and reload the up-front subtitle if any.
        if let name = item.localImportName {
            if let url = LocalPlaybackCoordinator.shared.resolveImport(name: name) {
                let subtitle = item.localSubtitleImportName
                    .flatMap { LocalPlaybackCoordinator.shared.resolveImport(name: $0) }
                    .map { SubtitleTrack(title: $0.deletingPathExtension().lastPathComponent, url: $0, headers: [:]) }
                LocalPlaybackCoordinator.shared.launch(videoURL: url, subtitle: subtitle, resumeFrom: item.watchedSeconds)
            } else {
                ToastManager.shared.show(message: "Die Datei wurde verschoben oder ist nicht mehr verfügbar.", type: .error)
            }
            return
        }
        // Legacy bookmark resume for items saved before the copy-into-storage change.
        if let data = item.bookmarkData {
            if let url = LocalPlaybackCoordinator.shared.resolveBookmark(data) {
                LocalPlaybackCoordinator.shared.launch(videoURL: url, subtitle: nil, resumeFrom: item.watchedSeconds)
            } else {
                ToastManager.shared.show(message: "Die Datei wurde verschoben oder ist nicht mehr verfügbar.", type: .error)
            }
            return
        }
        #endif
        guard !item.isPlaceholder, let url = URL(string: item.streamUrl) else { return }
        Logger.shared.log("[Subtitles] CW resume: selected=\(item.subtitle != nil) tracks=\(item.allSubtitles?.count ?? 0)", type: "Debug")

        // Ensure the correct module is active
        if let mid = item.moduleId, let module = ModuleManager.shared.modules.first(where: { $0.id == mid }) {
            ModuleManager.shared.selectModule(module)
        }

        let stream = StreamResult(
            title: item.streamTitle ?? item.episodeTitle ?? "Folge \(item.episodeNumber)",
            url: url,
            headers: item.headers ?? [:],
            subtitle: item.subtitle,
            subtitleHeaders: item.subtitleHeaders ?? [:],
            allSubtitles: item.allSubtitles,
            audioLanguage: item.audioLanguage,
            subtitleLanguage: item.subtitleLanguage,
            isHardsub: item.isHardsub ?? false
        )

        // Stored Continue Watching entries can retain a MAL ID even when the
        // AniList ID is absent. The old route threw that ID away, so AniSkip
        // never received a usable identity after resume.
        let playbackIdentity = item.resolvedPlaybackIdentity(
            linkedAniListID: AniListMappingManager.shared.getMapping(title: item.mediaTitle)
        )
        Logger.shared.log(
            "[ContinueWatching] Skip identity: AniList=\(playbackIdentity.aniListID.map(String.init) ?? "nil"), MAL=\(playbackIdentity.malID.map(String.init) ?? "nil")",
            type: "Debug"
        )

        let context = PlayerContext(
            mediaTitle: item.mediaTitle,
            episodeNumber: item.episodeNumber,
            episodeTitle: item.episodeTitle,
            imageUrl: item.imageUrl,
            aniListID: playbackIdentity.aniListID,
            malID: playbackIdentity.malID,
            moduleId: item.moduleId,
            totalEpisodes: item.totalEpisodes,
            availableEpisodes: item.availableEpisodes,
            isAiring: item.isAiring,
            resumeFrom: item.watchedSeconds,
            detailHref: item.detailHref,
            episodeHref: item.episodeHref,
            streamTitle: item.streamTitle,
            workingDetailHref: item.detailHref,
            thumbnailUrl: item.thumbnailUrl
        )

        // Setup Next Episode loader using ModuleJSRunner (if module) or JSEngine (if AniList).
        // Anchor on the saved episode href so multi-season flat lists (numbers repeat) advance
        // to the right season; the number-based match remains a fallback for items saved before
        // episodeHref was recorded.
        var currentHref = item.episodeHref
        let onWatchNext: WatchNextLoader? = { currentEpNum in
            Logger.shared.log("[ContinueWatching] onWatchNext called for episode \(currentEpNum)", type: "Debug")

            // For module-sourced items
            if let moduleId = item.moduleId, let module = ModuleManager.shared.modules.first(where: { $0.id == moduleId }) {
                do {
                    let runner = ModuleJSRunner()
                    try await runner.load(module: module)

                    // Fetch episodes via detailHref or search
                    var episodes: [EpisodeLink] = []
                    if let href = item.detailHref {
                        episodes = try await runner.fetchEpisodes(url: href)
                    } else {
                        let results = try await runner.search(keyword: item.mediaTitle)
                        if let match = results.first {
                            episodes = try await runner.fetchEpisodes(url: match.href)
                        }
                    }

                    guard !episodes.isEmpty else {
                        return nil
                    }

                    guard let nextEp = EpisodeNavigator.next(afterHref: currentHref, orNumber: currentEpNum, in: episodes) else {
                        return nil
                    }
                    let streams = try await runner.fetchStreams(episodeUrl: nextEp.href).sorted { $0.title < $1.title }

                    guard !streams.isEmpty else { return nil }
                    currentHref = nextEp.href
                    return (streams: streams, episodeNumber: Int(nextEp.number), episodeHref: nextEp.href)
                } catch {
                    Logger.shared.log("[ContinueWatching] Next episode failed (module): \(error)", type: "Error")
                    return nil
                }
            }
            // For AniList-sourced items with detailHref
            else if let href = item.detailHref {
                do {
                    let episodes = try await JSEngine.shared.fetchEpisodes(url: href)
                    guard let nextEp = EpisodeNavigator.next(afterHref: currentHref, orNumber: currentEpNum, in: episodes) else {
                        return nil
                    }
                    let streams = try await JSEngine.shared.fetchStreams(episodeUrl: nextEp.href).sorted { $0.title < $1.title }
                    guard !streams.isEmpty else { return nil }
                    currentHref = nextEp.href
                    return (streams: streams, episodeNumber: Int(nextEp.number), episodeHref: nextEp.href)
                } catch {
                    Logger.shared.log("[ContinueWatching] Next episode failed (anilist): \(error)", type: "Error")
                    return nil
                }
            }
            // No way to fetch next episode
            else {
                return nil
            }
        }

        // Anchor on the current episode's href (number repeats on flat multi-season lists),
        // so a post-advance refetch resolves the episode actually on screen.
        let onExpired: StreamRefetchLoader? = { episodeNumber, episodeHref in
            if let moduleId = item.moduleId,
               let module = ModuleManager.shared.modules.first(where: { $0.id == moduleId }),
               let href = item.detailHref {
                let runner = ModuleJSRunner()
                try await runner.load(module: module)
                let episodes = try await runner.fetchEpisodes(url: href)
                guard let ep = EpisodeNavigator.resolve(href: episodeHref, orNumber: episodeNumber, in: episodes) else { return [] }
                return try await runner.fetchStreams(episodeUrl: ep.href).sorted { $0.title < $1.title }
            } else if let href = item.detailHref {
                let episodes = try await JSEngine.shared.fetchEpisodes(url: href)
                guard let ep = EpisodeNavigator.resolve(href: episodeHref, orNumber: episodeNumber, in: episodes) else { return [] }
                return try await JSEngine.shared.fetchStreams(episodeUrl: ep.href).sorted { $0.title < $1.title }
            }
            return []
        }

        let storedStreams = item.allStreams?.compactMap { $0.asStreamResult } ?? []

        #if os(iOS)
        // Downloaded episodes saved a local URL: a file:// (MP4) or a 127.0.0.1 proxy URL
        // (HLS). The HLS proxy only works while DownloadManager's server is running, which
        // this path never starts — so replaying the stored URL fails and the onStreamExpired
        // fallback silently re-extracts the ONLINE stream. Re-resolve through getStream() to
        // get a fresh, server-backed local stream and drop the online fallback entirely.
        let isLocal = url.isFileURL || url.host == "127.0.0.1" || url.host?.lowercased() == "localhost"
        if isLocal, let download = DownloadManager.shared.completedDownload(
            mediaTitle: item.mediaTitle,
            episodeNumber: item.episodeNumber,
            aniListID: item.aniListID,
            moduleId: item.moduleId,
            streamTitle: item.streamTitle,
            episodeHref: item.episodeHref
        ) {
            Task {
                guard let localStream = await DownloadManager.shared.getStream(for: download) else {
                    ToastManager.shared.show(message: "Der Download fehlt. Lade die Folge für die Offline-Wiedergabe erneut herunter.", type: .error)
                    return
                }
                PlayerPresenter.shared.presentPlayer(stream: localStream, context: context, onWatchNext: onWatchNext)
            }
            return
        }

        // Saved remote URLs may already be expired. Resolving a fresh video
        // before mounting the AVPlayer avoids a black frame / 0:00 player.
        // The user sees the same fullscreen skeleton as a regular episode tap.
        if !isLocal, item.detailHref != nil, let onExpired {
            PlaybackPerformance.shared.begin(title: item.mediaTitle, episode: item.episodeNumber)
            PlayerPresenter.shared.presentResolvingEpisode(
                title: item.mediaTitle,
                episode: item.episodeNumber,
                artwork: item.imageUrl,
                onResolve: {
                    let fresh = try await onExpired(item.episodeNumber, item.episodeHref)
                    try Task.checkCancellation()
                    guard !fresh.isEmpty else {
                        throw NSError(
                            domain: "Shirox.Resume", code: 2,
                            userInfo: [NSLocalizedDescriptionKey:
                                "Der gespeicherte Stream ist abgelaufen. Es wurde kein Ersatz gefunden."]
                        )
                    }
                    let chosen = PlaybackLanguagePolicy.preferredStream(in: fresh, current: stream)
                        ?? fresh[0]
                    PlayerPresenter.shared.presentPlayer(
                        stream: chosen, streams: fresh, context: context,
                        onWatchNext: onWatchNext, onStreamExpired: onExpired)
                },
                onChooseSource: {
                    if item.moduleId != nil, item.detailHref != nil {
                        navTarget = .detail(item)
                    } else if item.aniListID != nil {
                        navTarget = .anilist(item)
                    }
                }
            )
            return
        }
        if !isLocal {
            // Legacy Continue Watching entries may lack a detail href entirely. They still
            // must NOT mount an expired, persisted CDN URL (the black 0:00 / short clip bug).
            // Use the existing headless Smart Play search to rediscover the exact episode.
            PlaybackPerformance.shared.begin(title: item.mediaTitle, episode: item.episodeNumber)
            PlayerPresenter.shared.presentResolvingPlayer(
                mediaId: playbackIdentity.aniListID, title: item.mediaTitle,
                episode: item.episodeNumber, artwork: item.imageUrl,
                onStreamsLoaded: { fresh, preferred, resolvedHref, resolvedCount, resolvedEpisodeHref in
                    guard let selected = PlaybackLanguagePolicy.preferredStream(
                        in: fresh, current: preferred ?? stream
                    ) ?? preferred else { return }
                    let resolvedModule = ModuleManager.shared.activeModule
                    let refreshedContext = PlayerContext(
                        mediaTitle: context.mediaTitle,
                        episodeNumber: context.episodeNumber,
                        episodeTitle: context.episodeTitle,
                        imageUrl: context.imageUrl,
                        aniListID: context.aniListID,
                        malID: context.malID,
                        moduleId: resolvedModule?.id ?? context.moduleId,
                        totalEpisodes: resolvedCount ?? context.totalEpisodes,
                        availableEpisodes: resolvedCount ?? context.availableEpisodes,
                        isAiring: context.isAiring,
                        resumeFrom: context.resumeFrom,
                        detailHref: resolvedHref,
                        episodeHref: resolvedEpisodeHref,
                        streamTitle: selected.title,
                        workingDetailHref: resolvedHref,
                        thumbnailUrl: context.thumbnailUrl
                    )
                    let refreshedExpired: StreamRefetchLoader? = {
                        guard let href = resolvedHref, let module = resolvedModule else { return nil }
                        return { episodeNumber, episodeHref in
                            let runner = ModuleJSRunner()
                            try await runner.load(module: module)
                            let episodes = try await runner.fetchEpisodes(url: href)
                            guard let target = EpisodeNavigator.resolve(
                                href: episodeHref, orNumber: episodeNumber, in: episodes
                            ) else { return [] }
                            return try await runner.fetchStreams(episodeUrl: target.href)
                        }
                    }()
                    let refreshedNext: WatchNextLoader? = {
                        guard let href = resolvedHref, let module = resolvedModule else { return nil }
                        var currentHref = resolvedEpisodeHref
                        return { currentNumber in
                            let runner = ModuleJSRunner()
                            try await runner.load(module: module)
                            let episodes = try await runner.fetchEpisodes(url: href)
                            guard let next = EpisodeNavigator.next(
                                afterHref: currentHref, orNumber: currentNumber, in: episodes
                            ) else { return nil }
                            let streams = try await runner.fetchStreams(episodeUrl: next.href)
                            guard !streams.isEmpty else { return nil }
                            currentHref = next.href
                            return (streams: streams, episodeNumber: Int(next.number),
                                    episodeHref: next.href)
                        }
                    }()
                    PlayerPresenter.shared.presentPlayer(
                        stream: selected, streams: fresh, context: refreshedContext,
                        onWatchNext: refreshedNext, onStreamExpired: refreshedExpired)
                },
                onChooseSource: {
                    if item.aniListID != nil {
                        navTarget = .anilist(item)
                    } else {
                        ToastManager.shared.show(
                            message: "Suche nach dem Titel, um eine andere Quelle auszuwählen.",
                            type: .error)
                    }
                }
            )
            return
        }
        PlayerPresenter.shared.presentPlayer(
            stream: stream, streams: storedStreams, context: context,
            onWatchNext: onWatchNext, onStreamExpired: onExpired)
        #endif
    }

    @ViewBuilder
    private func contextMenuItems(for item: ContinueWatchingItem) -> some View {
        if item.moduleId == GermanFilmCatalog.moduleID {
            if let title = GermanFilmCatalog.title(for: item) {
                Button {
                    navTarget = .film(title)
                } label: {
                    Label("Filmdetails anzeigen", systemImage: "film")
                }
            }
        } else if item.detailHref != nil, let mid = item.moduleId {
            Button {
                if let module = ModuleManager.shared.modules.first(where: { $0.id == mid }) {
                    ModuleManager.shared.selectModule(module)
                }
                navTarget = .detail(item)
            } label: {
                Label("Details anzeigen", systemImage: "list.bullet.below.rectangle")
            }
        }
        if item.aniListID != nil {
            Button {
                navTarget = .anilist(item)
            } label: {
                Label("Auf AniList ansehen", systemImage: "tv")
            }
        }
        Button(role: .destructive) {
            ContinueWatchingManager.shared.remove(item)
        } label: {
            Label("Aus „Weiterschauen“ entfernen", systemImage: "xmark.circle")
        }
    }
}

// MARK: - Card Display

/// The card and VoiceOver must describe the same episode as the resume coordinator.
/// A saved position can belong to a rewatch, even if a previous viewing is complete.
struct ContinueWatchingCardInfo {
    let isFilm: Bool
    let isCaughtUp: Bool
    let episode: String
    let status: String
    let progress: Double?
    let remaining: String?
    let accessibilityLabel: String

    init(_ item: ContinueWatchingItem) {
        isFilm = item.moduleId == GermanFilmCatalog.moduleID
        let available = item.availableEpisodes ?? 0
        let ongoing = item.isAiring ?? (item.totalEpisodes.map { available < $0 } ?? true)
        isCaughtUp = !isFilm && item.isPlaceholder && ongoing && available > 0 && item.episodeNumber > available

        let season = item.episodeHref.flatMap { ModuleSeasonRouting.seasonNumber(for: $0) } ?? item.sourceSeason
        let number = item.episodeHref.flatMap { ModuleSeasonRouting.episodeNumber(for: $0) } ?? item.sourceEpisode
        if isFilm {
            episode = "Film"
        } else if isCaughtUp {
            episode = "Bis Folge \(available)"
        } else if item.isPlaceholder, item.sourceReferenceOnly == true, item.episodeHref == nil {
            // The next link is resolved on tap. A guessed episode after a season finale
            // could name a non-existent episode, e.g. season 1 episode 11 instead of S2E1.
            episode = "Nächste Folge"
        } else if let season, let number {
            episode = "Staffel \(season) · Folge \(number)"
        } else if let count = item.availableEpisodes ?? item.totalEpisodes,
                  count >= item.episodeNumber, count > 0, number == nil {
            episode = "Folge \(item.episodeNumber) von \(count)"
        } else {
            // An outdated count must never lower the actual resume target.
            episode = "Folge \(number ?? item.episodeNumber)"
        }

        if !item.isPlaceholder, item.totalSeconds.isFinite, item.watchedSeconds.isFinite,
           item.totalSeconds > 0, item.watchedSeconds >= 0 {
            let position = EpisodePlaybackProgress(item)
            progress = position.fraction
            status = position.label
            let seconds = item.totalSeconds - item.watchedSeconds
            let minutes = Int(ceil(min(31_536_000, max(0, seconds)) / 60))
            remaining = minutes > 0 ? "Noch \(minutes) Min." : nil
            let spokenTime = minutes == 1 ? "Noch eine Minute" : "Noch \(minutes) Minuten"
            accessibilityLabel = [item.mediaTitle, episode, "\(Int(position.fraction * 100)) Prozent",
                                  minutes > 0 ? spokenTime : "Beendet"].joined(separator: ", ")
        } else {
            progress = nil
            remaining = nil
            if isCaughtUp {
                status = "Alle verfügbaren Folgen gesehen"
            } else if item.isPlaceholder {
                status = isFilm || item.sourceReferenceOnly == true ? "Jetzt abspielen" : "Als Nächstes"
            } else {
                status = "Fortsetzen"
            }
            accessibilityLabel = [item.mediaTitle, episode, status].joined(separator: ", ")
        }
    }
}

struct ContinueWatchingCardDisplay: View {
    let item: ContinueWatchingItem
    let info: ContinueWatchingCardInfo
    @State private var episodeThumbnail: String?

    private var displayImageUrl: String {
        [episodeThumbnail, item.thumbnailUrl, item.imageUrl].compactMap { $0 }.first { !$0.isEmpty } ?? ""
    }

    private var icon: String {
        if info.isCaughtUp { return "checkmark.circle.fill" }
        return item.isPlaceholder && !info.isFilm ? "arrow.right.circle.fill" : "play.fill"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Color.clear
                .aspectRatio(16/9, contentMode: .fit)
                .overlay(
                    CachedAsyncImage(urlString: displayImageUrl)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                )
                .overlay(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.45),
                            .init(color: .black.opacity(0.85), location: 1)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .overlay(alignment: .topTrailing) {
                    if let remaining = info.remaining {
                        Text(remaining)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.72), in: Capsule())
                            .padding(8)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    HStack(spacing: 5) {
                        Image(systemName: icon)
                        Text(info.episode)
                    }
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .padding(10)
                }
                .overlay(alignment: .bottom) {
                    if let progress = info.progress {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Color.white.opacity(0.25)
                                Color.white.frame(width: geo.size.width * progress)
                            }
                        }
                        .frame(height: 4)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .shadow(color: .black.opacity(0.3), radius: 6, x: 0, y: 3)

            Text(item.mediaTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
            Text(info.status)
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .multilineTextAlignment(.leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(info.accessibilityLabel))
        // Sync may keep a card's UUID while advancing to a different episode.
        .task(id: thumbnailKey) {
            episodeThumbnail = nil
            guard let id = item.aniListID ?? item.malID else { return }
            let provider: ProviderType = item.aniListID == nil ? .mal : .anilist
            if !info.isCaughtUp, let thumb = await TVDBMappingService.shared.getEpisode(
                for: id, episodeNumber: item.episodeNumber, provider: provider)?.thumbnail, !thumb.isEmpty {
                guard !Task.isCancelled else { return }
                episodeThumbnail = thumb
                return
            }
            guard !Task.isCancelled, item.thumbnailUrl?.isEmpty != false else { return }
            let artwork = await TVDBMappingService.shared.getArtwork(for: id, provider: provider)
            guard !Task.isCancelled else { return }
            episodeThumbnail = artwork.fanart ?? artwork.poster
        }
    }

    private var thumbnailKey: String {
        "\(item.aniListID ?? 0):\(item.malID ?? 0):\(item.episodeNumber):\(info.isCaughtUp)"
    }
}


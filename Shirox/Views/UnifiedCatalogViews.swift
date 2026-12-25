import SwiftUI
#if os(iOS)
import SafariServices
#endif

struct CatalogAccessSettings: View {
    @ObservedObject private var config = CatalogConfiguration.shared
    @State private var token = ""
    var body: some View {
        Section("Serien- und Filmkatalog") {
            Image("TMDBLogo").resizable().scaledToFit().frame(width: 70, height: 50).accessibilityLabel("TMDB")
            SecureField("Kostenloser TMDB-Lesezugang", text: $token)
                .autocorrectionDisabled()
            Button("Katalogzugang speichern") { config.save(token); token = "" }
                .disabled(token.isEmpty)
            if config.hasToken {
                Button("Katalogzugang entfernen", role: .destructive) { config.remove() }
            }
            if let message = config.message { Text(message).font(.caption).foregroundStyle(.secondary) }
            Link("Kostenlosen TMDB-Zugang einrichten", destination: URL(string: "https://www.themoviedb.org/settings/api")!)
            Text("Einmalige Einrichtung für deutsche Beschreibungen und Toplisten. Keine kostenpflichtigen Dienste und kein eigener Server. Streamingquellen funktionieren unabhängig davon.")
                .font(.caption).foregroundStyle(.secondary)
            Link("Metadaten und Bilder: TMDB", destination: URL(string: "https://www.themoviedb.org")!)
            Text("This product uses the TMDB API but is not endorsed or certified by TMDB.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }
}

struct UnifiedHomeSections: View {
    @ObservedObject var animeVM: HomeViewModel
    @ObservedObject private var catalog = UnifiedCatalog.shared
    @ObservedObject private var sources = SourceCatalog.shared
    @ObservedObject private var films = GermanFilmCatalog.shared
    @ObservedObject private var availability = CatalogAvailabilityStore.shared
    @ObservedObject private var configuration = CatalogConfiguration.shared
    @ObservedObject private var history = ContinueWatchingManager.shared
    @ObservedObject private var watchlist = CatalogWatchlist.shared
    @State private var filter = "Alle"
    private var rows: [CatalogRow] {
        var rows = filter == "Filme" ? [] : sources.rows
        if filter == "Alle" || filter == "Filme" {
            if !films.justWatchTitles.isEmpty {
                rows.append(CatalogRow(id: "justwatch-free", name: "Kinofilme · JustWatch TV Free", titles: films.justWatchTitles))
            }
            if !films.dailymeTitles.isEmpty {
                rows.append(CatalogRow(id: "dailyme", name: "dailyme · Ganze Filme", titles: Array(films.dailymeTitles.prefix(24))))
            }
            if !films.netzkinoTitles.isEmpty {
                rows.append(CatalogRow(id: "netzkino", name: "Netzkino · Highlights und Neuheiten", titles: films.netzkinoTitles))
            }
            if filter == "Filme", films.dailymeTitles.count > 24 {
                let more = films.dailymeTitles.dropFirst(24).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                let groups = Dictionary(grouping: more) { title -> String in
                    let letter = title.name.prefix(1).uppercased().folding(options: .diacriticInsensitive, locale: .current)
                    switch letter {
                    case "A"..."C": return "A–C"
                    case "D"..."F": return "D–F"
                    case "G"..."J": return "G–J"
                    case "K"..."M": return "K–M"
                    case "N"..."R": return "N–R"
                    case "S"..."T": return "S–T"
                    case "U"..."Z": return "U–Z"
                    default: return "0–9"
                    }
                }
                for key in groups.keys.sorted() {
                    rows.append(CatalogRow(id: "dailyme-" + key, name: "dailyme · " + key, titles: groups[key] ?? []))
                }
            }
        }
        let visible = rows.map { row in
            CatalogRow(id: row.id, name: row.name, titles: availability.rank(row.titles.filter { filter == "Alle" || $0.kind.label == filter }))
        }.filter { !$0.titles.isEmpty }
        let all = visible.flatMap { $0.titles }
        var seen = Set<String>()
        let confirmed = availability.rank(all).filter { availability.state($0.id) == .played && seen.insert($0.id).inserted }
        let genres = Set(history.items.flatMap { item in all.first(where: { $0.name.caseInsensitiveCompare(item.mediaTitle) == .orderedSame })?.genres ?? [] })
        seen = []
        let suggestions = all.filter { !genres.isEmpty && !Set($0.genres).isDisjoint(with: genres) && seen.insert($0.id).inserted }
        var result = visible
        let saved = watchlist.titles.filter { filter == "Alle" || $0.kind.label == filter }
        if !saved.isEmpty { result.insert(CatalogRow(id: "watchlist", name: "Meine Merkliste", titles: availability.rank(saved)), at: 0) }
        if !suggestions.isEmpty { result.insert(CatalogRow(id: "for-you", name: "Für dich", titles: availability.rank(suggestions)), at: 0) }
        if !confirmed.isEmpty { result.insert(CatalogRow(id: "confirmed", name: "Zuletzt erfolgreich abgespielt", titles: confirmed), at: 0) }
        return result
    }
    var body: some View {
        let visibleRows = rows
        return LazyVStack(alignment: .leading, spacing: 24) {
            Picker("Inhalte", selection: $filter) {
                ForEach(["Alle", "Serien", "Anime", "Filme"], id: \.self) { Text($0).tag($0) }
            }.pickerStyle(.segmented).padding(.horizontal)
            if let featured = visibleRows.first?.titles.first {
                NavigationLink { CatalogDetailScreen(title: featured) } label: { CatalogHero(title: featured) }
                    .buttonStyle(.plain)
            }
            if filter != "Filme" && sources.loading { ProgressView("Quellenkatalog wird geladen …").padding(.horizontal) }
            ForEach(visibleRows) { row in CatalogShelf(row: row) }
            if filter != "Filme" {
                ForEach(sources.errors, id: \.self) { message in
                    Text(message).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                }
            }
            if filter == "Alle" || filter == "Filme" {
                if films.loading { ProgressView("Filme werden geladen …").padding(.horizontal) }
                if let error = films.error {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(error, systemImage: "info.circle").font(.footnote).foregroundStyle(.secondary)
                        Button("Filme erneut laden") { Task { await films.load(force: true) } }
                    }.padding(.horizontal)
                }
                Text("Kostenlose Spielfilme mit Werbung · JustWatch TV Free, dailyme und Netzkino")
                    .font(.caption2).foregroundStyle(.secondary).padding(.horizontal)
            }
            if visibleRows.isEmpty, filter != "Filme", !sources.loading, !films.loading {
                Text("Noch keine Katalogdaten verfügbar. Die Suche in deinen Streamingquellen bleibt nutzbar.")
                    .foregroundStyle(.secondary).padding()
            }
            Link("Metadaten und Bilder: TMDB", destination: URL(string: "https://www.themoviedb.org")!)
                .font(.caption2).foregroundStyle(.secondary).padding(.horizontal)
        }
        .task { await films.load() }
        .task { async let metadata: () = catalog.load(); async let source: () = sources.load(); _ = await (metadata, source) }
        .onChange(of: configuration.hasToken) { _ in Task { await catalog.load() } }
        .onReceive(ModuleManager.shared.$modules.dropFirst()) { _ in
            Task { await sources.load() }
        }
    }
}

struct CatalogShelf: View {
    let row: CatalogRow
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(row.name).font(.title3.bold()).padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(row.titles) { title in
                        NavigationLink { CatalogDetailScreen(title: title) } label: {
                            CatalogPoster(title: title).frame(width: 145)
                        }.buttonStyle(.plain)
                    }
                }.padding(.horizontal)
            }
        }
    }
}

struct FilmWebSearchButton: View {
    let query: String
    @State private var showingSearch = false

    var body: some View {
        if let url = KinoXFilmSearch.url(for: query) {
            VStack(alignment: .leading, spacing: 5) {
                #if os(iOS)
                Button { showingSearch = true } label: {
                    Label("Auf KinoX suchen", systemImage: "safari")
                }
                .buttonStyle(.bordered)
                .sheet(isPresented: $showingSearch) {
                    FilmSearchBrowser(url: url).ignoresSafeArea()
                }
                #elseif os(macOS)
                Link("Auf KinoX suchen", destination: url)
                #endif
                #if os(iOS) || os(macOS)
                Text("Externe Suche auf kinox.fans · Ton und Verfügbarkeit ungeprüft")
                    .font(.caption).foregroundStyle(.secondary)
                #endif
            }
        }
    }
}

#if os(iOS)
private struct FilmSearchBrowser: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
#endif

private extension CatalogTitle {
    var listingOnly: Bool { kind == .movie && filmChannel == JustWatchFilmSource.listingChannel }
    var filmInfo: String {
        [filmChannel, year, durationMinutes.map { "\($0) Min." }].compactMap { $0 }.joined(separator: " · ")
    }
}

private struct FilmArtworkFallback: View {
    let title: CatalogTitle
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color.indigo.opacity(0.65), Color.black], startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(spacing: 10) {
                Image(systemName: "film").font(.largeTitle)
                Text(title.filmChannel ?? "Film").font(.subheadline.bold())
            }.foregroundStyle(.white)
        }
    }
}

struct CatalogPoster: View {
    let title: CatalogTitle
    @ObservedObject private var availability = CatalogAvailabilityStore.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geometry in
                AsyncImage(url: title.poster.flatMap(URL.init(string:))) { image in image.resizable().scaledToFill() }
                placeholder: {
                    if title.kind == .movie { FilmArtworkFallback(title: title) }
                    else { ZStack { Color.gray.opacity(0.2); Image(systemName: "play.rectangle").font(.largeTitle) } }
                }
                    .frame(width: geometry.size.width, height: geometry.size.height).clipped()
            }.aspectRatio(2.0 / 3.0, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            Text(title.name).font(.subheadline.weight(.semibold)).lineLimit(2)
            if title.kind == .movie, !title.filmInfo.isEmpty {
                Text(title.filmInfo).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if let synopsis = title.synopsis, !synopsis.isEmpty {
                Text(synopsis).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Text(title.listingOnly ? "Verfügbarkeit prüfen" : availability.state(title.id).label)
                .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
        }.foregroundStyle(.primary)
    }
}

private struct CatalogHero: View {
    let title: CatalogTitle
    var showsAction = true
    @Environment(\.horizontalSizeClass) private var sizeClass
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottomLeading) {
                AsyncImage(url: (title.backdrop ?? title.poster).flatMap(URL.init(string:))) { image in image.resizable().scaledToFill() }
                placeholder: {
                    if title.kind == .movie { FilmArtworkFallback(title: title) }
                    else { Color.gray.opacity(0.2) }
                }
                    .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                LinearGradient(colors: [.clear, .black.opacity(0.95)], startPoint: .top, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 10) {
                    Text(title.kind == .movie ? "FILM" : title.kind.label.uppercased()).font(.caption.bold()).tracking(2)
                    Text(title.name).font(sizeClass == .compact ? .title2.bold() : .largeTitle.bold()).lineLimit(2)
                    if let synopsis = title.synopsis, !synopsis.isEmpty { Text(synopsis).font(.subheadline).lineLimit(2) }
                    if showsAction {
                        Label(title.listingOnly ? "Verfügbarkeit prüfen" : "Details und Wiedergabe",
                              systemImage: title.listingOnly ? "magnifyingglass" : "play.fill")
                            .font(.subheadline.bold()).padding(.horizontal, 16).padding(.vertical, 10)
                            .background(.white, in: Capsule()).foregroundStyle(.black)
                    }
                }.foregroundStyle(.white).padding(sizeClass == .compact ? 16 : 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.frame(width: geometry.size.width, height: geometry.size.height).clipped()
        }.frame(height: sizeClass == .compact ? 260 : 330)
            .clipShape(RoundedRectangle(cornerRadius: 18)).padding(.horizontal)
    }
}

struct CatalogDetailScreen: View {
    let title: CatalogTitle
    @State private var seasons: [CatalogSeason] = []
    @State private var episodes: [CatalogEpisode] = []
    @State private var season = 1
    @State private var loading = false
    @State private var error: String?
    @State private var playTask: Task<Void, Never>?
    @State private var sourceSynopsis: String?
    @State private var sourceMetadata: ModuleJSRunner.SourceMetadata?
    @State private var filmPage: FilmPortalPage?
    @State private var listingDetails: CatalogTitle?
    @State private var filmCheckID = UUID()
    @State private var checkingFilm = false
    private var displayedTitle: CatalogTitle {
        var value = filmPage?.title ?? listingDetails ?? title
        if let sourceSynopsis { value.synopsis = sourceSynopsis }
        if let image = sourceMetadata?.image, value.poster?.isEmpty != false { value.poster = image }
        if let backdrop = sourceMetadata?.backdrop { value.backdrop = backdrop }
        if let synopsis = sourceMetadata?.synopsis { value.synopsis = synopsis }
        return value
    }
    @State private var sourceEpisodes: [EpisodeLink] = []
    @State private var sourceIndex: [Int: [Int: EpisodeLink]] = [:]
    @ObservedObject private var availability = CatalogAvailabilityStore.shared
    @ObservedObject private var watchlist = CatalogWatchlist.shared

    @ObservedObject private var history = ContinueWatchingManager.shared

    private var savedItem: ContinueWatchingItem? {
        history.latestItem(aniListID: title.anime?.provider == .anilist ? title.anime?.id : nil,
                           moduleId: title.moduleID, mediaTitle: title.name, detailHref: title.sourceHref)
    }
    private var firstEpisode: Int { title.sourceHref == nil ? 1 : (episodes.first?.number ?? 1) }
    private var resumeLabel: String {
        guard let item = savedItem else { return title.kind == .movie ? "Abspielen" : "Folge \(firstEpisode) abspielen" }
        if title.kind == .movie { return EpisodePlaybackProgress(item).resumeSeconds == nil ? "Abspielen" : "Weiterschauen" }
        if item.isPlaceholder, item.sourceReferenceOnly == true, item.episodeHref == nil {
            return "Nächste Folge abspielen"
        }
        let s = item.episodeHref.flatMap { ModuleSeasonRouting.seasonNumber(for: $0) } ?? item.sourceSeason ?? 1
        let e = item.episodeHref.flatMap { ModuleSeasonRouting.episodeNumber(for: $0) } ?? item.sourceEpisode ?? item.episodeNumber
        return "\(item.watchedSeconds > 0 ? "Weiterschauen" : "Abspielen") · S\(s) F\(e)"
    }
    @ViewBuilder private var synopsisText: some View {
        if let synopsis = displayedTitle.synopsis, !synopsis.isEmpty { Text(synopsis) }
        else if !checkingFilm { Text("Deutsche Beschreibung nicht verfügbar.").foregroundStyle(.secondary) }
    }

    private func sourceLink(_ number: Int) -> EpisodeLink? {
        sourceIndex[season]?[number]
    }
    private func record(_ number: Int) -> EpisodePlaybackProgress? {
        history.episodeRecord(aniListID: title.anime?.provider == .anilist ? title.anime?.id : nil,
            moduleId: title.moduleID, mediaTitle: title.name, detailHref: title.sourceHref,
            episodeNumber: number, episodeHref: sourceLink(number)?.href, season: season)
    }
    private func watched(_ number: Int) -> Bool {
        let link = sourceLink(number)
        let aid = title.anime?.provider == .anilist ? title.anime?.id : nil
        if history.isWatchedHref(aniListID: aid, moduleId: title.moduleID, mediaTitle: title.name, episodeHref: link?.href) { return true }
        // Numeric markers cannot identify a season in a multi-season source list.
        guard seasons.count <= 1 else { return false }
        return history.isWatched(aniListID: aid, moduleId: title.moduleID, mediaTitle: title.name,
                                 episodeNumber: link.map { Int($0.number) } ?? number)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                CatalogHero(title: displayedTitle, showsAction: false)
                LazyVStack(alignment: .leading, spacing: 16) {
                    Text(title.name).font(.title.bold())
                    if title.kind == .movie {
                        Text(displayedTitle.filmInfo.isEmpty ? "Film" : "Film · " + displayedTitle.filmInfo).foregroundStyle(.secondary)
                    } else {
                        Text([title.kind.label, title.year].compactMap { $0 }.joined(separator: " · ")).foregroundStyle(.secondary)
                    }
                    if !displayedTitle.listingOnly {
                        Text(availability.state(title.id).label).font(.caption)
                    }
                    Button { watchlist.toggle(displayedTitle) } label: {
                        Label(watchlist.contains(title) ? "Aus Merkliste entfernen" : "Zur Merkliste hinzufügen",
                              systemImage: watchlist.contains(title) ? "checkmark" : "plus")
                    }.buttonStyle(.bordered)
                    if title.kind != .movie { synopsisText }
                    if let media = title.anime {
                        NavigationLink("Anime-Details und Merkliste") { AniListDetailView(mediaId: media.id, preloadedMedia: media) }
                    }
                    if displayedTitle.listingOnly {
                        if checkingFilm {
                            ProgressView("Deutsche Fassung wird geprüft …")
                        } else {
                            Button { filmCheckID = UUID() } label: {
                                Label("Verfügbarkeit erneut prüfen", systemImage: "arrow.clockwise")
                            }.buttonStyle(.bordered)
                        }
                    } else {
                        Button {
                            if title.kind == .movie { AutomaticPlaybackCoordinator.shared.playFilm(displayedTitle, saved: savedItem, resolved: filmPage) }
                            else if let item = savedItem { AutomaticPlaybackCoordinator.shared.resume(item) }
                            else { play(episode: firstEpisode) }
                        } label: {
                            Label(resumeLabel, systemImage: "play.fill")
                                .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 8)
                        }.buttonStyle(.borderedProminent).disabled(loading || (title.kind == .movie ? title.moduleID != GermanFilmCatalog.moduleID :
                            (savedItem == nil && title.sourceHref != nil && episodes.isEmpty)))
                        if let item = savedItem, item.totalSeconds > 0 {
                            EpisodeProgressIndicator(record: EpisodePlaybackProgress(item))
                        }
                        Text(title.kind == .movie ? "Wiedergabe im Originalplayer des Anbieters · Kostenlos mit Werbung" :
                            "Deutsch bevorzugt · danach deutsche, zuletzt englische Untertitel")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if title.kind == .movie {
                        FilmWebSearchButton(query: displayedTitle.name)
                        if let error { Text(error).font(.footnote).foregroundStyle(.secondary) }
                        synopsisText
                    }
                    if !seasons.isEmpty {
                        Picker("Staffel", selection: $season) {
                            ForEach(seasons) { Text($0.name).tag($0.number) }
                        }.pickerStyle(.menu)
                    }
                    ForEach(episodes) { episode in
                        Button { play(episode: episode.number) } label: {
                            HStack {
                                Text("\(episode.number)").font(.title3.monospacedDigit()).frame(width: 35)
                                VStack(alignment: .leading) {
                                    Text(episode.name).font(.subheadline.weight(.semibold))
                                    if let progress = record(episode.number) {
                                        EpisodeProgressIndicator(record: progress, isWatched: watched(episode.number))
                                    } else if watched(episode.number) {
                                        Label("Gesehen", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                                    }
                                    if !episode.released { Text("Noch nicht veröffentlicht").font(.caption).foregroundStyle(.secondary) }
                                }
                                Spacer(); Image(systemName: "play.circle.fill")
                            }.padding(12).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
                        }.buttonStyle(.plain).disabled(!episode.released || loading)
                    }
                    if loading { ProgressView("Quelle und Folge werden geprüft …") }
                    if title.kind != .movie, let error { Text(error).font(.footnote).foregroundStyle(.secondary) }
                    if title.isTMDB {
                        Link("Metadaten: TMDB", destination: URL(string: "https://www.themoviedb.org/\(title.tmdbType)/\(title.remoteID)")!)
                            .font(.caption)
                    }
                }.padding(.horizontal, 20)
            }.padding(.bottom, 28).frame(maxWidth: 1100).frame(maxWidth: .infinity)
        }
        .navigationTitle(title.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: filmCheckID) {
            if title.kind == .movie {
                guard title.moduleID == GermanFilmCatalog.moduleID, title.sourceHref != nil else {
                    error = "Nur Katalogeintrag. Suche den Film unter „Filme auf Deutsch“."
                    return
                }
                checkingFilm = true
                filmPage = nil
                self.error = nil
                defer { if !Task.isCancelled { checkingFilm = false } }
                do {
                    if title.listingOnly {
                        let details = try await JustWatchFilmSource.inspect(title)
                        try Task.checkCancellation()
                        listingDetails = details.title
                        let page = try details.playback.get()
                        guard page.title.id == title.id, page.accepts(page.playerURL) else { throw FilmPlaybackError.unavailable }
                        filmPage = page
                    } else {
                        let result = try await GermanFilmCatalog.shared.resolve(title)
                        try Task.checkCancellation()
                        filmPage = result
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    if let reason = error as? FilmPlaybackError {
                        if case .unavailable = reason, title.listingOnly {
                            self.error = "Bei JustWatch TV Free ist zurzeit keine kostenlose deutsche Fassung bestätigt. Beim Öffnen aus der Merkliste prüft Shirox erneut."
                        } else { self.error = reason.localizedDescription }
                    } else { self.error = "Die Verfügbarkeit konnte gerade nicht geprüft werden." }
                }
                return
            }
            if let href = title.sourceHref, let bundled = BundledUnifiedSource.module {
                let module = SourceModuleRevision.effective(ModuleManager.shared.modules.first { $0.id == bundled.id } ?? bundled)
                do {
                    let runner = ModuleJSRunner(); runner.allowsVerificationPrompt = false; try await runner.load(module: module)
                    sourceEpisodes = try await PlaybackDeadline.run(seconds: 25) { try await runner.fetchEpisodes(url: href) }
                    let groups = DetailEpisodeSequence.index(sourceEpisodes)
                    sourceIndex = groups
                    seasons = groups.keys.sorted().map { CatalogSeason(number: $0, name: "Staffel \($0)", episodeCount: groups[$0]?.count ?? 0) }
                    let savedSeason = savedItem?.episodeHref.flatMap { ModuleSeasonRouting.seasonNumber(for: $0) } ?? savedItem?.sourceSeason
                    season = savedSeason.flatMap { groups[$0] == nil ? nil : $0 } ?? seasons.first?.number ?? 1
                    await loadEpisodes()
                    if sourceEpisodes.isEmpty { error = "Die Quelle hat keine Folgen geliefert. Bitte später erneut versuchen." }
                    // Artwork and synopsis are optional. A slow metadata request
                    // must not delay the episode picker or the Play button.
                    sourceMetadata = try? await PlaybackDeadline.run(seconds: 6) {
                        try await runner.sourceMetadata(url: href)
                    }
                } catch { self.error = error.localizedDescription }
                return
            }
            do {
                seasons = try await UnifiedCatalog.shared.seasons(title)
                if let saved = savedItem { season = saved.episodeHref.flatMap { ModuleSeasonRouting.seasonNumber(for: $0) } ?? saved.sourceSeason ?? 1 }
                await loadEpisodes()
            }
            catch { self.error = error.localizedDescription }
            if let anime = title.anime {
                let count = anime.nextAiringEpisode.map { max(0, $0.episode - 1) }
                    ?? (["FINISHED", "finished_airing"].contains(anime.status ?? "") ? anime.episodes ?? 0 : 0)
                if count > 0 {
                    episodes = (1...min(count, 3000)).map { CatalogEpisode(number: $0, name: "Folge \($0)", airDate: nil, knownReleased: true) }
                }
                sourceSynopsis = await UnifiedCatalog.shared.germanDescription(title)
            }
        }
        .onChange(of: season) { _ in Task { await loadEpisodes() } }
    }

    private func loadEpisodes() async {
        if title.sourceHref != nil {
            episodes = (sourceIndex[season]?.keys.sorted() ?? []).map { number in
                return CatalogEpisode(number: number, name: "Folge \(number)", airDate: nil, knownReleased: true)
            }
            return
        }
        guard title.isTMDB, title.kind != .movie else { return }
        let selected = season
        do {
            let fetched = try await UnifiedCatalog.shared.episodes(title, season: selected)
            guard season == selected else { return }
            episodes = fetched
        } catch { self.error = error.localizedDescription }
    }
    private func play(episode: Int) {
        guard !loading else { return }
        error = nil; loading = true
        // The selected row has already been resolved. Reuse its exact route
        // instead of fetching the season a second time on each tap.
        let episodeHref = sourceLink(episode).flatMap { link -> String? in
            guard let detail = title.sourceHref, SourceCatalogRouting.accepts(link.href, kind: title.kind),
                  PlaybackHistoryIdentity.show(link.href) == PlaybackHistoryIdentity.show(detail),
                  ModuleSeasonRouting.seasonNumber(for: link.href) == season,
                  ModuleSeasonRouting.episodeNumber(for: link.href) == episode else { return nil }
            return link.href
        }
        let progress = record(episode)
        let request = AutomaticPlaybackRequest(catalogID: title.id, title: title.name,
                                               aliases: [title.originalName].compactMap { $0 }, kind: title.kind,
                                               animeID: title.anime?.provider == .anilist ? title.anime?.id : nil,
                                               seasonIsExplicit: title.sourceHref != nil || title.kind != .anime,
                                               season: season, episode: episode, detailHref: title.sourceHref,
                                               episodeHref: episodeHref, moduleID: title.moduleID,
                                               preferredStreamTitle: progress?.streamTitle ?? savedItem?.streamTitle,
                                               isResume: progress?.resumeSeconds != nil)
        #if os(iOS)
        PlayerPresenter.shared.presentResolvingEpisode(title: title.name, episode: episode, artwork: title.poster ?? "", onResolve: {
            defer { loading = false }
            do { try await launch(request) }
            catch { self.error = error.localizedDescription; throw error }
        }, onChooseSource: { self.error = "Keine passende Quelle verfügbar. Die Quellen können in den Einstellungen geprüft werden." })
        #else
        playTask = Task {
            defer { loading = false }
            do { try await launch(request) } catch { self.error = error.localizedDescription }
        }
        #endif
    }
    @MainActor private func launch(_ request: AutomaticPlaybackRequest) async throws {
        let result = try await AutomaticPlaybackCoordinator.shared.resolve(request)
        try Task.checkCancellation()
        ModuleManager.shared.selectModule(result.module)
        let sequence = DetailEpisodeSequence(playing: result.episode, displayed: sourceEpisodes, resolved: result.episodes)
        let trackedSeason = title.anime != nil
        let available = title.anime?.airedOrAnnouncedEpisodes ?? sequence.episodes.count
        let total = title.anime?.episodes ?? (title.sourceHref != nil ? sequence.episodes.count : seasons.first(where: { $0.number == request.season })?.episodeCount) ?? sequence.episodes.count
        let context = PlayerContext(mediaTitle: title.name, episodeNumber: trackedSeason ? request.episode : Int(sequence.playing.number), episodeTitle: nil,
                                    imageUrl: title.poster ?? "", aniListID: title.anime?.provider == .anilist ? title.anime?.id : nil,
                                    malID: title.anime?.idMal, moduleId: result.module.id, totalEpisodes: total,
                                    availableEpisodes: available, isAiring: total > available,
                                    resumeFrom: history.episodeRecord(aniListID: title.anime?.provider == .anilist ? title.anime?.id : nil,
                                        moduleId: result.module.id, mediaTitle: title.name, detailHref: result.detailHref,
                                        episodeNumber: request.episode, episodeHref: result.episode.href, season: request.season)?.resumeSeconds,
                                    detailHref: result.detailHref, episodeHref: result.episode.href, streamTitle: result.selected.title,
                                    workingDetailHref: result.detailHref, thumbnailUrl: nil)
        let refresh: StreamRefetchLoader = { number, href in
            guard let exact = EpisodeNavigator.resolve(href: href, orNumber: number, in: sequence.episodes) else { return [] }
            let runner = ModuleJSRunner(); try await runner.load(module: result.module)
            return try await AutomaticPlaybackCoordinator.shared.streams(runner: runner, episodeHref: exact.href, legacyModule: result.module,
                preferredStreamTitle: result.selected.title, isResume: true)
        }
        var anchor = sequence.playing.href
        let limit = trackedSeason ? title.anime?.episodes : nil
        let hasNext = DetailEpisodeSequence.next(after: anchor, number: context.episodeNumber,
            in: sequence.episodes, trackedSeason: trackedSeason, limit: limit) != nil
        let next: WatchNextLoader = { number in
            guard let step = DetailEpisodeSequence.next(after: anchor, number: number,
                in: sequence.episodes, trackedSeason: trackedSeason, limit: limit) else { return nil }
            let runner = ModuleJSRunner(); try await runner.load(module: result.module)
            let streams = try await AutomaticPlaybackCoordinator.shared.streams(runner: runner, episodeHref: step.episode.href, legacyModule: result.module,
                preferredStreamTitle: result.selected.title, isResume: true)
            try Task.checkCancellation()
            guard !streams.isEmpty else { return nil }
            anchor = step.episode.href
            return (streams: streams, episodeNumber: step.number, episodeHref: step.episode.href)
        }
        #if os(iOS)
        PlayerPresenter.shared.presentPlayer(stream: result.selected, streams: result.streams, context: context,
                                             onWatchNext: hasNext ? next : nil, onStreamExpired: refresh)
        #elseif os(macOS)
        MacPlayerWindowManager.shared.open(stream: result.selected, streams: result.streams, context: context,
                                          onWatchNext: hasNext ? next : nil, onStreamExpired: refresh)
        #endif
    }
}

struct CatalogWatchlistScreen: View {
    @ObservedObject private var watchlist = CatalogWatchlist.shared
    var body: some View {
        ScrollView {
            if watchlist.titles.isEmpty {
                Text("Deine Merkliste ist noch leer.").foregroundStyle(.secondary).padding(30)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140))], spacing: 16) {
                    ForEach(watchlist.titles) { title in
                        NavigationLink { CatalogDetailScreen(title: title) } label: { CatalogPoster(title: title) }
                            .buttonStyle(.plain)
                    }
                }.padding()
            }
        }.navigationTitle("Meine Merkliste")
    }
}

import Foundation
import Combine

/// A website refusing a request is distinct from an empty catalogue result.
/// Never claim its protected page can be viewed without authorization.
enum ModuleSearchFailure: LocalizedError {
    case websiteRestricted

    var errorDescription: String? {
        switch self {
        case .websiteRestricted:
            return "Die Streamingquelle blockiert die Anfrage. Wähle eine andere verfügbare Quelle oder versuche es später erneut."
        }
    }
}

@MainActor
final class SearchViewModel: ObservableObject {
    @Published var moduleResults: [SearchItem] = []
    @Published var aniListResults: [Media] = []
    @Published var catalogResults: [CatalogTitle] = []
    @Published var catalogError: String?
    @Published private(set) var catalogLoading = false
    @Published private(set) var filmResults: [CatalogTitle] = []
    @Published private var catalogFilms: [CatalogTitle] = []
    var filmListings: [CatalogTitle] { Self.unmatchedListings(catalogFilms, available: filmResults) }
    @Published private(set) var filmsLoading = false
    @Published private(set) var filmError: String?
    @Published private(set) var primaryLoading = false
    @Published var errorMessage: String?
    @Published var query = "" {
        didSet {
            if hasSearched && query != oldValue { clearResults() }
        }
    }
    @Published var hasSearched = false

    private(set) var isUsingModule = false
    private var searchTask: Task<Void, Never>?
    private var catalogTask: Task<Void, Never>?
    private var filmTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    init() {
        ProviderManager.shared.$orderedProviders
            .map { $0.first?.providerType }
            .removeDuplicates { $0 == $1 }
            .dropFirst()
            .sink { [weak self] _ in self?.clearResults() }
            .store(in: &cancellables)
    }

    func search(usingModule: Bool) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        clearResults()
        guard !q.isEmpty else { return }
        isUsingModule = usingModule
        hasSearched = true
        primaryLoading = true
        searchFilms()
        catalogLoading = true
        catalogTask = Task {
            defer { if !Task.isCancelled { catalogLoading = false } }
            do {
                let titles = try await UnifiedCatalog.shared.search(q)
                guard !Task.isCancelled else { return }
                // Film sources and movie listings are handled separately.
                catalogResults = CatalogAvailabilityStore.shared.rank(titles.filter { $0.kind == .series })
            } catch CatalogError.configuration {
                // The optional TMDB key is not needed for film or module search.
                return
            } catch {
                guard !Task.isCancelled else { return }
                catalogError = "Der Serienkatalog ist momentan nicht erreichbar."
            }
        }

        searchTask = Task {
            do {
                if usingModule {
                    CloudflareBypassManager.shared.pendingVerificationURL = nil
                    // Do not automatically open a blocking Security Check window.
                    // A verification-required page is not a valid search result.
                    let res: [SearchItem]
                    do {
                        res = try await moduleSearch(q)
                    } catch {
                        if CloudflareBypassManager.shared.pendingVerificationURL != nil {
                            CloudflareBypassManager.shared.pendingVerificationURL = nil
                            throw ModuleSearchFailure.websiteRestricted
                        }
                        throw error
                    }
                    if CloudflareBypassManager.shared.pendingVerificationURL != nil && res.isEmpty {
                        throw ModuleSearchFailure.websiteRestricted
                    }
                    if !Task.isCancelled {
                        var seen = Set<String>()
                        let deduped = res.filter { seen.insert($0.href).inserted }
                        let filtered = await NSFWContentFilter.shared.filter(deduped, keyword: q)
                        guard !Task.isCancelled else { return }
                        moduleResults = filtered
                        aniListResults = []
                    }
                } else {
                    let res = try await ProviderManager.shared.call { try await $0.search(q) }
                    if !Task.isCancelled {
                        var seen = Set<String>()
                        aniListResults = res.filter { seen.insert($0.uniqueId).inserted }
                        moduleResults = []
                    }
                }
            } catch {
                if !Task.isCancelled {
                    errorMessage = error.localizedDescription
                }
            }
            if !Task.isCancelled {
                primaryLoading = false
            }
        }
    }

    /// Retry this source independently so a temporary failure never clears other matches.
    func searchFilms() {
        guard hasSearched else { return }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        filmTask?.cancel()
        filmsLoading = true
        filmError = nil
        filmTask = Task {
            defer { if !Task.isCancelled { filmsLoading = false } }
            async let listings: Void = loadFilmListings(q)
            do {
                let titles = try await GermanFilmCatalog.shared.search(q) { partial in
                    guard !Task.isCancelled else { return }
                    filmResults = Self.sourcedFilms(partial)
                }
                guard !Task.isCancelled else { return }
                filmResults = Self.sourcedFilms(titles)
            } catch {
                guard !Task.isCancelled else { return }
                filmError = "Die Filmsuche ist momentan nicht erreichbar."
            }
            await listings
        }
    }

    private func loadFilmListings(_ term: String) async {
        guard let rows = try? await JustWatchFilmSource.shared.listings(query: term), !Task.isCancelled else { return }
        catalogFilms = rows
    }

    nonisolated static func unmatchedListings(_ listings: [CatalogTitle], available: [CatalogTitle]) -> [CatalogTitle] {
        let ids = Set(available.map(\.id))
        return listings.filter { film in
            !ids.contains(film.id) && !available.contains(where: {
                film.year != nil && $0.year == film.year && $0.name.localizedCaseInsensitiveCompare(film.name) == .orderedSame
            })
        }
    }

    nonisolated static func sourcedFilms(_ titles: [CatalogTitle]) -> [CatalogTitle] {
        var ids = Set<String>()
        var links = Set<String>()
        return titles.filter { title in
            guard title.kind == .movie, let href = title.sourceHref, !href.isEmpty,
                  title.moduleID?.isEmpty == false,
                  !ids.contains(title.id), !links.contains(href) else { return false }
            ids.insert(title.id)
            links.insert(href)
            return true
        }
    }

    /// Manga modules use the Luna contract (raw-object returns); everything
    /// else uses the Sora searchResults path. Both produce [SearchItem].
    private func moduleSearch(_ q: String) async throws -> [SearchItem] {
        if ModuleManager.shared.activeModule?.isManga == true {
            return try await JSEngine.shared.mangaSearch(keyword: q)
        }
        return try await JSEngine.shared.search(keyword: q)
    }

    func clearResults() {
        searchTask?.cancel()
        catalogTask?.cancel()
        filmTask?.cancel()
        searchTask = nil
        catalogTask = nil
        filmTask = nil
        moduleResults = []
        aniListResults = []
        filmResults = []
        catalogFilms = []
        filmsLoading = false
        filmError = nil
        catalogLoading = false
        primaryLoading = false
        errorMessage = nil
        hasSearched = false
        catalogResults = []
        catalogError = nil
    }

    var isLoading: Bool { primaryLoading || catalogLoading || filmsLoading }
    var hasResults: Bool { resultCount > 0 }
    var resultCount: Int { catalogResults.count + moduleResults.count + aniListResults.count + filmResults.count + filmListings.count }
}


// MARK: - Independent live-action catalog
// TVmaze provides TV-series metadata; Apple's Search API provides film metadata.
// These are discovery sources, never streaming endpoints or anime list providers.
enum LiveActionKind: String, Sendable { case series = "Series", movie = "Movie" }

struct LiveActionTitle: Identifiable, Hashable, Sendable {
    let id: String
    let remoteID: Int
    let kind: LiveActionKind
    let name: String
    let posterURL: String?
    let synopsis: String?
    let releaseDate: String?
    let sourceURL: String?
    let requestedSeason: Int?
}

struct LiveActionSeason: Identifiable, Decodable {
    let id: Int
    let number: Int
    let episodeCount: Int?
    let premiereDate: String?
}
enum LiveActionReleaseStatus: Equatable {
    case aired
    case upcoming
    case unknown
}

struct LiveActionEpisode: Identifiable, Decodable {
    let id: Int
    let number: Int?
    let name: String
    let airdate: String?

    /// TVmaze's airdate is YYYY-MM-DD. This indicates whether the announced
    /// broadcast date has passed, NOT whether a video is licensed or playable
    /// in any installed streaming module.
    func releaseStatus(asOf date: Date = Date(), calendar: Calendar = .current) -> LiveActionReleaseStatus {
        guard let airdate,
              airdate.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
        else { return .unknown }

        let parts = airdate.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3,
              let day = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
              calendar.component(.year, from: day) == parts[0],
              calendar.component(.month, from: day) == parts[1],
              calendar.component(.day, from: day) == parts[2]
        else { return .unknown }
        return day <= calendar.startOfDay(for: date) ? .aired : .upcoming
    }
}

@MainActor
final class LiveActionCatalog {
    static let shared = LiveActionCatalog()
    private init() {}

    static func requestedSeason(in query: String) -> Int? {
        let pattern = #"(?i)\b(?:season|staffel|s)\s*(\d{1,2})\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: query, range: NSRange(query.startIndex..., in: query)),
              let range = Range(match.range(at: 1), in: query) else { return nil }
        return Int(query[range])
    }
    static func seriesQuery(_ query: String) -> String {
        query.replacingOccurrences(of: #"(?i)\s*\b(?:season|staffel|s)\s*\d{1,2}\s*$"#,
                                  with: "", options: .regularExpression)
            .replacingOccurrences(of: "resurrected", with: "resurrection",
                                  options: .caseInsensitive)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct ShowHit: Decodable { let show: Show }
    private struct Show: Decodable {
        let id: Int
        let name: String
        let summary: String?
        let premiered: String?
        let url: String?
        let image: Poster?
    }
    private struct Poster: Decodable { let medium: String?; let original: String? }
    private struct FilmResponse: Decodable { let results: [Film] }
    private struct Film: Decodable {
        let trackId: Int?
        let trackName: String?
        let artworkUrl100: String?
        let longDescription: String?
        let shortDescription: String?
        let releaseDate: String?
        let trackViewUrl: String?
    }

    private func read<T: Decodable>(_ url: URL, type: T.Type) async throws -> T {
        var request = URLRequest(url: url)
        request.setValue("Shirox/1.0 (TV/movie metadata discovery)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 12
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            throw ProviderError.serverError(http.statusCode)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func search(_ query: String) async throws -> [LiveActionTitle] {
        let season = Self.requestedSeason(in: query)
        let clean = Self.seriesQuery(query)
        async let series = searchShows(clean, season: season)
        async let movies = searchFilms(clean)
        let showResult = await series
        let filmResult = await movies
        try Task.checkCancellation()
        if case .failure(let error) = showResult, case .failure = filmResult { throw error }
        return ((try? showResult.get()) ?? []) + (season == nil ? ((try? filmResult.get()) ?? []) : [])
    }

    private func searchShows(_ query: String, season: Int?) async -> Result<[LiveActionTitle], Error> {
        do {
            var url = URLComponents(string: "https://api.tvmaze.com/search/shows")!
            url.queryItems = [URLQueryItem(name: "q", value: query)]
            let hits: [ShowHit] = try await read(url.url!, type: [ShowHit].self)
            return .success(hits.prefix(20).map { entry in
                LiveActionTitle(id: "tvmaze-\(entry.show.id)", remoteID: entry.show.id,
                                kind: .series, name: entry.show.name,
                                posterURL: entry.show.image?.medium ?? entry.show.image?.original,
                                synopsis: entry.show.summary, releaseDate: entry.show.premiered,
                                sourceURL: entry.show.url, requestedSeason: season)
            })
        } catch { return .failure(error) }
    }

    private func searchFilms(_ query: String) async -> Result<[LiveActionTitle], Error> {
        do {
            var url = URLComponents(string: "https://itunes.apple.com/search")!
            url.queryItems = [
                URLQueryItem(name: "term", value: query),
                URLQueryItem(name: "country", value: "DE"),
                URLQueryItem(name: "media", value: "movie"),
                URLQueryItem(name: "entity", value: "movie"),
                URLQueryItem(name: "limit", value: "20")
            ]
            let response: FilmResponse = try await read(url.url!, type: FilmResponse.self)
            return .success(response.results.compactMap { film in
                guard let id = film.trackId, let name = film.trackName else { return nil }
                return LiveActionTitle(
                    id: "itunes-\(id)", remoteID: id, kind: .movie, name: name,
                    posterURL: film.artworkUrl100,
                    synopsis: film.longDescription ?? film.shortDescription,
                    releaseDate: film.releaseDate, sourceURL: film.trackViewUrl,
                    requestedSeason: nil)
            })
        } catch { return .failure(error) }
    }

    func seasons(showID: Int) async throws -> [LiveActionSeason] {
        try await read(URL(string: "https://api.tvmaze.com/shows/\(showID)/seasons")!,
                       type: [LiveActionSeason].self)
    }
    func episodes(seasonID: Int) async throws -> [LiveActionEpisode] {
        try await read(URL(string: "https://api.tvmaze.com/seasons/\(seasonID)/episodes")!,
                       type: [LiveActionEpisode].self)
    }
}

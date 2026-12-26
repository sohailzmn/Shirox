import Foundation
import Combine

enum FilmPlaybackError: LocalizedError {
    case unavailable, region, restricted, language, connection
    var errorDescription: String? {
        switch self {
        case .unavailable: return "Dieser Film ist bei diesem Anbieter nicht mehr verfügbar."
        case .region: return "Dieser Film ist in deiner Region nicht verfügbar."
        case .restricted: return "Der Anbieter verlangt eine Anmeldung oder Altersfreigabe oder erlaubt keine externe Wiedergabe."
        case .language: return "Keine deutsche oder englische Tonspur verfügbar."
        case .connection: return "Der Anbieter liefert gerade kein abspielbares Video. Bitte später erneut versuchen."
        }
    }
}

/// Only a selected film with a known year is eligible. A catalogue hit alone
/// is never recorded as a play, and other websites cannot supply a player URL.
enum KinoXFilmSearch {
    static func url(for query: String) -> URL? {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty,
              let value = term.addingPercentEncoding(withAllowedCharacters:
                CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) else { return nil }
        return URL(string: "https://kinox.fans/?do=search&subaction=search&story=" + value)
    }

    static func request(for title: CatalogTitle) -> URL? {
        guard GermanFilmCatalog.supportsLookup(title) else { return nil }
        return url(for: title.name)
    }

    static func article(_ link: String) -> Bool {
        link.range(of: #"^https://kinox\.fans/[0-9]+-[A-Za-z0-9_-]+\.html\z"#, options: .regularExpression) != nil
    }

    static func candidates(_ rows: [[String]], for title: CatalogTitle) -> [FilmPortalPage] {
        guard request(for: title) != nil, let year = title.year else { return [] }
        var unique = Set<String>()
        var pages: [FilmPortalPage] = []
        let ending = "(\(year))"
        for row in rows where row.count == 2 {
            let label = row[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard label.hasSuffix(ending), article(row[1]),
                  let url = URL(string: row[1]) else { continue }
            let name = String(label.dropLast(ending.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard GermanFilmCatalog.sameName(name, as: title), unique.insert(row[1]).inserted,
                  url.lastPathComponent.range(of: #"(?i)(?:^|[-_])(?:trailer|teaser|premiere|staffel|episode|serie)(?:[-_.]|\z)"#,
                                              options: .regularExpression) == nil else { continue }
            let candidate = CatalogTitle(id: row[1], remoteID: 0, kind: .movie, name: title.name,
                poster: title.poster, year: title.year, sourceHref: row[1], moduleID: GermanFilmCatalog.moduleID,
                filmChannel: "KinoX", durationMinutes: title.durationMinutes)
            pages.append(FilmPortalPage(title: candidate, playerURL: url, requestedTitle: title))
            if pages.count == 3 { break }
        }
        return pages
    }
}

/// History, bookmarks and search use a stable publisher reference. Media URLs
/// are resolved at play time and never stored in the catalogue.
@MainActor
final class GermanFilmCatalog: ObservableObject {
    static let shared = GermanFilmCatalog()
    nonisolated static let moduleID = "shirox.de.filmportale"
    @Published private(set) var justWatchTitles: [CatalogTitle] = []
    @Published private(set) var netzkinoTitles: [CatalogTitle] = []
    @Published private(set) var dailymeTitles: [CatalogTitle] = []
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    private var refreshed: Date?

    func load(force: Bool = false) async {
        guard !loading, force || refreshed.map({ Date().timeIntervalSince($0) > 1800 }) != false else { return }
        loading = true
        error = nil
        defer { loading = false }
        async let justWatch = refreshJustWatch()
        async let netzkino = refreshNetzkino()
        async let dailyme = refreshDailyme()
        var failed: [String] = []
        if await !justWatch { failed.append("JustWatch TV Free") }
        if await !netzkino { failed.append("Netzkino") }
        if await !dailyme { failed.append("dailyme") }
        guard !Task.isCancelled else { return }
        if failed.isEmpty { refreshed = Date() }
        else {
            refreshed = nil
            error = "Filme von \(failed.joined(separator: " und ")) konnten nicht aktualisiert werden."
        }
    }

    private func refreshJustWatch() async -> Bool {
        guard let titles = try? await JustWatchFilmSource.shared.films(query: nil), !titles.isEmpty, !Task.isCancelled else { return false }
        justWatchTitles = titles
        return true
    }

    private func refreshNetzkino() async -> Bool {
        guard let titles = try? await NetzkinoFilmSource.shared.films(query: nil), !titles.isEmpty, !Task.isCancelled else { return false }
        netzkinoTitles = titles
        return true
    }

    private func refreshDailyme() async -> Bool {
        guard let titles = try? await DailymeFilmSource.shared.films(query: nil), !titles.isEmpty, !Task.isCancelled else { return false }
        dailymeTitles = titles
        return true
    }

    func search(_ query: String, onResults: ([CatalogTitle]) -> Void = { _ in }) async throws -> [CatalogTitle] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        let cached = (netzkinoTitles + dailymeTitles).filter { $0.name.localizedStandardContains(term) }
        if !cached.isEmpty { onResults(Self.merge(cached, query: term)) }
        // Display the first portal's results immediately, even when the
        // other portal is offline or waiting for a network timeout.
        var found: [CatalogTitle] = []
        var incomplete = false
        await withTaskGroup(of: [CatalogTitle]?.self) { group in
            group.addTask { try? await JustWatchFilmSource.shared.films(query: term) }
            group.addTask { try? await NetzkinoFilmSource.shared.films(query: term) }
            group.addTask { try? await DailymeFilmSource.shared.films(query: term) }
            for await batch in group {
                guard !Task.isCancelled else { return }
                guard let batch else { incomplete = true; continue }
                found.append(contentsOf: batch)
                if !batch.isEmpty { onResults(Self.merge(found + cached, query: term)) }
            }
        }
        try Task.checkCancellation()
        let matches = Self.merge(found + cached, query: term)
        if matches.isEmpty && incomplete { throw FilmPlaybackError.connection }
        return matches
    }

    nonisolated static func merge(_ items: [CatalogTitle], query: String) -> [CatalogTitle] {
        var seen = Set<String>()
        let unique = items.filter { seen.insert($0.id).inserted }
        func exact(_ t: CatalogTitle) -> Bool { t.name.localizedCaseInsensitiveCompare(query) == .orderedSame }
        let ranked = unique.filter { $0.filmChannel == "JustWatch TV Free" }
            + unique.filter { $0.filmChannel == "dailyme" }
            + unique.filter { $0.filmChannel != "dailyme" && $0.filmChannel != "JustWatch TV Free" }
        let ordered = ranked.filter { $0.filmAudio != "en" } + ranked.filter { $0.filmAudio == "en" }
        return ordered.filter(exact) + ordered.filter { !exact($0) }
    }

    nonisolated static func title(for item: ContinueWatchingItem) -> CatalogTitle? {
        guard item.moduleId == moduleID, let href = item.detailHref else { return nil }
        let channel: String
        if JustWatchFilmSource.accepts(href) { channel = "JustWatch TV Free" }
        else if NetzkinoFilmSource.accepts(href) { channel = "Netzkino" }
        else if DailymeFilmSource.accepts(href) { channel = "dailyme" }
        else { return nil }
        return CatalogTitle(id: href, remoteID: 0, kind: .movie, name: item.mediaTitle,
                            poster: item.imageUrl.isEmpty ? nil : item.imageUrl, backdrop: item.thumbnailUrl,
                            year: item.filmYear, sourceHref: href, moduleID: moduleID, filmChannel: channel,
                            durationMinutes: (1...86400).contains(item.totalSeconds)
                                ? Int((item.totalSeconds / 60).rounded()) : nil,
                            filmAudio: item.audioLanguage)
    }

    func resolve(_ title: CatalogTitle) async throws -> FilmPortalPage {
        guard title.kind == .movie, title.moduleID == Self.moduleID,
              let href = title.sourceHref, href == title.id else { throw FilmPlaybackError.unavailable }
        let page: FilmPortalPage
        if JustWatchFilmSource.accepts(href) {
            page = try await JustWatchFilmSource.shared.resolve(title)
        } else if NetzkinoFilmSource.accepts(href) {
            page = try await NetzkinoFilmSource.shared.resolve(title)
        } else if DailymeFilmSource.accepts(href) {
            page = try await DailymeFilmSource.shared.resolve(title)
        } else { throw FilmPlaybackError.unavailable }
        try Task.checkCancellation()
        guard page.title.sourceHref == href, page.title.id == title.id, page.accepts(page.playerURL) else {
            throw FilmPlaybackError.unavailable
        }
        return page
    }

    /// Only playback can change providers. Detail checks stay scoped to the
    /// selected page so an unavailable title never acquires an unrelated offer.
    func resolveForPlayback(_ title: CatalogTitle, cached: FilmPortalPage? = nil) async throws -> FilmPortalPage {
        try Task.checkCancellation()
        let direct: FilmPortalPage
        do {
            if let cached, cached.historyTitle.id == title.id, cached.accepts(cached.playerURL) {
                direct = cached
            } else {
                direct = try await resolve(title)
            }
        } catch {
            try Task.checkCancellation()
            let original = error
            do { return try await resolveAlternative(for: title) }
            catch FilmPlaybackError.unavailable { throw original }
        }
        guard direct.audioLanguage == "en" else { return direct }
        // Keep the English offer even if a different provider is offline.
        let other = try? await resolveAlternative(for: direct.historyTitle)
        try Task.checkCancellation()
        return Self.preferred(direct, other)
    }

    nonisolated static func preferred(_ current: FilmPortalPage, _ other: FilmPortalPage?) -> FilmPortalPage {
        guard let other else { return current }
        if current.audioLanguage != other.audioLanguage { return other.audioLanguage == "de" ? other : current }
        if current.title.durationMinutes == nil, other.title.durationMinutes != nil { return other }
        return current
    }

    private enum Portal: String, CaseIterable, Sendable {
        case justWatch = "JustWatch TV Free", dailyme = "dailyme", netzkino = "Netzkino"

        init?(_ title: CatalogTitle) {
            guard title.kind == .movie, title.moduleID == GermanFilmCatalog.moduleID,
                  title.sourceHref == title.id else { return nil }
            if JustWatchFilmSource.accepts(title.id) { self = .justWatch }
            else if DailymeFilmSource.accepts(title.id) { self = .dailyme }
            else if NetzkinoFilmSource.accepts(title.id) { self = .netzkino }
            else { return nil }
            guard title.filmChannel == rawValue ||
                    (self == .justWatch && title.filmChannel == JustWatchFilmSource.listingChannel) else { return nil }
        }

        @MainActor func films(_ query: String) async throws -> [CatalogTitle] {
            switch self {
            case .justWatch: return try await JustWatchFilmSource.shared.films(query: query)
            case .dailyme: return try await DailymeFilmSource.shared.films(query: query)
            case .netzkino: return try await NetzkinoFilmSource.shared.films(query: query)
            }
        }
    }

    /// Called directly when the detail screen already tried the original URL.
    func resolveAlternative(for title: CatalogTitle) async throws -> FilmPortalPage {
        try Task.checkCancellation()
        guard let source = Portal(title), Self.eligible(title) else { throw FilmPlaybackError.unavailable }
        return try await withThrowingTaskGroup(of: FilmPortalPage?.self) { group in
            for provider in Portal.allCases where provider != source {
                group.addTask { try await self.alternative(for: title, on: provider) }
            }
            var incomplete = false
            var backup: FilmPortalPage?
            while let result = await group.nextResult() {
                try Task.checkCancellation()
                switch result {
                case .success(let page?):
                    // Prefer a complete player page over an index entry with no runtime.
                    if page.title.durationMinutes == nil || page.audioLanguage == "en" {
                        backup = backup.map { Self.preferred($0, page) } ?? page
                        continue
                    }
                    group.cancelAll()
                    return page
                case .success(nil): continue
                case .failure: incomplete = true
                }
            }
            if let backup { return backup }
            throw incomplete ? FilmPlaybackError.connection : FilmPlaybackError.unavailable
        }
    }

    private func alternative(for title: CatalogTitle, on provider: Portal) async throws -> FilmPortalPage? {
        let rows = try await provider.films(title.name)
        try Task.checkCancellation()
        // The dailyme index has no year. Inspect only exact title matches and
        // require the publisher's year on the resolved page before playing.
        var seen = Set<String>()
        let candidates = rows.filter {
            Portal($0) == provider && Self.namesMatch(title, $0) &&
            ($0.year == nil || $0.year == title.year) && seen.insert($0.id).inserted
        }
        guard !candidates.isEmpty, candidates.count <= 3 else { return nil }
        var pages: [FilmPortalPage] = []
        for candidate in candidates {
            try Task.checkCancellation()
            do { pages.append(try await resolve(candidate)) }
            catch FilmPlaybackError.unavailable { continue }
            catch FilmPlaybackError.language { continue }
        }
        return Self.matchingAlternative(for: title, pages: pages)
    }

    private nonisolated static func normalized(_ value: String?) -> String {
        (value ?? "").folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "de_DE"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private nonisolated static func eligible(_ title: CatalogTitle) -> Bool {
        guard let year = title.year, year.range(of: #"^(?:18|19|20|21)\d{2}\z"#, options: .regularExpression) != nil,
              !normalized(title.name).isEmpty else { return false }
        if let minutes = title.durationMinutes, !(45...360).contains(minutes) { return false }
        return [title.name, title.originalName ?? ""].allSatisfy {
            normalized($0).range(of: #"\b(?:trailer|teaser|premiere|making of|omu|ov|originalfassung|staffel|folge|episode|s\d+e\d+)\b"#,
                                 options: .regularExpression) == nil
        }
    }

    nonisolated static func supportsLookup(_ title: CatalogTitle) -> Bool {
        Portal(title) != nil && eligible(title)
    }

    nonisolated static func sameName(_ name: String, as title: CatalogTitle) -> Bool {
        let term = normalized(name)
        return !term.isEmpty && (term == normalized(title.name) || term == normalized(title.originalName))
    }

    private nonisolated static func namesMatch(_ lhs: CatalogTitle, _ rhs: CatalogTitle) -> Bool {
        let a = normalized(lhs.originalName), b = normalized(rhs.originalName)
        if !a.isEmpty && !b.isEmpty { return a == b }
        let x = normalized(lhs.name), y = normalized(rhs.name)
        return !x.isEmpty && !y.isEmpty && (x == y || x == b || a == y)
    }

    /// Multiple distinct matches on the same portal are ambiguous. A second
    /// portal can still win the race with a single unambiguous German offer.
    nonisolated static func matchingAlternative(for title: CatalogTitle, pages: [FilmPortalPage]) -> FilmPortalPage? {
        guard let source = Portal(title), eligible(title) else { return nil }
        var match: FilmPortalPage?
        let preferredLanguage = pages.sorted { $0.audioLanguage == "de" && $1.audioLanguage != "de" }
        for page in preferredLanguage {
            if let match, match.audioLanguage != page.audioLanguage { continue }
            let film = page.title
            guard let provider = Portal(film), provider != source, film.filmChannel == provider.rawValue,
                  page.requestedTitle == nil, page.accepts(page.playerURL), eligible(film),
                  title.year == film.year, namesMatch(title, film) else { continue }
            if let a = title.durationMinutes, let b = film.durationMinutes, abs(a - b) > 6 { continue }
            if let match, match.title.id != film.id { return nil }
            match = page
        }
        match?.requestedTitle = title
        return match
    }
}

enum FilmLookupIssue: Int {
    case missing, englishOnly, noPlayer, runtime, audio, stalled, denied

    var message: String {
        switch self {
        case .missing, .englishOnly: return "Kein Hauptfilm auf Deutsch oder Englisch gefunden."
        case .noPlayer: return "Filmseite gefunden. Sie stellt Shirox keinen direkt abspielbaren Player bereit."
        case .runtime: return "Die Videolänge passt nicht zum ausgewählten Hauptfilm."
        case .audio: return "Der Player meldet keine erkennbare deutsche oder englische Tonspur."
        case .stalled: return "Der Film wurde gefunden, aber die Wiedergabe startet nicht."
        case .denied: return "KinoX hat den Zugriff auf diesen Film abgelehnt."
        }
    }
}

struct FilmPortalPage: Sendable {
    let title: CatalogTitle
    let playerURL: URL
    var requestedTitle: CatalogTitle? = nil
    var audioLanguage: String = "de"
    var historyTitle: CatalogTitle { requestedTitle ?? title }

    var isKinoX: Bool { title.filmChannel == "KinoX" }

    // Both the WebKit start check and history must accept the same edition.
    // A matched article inherits the catalogue time, not an actual runtime.
    // Allow shorter credits or different cuts only after verifying its identity.
    var runtimeRange: ClosedRange<Double> {
        let limits = 2700.0...21600.0
        guard let minutes = title.durationMinutes ?? historyTitle.durationMinutes,
              (45...360).contains(minutes) else { return limits }
        let expected = Double(minutes) * 60
        let tolerance = isKinoX && accepts(playerURL) ? min(720, max(360, expected * 0.08)) : 360
        return max(limits.lowerBound, expected - tolerance)...min(limits.upperBound, expected + tolerance)
    }

    /// An English-only match may be replayed once after all other German
    /// candidates are exhausted. A denied host is never tried again.
    static func remaining(after issue: FilmLookupIssue, in choices: [Self]) -> [Self] {
        guard var current = choices.first else { return [] }
        var rest = Array(choices.dropFirst())
        if issue == .denied { return rest.filter { !$0.isKinoX } }
        if issue == .englishOnly, current.audioLanguage != "en", !rest.isEmpty,
           !rest.contains(where: { $0.audioLanguage == "en" }) {
            current.audioLanguage = "en"
            rest.append(current)
        }
        return rest
    }

    /// A redirect to a different film must never receive this film's progress.
    func accepts(_ url: URL) -> Bool {
        guard let href = title.sourceHref, let source = URL(string: href),
              url.scheme == "https", source.host == url.host, url.port == nil,
              url.user == nil, url.password == nil, !url.pathComponents.contains("..") else { return false }
        if isKinoX {
            guard let requestedTitle, GermanFilmCatalog.supportsLookup(requestedTitle) else { return false }
            return url == playerURL && url.absoluteString == href && title.id == href &&
                KinoXFilmSearch.article(href) && requestedTitle.year == title.year && requestedTitle.name == title.name
        }
        if JustWatchFilmSource.accepts(href) {
            return url.path == source.path && (url.query == nil || url.query == "package=jwt")
        }
        if NetzkinoFilmSource.accepts(href) { return url.path == source.path }
        guard DailymeFilmSource.accepts(href) else { return false }
        let parts = url.pathComponents
        return parts.count == 5 && parts[1] == "content" && parts[2] == "player"
            && parts[3] == source.lastPathComponent && url.path == playerURL.path
    }

    func position(_ item: ContinueWatchingItem?) -> Double? {
        guard let item, item.moduleId == GermanFilmCatalog.moduleID, item.detailHref == historyTitle.sourceHref else { return nil }
        if let year = item.filmYear, let current = historyTitle.year, year != current { return nil }
        return EpisodePlaybackProgress(item).resumeSeconds
    }

    func progress(id: UUID, seconds: Double, duration: Double) -> ContinueWatchingItem? {
        guard seconds.isFinite, duration.isFinite, runtimeRange.contains(duration),
              seconds > 0, seconds <= duration, let href = historyTitle.sourceHref else { return nil }
        var record = ContinueWatchingItem(id: id, mediaTitle: historyTitle.name, episodeNumber: 1,
            episodeTitle: nil, imageUrl: historyTitle.poster ?? title.poster ?? title.backdrop ?? "", streamUrl: "",
            headers: nil, subtitle: nil, streamTitle: title.filmChannel, aniListID: nil, malID: nil,
            moduleId: GermanFilmCatalog.moduleID, detailHref: href, episodeHref: href,
            watchedSeconds: seconds, totalSeconds: duration, totalEpisodes: 1, availableEpisodes: 1,
            isAiring: false, lastWatchedAt: Date(), thumbnailUrl: historyTitle.backdrop ?? title.backdrop)
        record.sourceReferenceOnly = true
        record.filmYear = historyTitle.year
        record.audioLanguage = audioLanguage
        return record
    }
}

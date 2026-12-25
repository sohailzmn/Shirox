import Foundation
import Combine

enum FilmPlaybackError: LocalizedError {
    case unavailable, region, restricted, language, connection
    var errorDescription: String? {
        switch self {
        case .unavailable: return "Dieser Film ist bei diesem Anbieter nicht mehr verfügbar."
        case .region: return "Dieser Film ist in deiner Region nicht verfügbar."
        case .restricted: return "Der Anbieter verlangt eine Anmeldung oder Altersfreigabe oder erlaubt keine externe Wiedergabe."
        case .language: return "Keine deutsche Fassung für diesen Film verfügbar."
        case .connection: return "Der Anbieter liefert gerade kein abspielbares Video. Bitte später erneut versuchen."
        }
    }
}

/// A user-initiated web search, separate from verified playback and history.
enum KinoXFilmSearch {
    static func url(for query: String) -> URL? {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty,
              let value = term.addingPercentEncoding(withAllowedCharacters:
                CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) else { return nil }
        return URL(string: "https://kinox.fans/?do=search&subaction=search&story=" + value)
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
        return ranked.filter(exact) + ranked.filter { !exact($0) }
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
                            sourceHref: href, moduleID: moduleID, filmChannel: channel,
                            durationMinutes: (1...86400).contains(item.totalSeconds)
                                ? Int((item.totalSeconds / 60).rounded()) : nil)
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
}

struct FilmPortalPage: Sendable {
    let title: CatalogTitle
    let playerURL: URL

    /// A redirect to a different film must never receive this film's progress.
    func accepts(_ url: URL) -> Bool {
        guard let href = title.sourceHref, let source = URL(string: href),
              url.scheme == "https", source.host == url.host, url.port == nil,
              url.user == nil, url.password == nil, !url.pathComponents.contains("..") else { return false }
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
        guard let item, item.moduleId == GermanFilmCatalog.moduleID, item.detailHref == title.sourceHref else { return nil }
        return EpisodePlaybackProgress(item).resumeSeconds
    }

    func progress(id: UUID, seconds: Double, duration: Double) -> ContinueWatchingItem? {
        guard seconds.isFinite, duration.isFinite, (2700...21600).contains(duration),
              seconds > 0, seconds <= duration, let href = title.sourceHref else { return nil }
        if let minutes = title.durationMinutes, minutes >= 45, abs(Double(minutes) * 60 - duration) > 360 { return nil }
        var record = ContinueWatchingItem(id: id, mediaTitle: title.name, episodeNumber: 1,
            episodeTitle: nil, imageUrl: title.poster ?? title.backdrop ?? "", streamUrl: "",
            headers: nil, subtitle: nil, streamTitle: title.filmChannel, aniListID: nil, malID: nil,
            moduleId: GermanFilmCatalog.moduleID, detailHref: href, episodeHref: href,
            watchedSeconds: seconds, totalSeconds: duration, totalEpisodes: 1, availableEpisodes: 1,
            isAiring: false, lastWatchedAt: Date(), thumbnailUrl: title.backdrop)
        record.sourceReferenceOnly = true
        record.audioLanguage = "de"
        return record
    }
}

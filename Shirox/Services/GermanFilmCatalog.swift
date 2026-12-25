import Foundation
import Combine

enum FilmPlaybackError: LocalizedError {
    case unavailable, region, restricted, language, connection
    var errorDescription: String? {
        switch self {
        case .unavailable: return "Dieser Film ist in der Mediathek nicht mehr verfügbar."
        case .region: return "Dieser Film ist in deiner Region nicht verfügbar."
        case .restricted: return "Die Mediathek verlangt eine Anmeldung oder Altersfreigabe oder erlaubt keine externe Wiedergabe."
        case .language: return "Keine deutsche Fassung für diesen Film verfügbar."
        case .connection: return "Die Mediathek liefert gerade kein abspielbares Video. Bitte später erneut versuchen."
        }
    }
}

/// History, bookmarks and search use a stable publisher reference. Media URLs
/// are resolved at play time and never stored in the catalogue.
@MainActor
final class GermanFilmCatalog: ObservableObject {
    static let shared = GermanFilmCatalog()
    nonisolated static let moduleID = "shirox.de.mediatheken"
    @Published private(set) var ardRows: [CatalogRow] = []
    @Published private(set) var zdfTitles: [CatalogTitle] = []
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    private var refreshed: Date?

    func load(force: Bool = false) async {
        guard !loading, force || refreshed.map({ Date().timeIntervalSince($0) > 1800 }) != false else { return }
        loading = true
        error = nil
        defer { loading = false }
        async let ard = refreshARD()
        async let zdf = refreshZDF()
        var failed: [String] = []
        if await !ard { failed.append("ARD") }
        if await !zdf { failed.append("ZDF und 3sat") }
        guard !Task.isCancelled else { return }
        if failed.isEmpty { refreshed = Date() }
        else {
            refreshed = nil
            error = "Filme von \(failed.joined(separator: " und ")) konnten nicht aktualisiert werden."
        }
    }

    private func refreshARD() async -> Bool {
        guard let rows = try? await ARDFilms.rows(query: nil), !rows.isEmpty, !Task.isCancelled else { return false }
        ardRows = rows
        return true
    }

    private func refreshZDF() async -> Bool {
        guard let titles = try? await ZDFFilmSource.shared.films(query: nil), !titles.isEmpty, !Task.isCancelled else { return false }
        zdfTitles = titles
        return true
    }

    func search(_ query: String, onResults: ([CatalogTitle]) -> Void = { _ in }) async throws -> [CatalogTitle] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        let cached = (ardRows.flatMap(\.titles) + zdfTitles).filter { $0.name.localizedStandardContains(term) }
        if !cached.isEmpty { onResults(Self.merge(cached, query: term)) }
        // Display the first broadcaster's results immediately, even when the
        // other broadcaster is offline or waiting for a network timeout.
        var found: [CatalogTitle] = []
        var incomplete = false
        await withTaskGroup(of: [CatalogTitle]?.self) { group in
            group.addTask { try? await ARDFilms.rows(query: term).flatMap(\.titles) }
            group.addTask { try? await ZDFFilmSource.shared.films(query: term) }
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
        return unique.filter(exact) + unique.filter { !exact($0) }
    }

    nonisolated static func title(for item: ContinueWatchingItem) -> CatalogTitle? {
        guard item.moduleId == moduleID, let href = item.detailHref,
              ARDFilms.identifier(href) != nil || ZDFFilmSource.accepts(href) else { return nil }
        return CatalogTitle(id: href, remoteID: 0, kind: .movie, name: item.mediaTitle,
                            poster: item.imageUrl.isEmpty ? nil : item.imageUrl, backdrop: item.thumbnailUrl,
                            sourceHref: href, moduleID: moduleID, durationMinutes: (1...86400).contains(item.totalSeconds)
                                ? Int((item.totalSeconds / 60).rounded()) : nil)
    }

    func streams(for title: CatalogTitle) async throws -> [StreamResult] {
        guard title.kind == .movie, title.moduleID == Self.moduleID, let href = title.sourceHref else {
            throw FilmPlaybackError.unavailable
        }
        let options: [StreamResult]
        if let id = ARDFilms.identifier(href) {
            options = try await ARDFilms.item(id).streams
        } else if ZDFFilmSource.accepts(href) {
            options = try await ZDFFilmSource.shared.streams(for: title)
        } else {
            throw FilmPlaybackError.unavailable
        }
        try Task.checkCancellation()
        guard !options.isEmpty else { throw FilmPlaybackError.unavailable }
        return try await Self.firstPlayable(options) { try await StreamPreflight.check($0) }
    }

    /// Prefer adaptive playback. If an endpoint is stale, try the next
    /// rendition before opening the player. Keep alternatives for recovery.
    static func firstPlayable(_ options: [StreamResult], check: (StreamResult) async throws -> Bool) async throws -> [StreamResult] {
        for (index, option) in options.enumerated() {
            try Task.checkCancellation()
            let ok = (try? await check(option)) == true
            try Task.checkCancellation()
            if ok { return Array(options.dropFirst(index)) }
        }
        throw FilmPlaybackError.connection
    }
}

enum ARDFilms {
    private static let api = "https://api.ardmediathek.de"
    private static let prefix = api + "/page-gateway/pages/ard/item/"
    private typealias Object = [String: Any]
    struct Item {
        let synopsis: String?
        let channel: String?
        let streams: [StreamResult]
    }

    static func identifier(_ href: String) -> String? {
        guard href.hasPrefix(prefix) else { return nil }
        let id = String(href.dropFirst(prefix.count))
        guard (1...512).contains(id.utf8.count),
              id.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                                  (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        return id
    }

    private static func read(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw FilmPlaybackError.connection }
        if [404, 410].contains(http.statusCode) { throw FilmPlaybackError.unavailable }
        guard http.statusCode == 200, data.count < 12_000_000 else { throw FilmPlaybackError.connection }
        return data
    }

    static func rows(query: String?) async throws -> [CatalogRow] {
        let url: URL
        if let query {
            var components = URLComponents(string: api + "/search-system/search/vods/ard")!
            components.queryItems = [URLQueryItem(name: "query", value: query),
                URLQueryItem(name: "pageNumber", value: "0"), URLQueryItem(name: "pageSize", value: "48"),
                URLQueryItem(name: "platform", value: "MEDIA_THEK"), URLQueryItem(name: "sortingCriteria", value: "SCORE_DESC")]
            guard let searchURL = components.url else { throw URLError(.badURL) }
            url = searchURL
        } else {
            url = URL(string: api + "/page-gateway/pages/ard/editorial/filme?embedded=true")!
        }
        let data = try await read(url)
        try Task.checkCancellation()
        return try parseRows(data, query: query)
    }

    static func parseRows(_ data: Data, query: String?, now: Date = Date()) throws -> [CatalogRow] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? Object else { throw FilmPlaybackError.connection }
        let widgets: [Object]
        if query != nil, root["teasers"] is [Object] { widgets = [root] }
        else if let groups = root["widgets"] as? [Object] { widgets = groups }
        else { throw FilmPlaybackError.connection }

        let formatter = ISO8601DateFormatter()
        var seen = Set<String>()
        return widgets.enumerated().compactMap { index, widget in
            guard let teasers = widget["teasers"] as? [Object] else { return nil }
            let heading = (widget["title"] as? String ?? "Filme").components(separatedBy: " | ")[0]
            guard !heading.localizedStandardContains("Originalversion") else { return nil }
            let titles = teasers.compactMap { teaser -> CatalogTitle? in
                guard let target = (teaser["links"] as? Object)?["target"] as? Object,
                      let targetURL = target["href"] as? String, targetURL.contains("/item/"),
                      let id = target["id"] as? String, identifier(prefix + id) != nil,
                      let seconds = teaser["duration"] as? Int, (3600...18000).contains(seconds),
                      let name = teaser["longTitle"] as? String, !name.isEmpty else { return nil }
                if let end = teaser["availableTo"] as? String, let date = formatter.date(from: end), date <= now { return nil }
                let show = (teaser["show"] as? Object)?["title"] as? String ?? ""
                if let query, !name.localizedStandardContains(query), !show.localizedStandardContains(query) { return nil }
                let excluded = ["Trailer", "Hörfassung", "Audiodeskription", "Gebärdensprache", "Originalfassung", "(OV)", "(OmU)", "Cinema Strikes Back"]
                guard !excluded.contains(where: { name.localizedStandardContains($0) || show.localizedStandardContains($0) }),
                      seen.insert(id).inserted else { return nil }
                func image(_ aspect: String, _ width: Int) -> String? {
                    guard let images = teaser["images"] as? Object, let info = images[aspect] as? Object,
                          let src = info["src"] as? String, src.hasPrefix("https://") else { return nil }
                    return src.replacingOccurrences(of: "{width}", with: String(width))
                }
                let backdrop = image("aspect16x9", 960)
                let channel = (teaser["publicationService"] as? Object)?["name"] as? String
                return CatalogTitle(id: prefix + id, remoteID: 0, kind: .movie, name: name,
                    poster: image("aspect3x4", 480) ?? backdrop, backdrop: backdrop, synopsis: teaser["synopsis"] as? String,
                    sourceHref: prefix + id, moduleID: GermanFilmCatalog.moduleID, filmChannel: channel ?? "ARD",
                    durationMinutes: (seconds + 30) / 60)
            }
            return titles.isEmpty ? nil : CatalogRow(id: "ard-films-\(index)", name: "ARD · " + heading, titles: titles)
        }
    }

    static func item(_ id: String) async throws -> Item {
        guard identifier(prefix + id) == id, let url = URL(string: prefix + id + "?embedded=true") else {
            throw FilmPlaybackError.unavailable
        }
        return try parseItem(try await read(url), id: id)
    }

    static func parseItem(_ data: Data, id: String, now: Date = Date()) throws -> Item {
        guard let root = try JSONSerialization.jsonObject(with: data) as? Object,
              let widgets = root["widgets"] as? [Object],
              let player = widgets.first(where: { ($0["id"] as? String) == id && ($0["type"] as? String) == "player_ondemand" })
        else { throw FilmPlaybackError.unavailable }
        if let end = player["availableTo"] as? String, let date = ISO8601DateFormatter().date(from: end), date <= now {
            throw FilmPlaybackError.unavailable
        }
        if player["geoblocked"] as? Bool == true { throw FilmPlaybackError.region }
        guard player["embeddable"] as? Bool == true, player["blockedByLoginOnly"] as? Bool == false,
              player["blockedByFsk"] as? Bool == false else { throw FilmPlaybackError.restricted }
        guard let media = (player["mediaCollection"] as? Object)?["embedded"] as? Object,
              let streams = media["streams"] as? [Object] else { throw FilmPlaybackError.unavailable }
        let captions = (media["subtitles"] as? [Object] ?? []).filter { $0["languageCode"] as? String == "deu" }
            .flatMap { $0["sources"] as? [Object] ?? [] }
            .first { $0["kind"] as? String == "webvtt" }?["url"] as? String
        let subtitle = captions.flatMap { $0.hasPrefix("https://") ? $0 : nil }
        var seen = Set<URL>()
        var results = [StreamResult]()
        for group in streams where group["kind"] as? String == "main" {
            for file in group["media"] as? [Object] ?? [] {
                guard let audios = file["audios"] as? [Object],
                      audios.contains(where: { $0["languageCode"] as? String == "deu" && $0["kind"] as? String == "standard" }),
                      let raw = file["url"] as? String, let url = URL(string: raw), StreamPreflight.validRemoteURL(url),
                      let mime = (file["mimeType"] as? String)?.lowercased(),
                      ["video/mp4","application/vnd.apple.mpegurl","application/x-mpegurl"].contains(mime),
                      seen.insert(url).inserted else { continue }
                let height = mime == "video/mp4" ? file["maxVResolutionPx"] as? Int : nil
                let label = height.map { "\($0)p" } ?? "Auto"
                results.append(StreamResult(title: "ARD · Deutsch · \(label)", url: url, headers: [:],
                    subtitle: subtitle, audioLanguage: "de", subtitleLanguage: subtitle == nil ? nil : "de", resolution: height))
            }
        }
        guard !results.isEmpty else { throw FilmPlaybackError.language }
        return Item(synopsis: player["synopsis"] as? String,
                    channel: (player["publicationService"] as? Object)?["name"] as? String,
                    streams: results.sorted { ($0.resolution ?? Int.max) > ($1.resolution ?? Int.max) })
    }
}

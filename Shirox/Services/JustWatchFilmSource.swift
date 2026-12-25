import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Only JustWatch's own free German player. A search result or another
/// provider's offer never suffices to construct a playback URL.
@MainActor
final class JustWatchFilmSource {
    static let shared = JustWatchFilmSource()
    private nonisolated static let site = "https://www.justwatch.com"
    private nonisolated static let provider = "JustWatch TV Free"
    private typealias Object = [String: Any]
    private var cache: (date: Date, titles: [CatalogTitle])?

    func films(query: String?) async throws -> [CatalogTitle] {
        guard let query else {
            if let cache, Date().timeIntervalSince(cache.date) < 1800 { return cache.titles }
            async let first = Self.grid(page: 1)
            async let second = Self.grid(page: 2)
            let titles = await Self.unique(first + second)
            try Task.checkCancellation()
            guard !titles.isEmpty else {
                if let cache { return cache.titles }
                throw FilmPlaybackError.connection
            }
            cache = (Date(), titles)
            return titles
        }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        let local = (cache?.titles ?? []).filter { $0.name.localizedStandardContains(term) }
        var remote: [CatalogTitle] = []
        do {
            remote = try await Self.search(term)
        } catch {
            try Task.checkCancellation()
            if local.isEmpty { throw FilmPlaybackError.connection }
        }

        // Search can return unrelated paid, foreign-language and series offers.
        // Confirm only a few of the best free candidates, in parallel.
        let candidates = Self.unique(remote + local)
        let selected = candidates.filter { $0.name.localizedCaseInsensitiveCompare(term) == .orderedSame }
            + candidates.filter { $0.name.localizedCaseInsensitiveCompare(term) != .orderedSame }
        var matches: [Int: CatalogTitle] = [:]
        var failed = false
        await withTaskGroup(of: (Int, CatalogTitle?, Bool).self) { group in
            for (index, candidate) in selected.prefix(3).enumerated() {
                group.addTask {
                    do { return (index, try await Self.detail(candidate).title, false) }
                    catch FilmPlaybackError.connection { return (index, nil, true) }
                    catch is FilmPlaybackError { return (index, nil, false) }
                    catch { return (index, nil, true) }
                }
            }
            for await (index, title, unavailable) in group {
                if let title { matches[index] = title }
                if unavailable { failed = true }
            }
        }
        try Task.checkCancellation()
        if matches.isEmpty && failed { throw FilmPlaybackError.connection }
        return matches.keys.sorted().compactMap { matches[$0] }
    }

    func resolve(_ title: CatalogTitle) async throws -> FilmPortalPage {
        try await Self.detail(title)
    }

    nonisolated static func accepts(_ href: String) -> Bool {
        href.range(of: #"^https://www\.justwatch\.com/de/Film/[A-Za-z0-9][A-Za-z0-9-]*\z"#, options: .regularExpression) != nil
    }

    private nonisolated static func unique(_ titles: [CatalogTitle]) -> [CatalogTitle] {
        var seen = Set<String>()
        return titles.filter { seen.insert($0.id).inserted }
    }

    private nonisolated static func read(_ url: URL) async throws -> String {
        var request = URLRequest(url: url, timeoutInterval: 7)
        request.setValue("de-DE,de;q=0.9", forHTTPHeaderField: "Accept-Language")
        let (data, response) = try await URLSession.shared.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw FilmPlaybackError.connection }
        switch http.statusCode {
        case 401, 403: throw FilmPlaybackError.restricted
        case 404, 410: throw FilmPlaybackError.unavailable
        case 451: throw FilmPlaybackError.region
        case 200: break
        default: throw FilmPlaybackError.connection
        }
        guard response.url == url, data.count < 5_000_000, let html = String(data: data, encoding: .utf8) else {
            throw FilmPlaybackError.connection
        }
        return html
    }

    private nonisolated static func grid(page: Int) async -> [CatalogTitle] {
        let path = "/de/Anbieter/justwatch-tv-free/Filme" + (page > 1 ? "?page=\(page)" : "")
        guard let html = try? await read(URL(string: site + path)!) else { return [] }
        return parseGrid(html)
    }

    private nonisolated static func search(_ term: String) async throws -> [CatalogTitle] {
        var components = URLComponents(string: site + "/de/Suche")!
        components.queryItems = [URLQueryItem(name: "q", value: term)]
        guard let url = components.url else { return [] }
        return parseSearch(try await read(url))
    }

    private nonisolated static func detail(_ title: CatalogTitle) async throws -> FilmPortalPage {
        guard title.kind == .movie, title.moduleID == GermanFilmCatalog.moduleID,
              title.id == title.sourceHref, accepts(title.id), let url = URL(string: title.id) else {
            throw FilmPlaybackError.unavailable
        }
        return try parsePage(try await read(url), title: title)
    }

    private nonisolated static func captures(_ pattern: String, _ text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return [] }
        let value = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: value.length))
            .map { value.substring(with: $0.range(at: 1)) }
    }

    private nonisolated static func visible(_ html: String) -> String {
        html.replacingOccurrences(of: #"(?is)<!--.*?-->|<(script|style|template)\b[^>]*>.*?</\1>"#,
                                  with: "", options: .regularExpression)
    }

    /// Keep a row's nested elements together, stopping at its matching closing
    /// div. A German soundtrack from the next offer must not qualify this one.
    private nonisolated static func containers(_ name: String, in html: String) -> [String] {
        let source = visible(html) as NSString
        guard let tags = try? NSRegularExpression(pattern: #"</?div\b[^>]*>"#) else { return [] }
        var depth = 0, start = 0
        var rows: [String] = []
        for match in tags.matches(in: source as String, range: NSRange(location: 0, length: source.length)) {
            let tag = source.substring(with: match.range)
            if depth == 0 {
                guard tag.contains("class=\"\(name)\"") else { continue }
                start = match.range.location
                depth = 1
            } else if tag.hasPrefix("</") {
                depth -= 1
                if depth == 0 {
                    rows.append(source.substring(with: NSRange(location: start, length: NSMaxRange(match.range) - start)))
                }
            } else { depth += 1 }
        }
        return rows
    }

    private nonisolated static func card(_ html: String) -> CatalogTitle? {
        guard let path = captures(#"<a\b[^>]*\shref="((?:https://www\.justwatch\.com)?/de/Film/[^"]+)""#, html).first,
              let img = captures(#"(<img\b[^>]*\ssrc="https://images\.justwatch\.com/poster/[^"]+"[^>]*>)"#, html).first,
              let alt = captures(#"\salt="([^"]+)""#, img).first,
              let poster = captures(#"\ssrc="([^"]+)""#, img).first else { return nil }
        let href = path.hasPrefix("/") ? site + path : path
        guard accepts(href) else { return nil }
        let name = alt.replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&amp;", with: "&")
        return CatalogTitle(id: href, remoteID: 0, kind: .movie, name: name, poster: poster,
                            sourceHref: href, moduleID: GermanFilmCatalog.moduleID, filmChannel: provider)
    }

    nonisolated static func parseGrid(_ html: String) -> [CatalogTitle] {
        let cards = captures(#"(<a\b[^>]*class="title-list-grid__item--link"[^>]*>.*?</a>)"#, visible(html))
        return unique(cards.compactMap { item in
            guard item.range(of: #"<span\b[^>]*class="title-poster__free-tag[^"]*"[^>]*>\s*Kostenlos\s*</span>"#,
                             options: .regularExpression) != nil else { return nil }
            return card(item)
        })
    }

    nonisolated static func parseSearch(_ html: String) -> [CatalogTitle] {
        unique(containers("title-list-row__row", in: html).compactMap { row in
            let buttons = captures(#"(<button\b[^>]*class="offer"[^>]*>.*?</button>)"#, row)
            guard buttons.contains(where: {
                $0.contains("alt=\"\(provider)\"") && $0.contains(">Kostenlos</span>")
            }) else { return nil }
            return card(row)
        })
    }

    nonisolated static func parsePage(_ html: String, title: CatalogTitle) throws -> FilmPortalPage {
        guard let href = title.sourceHref, accepts(href), title.id == href else { throw FilmPlaybackError.unavailable }
        let scripts = captures(#"<script\b[^>]*type="application/ld\+json"[^>]*>(.*?)</script>"#, html)
        let graph = scripts.flatMap { script -> [Object] in
            guard let obj = try? JSONSerialization.jsonObject(with: Data(script.utf8)) as? Object else { return [] }
            return obj["@graph"] as? [Object] ?? [obj]
        }
        guard let movie = graph.first(where: { $0["@type"] as? String == "Movie" && $0["@id"] as? String == href }),
              let name = movie["name"] as? String, !name.isEmpty else { throw FilmPlaybackError.unavailable }

        let offers = containers("offer-container", in: html).filter {
            $0.contains("alt=\"\(provider)\"") &&
            $0.range(of: #"<p class="offer__label__text"[^>]*>\s*<span[^>]*>\s*Kostenlos\s*</span>"#,
                     options: .regularExpression) != nil
        }
        guard !offers.isEmpty else { throw FilmPlaybackError.unavailable }
        guard offers.contains(where: { offer in
            captures(#"<p class="offer__presentation__info"[^>]*>(.*?)</p>"#, offer)
                .contains { $0.range(of: #"\bDeutsch\b"#, options: .regularExpression) != nil }
        }) else { throw FilmPlaybackError.language }

        // The same movie's own WatchAction must publish this exact free URL.
        let link = href + "?package=jwt"
        let actions = movie["potentialAction"] as? [Object] ?? []
        guard let action = actions.first(where: {
            $0["@type"] as? String == "WatchAction" && ($0["target"] as? Object)?["urlTemplate"] as? String == link
        }), let offer = action["expectsAcceptanceOf"] as? Object,
              (offer["offeredBy"] as? Object)?["name"] as? String == provider,
              let url = URL(string: link) else { throw FilmPlaybackError.unavailable }
        if let region = (offer["eligibleRegion"] as? Object)?["name"] as? String, region != "DE" {
            throw FilmPlaybackError.region
        }
        let info = offer["additionalProperty"] as? [Object] ?? []
        if let audio = info.first(where: { $0["name"] as? String == "audioLanguage" }),
           (audio["value"] as? [String])?.contains("de") != true { throw FilmPlaybackError.language }

        var film = CatalogTitle(id: href, remoteID: 0, kind: .movie, name: name,
                                originalName: movie["alternateName"] as? String, poster: title.poster,
                                synopsis: movie["description"] as? String,
                                year: (movie["dateCreated"] as? String).map { String($0.prefix(4)) },
                                genres: movie["genre"] as? [String] ?? [], sourceHref: href,
                                moduleID: GermanFilmCatalog.moduleID, filmChannel: provider)
        if let duration = movie["duration"] as? String {
            let hours = captures(#"([0-9]{1,2})H"#, duration).first.flatMap(Int.init) ?? 0
            let minutes = captures(#"([0-9]{1,3})M"#, duration).first.flatMap(Int.init) ?? 0
            if hours + minutes > 0 { film.durationMinutes = hours * 60 + minutes }
        }
        return FilmPortalPage(title: film, playerURL: url)
    }
}

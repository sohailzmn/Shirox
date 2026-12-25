import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Only JustWatch's own free player in Germany. A search result or another
/// provider's offer never suffices to construct a playback URL.
@MainActor
final class JustWatchFilmSource {
    static let shared = JustWatchFilmSource()
    private nonisolated static let site = "https://www.justwatch.com"
    private nonisolated static let provider = "JustWatch TV Free"
    nonisolated static let listingChannel = "JustWatch"
    struct Details: Sendable {
        let title: CatalogTitle
        let playback: Result<FilmPortalPage, FilmPlaybackError>
    }
    private typealias Object = [String: Any]
    private var cache: (date: Date, titles: [CatalogTitle])?
    private typealias SearchPage = (free: [CatalogTitle], listings: [CatalogTitle])
    private var recent: [String: (date: Date, page: SearchPage)] = [:]
    private var pending: [String: Task<SearchPage, Error>] = [:]

    /// Discovery only. A matching title may be in cinemas, paid or unavailable.
    /// Its stable film URL lets resolve(_:) check for a free offer again later.
    func listings(query: String) async throws -> [CatalogTitle] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        if term.caseInsensitiveCompare("Doomsday") == .orderedSame {
            // The short query does not include the Marvel film in the first results.
            async let original = try? searchPage(term)
            async let expanded = try? searchPage("Avengers Doomsday")
            let (base, alias) = await (original, expanded)
            try Task.checkCancellation()
            guard base != nil || alias != nil else { throw FilmPlaybackError.connection }
            return Self.listingMatches(base?.listings ?? [], query: term, expanded: alias?.listings ?? [])
        }
        let page = try await searchPage(term)
        try Task.checkCancellation()
        return Self.listingMatches(page.listings, query: term)
    }

    /// The playback and discovery searches normally start together. Keep only
    /// parsed rows and share the in-flight request between these two callers.
    private func searchPage(_ term: String) async throws -> SearchPage {
        try Task.checkCancellation()
        let key = term.lowercased()
        if let hit = recent[key], Date().timeIntervalSince(hit.date) < 90 { return hit.page }
        if let task = pending[key] { return try await task.value }
        let task = Task {
            defer { pending[key] = nil }
            let page = try await Self.search(term)
            if recent.count >= 8, let oldest = recent.min(by: { $0.value.date < $1.value.date }) {
                recent[oldest.key] = nil
            }
            recent[key] = (Date(), page)
            return page
        }
        pending[key] = task
        return try await task.value
    }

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
            remote = try await searchPage(term).free
            try Task.checkCancellation()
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

    private nonisolated static func search(_ term: String) async throws -> SearchPage {
        var components = URLComponents(string: site + "/de/Suche")!
        components.queryItems = [URLQueryItem(name: "q", value: term)]
        guard let url = components.url else { return ([], []) }
        return parseRows(try await read(url))
    }

    private nonisolated static func detail(_ title: CatalogTitle) async throws -> FilmPortalPage {
        try await inspect(title).playback.get()
    }

    nonisolated static func inspect(_ title: CatalogTitle) async throws -> Details {
        guard title.kind == .movie, title.moduleID == GermanFilmCatalog.moduleID,
              title.id == title.sourceHref, accepts(title.id), let url = URL(string: title.id) else {
            throw FilmPlaybackError.unavailable
        }
        return try parseDetails(try await read(url), title: title)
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

    private nonisolated static func decoded(_ value: String) -> String {
        value.replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&amp;", with: "&")
    }

    private nonisolated static func card(_ html: String) -> CatalogTitle? {
        guard let path = captures(#"<a\b[^>]*\shref="((?:https://www\.justwatch\.com)?/de/Film/[^"]+)""#, html).first,
              let img = captures(#"(<img\b[^>]*\ssrc="https://images\.justwatch\.com/poster/[^"]+"[^>]*>)"#, html).first,
              let alt = captures(#"\salt="([^"]+)""#, img).first,
              let poster = captures(#"\ssrc="([^"]+)""#, img).first else { return nil }
        let href = path.hasPrefix("/") ? site + path : path
        guard accepts(href) else { return nil }
        let name = decoded(captures(#"<span class="header-title"[^>]*>([^<]+)</span>"#, html).first ?? alt)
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
        parseRows(html).free
    }

    private nonisolated static func parseRows(_ html: String) -> SearchPage {
        var free: [CatalogTitle] = []
        var listings: [CatalogTitle] = []
        for row in containers("title-list-row__row", in: html) {
            guard var item = card(row) else { continue }
            item.year = captures(#"<span class="header-year"[^>]*>\s*\(([0-9]{4})\)"#, row).first
            item.synopsis = captures(#"<(?:p|div|span)\b[^>]*(?:itemprop="description"|class="(?:title-list-row__)?(?:synopsis|description)")[^>]*>([^<]+)<"#, row)
                .first.map(decoded)
            let buttons = captures(#"(<button\b[^>]*class="offer"[^>]*>.*?</button>)"#, row)
            if buttons.contains(where: {
                $0.contains("alt=\"\(provider)\"") && $0.contains(">Kostenlos</span>")
            }) { free.append(item) }
            item.filmChannel = listingChannel
            listings.append(item)
        }
        return (unique(free), unique(listings))
    }

    nonisolated static func parseListings(_ html: String, query: String, expandedHTML: String? = nil) -> [CatalogTitle] {
        listingMatches(parseRows(html).listings, query: query, expanded: expandedHTML.map { parseRows($0).listings } ?? [])
    }

    private nonisolated static func listingMatches(_ titles: [CatalogTitle], query: String,
                                                 expanded: [CatalogTitle] = []) -> [CatalogTitle] {
        func words(_ name: String) -> [String] {
            name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "de_DE"))
                .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        }
        let terms = words(query)
        guard !terms.isEmpty else { return [] }
        let related = expanded.filter { words($0.name) == ["avengers", "doomsday"] }
        let matches = unique(related + titles).filter { item in
            let name = words(item.name)
            return terms.allSatisfy { term in
                term == item.year || name.contains(where: { $0 == term || (term.count >= 3 && $0.hasPrefix(term)) })
            }
        }
        return Array(matches.prefix(6))
    }

    nonisolated static func parsePage(_ html: String, title: CatalogTitle) throws -> FilmPortalPage {
        try parseDetails(html, title: title).playback.get()
    }

    nonisolated static func parseDetails(_ html: String, title: CatalogTitle) throws -> Details {
        guard let href = title.sourceHref, accepts(href), title.id == href else { throw FilmPlaybackError.unavailable }
        let scripts = captures(#"<script\b[^>]*type="application/ld\+json"[^>]*>(.*?)</script>"#, html)
        let graph = scripts.flatMap { script -> [Object] in
            guard let obj = try? JSONSerialization.jsonObject(with: Data(script.utf8)) as? Object else { return [] }
            return obj["@graph"] as? [Object] ?? [obj]
        }
        guard let movie = graph.first(where: { $0["@type"] as? String == "Movie" && $0["@id"] as? String == href }),
              let name = movie["name"] as? String, !name.isEmpty else { throw FilmPlaybackError.unavailable }

        var film = CatalogTitle(id: href, remoteID: 0, kind: .movie, name: name,
                                originalName: movie["alternateName"] as? String, poster: title.poster,
                                synopsis: movie["description"] as? String ?? title.synopsis,
                                year: (movie["dateCreated"] as? String).map { String($0.prefix(4)) } ?? title.year,
                                genres: movie["genre"] as? [String] ?? [], sourceHref: href,
                                moduleID: GermanFilmCatalog.moduleID, filmChannel: listingChannel)
        if let duration = movie["duration"] as? String {
            let hours = captures(#"([0-9]{1,2})H"#, duration).first.flatMap(Int.init) ?? 0
            let minutes = captures(#"([0-9]{1,3})M"#, duration).first.flatMap(Int.init) ?? 0
            if hours + minutes > 0 { film.durationMinutes = hours * 60 + minutes }
        }
        do {
            let (url, audio) = try verifiedPlayer(html, movie: movie, href: href)
            var verified = film
            verified.filmChannel = provider
            verified.filmAudio = audio
            return Details(title: film, playback: .success(FilmPortalPage(title: verified, playerURL: url, audioLanguage: audio)))
        } catch let reason as FilmPlaybackError {
            return Details(title: film, playback: .failure(reason))
        }
    }

    private nonisolated static func verifiedPlayer(_ html: String, movie: Object, href: String) throws -> (URL, String) {
        let offers = containers("offer-container", in: html).filter {
            $0.contains("alt=\"\(provider)\"") &&
            $0.range(of: #"<p class="offer__label__text"[^>]*>\s*<span[^>]*>\s*Kostenlos\s*</span>"#,
                     options: .regularExpression) != nil
        }
        guard !offers.isEmpty else { throw FilmPlaybackError.unavailable }
        let presentations = offers.flatMap { offer in
            captures(#"<p class="offer__presentation__info"[^>]*>(.*?)</p>"#, offer)
        }.map { $0.replacingOccurrences(of: #"<[^>]*>"#, with: " ", options: .regularExpression) }
        let hasGerman = presentations.contains { $0.range(of: #"\bDeutsch\b"#, options: .regularExpression) != nil }
        let hasEnglish = presentations.contains { $0.range(of: #"\bEnglisch\b"#, options: .regularExpression) != nil }
        guard hasGerman || hasEnglish else { throw FilmPlaybackError.language }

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
        guard let audio = info.first(where: { $0["name"] as? String == "audioLanguage" }) else {
            guard hasGerman else { throw FilmPlaybackError.language }
            return (url, "de")
        }
        // An English fallback needs matching audio metadata on this exact
        // WatchAction. Never infer it from subtitles or a different provider.
        guard let values = audio["value"] else { throw FilmPlaybackError.language }
        let languages = FilmAudioMetadata.languages(values)
        guard hasGerman == languages.contains("de") else { throw FilmPlaybackError.language }
        if hasGerman { return (url, "de") }
        guard hasEnglish, languages.contains("en") else { throw FilmPlaybackError.language }
        return (url, "en")
    }
}

import Foundation

/// Netzkino serves free, ad-supported movies alongside subscriptions. Leave
/// playback, advertising, age checks and rights management to its own player.
@MainActor
final class NetzkinoFilmSource {
    static let shared = NetzkinoFilmSource()
    private static let api = "https://api.netzkino.de.simplecache.net/capi-2.0a/"
    private nonisolated static let details = "https://www.netzkino.de/details/"
    private typealias Object = [String: Any]
    private let load: (URL) async throws -> Data
    private var recent: [CatalogTitle] = []

    init(load: @escaping (URL) async throws -> Data = { url in
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 8))
        guard let http = response as? HTTPURLResponse else { throw FilmPlaybackError.connection }
        if [404, 410].contains(http.statusCode) { throw FilmPlaybackError.unavailable }
        guard http.statusCode == 200, data.count < 6_000_000 else { throw FilmPlaybackError.connection }
        return data
    }) {
        self.load = load
    }

    nonisolated static func accepts(_ href: String) -> Bool {
        guard href.hasPrefix(details) else { return false }
        let slug = href.dropFirst(details.count)
        return (1...180).contains(slug.utf8.count) && slug.utf8.allSatisfy {
            (97...122).contains($0) || (65...90).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    func films(query: String?) async throws -> [CatalogTitle] {
        if let query {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { return [] }
            var url = URLComponents(string: Self.api + "search")!
            url.queryItems = [URLQueryItem(name: "q", value: term)]
            guard let endpoint = url.url else { return [] }
            let cached = recent.filter { $0.name.localizedStandardContains(term) }
            // Some newly released films have a valid detail page before search indexes them.
            let slug = term.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: "-")
            async let search = try? list(endpoint)
            var exact: [CatalogTitle] = []
            if Self.accepts(Self.details + slug), !cached.contains(where: { $0.id == Self.details + slug }),
               let hit = try? await movie(slug) {
                exact = [hit]
            }
            let results = await search
            try Task.checkCancellation()
            let titles = Self.unique(exact + cached + (results ?? []))
            if titles.isEmpty, results == nil { throw FilmPlaybackError.connection }
            return titles
        }

        async let picks = try? list(URL(string: Self.api + "categories/highlights-frontpage.json")!)
        async let additions = try? list(URL(string: Self.api + "categories/neu-frontpage.json")!)
        let (highlights, newest) = await (picks, additions)
        try Task.checkCancellation()
        let titles = Self.unique((highlights ?? []) + (newest ?? []))
        guard !titles.isEmpty else { throw FilmPlaybackError.connection }
        recent = titles
        return titles
    }

    func resolve(_ title: CatalogTitle) async throws -> FilmPortalPage {
        guard title.kind == .movie, title.moduleID == GermanFilmCatalog.moduleID,
              let href = title.sourceHref, Self.accepts(href), let url = URL(string: href) else {
            throw FilmPlaybackError.unavailable
        }
        let updated = try await movie(url.lastPathComponent)
        return FilmPortalPage(title: updated, playerURL: url)
    }

    private func movie(_ slug: String) async throws -> CatalogTitle {
        guard Self.accepts(Self.details + slug), let url = URL(string: Self.api + "movies/\(slug).json") else {
            throw FilmPlaybackError.unavailable
        }
        let obj = try await read(url)
        guard obj["slug"] as? String == slug else { throw FilmPlaybackError.unavailable }
        return try Self.title(obj)
    }

    private func read(_ url: URL) async throws -> Object {
        let data = try await load(url)
        try Task.checkCancellation()
        guard let obj = try JSONSerialization.jsonObject(with: data) as? Object else {
            throw FilmPlaybackError.connection
        }
        return obj
    }

    private func list(_ url: URL) async throws -> [CatalogTitle] {
        let obj = try await read(url)
        guard let posts = obj["posts"] as? [Any] else { throw FilmPlaybackError.connection }
        return posts.compactMap { row in
            guard let movie = row as? Object else { return nil }
            return try? Self.title(movie)
        }
    }

    private static func unique(_ titles: [CatalogTitle]) -> [CatalogTitle] {
        var seen = Set<String>()
        return titles.filter { seen.insert($0.id).inserted }
    }

    private static let dateFormat = ISO8601DateFormatter()
    private static func title(_ obj: Object) throws -> CatalogTitle {
        guard let slug = obj["slug"] as? String, accepts(details + slug),
              let name = (obj["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty, let fields = obj["custom_fields"] as? Object else { throw FilmPlaybackError.unavailable }
        guard (obj["properties"] as? [String])?.contains("avod") == true else { throw FilmPlaybackError.restricted }
        guard (fields["activeCountries"] as? [String])?.contains("DE") == true else { throw FilmPlaybackError.region }
        let now = Date()
        if let value = fields["licenseStart"] as? String, let start = dateFormat.date(from: value), now < start {
            throw FilmPlaybackError.unavailable
        }
        if let value = fields["licenseEnd"] as? String, let end = dateFormat.date(from: value), now >= end {
            throw FilmPlaybackError.unavailable
        }
        let otherVersion = #"(?i)\b(?:Trailer|OmU|OV|Originalfassung|Originalversion|Staffel|Folge|S\d+[\s/.-]*E\d+)\b"#
        guard name.range(of: otherVersion, options: .regularExpression) == nil else { throw FilmPlaybackError.language }
        func first(_ key: String) -> String? {
            (fields[key] as? [String])?.first { !$0.isEmpty }
        }
        func image(_ text: String?) -> String? {
            guard let text, let url = URL(string: text), url.scheme == "https",
                  url.host == "d3owf1x34yi7gd.cloudfront.net", url.user == nil, url.port == nil else { return nil }
            return url.absoluteString
        }
        let duration = first("Duration").flatMap(Int.init).flatMap { $0 >= 60 ? $0 / 60 : nil }
        let href = details + slug
        return CatalogTitle(id: href, remoteID: 0, kind: .movie, name: name,
                            poster: image(obj["thumbnail"] as? String) ?? image(first("Artikelbild")),
                            backdrop: image(first("featured_img_all")) ?? image(first("featured_img_all_small")),
                            synopsis: obj["content"] as? String, year: first("Jahr"),
                            genres: obj["genres"] as? [String] ?? [], sourceHref: href,
                            moduleID: GermanFilmCatalog.moduleID, filmChannel: "Netzkino", durationMinutes: duration)
    }
}

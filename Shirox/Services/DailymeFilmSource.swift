import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Language metadata belongs to the publisher's movie or video, never to the
/// language of the catalogue page or its subtitle list.
enum FilmAudioMetadata {
    static func languages(_ metadata: Any) -> Set<String> {
        let values = metadata as? [String] ?? [metadata as? String ?? ""]
        return Set(values.compactMap { value -> String? in
            let code = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch code {
            case "de", "deu", "ger", "deutsch", "german": return "de"
            case "en", "eng", "englisch", "english": return "en"
            default:
                guard code.range(of: #"^(?:de|en)[-_][a-z]{2}$"#, options: .regularExpression) != nil else { return nil }
                return String(code.prefix(2))
            }
        })
    }
}

/// Index only the German film collection. The public film page identifies the
/// publisher's own web player, which handles playback, advertising and consent.
@MainActor
final class DailymeFilmSource {
    static let shared = DailymeFilmSource()
    private var cache: (date: Date, titles: [CatalogTitle])?
    private var refreshing: Task<[CatalogTitle], Error>?
    private nonisolated static let site = "https://www.dailyme.de"
    private typealias Object = [String: Any]

    func films(query: String?) async throws -> [CatalogTitle] {
        let titles = try await index()
        try Task.checkCancellation()
        guard let query else { return titles }
        let terms = Self.words(query)
        guard !terms.isEmpty else { return [] }
        return titles.filter { title in
            let name = Self.words(title.name).joined(separator: " ")
            return terms.allSatisfy { name.contains($0) }
        }
    }

    private nonisolated static func words(_ name: String) -> [String] {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "de_DE"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    private func index() async throws -> [CatalogTitle] {
        if let cache, Date().timeIntervalSince(cache.date) < 1800 { return cache.titles }
        if let refreshing { return try await refreshing.value }
        let task = Task {
            defer { refreshing = nil }
            do {
                let titles = try await Self.loadIndex()
                cache = (Date(), titles)
                return titles
            } catch {
                if let cache { return cache.titles }
                throw error
            }
        }
        refreshing = task
        return try await task.value
    }

    private nonisolated static func loadIndex() async throws -> [CatalogTitle] {
        async let feature = try? read(URL(string: site + "/content/theme/filme")!)
        async let partner = try? read(URL(string: site + "/content/provider/netzkino")!)
        let (first, second) = await (feature, partner)
        var seen = Set<String>()
        let titles = [first, second].compactMap { $0 }.flatMap { parseIndex($0) }
            .filter { seen.insert($0.id).inserted }
        guard !titles.isEmpty else { throw FilmPlaybackError.connection }
        return titles
    }

    func resolve(_ title: CatalogTitle) async throws -> FilmPortalPage {
        guard title.kind == .movie, title.moduleID == GermanFilmCatalog.moduleID,
              let href = title.sourceHref, Self.accepts(href), let url = URL(string: href) else {
            throw FilmPlaybackError.unavailable
        }
        let html = try await Self.read(url)
        try Task.checkCancellation()
        return try Self.parsePage(html, title: title)
    }

    private nonisolated static func read(_ url: URL) async throws -> String {
        let request = URLRequest(url: url, timeoutInterval: 8)
        let (data, response) = try await URLSession.shared.data(for: request)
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

    nonisolated static func accepts(_ href: String) -> Bool {
        href.range(of: #"^https://www\.dailyme\.de/content/show/[0-9]+-[A-Za-z0-9-]+/\z"#,
                   options: .regularExpression) != nil
    }

    private nonisolated static func captures(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        let value = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: value.length))
            .map { value.substring(with: $0.range(at: 1)) }
    }

    private nonisolated static func structuredData(_ html: String) -> [Object] {
        let scripts = captures(#"<script\b[^>]*type=["']application/ld\+json["'][^>]*>(.*?)</script>"#, in: html)
        return scripts.flatMap { script -> [Object] in
            guard let object = try? JSONSerialization.jsonObject(with: Data(script.utf8)) as? Object else { return [] }
            return object["@graph"] as? [Object] ?? [object]
        }
    }

    private nonisolated static func image(_ value: String?) -> String? {
        guard let value, value.hasPrefix(site + "/fast/cover/") || value.hasPrefix("https://i.selocon.com/resources/") else { return nil }
        return value
    }

    nonisolated static func parseIndex(_ html: String) -> [CatalogTitle] {
        var seen = Set<String>()
        var output: [CatalogTitle] = []
        func add(_ href: String?, _ name: String?, _ poster: String?) {
            guard let href, accepts(href), let name, !name.isEmpty,
                  name.range(of: #"\b(?:Folge|Staffel|Episode)\s*\d+|\b(?:Trailer|OmU|OV|Doku Collection)\b"#,
                             options: [.regularExpression, .caseInsensitive]) == nil,
                  seen.insert(href).inserted else { return }
            output.append(CatalogTitle(id: href, remoteID: 0, kind: .movie, name: name,
                                       poster: image(poster), sourceHref: href,
                                       moduleID: GermanFilmCatalog.moduleID, filmChannel: "dailyme"))
        }

        // Structured highlights are a small subset of the full film grid.
        for page in structuredData(html) where page["@type"] as? String == "CollectionPage" {
            let list = page["mainEntity"] as? Object
            for item in list?["itemListElement"] as? [Object] ?? [] {
                add(item["url"] as? String, item["name"] as? String, item["image"] as? String)
            }
        }
        let cards = captures(#"(<a\b[^>]*\shref="/content/show/[^"]+/"[^>]*>.*?</a>)"#, in: html)
        for card in cards {
            guard let path = captures(#"\shref="([^"]+)""#, in: card).first,
                  let title = captures(#"\stitle="([^"]+)""#, in: card).first else { continue }
            let name = title.replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&amp;", with: "&")
            add(site + path, name, captures(#"<img\b[^>]*\ssrc="([^"]+)""#, in: card).first)
        }
        return output
    }

    nonisolated static func parsePage(_ html: String, title: CatalogTitle) throws -> FilmPortalPage {
        let data = structuredData(html)
        guard let href = title.sourceHref, accepts(href),
              let movie = data.first(where: { $0["@type"] as? String == "Movie" && $0["@id"] as? String == href + "#film" }),
              let video = data.first(where: { $0["@type"] as? String == "VideoObject" && $0["@id"] as? String == href + "#video" }),
              let name = movie["name"] as? String, !name.isEmpty,
              let embed = video["embedUrl"] as? String, let playerURL = URL(string: embed) else {
            throw FilmPlaybackError.unavailable
        }
        let prefix = href.replacingOccurrences(of: "/content/show/", with: "/content/player/")
        guard embed.hasPrefix(prefix),
              embed.dropFirst(prefix.count).range(of: #"^[0-9]+-[A-Za-z0-9-]+/?\z"#, options: .regularExpression) != nil else {
            throw FilmPlaybackError.unavailable
        }
        guard movie["isAccessibleForFree"] as? Bool == true, video["isAccessibleForFree"] as? Bool == true else {
            throw FilmPlaybackError.restricted
        }
        // A missing language tag keeps the existing German collection default.
        // English must be explicit, and never wins against a German track.
        var supported: Set<String>?
        for object in [movie, video] {
            guard let language = object["inLanguage"] else { continue }
            let languages = FilmAudioMetadata.languages(language)
            let common = supported?.intersection(languages) ?? languages
            guard !common.isEmpty else { throw FilmPlaybackError.language }
            supported = common
        }
        let audio = supported.map { $0.contains("de") ? "de" : "en" }
        var result = CatalogTitle(id: href, remoteID: 0, kind: .movie, name: name,
                                  poster: title.poster ?? image(movie["image"] as? String),
                                  backdrop: image(movie["image"] as? String) ?? title.backdrop,
                                  synopsis: movie["description"] as? String ?? title.synopsis,
                                  year: movie["copyrightYear"] as? String
                                    ?? (movie["copyrightYear"] as? Int).map(String.init) ?? title.year,
                                  sourceHref: href, moduleID: GermanFilmCatalog.moduleID, filmChannel: "dailyme")
        if let duration = movie["duration"] as? String {
            func component(_ unit: String) -> Int { captures("([0-9]+)" + unit, in: duration).first.flatMap(Int.init) ?? 0 }
            let hours = component("H"), minutes = component("M"), seconds = component("S")
            guard hours <= 12, minutes <= 720, seconds <= 59, hours + minutes > 0 else { throw FilmPlaybackError.unavailable }
            result.durationMinutes = hours * 60 + minutes + (seconds >= 30 ? 1 : 0)
        }
        result.filmAudio = audio
        return FilmPortalPage(title: result, playerURL: playerURL, audioLanguage: audio ?? "de")
    }
}

import Foundation

/// MediathekViewWeb indexes the broadcasters' public MP4s. Only the broadcaster
/// page is a durable identity. Alternative audio versions share that page.
@MainActor
final class ZDFFilmSource {
    static let shared = ZDFFilmSource()

    private let load: (URLRequest) async throws -> Data
    private var cache: [String: (until: Date, streams: [StreamResult])] = [:]
    private let posters = NSCache<NSString, NSString>()

    init(load: @escaping (URLRequest) async throws -> Data = { request in
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }) {
        self.load = load
        posters.countLimit = 200
    }

    nonisolated static func accepts(_ href: String) -> Bool {
        guard let url = https(href), let host = url.host?.lowercased() else { return false }
        switch host {
        case "www.zdf.de", "zdf.de":
            return url.path.hasPrefix("/video/filme/") || url.path.hasPrefix("/filme/")
        case "www.3sat.de", "3sat.de":
            return url.path.hasPrefix("/film/") && url.pathExtension == "html"
        default: return false
        }
    }

    private nonisolated static func https(_ href: String) -> URL? {
        guard let url = URL(string: href), url.scheme == "https", url.user == nil,
              url.password == nil, url.port == nil, url.host != nil,
              !url.pathComponents.contains("..") else { return nil }
        return url
    }

    func films(query: String?) async throws -> [CatalogTitle] {
        let search = query?.trimmingCharacters(in: .whitespacesAndNewlines)
        if search == "" { return [] }
        let filter: [String: Any] = ["fields": [search == nil ? "topic" : "title"], "query": search ?? "Spielfilm"]
        var request = URLRequest(url: URL(string: "https://mediathekviewweb.de/api/query")!,
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "queries": [filter], "sortBy": "timestamp", "sortOrder": "desc", "future": false,
            "offset": 0, "size": 70, "duration_min": 3600
        ])
        let data = try await load(request)
        try Task.checkCancellation()
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = json["result"] as? [String: Any],
              let rows = result["results"] as? [[String: Any]] else { throw URLError(.cannotParseResponse) }

        let now = Date()
        let until = now.addingTimeInterval(15 * 60)
        cache = cache.filter { $0.value.until > now }
        var seen = Set<String>()
        var titles: [CatalogTitle] = []
        for row in rows {
            guard let title = Self.film(row), !seen.contains(title.id) else { continue }
            let streams = Self.variants(row, until: until)
            guard !streams.isEmpty else { continue }
            seen.insert(title.id)
            cache[title.id] = (until, streams)
            titles.append(title)
        }
        return titles
    }

    func streams(for title: CatalogTitle) async throws -> [StreamResult] {
        guard let href = title.sourceHref, Self.accepts(href) else { return [] }
        if let hit = cache[href], hit.until > Date() { return hit.streams }
        // A name match alone can return another release or a different film.
        let matches = try await films(query: title.name)
        guard matches.contains(where: { $0.id == href }) else { return [] }
        return cache[href]?.streams ?? []
    }

    private static func film(_ row: [String: Any]) -> CatalogTitle? {
        guard let channel = row["channel"] as? String, ["ZDF", "ZDFneo", "3Sat"].contains(channel),
              let href = row["url_website"] as? String, accepts(href),
              let duration = row["duration"] as? Int, duration >= 3600,
              let raw = (row["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        let excluded = #"(?i)\b(?:Audiodeskription|Hörfassung|AD|DGS|Gebärdensprache|Trailer|Making[- ]of|Vorschau|Staffel|Folge|S\d+[\s/.-]*E\d+|OV|OmU|Originalfassung|Originalversion)\b|\([^)]*isch\)$"#
        guard raw.range(of: excluded, options: .regularExpression) == nil else { return nil }

        // 3sat appends the genre, production country and year to the film name.
        let suffix = raw.range(of: #" - [^,-]+, [^,]+\b(?:19|20)\d{2}(?:/\d{4})?$"#, options: .regularExpression)
        let name = suffix.map { String(raw[..<$0.lowerBound]) } ?? raw
        let year = suffix.map { String(raw[$0].suffix(4)) }
        return CatalogTitle(id: href, remoteID: 0, kind: .movie, name: name,
                            synopsis: row["description"] as? String, year: year,
                            sourceHref: href, moduleID: GermanFilmCatalog.moduleID,
                            filmChannel: channel == "3Sat" ? "3sat" : channel, durationMinutes: duration / 60)
    }

    private static func variants(_ row: [String: Any], until: Date) -> [StreamResult] {
        var seen = Set<URL>()
        return [("url_video_hd", "HD"), ("url_video", "Standard"), ("url_video_low", "Datensparend")].compactMap { key, label in
            guard let value = row[key] as? String, let url = https(value),
                  let host = url.host?.lowercased(), ["nrodlzdf-a.akamaihd.net", "rodlzdf-a.akamaihd.net"].contains(host),
                  url.pathExtension.lowercased() == "mp4",
                  url.path.range(of: #"_a(?!1a2_)\d+a\d+_"#, options: .regularExpression) == nil,
                  seen.insert(url).inserted else { return nil }
            return StreamResult(title: "Deutsch · \(label)", url: url, headers: [:],
                                audioLanguage: "de", expiresAt: until)
        }
    }

    func poster(for title: CatalogTitle) async -> String? {
        guard let href = title.sourceHref, Self.accepts(href), let url = URL(string: href) else { return nil }
        if let hit = posters.object(forKey: href as NSString) { return hit as String }
        guard let result = try? await Self.readPoster(url) else { return nil }
        posters.setObject(result as NSString, forKey: href as NSString)
        return result
    }

    private nonisolated static func readPoster(_ url: URL) async throws -> String? {
        let (bytes, response) = try await URLSession.shared.bytes(for: URLRequest(url: url, timeoutInterval: 6))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        var head = Data()
        for try await byte in bytes.prefix(48 * 1024) {
            head.append(byte)
            if byte == 62, head.suffix(7).elementsEqual("</head>".utf8) { break }
        }
        return imageURL(in: String(decoding: head, as: UTF8.self))
    }

    nonisolated static func imageURL(in html: String) -> String? {
        let pattern = #"(?i)<meta\s+property=["']og:image["']\s+content=["']([^"']+)["']"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range(at: 1), in: html),
              let url = https(String(html[range]).replacingOccurrences(of: "&amp;", with: "&")),
              let host = url.host?.lowercased(), ["www.zdf.de", "www.3sat.de"].contains(host),
              url.path.hasPrefix("/assets/") else { return nil }
        return url.absoluteString
    }
}

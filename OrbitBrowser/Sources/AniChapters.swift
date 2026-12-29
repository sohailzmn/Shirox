import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Optional metadata lookups. Never send episode URLs, media URLs or browser cookies.
enum AniChapters {
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 5
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    private static func metadata(_ url: URL) async -> Data? {
        guard !Task.isCancelled, let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              data.count <= 1_000_000, !Task.isCancelled else { return nil }
        return data
    }

    static func fetch(episode: Episode, duration: Double, malID: Int?) async -> [SkipRange] {
        await resolve(episode: episode, duration: duration, malID: malID, load: metadata)
    }

    static func resolve(episode: Episode, duration: Double, malID: Int?,
                        load: (URL) async -> Data?) async -> [SkipRange] {
        guard episode.isAnime, (60...14400).contains(duration), !Task.isCancelled else { return [] }
        let id: Int
        if let malID {
            guard malID > 0 else { return [] }
            id = malID
        } else {
            // An unqualified series title cannot identify a later season's MAL entry.
            guard episode.season == 1, var search = URLComponents(string: "https://api.jikan.moe/v4/anime") else { return [] }
            search.queryItems = [URLQueryItem(name: "q", value: episode.series), URLQueryItem(name: "type", value: "tv")]
            guard let url = search.url, let data = await load(url),
                  let match = uniqueTVMatch(data, episode: episode) else { return [] }
            id = match
        }
        guard !Task.isCancelled,
              var request = URLComponents(string: "https://api.aniskip.com/v2/skip-times/\(id)/\(episode.number)") else { return [] }
        let length = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), duration)
        request.queryItems = [URLQueryItem(name: "episodeLength", value: length)] +
            ["op", "ed", "recap", "mixed-op", "mixed-ed"].map { URLQueryItem(name: "types", value: $0) }
        guard let url = request.url, let data = await load(url), !Task.isCancelled else { return [] }
        return chapters(data, duration: duration)
    }

    private struct Search: Decodable {
        struct Anime: Decodable {
            struct Name: Decodable { let title: String }
            let mal_id: Int
            let type: String?
            let title, title_english, title_japanese: String?
            let titles: [Name]?
            let episodes: Int?
        }
        let data: [Anime]
    }

    private static func uniqueTVMatch(_ data: Data, episode: Episode) -> Int? {
        func normalized(_ name: String) -> String {
            name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .filter { $0.isLetter || $0.isNumber }
        }
        let expected = normalized(episode.series)
        guard !expected.isEmpty, let results = try? JSONDecoder().decode(Search.self, from: data) else { return nil }
        var matches: Set<Int> = []
        for anime in results.data where anime.type == "TV" && anime.mal_id > 0 {
            if let count = anime.episodes, count < episode.number { continue }
            let names = [anime.title, anime.title_english, anime.title_japanese].compactMap { $0 } +
                (anime.titles?.map(\.title) ?? [])
            if names.contains(where: { normalized($0) == expected }) { matches.insert(anime.mal_id) }
        }
        return matches.count == 1 ? matches.first : nil
    }

    private struct Response: Decodable {
        struct Marker: Decodable {
            struct Interval: Decodable { let startTime, endTime: Double }
            let skipType: String
            let interval: Interval
            let episodeLength: Double?
        }
        let found: Bool
        let results: [Marker]
    }

    private static func chapters(_ data: Data, duration: Double) -> [SkipRange] {
        guard let response = try? JSONDecoder().decode(Response.self, from: data), response.found else { return [] }
        var best: [String: (error: Double, range: SkipRange)] = [:]
        for marker in response.results {
            guard let length = marker.episodeLength else { continue }
            let error = abs(length - duration)
            let start = marker.interval.startTime, end = marker.interval.endTime
            guard error <= max(4, duration * 0.005), start >= 0, end <= min(length, duration),
                  (2...min(360, duration / 2)).contains(end - start) else { continue }
            let kind: String
            switch marker.skipType {
            case "op", "mixed-op": kind = "intro"
            case "ed", "mixed-ed": kind = "outro"
            case "recap": kind = "recap"
            default: continue
            }
            guard kind == "outro" ? start >= duration / 2 : start < duration / 2,
                  error < (best[kind]?.error ?? .infinity) else { continue }
            best[kind] = (error, SkipRange(kind: kind, start: start, end: end))
        }
        return best.values.map(\.range).sorted { $0.start < $1.start }
    }
}

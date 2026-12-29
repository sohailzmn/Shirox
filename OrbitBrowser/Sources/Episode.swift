import Foundation

/// Identifies an episode by the public page, never by its changing video URL.
struct Episode: Equatable {
    let url: URL
    let series: String
    let season: Int
    let number: Int
    let isAnime: Bool
    private let slug: String

    var key: String { "\(isAnime ? "anime" : "serie")/\(slug)/\(season)/\(number)" }
    var label: String { "S\(season) · F\(number)" }

    private static func section(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return nil }
        switch host.hasPrefix("www.") ? String(host.dropFirst(4)) : host {
        case "aniworld.to", "aniworld.cc": return "anime"
        case "serienstream.to", "serienstream.cx", "s.to": return "serie"
        default: return nil
        }
    }

    static func supports(_ url: URL) -> Bool { section(url) != nil }

    static func parse(_ url: URL) -> Episode? {
        guard let section = section(url),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        var path = parts.percentEncodedPath.lowercased()
        if path.hasSuffix("/") { path.removeLast() }
        let fields = path.split(separator: "/", omittingEmptySubsequences: false)
        guard fields.count == 5 || (fields.count == 6 && fields[2] == "stream"),
              fields[0].isEmpty, fields[1] == section,
              let slug = fields[fields.count - 3].removingPercentEncoding?.lowercased(),
              !slug.isEmpty, slug.count <= 200,
              slug.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
              let season = integer(fields[fields.count - 2], after: "staffel-"),
              let number = integer(fields[fields.count - 1], after: "episode-") else { return nil }
        let name = slug.split { $0 == "-" || $0 == "_" }.map { $0.capitalized }.joined(separator: " ")
        guard !name.isEmpty else { return nil }

        // Keep only an explicit language choice in history. Do not retain tokens,
        // redirects or playback timestamps from links on the website.
        parts.fragment = nil
        parts.queryItems = parts.queryItems?.filter { item in
            guard item.name == "lang", let value = item.value else { return false }
            return (1...12).contains(value.count) &&
                value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
        if parts.queryItems?.count != 1 { parts.query = nil }
        guard let page = parts.url else { return nil }
        return Episode(url: page, series: name, season: season, number: number, isAnime: section == "anime", slug: slug)
    }

    private static func integer(_ field: Substring, after prefix: String) -> Int? {
        guard field.hasPrefix(prefix) else { return nil }
        let digits = field.dropFirst(prefix.count)
        guard digits.count <= 6, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(digits), value > 0 else { return nil }
        return value
    }

    /// Never construct a guessed URL. A later episode in this season rules
    /// out jumping to the next season when an intermediate link is missing.
    func next(in urls: [URL]) -> URL? {
        var adjacent: URL?
        var premiere: URL?
        var hasLater = false
        for link in urls {
            guard let candidate = Episode.parse(link), candidate.isAnime == isAnime, candidate.slug == slug else { continue }
            if candidate.season == season && candidate.number > number {
                hasLater = true
                if candidate.number == number + 1 {
                    if candidate.url.host == url.host { return candidate.url }
                    adjacent = adjacent ?? candidate.url
                }
            } else if candidate.season == season + 1 && candidate.number == 1 {
                if premiere == nil || candidate.url.host == url.host { premiere = candidate.url }
            }
        }
        return hasLater ? adjacent : premiere
    }
}

struct SkipRange: Codable, Equatable {
    let kind: String
    let start: Double
    let end: Double
}

enum EpisodeSkips {
    static func isEstimate(_ range: SkipRange, cues: [SkipRange]) -> Bool {
        !cues.contains(range)
    }

    /// Playback times are seconds. Estimated windows are manual shortcuts only.
    static func ranges(duration: Double, episode: Episode, cues: [SkipRange]) -> [SkipRange] {
        guard duration.isFinite, (60...14400).contains(duration) else { return [] }
        let valid = cues.filter { cue in
            guard cue.start.isFinite, cue.end.isFinite, cue.start >= 0, cue.end <= duration,
                  (2...min(360, duration / 2)).contains(cue.end - cue.start) else { return false }
            switch cue.kind {
            case "intro", "recap": return cue.start < duration / 2
            case "outro": return cue.start >= duration / 2
            default: return false
            }
        }.sorted { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
        var result: [SkipRange] = []
        for cue in valid where !result.contains(where: { $0.kind == cue.kind || $0.end > cue.start }) {
            result.append(cue)
        }
        guard duration >= 600 else { return result }
        if !result.contains(where: { $0.kind == "intro" }) {
            let start = result.first(where: { $0.kind == "recap" })?.end ?? 0
            if start <= 180 {
                let length = min(episode.isAnime ? 90.0 : 45.0, duration * 0.1)
                result.append(SkipRange(kind: "intro", start: start, end: start + length))
            }
        }
        if !result.contains(where: { $0.kind == "outro" }) {
            let length = min(episode.isAnime ? 90.0 : 60.0, duration * 0.1)
            result.append(SkipRange(kind: "outro", start: duration - length, end: duration))
        }
        return result.sorted { $0.start < $1.start }
    }
}

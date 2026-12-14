import Foundation

@MainActor
final class SkipTimestampsService {
    static let shared = SkipTimestampsService()

    private struct CacheKey: Hashable {
        let aniListID: Int
        let episodeNumber: Int
        let malID: Int?
        let durationBucket: Int
    }

    private var cache: [CacheKey: SkipSegments] = [:]
    private struct AniSkipKey: Hashable {
        let malID: Int
        let episode: Int
        let durationBucket: Int
    }
    private var fastCache: [AniSkipKey: SkipSegments] = [:]

    /// Return reliable, runtime-matched AniSkip markers immediately, without
    /// waiting for TVDB/TMDB/IMDB mapping. The player uses this result first;
    /// a longer secondary lookup may fill missing chapters afterwards.
    func fetchFastSegments(
        malID: Int, episode: Int, playbackDuration: Double,
        refreshIncomplete: Bool = false, onOpening: ((SkipSegments) -> Void)? = nil
    ) async -> SkipSegments? {
        guard malID > 0, episode > 0, playbackDuration.isFinite,
              playbackDuration >= 60, playbackDuration <= 14_400 else { return nil }
        let key = AniSkipKey(malID: malID, episode: episode,
                             durationBucket: Int((playbackDuration / 5).rounded()))
        if let cached = fastCache[key],
           !(refreshIncomplete && (cached.intro == nil || cached.credits == nil)) {
            return cached
        }
        let result = await fetchAniSkip(
            malID: malID, episode: episode, duration: playbackDuration, onOpening: onOpening)
        if let result {
            if fastCache.count >= 100 { fastCache.removeAll() }
            fastCache[key] = result
        }
        return result
    }

    private init() {}

    func fetchSegments(
        aniListID: Int, episodeNumber: Int, malID: Int? = nil,
        playbackDuration: Double = 0, refreshIncomplete: Bool = false
    ) async -> SkipSegments? {
        // The video is often a different cut from the database submission:
        // distinguish versions by runtime, not only the anime and episode ID.
        let duration = playbackDuration.isFinite && playbackDuration > 0 &&
            playbackDuration <= 14_400 ? playbackDuration : 0
        let key = CacheKey(
            aniListID: aniListID, episodeNumber: episodeNumber, malID: malID,
            durationBucket: Int((duration / 5).rounded())
        )
        if let cached = cache[key],
           !(refreshIncomplete && (cached.intro == nil || cached.credits == nil)) {
            return cached
        }

        // Try the fast, episode-specific MAL source before expensive cross-ID
        // mapping requests. An AniSkip result may have ONLY the opening or
        // ending: keep it, but let slower providers fill the missing chapter.
        let aniSkip: SkipSegments?
        if let malID, malID > 0 {
            aniSkip = await fetchFastSegments(
                malID: malID, episode: episodeNumber, playbackDuration: duration,
                refreshIncomplete: refreshIncomplete)
        } else {
            aniSkip = nil
        }
        if let aniSkip, aniSkip.intro != nil, aniSkip.credits != nil {
            cache[key] = aniSkip
            return aniSkip
        }

        let tvdbSeason: Int
        let epoffset: Int
        if let mapping = await TVDBMappingService.shared.getTVDBId(for: aniListID) {
            tvdbSeason = mapping.season.flatMap { $0 > 0 ? $0 : nil } ?? 1
            epoffset = TVDBMappingService.shared.cachedEpOffset(for: aniListID) ?? 0
        } else {
            tvdbSeason = 1
            epoffset = 0
        }
        // If episodeNumber > epoffset the module uses absolute/TVDB numbering —
        // convert to AniList-relative for Anira and use the value directly as tvdbEpisode.
        let isAbsolute = epoffset > 0 && episodeNumber > epoffset
        let aniListEpisode = isAbsolute ? episodeNumber - epoffset : episodeNumber
        let tvdbEpisode = isAbsolute ? episodeNumber : episodeNumber + epoffset

        // With sequel seasons, a module may send a global episode index,
        // whereas AniSkip expects the episode number local to that season.
        let preciseAniSkip: SkipSegments?
        if aniListEpisode != episodeNumber, let malID {
            preciseAniSkip = await fetchFastSegments(
                malID: malID, episode: aniListEpisode, playbackDuration: duration,
                refreshIncomplete: refreshIncomplete)
        } else {
            preciseAniSkip = nil
        }
        let verifiedAniSkip = preciseAniSkip ?? aniSkip
        if let verifiedAniSkip,
           verifiedAniSkip.intro != nil && verifiedAniSkip.credits != nil {
            cache[key] = verifiedAniSkip
            return verifiedAniSkip
        }

        // Anira/IntroDB are fallback timestamps. They are only manually skippable
        // when the exact cut cannot be verified (no guessed automatic seeks).
        // 1. Try Anira per-episode endpoint (has intro/outro in seconds)
        let aniraEp = await TVDBMappingService.shared.fetchAniraEpisode(id: aniListID, episodeNumber: aniListEpisode)
        var aniraSegments = SkipSegments()
        if let skips = aniraEp?.skips, !skips.isEmpty {
            for skip in skips {
                let seg = SkipSegments.Segment(startMs: skip.start * 1000, endMs: skip.end * 1000)
                switch skip.type {
                case "op", "mixed-op": aniraSegments.intro = seg
                case "ed", "mixed-ed": aniraSegments.credits = seg
                case "recap": aniraSegments.recap = seg
                default: break
                }
            }
            aniraSegments = validated(aniraSegments, duration: duration)
        }

        // 2. Fall back to introdb / theIntroDB
        let imdbID = await IDMappingService.shared.imdbId(forAnilistId: aniListID)
        let tmdb = await IDMappingService.shared.tmdbId(forAnilistId: aniListID)
        let isMovie = tmdb?.isMovie ?? false

        async let introDBResult = fetchIntroDB(imdbID: imdbID, season: tvdbSeason, episode: tvdbEpisode, isMovie: isMovie)
        async let theIntroDBResult = fetchTheIntroDB(tmdbID: tmdb?.id, season: tvdbSeason, episode: tvdbEpisode, isMovie: isMovie)

        var (introDB, theIntroDB) = await (introDBResult, theIntroDBResult)

        // If tvdbEpisode returned nothing and differs from the raw episode number, retry with the raw number
        if introDB?.hasSegments != true && tvdbEpisode != episodeNumber {
            introDB = await fetchIntroDB(imdbID: imdbID, season: tvdbSeason, episode: episodeNumber, isMovie: isMovie)
        }
        if theIntroDB == nil && tvdbEpisode != episodeNumber {
            theIntroDB = await fetchTheIntroDB(tmdbID: tmdb?.id, season: tvdbSeason, episode: episodeNumber, isMovie: isMovie)
        }
        var segments = validated(merge(introdb: introDB, theintrodb: theIntroDB), duration: duration)
        // AniSkip markers that match this video's runtime take precedence.
        // Otherwise show independently provided chapters as manual buttons.
        segments.intro = verifiedAniSkip?.intro ?? segments.intro ?? aniraSegments.intro
        segments.recap = verifiedAniSkip?.recap ?? segments.recap ?? aniraSegments.recap
        segments.credits = verifiedAniSkip?.credits ?? segments.credits ?? aniraSegments.credits
        segments.autoSkipIntro = verifiedAniSkip?.autoSkipIntro ?? false
        segments.autoSkipRecap = verifiedAniSkip?.autoSkipRecap ?? false
        segments.autoNextCredits = verifiedAniSkip?.autoNextCredits ?? false

        // A source without runtime metadata cannot authorize automatic jumps
        // alone. However, two independent providers marking essentially the
        // same scene within the actual runtime is a strong second signal.
        // This is intentionally strict to avoid skipping dialogue.
        let anira = aniraSegments
        let database = validated(merge(introdb: introDB, theintrodb: theIntroDB), duration: duration)
        let introAgrees = Self.agrees(anira.intro, database.intro) && Self.agrees(segments.intro, database.intro)
        let endingAgrees = Self.agrees(anira.credits, database.credits) && Self.agrees(segments.credits, database.credits)
        let recapAgrees = Self.agrees(anira.recap, database.recap) && Self.agrees(segments.recap, database.recap)
        if duration >= 60 {
            segments.autoSkipIntro = segments.autoSkipIntro || introAgrees
            segments.autoSkipRecap = segments.autoSkipRecap || recapAgrees
            segments.autoNextCredits = segments.autoNextCredits || endingAgrees
        }
        segments.isDurationVerified = segments.autoSkipIntro ||
            segments.autoSkipRecap || segments.autoNextCredits
        cache[key] = segments
        return segments
    }

    func clearCache() {
        cache.removeAll()
        fastCache.removeAll()
    }

    // MARK: - Exact-cut timestamps

    private func fetchAniSkip(malID: Int, episode: Int, duration: Double,
                              onOpening: ((SkipSegments) -> Void)? = nil) async -> SkipSegments? {
        guard malID > 0, episode > 0, duration >= 60, duration <= 14_400 else { return nil }
        return await Self.resolveAniSkipSegments(playbackDuration: duration, onOpening: onOpening) { requestedDuration in
            await self.fetchAniSkipData(malID: malID, episode: episode, requestedDuration: requestedDuration)
        }
    }

    private func fetchAniSkipData(malID: Int, episode: Int, requestedDuration: Double) async -> Data? {
        var url = URLComponents(string: "https://api.aniskip.com/v2/skip-times/\(malID)/\(episode)")
        url?.queryItems = [
            URLQueryItem(name: "episodeLength", value: String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), requestedDuration))
        ] + ["op", "ed", "recap", "mixed-op", "mixed-ed"].map {
            URLQueryItem(name: "types", value: $0)
        }
        guard let endpoint = url?.url else { return nil }
        var request = URLRequest(url: endpoint)
        request.timeoutInterval = requestedDuration == 0 ? 3 : 6
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        return data
    }

    static func resolveAniSkipSegments(
        playbackDuration: Double, onOpening: ((SkipSegments) -> Void)? = nil, fetch: (Double) async -> Data?
    ) async -> SkipSegments? {
        let exact = await fetch(playbackDuration)
        var result = aniSkipSegments(from: exact, duration: playbackDuration, manualOnly: false)
        if !Task.isCancelled, result.intro == nil || result.credits == nil {
            // An opening or recap can already be in progress. Don't keep the
            // user waiting for a second request looking for the ending.
            if result.intro != nil || result.recap != nil {
                result.isDurationVerified = result.autoSkipIntro || result.autoSkipRecap || result.autoNextCredits
                onOpening?(result)
            }
            // AniSkip filters by runtime before returning candidates. Query all
            // cuts to recover close matches for languages with a different edit.
            let alternate = await fetch(0)
            let manual = aniSkipSegments(from: alternate, duration: playbackDuration, manualOnly: true)
            result.intro = result.intro ?? manual.intro
            result.recap = result.recap ?? manual.recap
            result.credits = result.credits ?? manual.credits
        }
        guard result.intro != nil || result.credits != nil || result.recap != nil else { return nil }
        result.isDurationVerified = result.autoSkipIntro || result.autoSkipRecap || result.autoNextCredits
        return result
    }

    private static func aniSkipSegments(from data: Data?, duration: Double, manualOnly: Bool) -> SkipSegments {
        var result = SkipSegments()
        guard let data, let payload = try? JSONDecoder().decode(AniSkipResponse.self, from: data), payload.found else {
            return result
        }
        let candidates = manualOnly ? payload.results.sorted {
            abs(($0.episodeLength ?? .infinity) - duration) < abs(($1.episodeLength ?? .infinity) - duration)
        } : payload.results
        for entry in candidates {
            guard PlayerChapterTiming.canOfferManualChapter(entry.episodeLength, playbackDuration: duration),
                  let segment = validSegment(
                    .init(startMs: entry.interval.startTime * 1000,
                          endMs: entry.interval.endTime * 1000),
                    duration: duration
                  ) else { continue }
            if manualOnly, entry.episodeLength == nil || segment.endMs > duration * 1000 { continue }
            let verified = !manualOnly && PlayerChapterTiming.matchesRuntime(entry.episodeLength, playbackDuration: duration)
            switch entry.skipType {
            case "op", "mixed-op":
                if result.intro == nil || verified && !result.autoSkipIntro {
                    result.intro = segment; result.autoSkipIntro = verified
                }
            case "ed", "mixed-ed":
                // A match near the middle of a different cut is not useful as credits.
                if manualOnly, duration - entry.interval.startTime > max(180, duration * 0.1) { continue }
                if result.credits == nil || verified && !result.autoNextCredits {
                    result.credits = segment; result.autoNextCredits = verified
                }
            case "recap":
                if result.recap == nil || verified && !result.autoSkipRecap {
                    result.recap = segment; result.autoSkipRecap = verified
                }
            default: break
            }
        }
        return result
    }

    private static func agrees(
        _ lhs: SkipSegments.Segment?, _ rhs: SkipSegments.Segment?
    ) -> Bool {
        guard let lhs, let rhs, let lStart = lhs.startMs, let rStart = rhs.startMs,
              lStart.isFinite, rStart.isFinite, lhs.endMs.isFinite, rhs.endMs.isFinite else { return false }
        return abs(lStart - rStart) <= 3_000 && abs(lhs.endMs - rhs.endMs) <= 3_000
    }

    private static func validSegment(_ segment: SkipSegments.Segment?, duration: Double) -> SkipSegments.Segment? {
        guard let segment, segment.endMs.isFinite else { return nil }
        let start = segment.startMs ?? 0
        guard start.isFinite, start >= 0, segment.endMs > start + 3_000 else { return nil }
        if duration > 0 && segment.endMs > duration * 1_000 + 1_500 { return nil }
        return segment
    }

    private func validated(_ segments: SkipSegments, duration: Double) -> SkipSegments {
        var result = segments
        result.intro = Self.validSegment(segments.intro, duration: duration)
        result.recap = Self.validSegment(segments.recap, duration: duration)
        result.credits = Self.validSegment(segments.credits, duration: duration)
        result.preview = Self.validSegment(segments.preview, duration: duration)
        // Lack of verified source-duration matching means show the manual
        // Skip button but NEVER seek automatically.
        result.isDurationVerified = false
        return result
    }

    // MARK: - Private fetches

    private func fetchIntroDB(imdbID: String?, season: Int, episode: Int, isMovie: Bool) async -> IntroDBResponse? {
        guard let imdbID else { return nil }
        var urlString = "https://api.introdb.app/segments?imdb_id=\(imdbID)"
        if !isMovie { urlString += "&season=\(season)&episode=\(episode)" }
        guard let url = URL(string: urlString),
              let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
        return try? JSONDecoder().decode(IntroDBResponse.self, from: data)
    }

    private func fetchTheIntroDB(tmdbID: Int?, season: Int, episode: Int, isMovie: Bool) async -> TheIntroDBResponse? {
        guard let tmdbID else { return nil }
        var urlString = "https://api.theintrodb.org/v2/media?tmdb_id=\(tmdbID)"
        if !isMovie { urlString += "&season=\(season)&episode=\(episode)" }
        guard let url = URL(string: urlString),
              let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
        return try? JSONDecoder().decode(TheIntroDBResponse.self, from: data)
    }

    // MARK: - Merge

    private func merge(introdb: IntroDBResponse?, theintrodb: TheIntroDBResponse?) -> SkipSegments {
        var result = SkipSegments()

        if let seg = introdb?.intro {
            result.intro = SkipSegments.Segment(startMs: seg.start_ms, endMs: seg.end_ms)
        } else if let seg = theintrodb?.intro?.first, let endMs = seg.end_ms {
            result.intro = SkipSegments.Segment(startMs: seg.start_ms, endMs: endMs)
        }

        if let seg = introdb?.recap {
            result.recap = SkipSegments.Segment(startMs: seg.start_ms, endMs: seg.end_ms)
        } else if let seg = theintrodb?.recap?.first, let endMs = seg.end_ms {
            result.recap = SkipSegments.Segment(startMs: seg.start_ms, endMs: endMs)
        }

        if let seg = introdb?.outro {
            result.credits = SkipSegments.Segment(startMs: seg.start_ms, endMs: seg.end_ms)
        } else if let seg = theintrodb?.credits?.first, let endMs = seg.end_ms {
            result.credits = SkipSegments.Segment(startMs: seg.start_ms, endMs: endMs)
        }

        if let seg = theintrodb?.preview?.first, let endMs = seg.end_ms {
            result.preview = SkipSegments.Segment(startMs: seg.start_ms, endMs: endMs)
        }

        return result
    }
}

// MARK: - Response decodables (private to this file)

private struct IntroDBResponse: Decodable {
    struct Segment: Decodable {
        let start_ms: Double?
        let end_ms: Double
    }
    let intro: Segment?
    let recap: Segment?
    let outro: Segment?
    var hasSegments: Bool { intro != nil || recap != nil || outro != nil }
}

private struct TheIntroDBResponse: Decodable {
    struct Segment: Decodable {
        let start_ms: Double?
        let end_ms: Double?
    }
    let intro: [Segment]?
    let recap: [Segment]?
    let credits: [Segment]?
    let preview: [Segment]?
}

private struct AniSkipResponse: Decodable {
    struct Interval: Decodable {
        let startTime: Double
        let endTime: Double
    }
    struct Item: Decodable {
        let interval: Interval
        let skipType: String
        let episodeLength: Double?
    }
    let found: Bool
    let results: [Item]
}


/// Resolve only source-backed anime. A live-action series must never acquire
/// unrelated anime skip markers from a similarly named AniList search result.
@MainActor
final class SourceAnimeSkipIdentity {
    static let shared = SourceAnimeSkipIdentity()
    struct Identity { let aniListID: Int; let malID: Int? }
    private var cache: [String: Identity] = [:]

    static func canResolve(_ context: PlayerContext) -> Bool {
        [context.detailHref, context.workingDetailHref, context.episodeHref]
            .compactMap { $0 }.contains { SourceCatalogRouting.kind(for: $0) == .anime }
    }

    static func normalized(_ title: String) -> String {
        title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init).joined()
    }

    static func exactMatch(_ candidates: [AniListMedia], title: String) -> AniListMedia? {
        let expected = normalized(title)
        guard !expected.isEmpty else { return nil }
        let matches = candidates.filter { media in
            ([media.title.english, media.title.romaji, media.title.native].compactMap { $0 } + (media.synonyms ?? []))
                .contains { normalized($0) == expected }
        }
        // Exclude similarly titled films, specials and later seasons when a TV
        // franchise's original entry is available. No fuzzy first-result fallback.
        let tv = matches.filter { $0.format == "TV" }
        let eligible = tv.isEmpty ? matches : tv
        return eligible.sorted {
            if $0.seasonYear != $1.seasonYear { return ($0.seasonYear ?? Int.max) < ($1.seasonYear ?? Int.max) }
            return $0.id < $1.id
        }.first
    }

    /// A targeted source-season response starts numbering at one. Recover the
    /// franchise-global index from the full catalogue before season ID mapping.
    func globalEpisode(_ context: PlayerContext) async -> Int? {
        let season = context.episodeHref.flatMap { ModuleSeasonRouting.seasonNumber(for: $0) } ?? 1
        if season == 1 { return context.sourceEpisodeNumber }
        guard let href = context.episodeHref,
              let detail = context.workingDetailHref ?? context.detailHref,
              let module = ModuleManager.shared.modules.first(where: { $0.id == context.moduleId }) ?? BundledUnifiedSource.module else { return nil }
        return try? await PlaybackDeadline.run(seconds: 12) {
            let runner = ModuleJSRunner(); runner.allowsVerificationPrompt = false
            try await runner.load(module: module)
            let episodes = try await runner.fetchEpisodes(url: detail)
            return episodes.first { PlaybackHistoryIdentity.canonical($0.href) == PlaybackHistoryIdentity.canonical(href) }.map { Int($0.number) }
        }
    }

    func resolve(_ context: PlayerContext) async -> Identity? {
        guard Self.canResolve(context) else { return nil }
        let key = Self.normalized(context.mediaTitle)
        if let cached = cache[key] { return cached }
        if let savedID = AniListMappingManager.shared.getMapping(title: context.mediaTitle) {
            let identity = Identity(aniListID: savedID, malID: IDMappingService.shared.cachedMalId(forAnilistId: savedID))
            cache[key] = identity
            return identity
        }
        var queries = [context.mediaTitle]
        var index = 0
        while index < min(queries.count, 4), !Task.isCancelled {
            let query = queries[index]
            if let candidates = try? await AniListService.shared.search(keyword: query),
               let match = Self.exactMatch(candidates, title: query) {
                let identity = Identity(aniListID: match.id, malID: match.idMal)
                cache[key] = identity
                return identity
            }
            if index == 0, let detail = context.workingDetailHref ?? context.detailHref,
               let module = ModuleManager.shared.modules.first(where: { $0.id == context.moduleId }) ?? BundledUnifiedSource.module {
                // Source titles can be German while AniList uses Japanese/English.
                // Consult the source's own alternative titles before giving up.
                let metadata = try? await PlaybackDeadline.run(seconds: 6) {
                    let runner = ModuleJSRunner(); runner.allowsVerificationPrompt = false
                    try await runner.load(module: module)
                    return try await runner.sourceMetadata(url: detail)
                }
                if let aliases = metadata?.aliases {
                    let variants = [aliases] + aliases.components(separatedBy: CharacterSet(charactersIn: ",;|\n"))
                    for alias in variants.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
                        where !alias.isEmpty && !queries.contains(where: { Self.normalized($0) == Self.normalized(alias) }) {
                        queries.append(alias)
                    }
                }
            }
            index += 1
        }
        return nil
    }
}

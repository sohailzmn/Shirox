import XCTest
@testable import Shirox

final class AnimeModulePreferenceTests: XCTestCase {
    // `ModuleDefinition` is Codable with a custom `init(from:)` (ModuleDefinition.swift:41).
    // Required decode keys: sourceName, version, scriptUrl, type. `id` is computed as
    // `scriptUrl`, so set scriptUrl to the id. `isManga` is `type == "mangas" || "manga"`.
    private func mod(_ id: String, manga: Bool) -> ModuleDefinition {
        let type = manga ? "mangas" : "anime"
        let json = #"{"sourceName":"\#(id)","version":"1","scriptUrl":"\#(id)","type":"\#(type)"}"#
        return try! JSONDecoder().decode(ModuleDefinition.self, from: Data(json.utf8))
    }

    func testKeepsActiveWhenActiveIsAnime() {
        let active = mod("a", manga: false)
        let picked = AnimeModulePreference.pick(active: active, modules: [active, mod("m", manga: true)])
        XCTAssertEqual(picked?.id, "a")
    }

    func testSwitchesToFirstAnimeWhenActiveIsManga() {
        let active = mod("m", manga: true)
        let anime = mod("a", manga: false)
        let picked = AnimeModulePreference.pick(active: active, modules: [active, anime])
        XCTAssertEqual(picked?.id, "a")
    }

    func testNilWhenNoAnimeModule() {
        let active = mod("m", manga: true)
        XCTAssertNil(AnimeModulePreference.pick(active: active, modules: [active]))
    }
    func testUnifiedGermanMatchesRequestedSeasonOnly() {
        let combined = mod("Shirox Unified GER (AniWorld + S.to)", manga: false)
        let episodes = [
            EpisodeLink(number: 1, href: "https://aniworld.to/anime/stream/apothecary/staffel-1/episode-1"),
            EpisodeLink(number: 25, href: "https://aniworld.to/anime/stream/apothecary/staffel-2/episode-1"),
            EpisodeLink(number: 49, href: "https://aniworld.to/anime/stream/apothecary/staffel-3/episode-1")
        ]
        let result = ModuleSeasonFallback.aniWorldEpisode(
            from: episodes, title: "The Apothecary Diaries Season 3",
            module: combined, number: 1
        )
        XCTAssertTrue(result.handled)
        XCTAssertTrue(result.episode?.href.contains("/staffel-3/episode-1") == true)
    }

    func testDexterSearchAddsGermanTitle() {
        let queries = ModuleSeasonFallback.queries(for: "Dexter: Resurrection")
        XCTAssertTrue(queries.contains("Dexter: Wiedererwachen"))
        XCTAssertEqual(queries.first, "Dexter: Resurrection")
    }

    func testSourceFailureReasonRemainsSpecific() {
        XCTAssertTrue(FastSourceDecision.error(foundSeries: false, foundEpisodes: false, foundStream: false)
            .contains("Serie"))
        XCTAssertTrue(FastSourceDecision.error(foundSeries: true, foundEpisodes: false, foundStream: false)
            .contains("Folge"))
        XCTAssertTrue(FastSourceDecision.error(foundSeries: true, foundEpisodes: true, foundStream: false)
            .contains("Videolink"))
        XCTAssertTrue(FastSourceDecision.error(foundSeries: false, foundEpisodes: false,
                                               foundStream: false, timedOut: true).contains("langsam"))
    }

    func testSeasonSuffixIsStructuredMetadataNotSearchName() {
        let intent = ModuleSeasonFallback.mediaIntent(for: "Dexter: Resurrection Season 2")
        XCTAssertEqual(intent.seriesTitle, "Dexter: Resurrection")
        XCTAssertEqual(intent.seasonNumber, 2)

        let queries = ModuleSeasonFallback.queries(for: "Dexter: Resurrection Season 2")
        XCTAssertEqual(queries.first, "Dexter: Resurrection")
        XCTAssertEqual(queries.dropFirst().first, "Dexter: Wiedererwachen")
    }

    func testGermanSeasonSyntaxAlsoParses() {
        let intent = ModuleSeasonFallback.mediaIntent(for: "Dexter: Wiedererwachen Staffel 2")
        XCTAssertEqual(intent.seriesTitle, "Dexter: Wiedererwachen")
        XCTAssertEqual(intent.seasonNumber, 2)
    }

    func testExplicitSeasonNeverFallsBackToSeasonOne() {
        let module = mod("Shirox Unified GER (AniWorld + S.to)", manga: false)
        let episodes = [
            EpisodeLink(number: 1, href: "https://serienstream.to/serie/dexter-wiedererwachen/staffel-1/episode-1"),
            EpisodeLink(number: 2, href: "https://serienstream.to/serie/dexter-wiedererwachen/staffel-1/episode-2")
        ]
        let result = ModuleSeasonFallback.aniWorldEpisode(from: episodes,
            title: "Dexter: Resurrection Season 2", module: module, number: 1)
        XCTAssertTrue(result.handled)
        XCTAssertNil(result.episode)
    }

    func testSeasonTwoRequiresVerifiableSeasonPath() {
        let module = mod("Shirox Unified GER (AniWorld + S.to)", manga: false)
        let episodes = [
            EpisodeLink(number: 1, href: "https://example.org/episode-1"),
            EpisodeLink(number: 2, href: "https://example.org/episode-2")
        ]
        let result = ModuleSeasonFallback.aniWorldEpisode(from: episodes,
            title: "Dexter: Resurrection Season 2", module: module, number: 1)
        XCTAssertTrue(result.handled)
        XCTAssertNil(result.episode)
    }

    func testSTOSeriesExplicitSeasonDoesNotChooseWrongEpisode() {
        let module = mod("s.to German Dub", manga: false)
        let episodes = [
            EpisodeLink(number: 1, href: "https://serienstream.to/serie/dexter-wiedererwachen/staffel-1/episode-1"),
            EpisodeLink(number: 4, href: "https://serienstream.to/serie/dexter-wiedererwachen/staffel-2/episode-4")
        ]
        let matched = ModuleSeasonFallback.aniWorldEpisode(from: episodes, title: "Dexter: Wiedererwachen Season 2", module: module, number: 4)
        XCTAssertTrue(matched.handled)
        XCTAssertTrue(matched.episode?.href.hasSuffix("/staffel-2/episode-4") == true)
    }

    func testJevCannotInventOrReplaceSeasonIntent() {
        let intent = ModuleSeasonFallback.mediaIntent(for: "Dexter: Resurrection Season 2")
        XCTAssertEqual(intent.seriesTitle, "Dexter: Resurrection")
        XCTAssertEqual(intent.seasonNumber, 2)
        XCTAssertEqual(JevDecisionEngine.modelID, "free/jev-1.13")
    }

    func testDirectCandidateForLocalizedSeasonTwoEpisode() {
        let module = mod("Shirox Unified GER (AniWorld + S.to)", manga: false)
        let candidates = ModuleSeasonFallback.directEpisodeCandidates(
            for: "Dexter: Resurrection Season 2", alternatives: [],
            episodeNumber: 4, module: module)
        XCTAssertEqual(
            candidates.first?.episodeHref,
            "https://serienstream.to/serie/dexter-wiedererwachen/staffel-2/episode-4")
        XCTAssertTrue(candidates.allSatisfy {
            $0.episodeHref.contains("/staffel-2/episode-4")
        })
    }

    func testDirectCandidatesNeverGuessAnUnspecifiedSeason() {
        let module = mod("Shirox Unified GER (AniWorld + S.to)", manga: false)
        XCTAssertTrue(ModuleSeasonFallback.directEpisodeCandidates(
            for: "Dexter: Resurrection", alternatives: [],
            episodeNumber: 4, module: module).isEmpty)
    }

    func testDirectCandidatesNeverUseUnknownHostersOrUnsafeTitlePaths() {
        let unknown = mod("Some external module", manga: false)
        XCTAssertTrue(ModuleSeasonFallback.directEpisodeCandidates(
            for: "Dexter: Resurrection Season 2", alternatives: [],
            episodeNumber: 4, module: unknown).isEmpty)
        let unified = mod("Shirox Unified GER (AniWorld + S.to)", manga: false)
        let candidates = ModuleSeasonFallback.directEpisodeCandidates(
            for: "The Apothecary Diaries Season 3", alternatives: [],
            episodeNumber: 1, module: unified)
        XCTAssertTrue(candidates.first?.episodeHref.hasPrefix(
            "https://aniworld.to/anime/stream/the-apothecary-diaries/staffel-3/episode-1") == true)
    }

    func testGlobalEpisodeNumbersStillGroupIntoRealSeasons() {
        let episodes = [
            EpisodeLink(number: 1, href: "https://serienstream.to/serie/dexter-wiedererwachen/staffel-1/episode-1"),
            EpisodeLink(number: 10, href: "https://serienstream.to/serie/dexter-wiedererwachen/staffel-1/episode-10"),
            EpisodeLink(number: 11, href: "https://serienstream.to/serie/dexter-wiedererwachen/staffel-2/episode-1"),
            EpisodeLink(number: 13, href: "https://serienstream.to/serie/dexter-wiedererwachen/staffel-2/episode-3")
        ]
        let groups = ModuleSeasonRouting.groups(episodes)
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups.map { $0.count }, [2, 2])
        XCTAssertEqual(ModuleSeasonRouting.seasonNumber(for: groups[1][0].href), 2)
        XCTAssertEqual(ModuleSeasonRouting.episodeNumber(for: groups[1][1].href), 3)
        XCTAssertEqual(ModuleSeasonRouting.exactEpisode(episodes, season: 2, episode: 3)?.number, 13)
        XCTAssertNil(ModuleSeasonRouting.exactEpisode(episodes, season: 2, episode: 4))
    }

    func testRequestedSecondSeasonCannotBeReplacedByFirstSeason() {
        let episodes = (1...16).map { n in
            EpisodeLink(number: Double(n),
                href: "https://serienstream.to/serie/dexter-wiedererwachen/staffel-1/episode-\(n)")
        }
        XCTAssertNil(ModuleSeasonRouting.exactEpisode(episodes, season: 2, episode: 3))
        XCTAssertEqual(ModuleSeasonRouting.groups(episodes).count, 1)
    }

    func testNoSeasonGroupingForUnqualifiedEpisodeLinks() {
        let episodes = [
            EpisodeLink(number: 1, href: "https://example.com/episode-1"),
            EpisodeLink(number: 2, href: "https://example.com/episode-2")
        ]
        XCTAssertEqual(ModuleSeasonRouting.groups(episodes).count, 1)
        XCTAssertNil(ModuleSeasonRouting.exactEpisode(episodes, season: 2, episode: 1))
    }

    func testGlobalSeasonSelectionKeepsEpisodeURLsUnique() {
        let original = EpisodeLink(number: 13, href: "https://serienstream.to/serie/dexter-wiedererwachen/staffel-2/episode-3")
        XCTAssertEqual(ModuleSeasonRouting.episodeNumber(for: original.href), 3)
        XCTAssertEqual(original.number, 13)
    }

    func testTVmazeRequestedEpisodeIsNotAttachedToWrongDexterResult() {
        XCTAssertTrue(CatalogModuleTitleMatch.matches(
            candidateTitle: "Dexter: Wiedererwachen",
            requestedTitle: "Dexter: Resurrection"))
        XCTAssertTrue(CatalogModuleTitleMatch.matches(
            candidateTitle: "Dexter: Resurrection (2025)",
            requestedTitle: "Dexter: Resurrection"))
        XCTAssertFalse(CatalogModuleTitleMatch.matches(
            candidateTitle: "Dexter", requestedTitle: "Dexter: Resurrection"))
        XCTAssertFalse(CatalogModuleTitleMatch.matches(
            candidateTitle: "Dexter: New Blood", requestedTitle: "Dexter: Resurrection"))
        XCTAssertFalse(CatalogModuleTitleMatch.matches(
            candidateTitle: "Dexter: Wiedererwachen", requestedTitle: nil))
    }

    func testFilmSearchKeepsOnlyDistinctSourceBackedMoviesInSearchOrder() {
        let film = CatalogTitle(id: "film-1", remoteID: 0, kind: .movie, name: "Der Film",
                                sourceHref: "https://example.org/1", moduleID: "films")
        let remake = CatalogTitle(id: "film-2", remoteID: 0, kind: .movie, name: "Der Film",
                                  sourceHref: "https://example.org/2", moduleID: "films")
        let alias = CatalogTitle(id: "alias", remoteID: 0, kind: .movie, name: "Alias",
                                 sourceHref: film.sourceHref, moduleID: film.moduleID)
        let metadata = CatalogTitle(id: "tmdb-1", remoteID: 1, kind: .movie, name: "Der Film")
        let series = CatalogTitle(id: "series", remoteID: 0, kind: .series, name: "Serie",
                                  sourceHref: "https://example.org/series", moduleID: "series")
        let results = SearchViewModel.sourcedFilms([metadata, film, alias, film, series, remake])
        XCTAssertEqual(results, [film, remake])
    }

    func testBlockedModuleSearchExplainsSourceRestrictionWithoutClaimingPlayback() {
        let message = ModuleSearchFailure.websiteRestricted.errorDescription ?? ""
        XCTAssertTrue(message.contains("blockiert"))
        XCTAssertTrue(message.contains("andere"))
        XCTAssertFalse(message.contains("Umgehung"))
    }

}

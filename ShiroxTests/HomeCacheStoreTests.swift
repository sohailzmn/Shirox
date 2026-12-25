import XCTest
@testable import Shirox

/// Tests for `HomeCacheStore`, the disk cache behind Home's cache-then-refresh load.
///
/// Home had no cache at all: every cold start was a blank spinner until the network answered,
/// and a provider switch left the previous provider's rows up — indefinitely, if the new
/// provider's request then failed. Mirrors `LibraryCacheStoreTests`, which covers the same
/// pattern for the Library.
@MainActor
final class HomeCacheStoreTests: XCTestCase {

    private func tempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeMedia(
        id: Int, title: String, provider: ProviderType, genres: [String]? = nil
    ) -> Media {
        Media(
            id: id, idMal: nil, provider: provider,
            title: MediaTitle(romaji: title, english: title, native: nil),
            coverImage: MediaCoverImage(large: nil, extraLarge: nil),
            bannerImage: nil, description: nil, episodes: 12,
            status: nil, averageScore: nil, genres: genres,
            season: nil, seasonYear: nil, nextAiringEpisode: nil,
            relations: nil, type: nil, format: nil)
    }

    private func makeFeed(provider: ProviderType, prefix: String) -> HomeFeed {
        HomeFeed(
            trending: [makeMedia(id: 1, title: "\(prefix) trending", provider: provider)],
            seasonal: [makeMedia(id: 2, title: "\(prefix) seasonal", provider: provider)],
            lastSeason: [makeMedia(id: 3, title: "\(prefix) last season", provider: provider)],
            popular: [makeMedia(id: 4, title: "\(prefix) popular", provider: provider)],
            topRated: [makeMedia(id: 5, title: "\(prefix) top rated", provider: provider)])
    }

    /// The point of the cache: a later launch reads back what the last successful load wrote.
    func testSaveThenLoadRoundTrips() {
        let dir = tempDir()
        let store = HomeCacheStore(directory: dir)
        store.save(feed: makeFeed(provider: .anilist, prefix: "AniList"), provider: .anilist)

        let reopened = HomeCacheStore(directory: dir)
        let snap = reopened.snapshot(provider: .anilist)
        XCTAssertEqual(snap?.feed.trending.map(\.id), [1])
        XCTAssertEqual(snap?.feed.seasonal.map(\.id), [2])
        XCTAssertEqual(snap?.feed.lastSeason.map(\.id), [3])
        XCTAssertEqual(snap?.feed.popular.map(\.id), [4])
        XCTAssertEqual(snap?.feed.topRated.map(\.id), [5])
        XCTAssertNotNil(snap?.syncedAt)
    }

    /// Each provider gets its own snapshot — switching to AniList must never show MyAnimeList's
    /// cached rows, which is exactly the confusion the cache is meant to remove.
    func testSnapshotsAreIsolatedByProvider() {
        let dir = tempDir()
        let store = HomeCacheStore(directory: dir)
        store.save(feed: makeFeed(provider: .anilist, prefix: "AniList"), provider: .anilist)
        store.save(feed: makeFeed(provider: .mal, prefix: "MAL"), provider: .mal)

        let reopened = HomeCacheStore(directory: dir)
        XCTAssertEqual(reopened.snapshot(provider: .anilist)?.feed.trending.first?.provider, .anilist)
        XCTAssertEqual(reopened.snapshot(provider: .mal)?.feed.trending.first?.provider, .mal)
    }

    func testMissingSnapshotIsNil() {
        let store = HomeCacheStore(directory: tempDir())
        XCTAssertNil(store.snapshot(provider: .anilist))
    }

    /// A later successful load replaces the previous one rather than accumulating.
    func testSaveOverwritesPreviousSnapshot() {
        let dir = tempDir()
        let store = HomeCacheStore(directory: dir)
        store.save(feed: makeFeed(provider: .anilist, prefix: "first"), provider: .anilist)
        let second = HomeFeed(
            trending: [makeMedia(id: 99, title: "second", provider: .anilist)],
            seasonal: [], lastSeason: [], popular: [], topRated: [])
        store.save(feed: second, provider: .anilist)

        let reopened = HomeCacheStore(directory: dir)
        XCTAssertEqual(reopened.snapshot(provider: .anilist)?.feed.trending.map(\.id), [99])
        XCTAssertEqual(reopened.snapshot(provider: .anilist)?.feed.seasonal.count, 0)
    }

    func testClearAllRemovesEverything() {
        let dir = tempDir()
        let store = HomeCacheStore(directory: dir)
        store.save(feed: makeFeed(provider: .anilist, prefix: "AniList"), provider: .anilist)
        store.clearAll()

        XCTAssertNil(store.snapshot(provider: .anilist))
        XCTAssertNil(HomeCacheStore(directory: dir).snapshot(provider: .anilist))
    }

    // MARK: - Home personalization, using only already fetched anime
    private func watchedItem(title: String, aniListID: Int?) -> ContinueWatchingItem {
        ContinueWatchingItem(
            id: UUID(), mediaTitle: title, episodeNumber: 2,
            episodeTitle: nil, imageUrl: "", streamUrl: "https://example.test/master.m3u8",
            headers: nil, subtitle: nil, streamTitle: nil,
            aniListID: aniListID, malID: nil, moduleId: nil, detailHref: nil,
            episodeHref: nil, watchedSeconds: 420, totalSeconds: 1_400,
            totalEpisodes: 12, availableEpisodes: 12, isAiring: false,
            lastWatchedAt: .now, thumbnailUrl: nil
        )
    }

    func testPersonalRecommendationsRankSharedGenresAndExcludeWatchedAnime() {
        let vm = HomeViewModel(seedCachedFeed: false)
        vm.trending = [makeMedia(id: 10, title: "Blue Lock", provider: .anilist,
                                 genres: ["Sports", "Drama"])]
        vm.seasonal = [makeMedia(id: 11, title: "Haikyuu", provider: .anilist,
                                 genres: ["Sports", "Comedy"]),
                       makeMedia(id: 12, title: "Romance Show", provider: .anilist,
                                 genres: ["Romance"])]
        vm.popular = [makeMedia(id: 13, title: "Another Sports Anime", provider: .anilist,
                                genres: ["Sports", "Drama"])]
        let items = vm.recommendations(for: [watchedItem(title: "Blue Lock", aniListID: 10)])
        XCTAssertEqual(items.map(\.id), [13, 11],
                       "Overlap should rank recommendations and never repeat watched shows")
    }

    func testRecommendationsAreDeduplicatedAcrossFeedRows() {
        let vm = HomeViewModel(seedCachedFeed: false)
        vm.trending = [makeMedia(id: 10, title: "Blue Lock", provider: .anilist,
                                 genres: ["Sports"])]
        let repeated = makeMedia(id: 11, title: "Haikyuu", provider: .anilist, genres: ["Sports"])
        vm.seasonal = [repeated]
        vm.popular = [repeated]
        XCTAssertEqual(vm.recommendations(for: [
            watchedItem(title: "Blue Lock", aniListID: 10)
        ]).map(\.id), [11])
    }

    func testRecommendationsStayEmptyWithoutViewingHistory() {
        let vm = HomeViewModel(seedCachedFeed: false)
        vm.trending = [makeMedia(id: 10, title: "Blue Lock", provider: .anilist,
                                 genres: ["Sports"])]
        XCTAssertTrue(vm.recommendations(for: []).isEmpty)
    }
    // Playback Performance must never confuse AVPlayer.readyToPlay with a visible frame.
    func testPlaybackTimingKeepsFiveSeparateMilestones() {
        let diagnostics = PlaybackPerformance.shared
        diagnostics.clear()
        diagnostics.begin(title: "Test Episode", episode: 6)
        diagnostics.sourceSearch(provider: "Test Module")
        diagnostics.moduleResolved()
        diagnostics.episodeResolved()
        diagnostics.streamResolved()
        diagnostics.playerReady()

        guard let pending = diagnostics.samples.first else {
            XCTFail("Missing performance sample")
            return
        }
        XCTAssertNotNil(pending.moduleReadyMs)
        XCTAssertNotNil(pending.episodeReadyMs)
        XCTAssertNotNil(pending.streamReadyMs)
        XCTAssertNotNil(pending.playerReadyMs)
        XCTAssertNil(pending.firstFrameMs)
        XCTAssertEqual(pending.outcome, "Buffering", "readyToPlay must not count as video rendered")

        diagnostics.firstFrameReady()
        guard let rendered = diagnostics.samples.first else {
            XCTFail("Missing completed performance sample")
            return
        }
        XCTAssertNotNil(rendered.firstFrameMs)
        XCTAssertEqual(rendered.outcome, "Playing")

        // A playable five-second placeholder can render a frame but is not
        // the requested full episode; the metric must revoke false success.
        diagnostics.rejectedInvalidEpisode()
        XCTAssertNil(diagnostics.samples.first?.firstFrameMs)
        XCTAssertEqual(diagnostics.samples.first?.outcome, "Invalid episode source")
        diagnostics.clear()
    }

}

final class ContinueWatchingCardTests: XCTestCase {
    private func item(episode: Int = 16, queued: Bool = false) -> ContinueWatchingItem {
        ContinueWatchingItem(
            id: UUID(), mediaTitle: "Testserie", episodeNumber: episode,
            episodeTitle: nil, imageUrl: "", streamUrl: queued ? "" : "https://example.test/video",
            headers: nil, subtitle: nil, streamTitle: nil,
            aniListID: nil, malID: nil, moduleId: nil, detailHref: nil,
            watchedSeconds: queued ? 0 : 600, totalSeconds: queued ? 0 : 1200,
            totalEpisodes: 24, availableEpisodes: 16, isAiring: true,
            lastWatchedAt: .now, thumbnailUrl: nil
        )
    }

    func testCardDescribesPlaybackTargetAndProgressOnlyOnce() {
        var saved = item()
        saved.sourceSeason = 1
        saved.sourceEpisode = 16
        saved.episodeHref = "https://serienstream.to/serie/test/staffel-2/episode-6"
        let info = ContinueWatchingCardInfo(saved)
        XCTAssertEqual(info.episode, "Staffel 2 · Folge 6")
        XCTAssertEqual(info.status, "10:00 von 20:00 · 50 %")
        XCTAssertEqual(info.progress, 0.5)
        XCTAssertEqual(info.remaining, "Noch 10 Min.")
        XCTAssertEqual(info.accessibilityLabel, "Testserie, Staffel 2 · Folge 6, 50 Prozent, Noch 10 Minuten")
    }

    private func filmItem(id: String = "abc") -> ContinueWatchingItem {
        let href = "https://api.ardmediathek.de/page-gateway/pages/ard/item/" + id
        return ContinueWatchingItem(
            id: UUID(), mediaTitle: "Testfilm", episodeNumber: 1,
            episodeTitle: nil, imageUrl: "", streamUrl: "",
            headers: nil, subtitle: nil, streamTitle: nil,
            aniListID: nil, malID: nil, moduleId: GermanFilmCatalog.moduleID,
            detailHref: href, episodeHref: href, watchedSeconds: 2700, totalSeconds: 5400,
            totalEpisodes: 1, availableEpisodes: 1, isAiring: false,
            lastWatchedAt: .now, thumbnailUrl: nil, sourceReferenceOnly: true
        )
    }

    func testFilmCardShowsMovieProgressWithoutAnEpisodeOrNextPrompt() {
        var saved = filmItem()
        let info = ContinueWatchingCardInfo(saved)
        XCTAssertTrue(info.isFilm)
        XCTAssertFalse(info.isCaughtUp)
        XCTAssertEqual(info.episode, "Film")
        XCTAssertEqual(info.progress, 0.5)
        XCTAssertEqual(info.status, "45:00 von 1:30:00 · 50 %")
        XCTAssertEqual(info.accessibilityLabel, "Testfilm, Film, 50 Prozent, Noch 45 Minuten")

        saved.watchedSeconds = 0
        saved.totalSeconds = 0
        let unstarted = ContinueWatchingCardInfo(saved)
        XCTAssertEqual(unstarted.episode, "Film")
        XCTAssertEqual(unstarted.status, "Jetzt abspielen")
        XCTAssertNil(unstarted.progress)
    }

    @MainActor func testNativeFilmKeepsItsResumePositionAndDoesNotQueueEpisodeTwo() async throws {
        let manager = ContinueWatchingManager.shared
        let original = try XCTUnwrap(ProgressBackupSection().export())
        defer {
            manager.restore(items: original.continueWatching, watchedKeys: original.watchedKeys,
                            watchedHrefKeys: original.watchedHrefKeys, episodeProgress: original.episodeProgress ?? [:])
        }
        manager.restore(items: [], watchedKeys: [], watchedHrefKeys: [])
        var film = filmItem()
        film.watchedSeconds = 540
        manager.save(film)
        let saved = try XCTUnwrap(manager.latestItem(aniListID: nil, moduleId: GermanFilmCatalog.moduleID,
                                                     mediaTitle: film.mediaTitle, detailHref: film.detailHref))
        XCTAssertTrue(saved.streamUrl.isEmpty)
        XCTAssertFalse(saved.isPlaceholder)
        XCTAssertEqual(saved.moduleId, GermanFilmCatalog.moduleID)
        XCTAssertEqual(EpisodePlaybackProgress(saved).resumeSeconds, 540)
        let restored = try XCTUnwrap(GermanFilmCatalog.title(for: saved))
        XCTAssertEqual(restored.kind, .movie)
        XCTAssertEqual(restored.sourceHref, film.detailHref)
        XCTAssertEqual(restored.name, film.mediaTitle)
        var remake = filmItem(id: "def")
        manager.save(remake)
        XCTAssertEqual(manager.items.count, 2)
        film.watchedSeconds = film.totalSeconds
        manager.save(film)
        XCTAssertEqual(manager.items.map(\.detailHref), [remake.detailHref])
        remake.watchedSeconds = remake.totalSeconds
        manager.save(remake)
        XCTAssertTrue(manager.items.isEmpty)
    }

    func testSeriesWithOneEpisodeKeepsItsEpisodeLabel() {
        var saved = item(episode: 1)
        saved.totalEpisodes = 1
        saved.availableEpisodes = 1
        let info = ContinueWatchingCardInfo(saved)
        XCTAssertFalse(info.isFilm)
        XCTAssertEqual(info.episode, "Folge 1 von 1")
    }

    func testCardSupportsOfficialEpisodeLinksAndSubMinuteRemainingTime() {
        var saved = item()
        saved.episodeHref = "https://www.southpark.de/folgen/test-staffel-3-ep-7"
        saved.watchedSeconds = 1199.8
        let info = ContinueWatchingCardInfo(saved)
        XCTAssertEqual(info.episode, "Staffel 3 · Folge 7")
        XCTAssertEqual(info.remaining, "Noch 1 Min.")
        XCTAssertTrue(info.accessibilityLabel.hasSuffix("Noch eine Minute"))
    }

    func testStaleAiredCountDoesNotChangeTheEpisodeInProgress() {
        var saved = item(episode: 22)
        saved.totalSeconds = .infinity
        let info = ContinueWatchingCardInfo(saved)
        XCTAssertEqual(info.episode, "Folge 22")
        XCTAssertFalse(info.isCaughtUp)
        XCTAssertNil(info.progress)
        XCTAssertNil(info.remaining)
    }

    func testCaughtUpCardChangesToNextWhenNewEpisodeAirs() {
        var next = item(episode: 17, queued: true)
        let caughtUp = ContinueWatchingCardInfo(next)
        XCTAssertTrue(caughtUp.isCaughtUp)
        XCTAssertEqual(caughtUp.episode, "Bis Folge 16")
        XCTAssertNil(caughtUp.progress)
        XCTAssertNil(caughtUp.remaining)

        next.availableEpisodes = 17
        let ready = ContinueWatchingCardInfo(next)
        XCTAssertFalse(ready.isCaughtUp)
        XCTAssertEqual(ready.episode, "Folge 17 von 17")
        XCTAssertEqual(ready.status, "Als Nächstes")
    }

    func testQueuedSourceDoesNotInventAnEpisodeBeyondTheSeasonFinale() {
        var next = item(episode: 11, queued: true)
        next.sourceReferenceOnly = true
        next.sourceSeason = 1
        next.sourceEpisode = 11
        XCTAssertEqual(ContinueWatchingCardInfo(next).episode, "Nächste Folge")
        next.episodeHref = "https://serienstream.to/serie/test/staffel-2/episode-1"
        XCTAssertEqual(ContinueWatchingCardInfo(next).episode, "Staffel 2 · Folge 1")
    }
}

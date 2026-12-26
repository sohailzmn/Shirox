import XCTest
@testable import Shirox

/// Tests for next-episode navigation over a flat, multi-season episode list.
///
/// The reported bug: a module returns one list for the whole franchise — season 1's
/// episodes 1–12 followed by season 2's episodes 1–4 — so the numbers read
/// 1,2,…,12,1,2,3,4. Playing S2 E1 and pressing "next episode" played S2's *successor by
/// number* — but resolving by number alone always finds season 1's occurrence, so it
/// jumped to S1 E2 instead of S2 E2. The fix anchors on list position, not number.
final class EpisodeNavigatorTests: XCTestCase {

    func testDetailIndexKeepsSeasonLocalRowsDistinctAndFirstDuplicateStable() {
        let show = "https://serienstream.to/serie/example"
        let first = EpisodeLink(number: 1, href: show + "/staffel-1/episode-1")
        let next = EpisodeLink(number: 11, href: show + "/staffel-2/episode-1")
        let alias = EpisodeLink(number: 11, href: show + "/staffel-2/episode-1/")
        let index = DetailEpisodeSequence.index([first, next, alias])
        XCTAssertEqual(index[1]?[1], first)
        XCTAssertEqual(index[2]?[1], next)
        XCTAssertEqual(index[2]?.count, 1)
        XCTAssertNil(index[2]?[11])
    }

    func testDetailNextUsesCompleteDisplayedCatalogueAndCanRefreshInSeasonTwo() throws {
        let show = "https://serienstream.to/serie/example"
        let finale = EpisodeLink(number: 10, href: show + "/staffel-1/episode-10")
        let premiere = EpisodeLink(number: 11, href: show + "/staffel-2/episode-1")
        let second = EpisodeLink(number: 12, href: show + "/staffel-2/episode-2")
        let all = [finale, premiere, second]
        let launch = DetailEpisodeSequence(playing: finale, displayed: all, resolved: [finale])
        let step = try XCTUnwrap(DetailEpisodeSequence.next(after: finale.href, number: 10,
            in: launch.episodes, trackedSeason: false))
        XCTAssertEqual(step.episode, premiere)
        XCTAssertEqual(step.number, 11)
        XCTAssertEqual(EpisodeNavigator.resolve(href: step.episode.href, orNumber: step.number,
            in: launch.episodes), premiere)
        XCTAssertEqual(DetailEpisodeSequence.next(after: premiere.href, number: step.number,
            in: launch.episodes, trackedSeason: false)?.number, 12)
        XCTAssertNil(DetailEpisodeSequence.next(after: second.href, number: 12,
            in: launch.episodes, trackedSeason: false))
    }

    func testDirectSeasonTwoLaunchRestoresGlobalProgressNumberFromDisplayedCatalogue() {
        let direct = EpisodeLink(number: 1, href: "https://aniworld.cc/anime/show/staffel-2/episode-1")
        let linked = EpisodeLink(number: 25, href: "https://aniworld.to/anime/stream/show/staffel-2/episode-1")
        let following = EpisodeLink(number: 26, href: "https://aniworld.to/anime/stream/show/staffel-2/episode-2")
        let launch = DetailEpisodeSequence(playing: direct, displayed: [linked, following], resolved: [])
        XCTAssertEqual(launch.playing, linked)
        XCTAssertEqual(DetailEpisodeSequence.next(after: direct.href, number: Int(launch.playing.number),
            in: launch.episodes, trackedSeason: false)?.number, 26)
        XCTAssertEqual(DetailEpisodeSequence.next(after: direct.href, number: 1,
            in: launch.episodes, trackedSeason: true)?.number, 2)
    }

    func testDetailSequenceDoesNotAdoptUnmatchedCatalogueOrCrossShows() {
        let one = EpisodeLink(number: 1, href: "https://aniworld.to/anime/a/staffel-1/episode-1")
        let another = EpisodeLink(number: 2, href: "https://aniworld.to/anime/b/staffel-1/episode-2")
        let launch = DetailEpisodeSequence(playing: one, displayed: [another], resolved: [])
        XCTAssertEqual(launch.episodes, [one])
        XCTAssertNil(DetailEpisodeSequence.next(after: one.href, number: 1,
            in: [one, another], trackedSeason: false))
    }

    func testTrackedAnimeCannotAdvancePastEntryOrGuessFromSeasonRelativeNumber() {
        let episodes = twoSeasonChain()
        XCTAssertNil(DetailEpisodeSequence.next(after: "s2/ep4", number: 4, in: episodes, trackedSeason: true))
        XCTAssertNil(DetailEpisodeSequence.next(after: "deleted", number: 4, in: episodes, trackedSeason: true))
        XCTAssertNil(DetailEpisodeSequence.next(after: nil, number: 4, in: episodes, trackedSeason: true))
        XCTAssertNil(DetailEpisodeSequence.next(after: "s2/ep2", number: 2, in: episodes, trackedSeason: true, limit: 2))
        XCTAssertEqual(DetailEpisodeSequence.next(after: nil, number: 8, in: episodes, trackedSeason: true)?.number, 9)

        let finale = EpisodeLink(number: 10, href: "https://aniworld.to/anime/show/staffel-1/episode-10")
        let premiere = EpisodeLink(number: 11, href: "https://aniworld.to/anime/show/staffel-2/episode-1")
        XCTAssertNil(DetailEpisodeSequence.next(after: finale.href, number: 10,
            in: [finale, premiere], trackedSeason: true))
    }

    /// S1 1–12 then S2 1–4. hrefs are unique per episode even though numbers repeat.
    private func twoSeasonChain() -> [EpisodeLink] {
        let s1 = (1...12).map { EpisodeLink(number: Double($0), href: "s1/ep\($0)") }
        let s2 = (1...4).map { EpisodeLink(number: Double($0), href: "s2/ep\($0)") }
        return s1 + s2
    }

    /// THE BUG: next after S2 E1 (index 12, number 1) must be S2 E2 (index 13), not the
    /// first occurrence of number 2 — S1 E2 (index 1).
    func testNextAfterSeasonTwoEpisodeOneStaysInSeasonTwo() {
        let eps = twoSeasonChain()
        let anchor = eps.firstIndex { $0.href == "s2/ep1" }!  // = 12
        let step = EpisodeNavigator.next(currentNumber: 1, anchor: anchor, in: eps)
        XCTAssertEqual(step?.current, 12)
        XCTAssertEqual(step?.episode.href, "s2/ep2", "must be season 2 ep 2, not season 1 ep 2")
        XCTAssertEqual(step?.episode.number, 2)
    }

    /// Chaining forward through season 2: after the first hop the anchor advances, so the
    /// next number-2 lookup still resolves to season 2, never back to season 1.
    func testChainAdvancesThroughSeasonTwoWithoutFallingBack() {
        let eps = twoSeasonChain()
        var anchor = eps.firstIndex { $0.href == "s2/ep1" }!  // 12
        var visited: [String] = []
        // Simulate the player advancing: feed back the number we just landed on.
        var currentNumber = 1
        while let step = EpisodeNavigator.next(currentNumber: currentNumber, anchor: anchor, in: eps) {
            anchor = step.current
            currentNumber = Int(step.episode.number)
            visited.append(step.episode.href)
        }
        XCTAssertEqual(visited, ["s2/ep2", "s2/ep3", "s2/ep4"])
    }

    /// The last episode of season 2 (index 15) has no successor → nil.
    func testLastEpisodeHasNoNext() {
        let eps = twoSeasonChain()
        let anchor = eps.firstIndex { $0.href == "s2/ep4" }!  // 15
        XCTAssertNil(EpisodeNavigator.next(currentNumber: 4, anchor: anchor, in: eps))
    }

    /// Last episode of season 1 (index 11) DOES have a successor: season 2 ep 1.
    func testSeasonOneFinaleAdvancesIntoSeasonTwo() {
        let eps = twoSeasonChain()
        let anchor = eps.firstIndex { $0.href == "s1/ep12" }!  // 11
        let step = EpisodeNavigator.next(currentNumber: 12, anchor: anchor, in: eps)
        XCTAssertEqual(step?.episode.href, "s2/ep1")
        XCTAssertEqual(step?.episode.number, 1)
    }

    /// A simple single-season list still advances by number from the default anchor.
    func testSingleSeasonAdvancesNormally() {
        let eps = (1...5).map { EpisodeLink(number: Double($0), href: "ep\($0)") }
        let step = EpisodeNavigator.next(currentNumber: 3, anchor: 0, in: eps)
        XCTAssertEqual(step?.current, 2)
        XCTAssertEqual(step?.episode.number, 4)
    }

    // MARK: - href-based navigation (AniList / offset-numbered modules)

    /// Next after S2 E1 by href lands on S2 E2, regardless of the repeated number.
    func testNextAfterHrefStaysInSeasonTwo() {
        let eps = twoSeasonChain()
        let step = EpisodeNavigator.next(afterHref: "s2/ep1", in: eps)
        XCTAssertEqual(step?.current, 12)
        XCTAssertEqual(step?.episode.href, "s2/ep2")
        XCTAssertEqual(step?.episode.number, 2)
    }

    /// Offset numbering (module labels S2 as eps 25–28). href anchoring still advances
    /// to the right successor even though no episode is numbered `currentEpNum + 1`.
    func testNextAfterHrefHandlesOffsetNumbering() {
        let eps = (25...28).map { EpisodeLink(number: Double($0), href: "s2/ep\($0)") }
        let step = EpisodeNavigator.next(afterHref: "s2/ep25", in: eps)
        XCTAssertEqual(step?.episode.href, "s2/ep26")
        XCTAssertEqual(step?.episode.number, 26)
    }

    /// Last episode by href has no successor; unknown href returns nil.
    func testNextAfterHrefBoundaries() {
        let eps = twoSeasonChain()
        XCTAssertNil(EpisodeNavigator.next(afterHref: "s2/ep4", in: eps))
        XCTAssertNil(EpisodeNavigator.next(afterHref: "does/not/exist", in: eps))
        XCTAssertNil(EpisodeNavigator.next(afterHref: nil, in: eps))
    }

    // MARK: - href-or-number (resume paths)

    /// With a saved href, the resume helper advances within the right season.
    func testNextAfterHrefOrNumberPrefersHref() {
        let eps = twoSeasonChain()
        let next = EpisodeNavigator.next(afterHref: "s2/ep1", orNumber: 1, in: eps)
        XCTAssertEqual(next?.href, "s2/ep2")
    }

    func testNextAfterTerminalHrefDoesNotReuseAnotherEpisodesNumber() {
        let episodes = [EpisodeLink(number: 1, href: "s1/ep1"),
                        EpisodeLink(number: 2, href: "s1/ep2"),
                        EpisodeLink(number: 3, href: "s2/ep1")]
        // The player can label S2 E1 as 1 even when the catalogue calls it 3.
        XCTAssertNil(EpisodeNavigator.next(afterHref: "s2/ep1", orNumber: 1, in: episodes))
    }

    func testLegacyAniWorldHrefResolvesThroughCanonicalEpisodeIdentity() {
        let first = EpisodeLink(number: 23, href: "https://aniworld.to/anime/stream/title/staffel-2/episode-1")
        let last = EpisodeLink(number: 24, href: "https://aniworld.to/anime/stream/title/staffel-2/episode-2")
        let episodes = [first, last]
        let firstAlias = "https://aniworld.cc/anime/title/staffel-2/episode-1/"
        let lastAlias = "https://aniworld.cc/anime/title/staffel-2/episode-2/"

        XCTAssertEqual(EpisodeNavigator.next(afterHref: firstAlias, orNumber: 1, in: episodes), last)
        XCTAssertEqual(EpisodeNavigator.resolve(href: lastAlias, orNumber: 23, in: episodes), last)
        XCTAssertNil(EpisodeNavigator.next(afterHref: lastAlias, orNumber: 23, in: episodes))
    }

    func testUnmatchedSavedHrefCannotRefetchOrAdvanceFromAnotherSeason() {
        let episodes = [EpisodeLink(number: 1, href: "s1/ep1"), EpisodeLink(number: 2, href: "s1/ep2")]
        XCTAssertNil(EpisodeNavigator.resolve(href: "s2/ep1", orNumber: 1, in: episodes))
        XCTAssertNil(EpisodeNavigator.next(afterHref: "s2/ep1", orNumber: 1, in: episodes))
    }

    func testUnknownModuleHrefDoesNotDiscardEpisodeQuery() {
        let episodes = [EpisodeLink(number: 1, href: "https://example.test/episode?id=1")]
        XCTAssertNil(EpisodeNavigator.resolve(href: "https://example.test/episode?id=2", orNumber: 1, in: episodes))
    }

    /// Legacy items (no saved href) on a flat multi-season list: number 1 occurs in both
    /// seasons, so it cannot say which one is playing. Declining beats silently hopping to
    /// season 1 and syncing that episode to AniList.
    func testNextAfterHrefOrNumberDeclinesAmbiguousNumber() {
        let eps = twoSeasonChain()
        XCTAssertNil(EpisodeNavigator.next(afterHref: nil, orNumber: 1, in: eps),
                     "number 1 is ambiguous across seasons — must not guess season 1")
    }

    /// THE SEQUEL-SYNC BUG: the module numbers a sequel continuously (25…28) while the app
    /// tracks it season-relative, so "next after S2 E1" looks up a number the list doesn't
    /// contain. The old nearest-number guess advanced into an unrelated episode and wrote
    /// that number to AniList/MAL. With no href to disambiguate, the only safe answer is nil.
    func testNextAfterHrefOrNumberDeclinesWhenNumberIsAbsent() {
        let eps = (25...28).map { EpisodeLink(number: Double($0), href: "ep\($0)") }
        XCTAssertNil(EpisodeNavigator.next(afterHref: nil, orNumber: 1, in: eps),
                     "no episode 1 exists — must decline rather than guess the nearest")
    }

    /// The fallback still works where it is unambiguous: a single-season list with no saved
    /// href advances by number exactly as before. This is the case the fallback exists for.
    func testNextAfterHrefOrNumberAdvancesOnUnambiguousNumber() {
        let eps = (1...6).map { EpisodeLink(number: Double($0), href: "ep\($0)") }
        let next = EpisodeNavigator.next(afterHref: nil, orNumber: 3, in: eps)
        XCTAssertEqual(next?.href, "ep4")
    }

    // MARK: - seasonRelativeNumber (module number -> season-relative, the sync fix)

    /// Combined franchise list, S1 1–12 then S2 1–4 renumbered continuously by the app's
    /// offset. Advancing from S2 E1 (index 12) to index 13 must report 2, not the module's
    /// own number — this is the reported "ep 1 then ep 13" jump.
    func testSeasonRelativeUsesPositionOnCombinedList() {
        let eps = twoSeasonChain()
        let n = EpisodeNavigator.seasonRelativeNumber(
            moduleNumber: 2, index: 13, in: eps, seasonOffset: 12)
        XCTAssertEqual(n, 2)
    }

    /// First episode of the offset season maps back to 1.
    func testSeasonRelativeFirstEpisodeOfSeasonTwo() {
        let eps = twoSeasonChain()
        let n = EpisodeNavigator.seasonRelativeNumber(
            moduleNumber: 1, index: 12, in: eps, seasonOffset: 12)
        XCTAssertEqual(n, 1)
    }

    /// Season-specific page numbered absolutely (S2 = 25…28) with no resolvable chain:
    /// subtract the list's own base so ep 26 reports as season-relative 2.
    func testSeasonRelativeUsesListBaseWhenNoOffset() {
        let eps = (25...28).map { EpisodeLink(number: Double($0), href: "ep\($0)") }
        let n = EpisodeNavigator.seasonRelativeNumber(
            moduleNumber: 26, index: 1, in: eps, seasonOffset: 0)
        XCTAssertEqual(n, 2)
    }

    /// A module that already numbers the season from 1 is passed through untouched.
    func testSeasonRelativePassesThroughWhenAlreadyRelative() {
        let eps = (1...12).map { EpisodeLink(number: Double($0), href: "ep\($0)") }
        let n = EpisodeNavigator.seasonRelativeNumber(
            moduleNumber: 4, index: 3, in: eps, seasonOffset: 0)
        XCTAssertEqual(n, 4)
    }

    /// A season-1 anchor (offset 0) on a combined list is also a pass-through.
    func testSeasonRelativeSeasonOneOnCombinedList() {
        let eps = twoSeasonChain()
        let n = EpisodeNavigator.seasonRelativeNumber(
            moduleNumber: 3, index: 2, in: eps, seasonOffset: 0)
        XCTAssertEqual(n, 3)
    }

    // MARK: - resolve (stream refetch / recovery of the current episode)

    /// THE REFETCH BUG: after auto-advancing 7→8, a foreground/stall refetch must re-resolve the
    /// episode *currently on screen*. On a flat two-season list both seasons have an "ep 2", so a
    /// number-only lookup would return season 1's — the href anchor pins season 2.
    func testResolvePrefersHrefOnRepeatedNumbers() {
        let eps = twoSeasonChain()
        let ep = EpisodeNavigator.resolve(href: "s2/ep2", orNumber: 2, in: eps)
        XCTAssertEqual(ep?.href, "s2/ep2", "must refetch the season-2 occurrence, not season 1")
    }

    /// Offset numbering (module labels S2 as eps 25–28): the current number won't match, but the
    /// saved href still identifies the episode to refetch.
    func testResolveHandlesOffsetNumberingViaHref() {
        let eps = (25...28).map { EpisodeLink(number: Double($0), href: "s2/ep\($0)") }
        let ep = EpisodeNavigator.resolve(href: "s2/ep26", orNumber: 2, in: eps)
        XCTAssertEqual(ep?.number, 26)
    }

    /// Legacy items with no saved href fall back to an exact number match.
    func testResolveFallsBackToNumberWithoutHref() {
        let eps = (1...5).map { EpisodeLink(number: Double($0), href: "ep\($0)") }
        XCTAssertEqual(EpisodeNavigator.resolve(href: nil, orNumber: 3, in: eps)?.href, "ep3")
    }

    /// href wins even when a different episode happens to carry the target number.
    func testResolveHrefBeatsNumber() {
        let eps = twoSeasonChain()
        // Ask for href s2/ep3 but number 1 (mismatched on purpose) — href must win.
        XCTAssertEqual(EpisodeNavigator.resolve(href: "s2/ep3", orNumber: 1, in: eps)?.href, "s2/ep3")
    }

    /// Neither an unknown href nor an absent number matches → nil (refetch aborts rather than
    /// resurrecting the wrong episode).
    func testResolveReturnsNilWhenNothingMatches() {
        let eps = twoSeasonChain()
        XCTAssertNil(EpisodeNavigator.resolve(href: "does/not/exist", orNumber: 99, in: eps))
    }

    /// THE SEASON-1 LEAK: a legacy Continue-Watching item saved before episodeHref existed
    /// carries no href, so recovery can only offer a number. On a flat two-season list that
    /// number is ambiguous (S1 and S2 both have an "ep 2"), and a first-match lookup returns
    /// season 1 — the "leave the app, come back on season 1" bug. An ambiguous number must
    /// abort (nil), never resurrect season 1.
    func testResolveReturnsNilForAmbiguousNumberWithoutHref() {
        let eps = twoSeasonChain()
        XCTAssertNil(EpisodeNavigator.resolve(href: nil, orNumber: 2, in: eps),
                     "a repeated number with no href is ambiguous — must not resolve to season 1")
    }

    /// Same leak via a *present-but-unmatched* href: the saved href no longer appears in the
    /// refetched list (module changed its URL format / re-paginated). Falling back to the
    /// ambiguous number would still land on season 1, so this must abort too.
    func testResolveReturnsNilWhenHrefUnmatchedAndNumberAmbiguous() {
        let eps = twoSeasonChain()
        XCTAssertNil(EpisodeNavigator.resolve(href: "s2/ep2?token=stale", orNumber: 2, in: eps),
                     "unmatched href + repeated number must abort, not fall back to season 1")
    }
}

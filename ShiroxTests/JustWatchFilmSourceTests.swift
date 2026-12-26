import XCTest
@testable import Shirox

final class JustWatchFilmSourceTests: XCTestCase {
    private let href = "https://www.justwatch.com/de/Film/Beispiel"
    private let poster = #"<img alt="Film &amp; Kino" src="https://images.justwatch.com/poster/1/s332/test.jpg">"#

    func testOnlyTaggedMovieGridCards() {
        let grid = """
        <a href="/de/Film/Oben">\(poster)</a>
        <a class="title-list-grid__item--link" href="/de/Film/Beispiel">
        <span class="title-poster__free-tag extra"><!--[-->Kostenlos<!--]--></span>\(poster)</a>
        <a class="title-list-grid__item--link" href="/de/Film/Kauf">\(poster)</a>
        <a class="title-list-grid__item--link" href="/de/Serie/Folge">
        <span class="title-poster__free-tag">Kostenlos</span>\(poster)</a>
        """
        let cards = JustWatchFilmSource.parseGrid(grid + grid)
        XCTAssertEqual(cards.map(\.id), [href])
        XCTAssertEqual(cards.first?.name, "Film & Kino")
        XCTAssertFalse(JustWatchFilmSource.accepts(href + "?package=jwt"))
        XCTAssertFalse(JustWatchFilmSource.accepts(href + "/../test"))
        XCTAssertFalse(JustWatchFilmSource.accepts(href.replacingOccurrences(of: ".com/", with: ".com.example.org/")))
    }

    func testSearchRequiresFreeButtonOnSameRow() {
        let row = """
        <div class="title-list-row__row"><div><a href="\(href)">\(poster)</a></div>
        <button class="offer"><img alt="JustWatch TV Free"><span>Kostenlos</span></button></div>
        """
        let other = row.replacingOccurrences(of: "Beispiel", with: "Anderer")
            .replacingOccurrences(of: "JustWatch TV Free", with: "JustWatch TV Plus")
        XCTAssertEqual(JustWatchFilmSource.parseSearch(other + row).map(\.id), [href])
    }

    func testDoomsdayDiscoveryKeepsDifferentMoviesSeparate() throws {
        let row = """
        <div class="title-list-row__row"><a href="\(href)">\(poster)</a>
        <span class="header-title">Avengers: Doomsday</span><span class="header-year">(2026)</span></div>
        """
        let other = row.replacingOccurrences(of: "Beispiel", with: "Anderer")
            .replacingOccurrences(of: "Avengers: Doomsday", with: "Doomsday - Tag der Rache")
            .replacingOccurrences(of: "2026", with: "2008")
        let premiere = row.replacingOccurrences(of: "Beispiel", with: "Premiere")
            .replacingOccurrences(of: "Doomsday", with: "Doomsday World Premiere")
        let hits = JustWatchFilmSource.parseListings(other, query: "doomsday", expandedHTML: row + premiere + row)
        XCTAssertEqual(hits.map(\.year), ["2026", "2008"])
        XCTAssertEqual(hits.first?.name, "Avengers: Doomsday")
        XCTAssertEqual(hits.first?.filmChannel, "JustWatch")
        XCTAssertTrue(JustWatchFilmSource.parseSearch(row + other).isEmpty)
        XCTAssertEqual(JustWatchFilmSource.parseListings(row + other, query: "Avengers Doomsday 2026").map(\.id), [href])
        XCTAssertTrue(JustWatchFilmSource.parseListings(other, query: "Avengers Doomsday").isEmpty)
        let available = try XCTUnwrap(hits.first)
        XCTAssertEqual(SearchViewModel.unmatchedListings(hits, available: [available]).map(\.year), ["2008"])
    }

    func testListingRetainsMetadataWithoutClaimingPlayback() throws {
        let film = CatalogTitle(id: href, remoteID: 0, kind: .movie, name: "Beispiel",
                                sourceHref: href, moduleID: GermanFilmCatalog.moduleID, filmChannel: "JustWatch")
        let html = metadata.replacingOccurrences(of: #""duration""#, with: #""description":"Inhalt","duration""#)
        let listing = try JustWatchFilmSource.parseDetails(html, title: film)
        XCTAssertEqual(listing.title.synopsis, "Inhalt")
        XCTAssertEqual(listing.title.durationMinutes, 92)
        XCTAssertEqual(listing.title.filmChannel, "JustWatch")
        XCTAssertThrowsError(try listing.playback.get())
        let available = try JustWatchFilmSource.parseDetails(html + offer, title: film)
        XCTAssertEqual(try available.playback.get().title.filmChannel, "JustWatch TV Free")
    }

    func testFilmWebSearchUsesOnlyTheEnteredTitle() throws {
        XCTAssertNil(KinoXFilmSearch.url(for: "  \n"))
        let url = try XCTUnwrap(KinoXFilmSearch.url(for: "  Avengers: Doomsday  "))
        XCTAssertEqual(url.absoluteString, "https://kinox.fans/?do=search&subaction=search&story=Avengers%3A%20Doomsday")
        let query = "König + Königin & #3?x=5"
        let special = try XCTUnwrap(KinoXFilmSearch.url(for: query))
        let parts = try XCTUnwrap(URLComponents(url: special, resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.host, "kinox.fans")
        XCTAssertNil(parts.fragment)
        XCTAssertEqual(parts.queryItems?.map(\.name), ["do", "subaction", "story"])
        XCTAssertEqual(parts.queryItems?.last?.value, query)
        XCTAssertFalse(special.absoluteString.contains("+"))
        XCTAssertFalse(JustWatchFilmSource.accepts(special.absoluteString))
    }

    private var offer: String {
        """
        <div class="offer-container"><div><img alt="JustWatch TV Free"></div>
        <p class="offer__presentation__info"><span>92min</span><span> - Deutsch, Englisch</span></p>
        <p class="offer__label__text"><span>Kostenlos</span></p></div>
        """
    }

    private var metadata: String {
        """
        <script type="application/ld+json">
        {"@graph":[{"@type":"Movie","@id":"\(href)","name":"Beispiel","duration":"PT1H32M0S",
        "dateCreated":"2007-11-02","potentialAction":[{"@type":"WatchAction",
        "target":{"urlTemplate":"\(href)?package=jwt"},"expectsAcceptanceOf":{
        "offeredBy":{"name":"JustWatch TV Free"},"eligibleRegion":{"name":"DE"},
        "additionalProperty":[{"name":"audioLanguage","value":["de","en"]}]}}]}]}
        </script>
        """
    }

    private func parse(_ html: String) throws -> FilmPortalPage {
        let title = CatalogTitle(id: href, remoteID: 0, kind: .movie, name: "Beispiel",
                                 sourceHref: href, moduleID: GermanFilmCatalog.moduleID)
        return try JustWatchFilmSource.parsePage(html, title: title)
    }

    func testFreePlayerMatchesMovieAndAudio() throws {
        let result = try parse(metadata + offer)
        XCTAssertEqual(result.playerURL.absoluteString, href + "?package=jwt")
        XCTAssertEqual(result.title.id, href)
        XCTAssertEqual(result.title.durationMinutes, 92)
        XCTAssertEqual(result.title.year, "2007")
        XCTAssertEqual(result.audioLanguage, "de")
        XCTAssertEqual(result.title.filmAudio, "de")
    }

    func testEnglishFallbackRequiresTheSameFreeOfferAndAudioMetadata() throws {
        let english = offer.replacingOccurrences(of: "Deutsch, Englisch", with: "Englisch")
        let action = metadata.replacingOccurrences(of: #""de","en""#, with: #""en-US""#)
        let result = try parse(action + english)
        XCTAssertEqual(result.audioLanguage, "en")
        XCTAssertEqual(result.title.filmAudio, "en")
        XCTAssertEqual(result.playerURL.absoluteString, href + "?package=jwt")
        XCTAssertThrowsError(try parse(action.replacingOccurrences(of: "audioLanguage", with: "subtitleLanguage") + english))
        XCTAssertThrowsError(try parse(action.replacingOccurrences(of: "en-US", with: "fr") + english))
        XCTAssertThrowsError(try parse(action + english.replacingOccurrences(of: "Englisch", with: "Französisch")))
        XCTAssertThrowsError(try parse(action + english.replacingOccurrences(of: "Kostenlos", with: "Kaufen")))
        XCTAssertThrowsError(try parse(action + english.replacingOccurrences(of: "JustWatch TV Free", with: "Other")))
        let reversed = metadata.replacingOccurrences(of: #""de","en""#, with: #""en","de""#)
        XCTAssertEqual(try parse(reversed + offer).audioLanguage, "de")
    }

    func testNeverCombinesSeparateOffersOrAcceptsUnrelatedActions() {
        let other = offer.replacingOccurrences(of: "JustWatch TV Free", with: "Andere")
        let foreign = offer.replacingOccurrences(of: "Deutsch, Englisch", with: "Englisch")
        XCTAssertThrowsError(try parse(metadata + foreign + other))
        XCTAssertThrowsError(try parse(metadata + offer.replacingOccurrences(of: "Kostenlos", with: "Kaufen") + other))
        XCTAssertThrowsError(try parse(metadata + "<!--" + offer + "-->"))
        XCTAssertThrowsError(try parse(metadata.replacingOccurrences(of: "package=jwt", with: "package=paid") + offer))
        XCTAssertThrowsError(try parse(metadata.replacingOccurrences(of: "Beispiel", with: "Anderer") + offer))
        XCTAssertThrowsError(try parse(metadata.replacingOccurrences(of: #""de","en""#, with: #""en""#) + offer))
    }

    private var requestedFilm: CatalogTitle {
        CatalogTitle(id: href, remoteID: 0, kind: .movie, name: "Avengers: Doomsday",
                     year: "2026", sourceHref: href, moduleID: GermanFilmCatalog.moduleID,
                     filmChannel: JustWatchFilmSource.listingChannel, durationMinutes: 152)
    }

    func testDoomsdayAutomaticLookupMatchesFilmAndYearOnly() throws {
        let target = "https://kinox.fans/1234-beispiel-film.html"
        let pages = KinoXFilmSearch.candidates([
            ["Doomsday (2008)", target],
            ["Avengers: Doomsday World Premiere (2026)", target],
            ["Avengers: Doomsday (2025)", target],
            ["Avengers: Doomsday (2026)", "https://kinox.fans/1-trailer.html"],
            ["Avengers: Doomsday (2026)", "https://kinox.fans.example.org/1-beispiel.html"],
            ["Avengers: Doomsday (2026)", target],
            ["Avengers: Doomsday (2026)", target]
        ], for: requestedFilm)
        XCTAssertEqual(pages.count, 1)
        let page = try XCTUnwrap(pages.first)
        XCTAssertTrue(page.accepts(page.playerURL))
        XCTAssertFalse(page.accepts(try XCTUnwrap(KinoXFilmSearch.request(for: requestedFilm))))
        XCTAssertFalse(page.accepts(try XCTUnwrap(URL(string: target + "?redirect=1"))))
        XCTAssertEqual(page.playerURL.absoluteString, target)
        XCTAssertEqual(page.historyTitle.id, requestedFilm.id)
        XCTAssertNil(page.progress(id: UUID(), seconds: 1, duration: 45))
        var noYear = requestedFilm
        noYear.year = nil
        XCTAssertNil(KinoXFilmSearch.request(for: noYear))
        XCTAssertNil(KinoXFilmSearch.request(for: page.title))
    }

    private func alternate(_ name: String = "Avengers Doomsday", year: String? = "2026",
                           minutes: Int = 150, slug: String = "beispiel") -> FilmPortalPage {
        let address = "https://www.netzkino.de/details/" + slug
        let film = CatalogTitle(id: address, remoteID: 0, kind: .movie, name: name,
                                year: year, sourceHref: address, moduleID: GermanFilmCatalog.moduleID,
                                filmChannel: "Netzkino", durationMinutes: minutes)
        return FilmPortalPage(title: film, playerURL: URL(string: address)!)
    }

    func testSelectedCutAndHistoryShareTheSameRuntimeLimits() throws {
        let rows = [["Avengers: Doomsday (2026)", "https://kinox.fans/11-beispiel.html"]]
        let page = try XCTUnwrap(KinoXFilmSearch.candidates(rows, for: requestedFilm).first)
        XCTAssertEqual(page.runtimeRange, 8400...9840)
        let saved = try XCTUnwrap(page.progress(id: UUID(), seconds: 70, duration: 8500))
        XCTAssertEqual(saved.totalSeconds, 8500)
        XCTAssertEqual(saved.detailHref, requestedFilm.id)
        XCTAssertEqual(saved.filmYear, "2026")
        for duration in [45.0, 2699, 8120, 8399, 9841, 21601, .infinity, .nan] {
            XCTAssertNil(page.progress(id: UUID(), seconds: 10, duration: duration))
        }
        XCTAssertNil(alternate(minutes: 152).progress(id: UUID(), seconds: 70, duration: 8500))
        var shortFeature = requestedFilm
        shortFeature.durationMinutes = 46
        let short = try XCTUnwrap(KinoXFilmSearch.candidates(rows, for: shortFeature).first)
        XCTAssertEqual(short.runtimeRange, 2700...3120)
    }

    func testEnglishWaitsForGermanAndRemainsAvailableOnDenial() throws {
        let pages = KinoXFilmSearch.candidates([
            ["Avengers: Doomsday (2026)", "https://kinox.fans/11-beispiel-english.html"],
            ["Avengers: Doomsday (2026)", "https://kinox.fans/22-beispiel.html"]
        ], for: requestedFilm)
        XCTAssertEqual(pages.count, 2)
        guard pages.count == 2 else { return }
        let queue = FilmPortalPage.remaining(after: .englishOnly, in: pages)
        XCTAssertEqual(queue.map(\.title.id), [pages[1].title.id, pages[0].title.id])
        let fallback = try XCTUnwrap(FilmPortalPage.remaining(after: .missing, in: queue).first)
        XCTAssertEqual(fallback.audioLanguage, "en")
        XCTAssertTrue(FilmPortalPage.remaining(after: .englishOnly, in: [fallback]).isEmpty)
        let record = try XCTUnwrap(fallback.progress(id: UUID(), seconds: 100, duration: 9120))
        XCTAssertEqual(record.audioLanguage, "en")
        XCTAssertEqual(record.detailHref, requestedFilm.id)
        XCTAssertEqual(GermanFilmCatalog.title(for: record)?.filmAudio, "en")
        var backup = alternate()
        backup.audioLanguage = "en"
        XCTAssertEqual(FilmPortalPage.remaining(after: .denied, in: pages + [backup]).map(\.title.id), [backup.title.id])
        XCTAssertEqual(GermanFilmCatalog.preferred(backup, pages[1]).audioLanguage, "de")
        XCTAssertEqual(GermanFilmCatalog.preferred(pages[1], backup).audioLanguage, "de")
        XCTAssertEqual(GermanFilmCatalog.preferred(backup, nil).audioLanguage, "en")
    }

    func testFallbackRequiresExactFilmYearAndUnambiguousEdition() {
        for page in [alternate("Doomsday"), alternate("Avengers: Doomsday World Premiere"),
                     alternate("Avengers: Doomsday Trailer"), alternate(year: "2008"), alternate(year: nil),
                     alternate(minutes: 141), alternate(minutes: 3)] {
            XCTAssertNil(GermanFilmCatalog.matchingAlternative(for: requestedFilm, pages: [page]))
        }
        XCTAssertNil(GermanFilmCatalog.matchingAlternative(for: requestedFilm, pages: [alternate(), alternate(slug: "other")]))
        var noYear = requestedFilm
        noYear.year = nil
        XCTAssertNil(GermanFilmCatalog.matchingAlternative(for: noYear, pages: [alternate()]))
        let wrongPage = FilmPortalPage(title: alternate().title, playerURL: alternate(slug: "different").playerURL)
        XCTAssertNil(GermanFilmCatalog.matchingAlternative(for: requestedFilm, pages: [wrongPage]))
        var fake = alternate().title
        fake.filmChannel = "dailyme"
        let mislabeled = FilmPortalPage(title: fake, playerURL: alternate().playerURL)
        XCTAssertNil(GermanFilmCatalog.matchingAlternative(for: requestedFilm, pages: [mislabeled]))
    }

    func testProviderSwitchRetainsRequestedIdentityAndYearForResume() throws {
        let page = try XCTUnwrap(GermanFilmCatalog.matchingAlternative(for: requestedFilm,
            pages: [alternate(year: "2008", slug: "older"), alternate(), alternate()]))
        XCTAssertEqual(page.historyTitle.id, href)
        XCTAssertEqual(page.title.id, alternate().title.id)
        XCTAssertTrue(page.accepts(page.playerURL))
        XCTAssertFalse(page.accepts(URL(string: href)!))
        var saved = try XCTUnwrap(page.progress(id: UUID(), seconds: 600, duration: 9_000))
        XCTAssertEqual(saved.mediaTitle, requestedFilm.name)
        XCTAssertEqual(saved.streamTitle, "Netzkino")
        XCTAssertEqual(saved.detailHref, href)
        XCTAssertEqual(saved.episodeHref, href)
        XCTAssertEqual(GermanFilmCatalog.title(for: saved)?.year, "2026")
        XCTAssertNotNil(page.position(saved))
        XCTAssertNil(alternate().position(saved))
        saved.filmYear = "2008"
        XCTAssertNil(page.position(saved))
        saved.filmYear = nil
        XCTAssertNotNil(page.position(saved))
    }

    func testDailymeYearIsVerifiedOnTheActualMoviePage() throws {
        let url = "https://www.dailyme.de/content/show/123-beispiel/"
        let listing = CatalogTitle(id: url, remoteID: 0, kind: .movie, name: "Avengers Doomsday",
                                  sourceHref: url, moduleID: GermanFilmCatalog.moduleID, filmChannel: "dailyme")
        let fixture = """
        <script type="application/ld+json">
        {"@graph":[{"@type":"Movie","@id":"\(url)#film","name":"Avengers Doomsday","duration":"PT2H32M0S",
            "copyrightYear":2026,"isAccessibleForFree":true,"inLanguage":"de"},
            {"@type":"VideoObject","@id":"\(url)#video","isAccessibleForFree":true,
             "embedUrl":"https://www.dailyme.de/content/player/123-beispiel/555-beispiel/"}]}
        </script>
        """
        let page = try DailymeFilmSource.parsePage(fixture, title: listing)
        XCTAssertEqual(page.title.year, "2026")
        XCTAssertNotNil(GermanFilmCatalog.matchingAlternative(for: requestedFilm, pages: [page]))
        let english = fixture.replacingOccurrences(of: #""inLanguage":"de""#, with: #""inLanguage":"en""#)
        XCTAssertEqual(try DailymeFilmSource.parsePage(english, title: listing).title.filmAudio, "en")
        XCTAssertThrowsError(try DailymeFilmSource.parsePage(english.replacingOccurrences(of: #""en""#, with: #""fr""#), title: listing))
    }
}

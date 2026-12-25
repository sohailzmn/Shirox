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
}

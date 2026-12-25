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

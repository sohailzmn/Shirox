import XCTest
@testable import Shirox

final class DailymeFilmSourceTests: XCTestCase {
    private let href = "https://www.dailyme.de/content/show/123-beispiel/"
    private let player = "https://www.dailyme.de/content/player/123-beispiel/456-beispiel"

    func testIndexCombinesStructuredHighlightsAndGridWithoutEpisodesOrLiveTV() {
        let html = """
        <script type="application/ld+json">
        {"@graph":[{"@type":"CollectionPage","mainEntity":{"itemListElement":[
            {"url":"\(href)","name":"Beispiel","image":"https://www.dailyme.de/fast/cover/c123.jpg"}
        ]}}]}</script>
        <a title="Beispiel" href="/content/show/123-beispiel/"></a>
        <a href="/content/show/200-sommer/"><img src="https://i.selocon.com/resources/cover.jpg">
        <div title="Sommer &amp; Herbst"></div></a>
        <a title="Spätfilm" href="/live-tv/spaetfilm/"></a>
        <a title="Serie – Folge 3" href="/content/show/201-serie/"></a>
        <a title="Trailer" href="/content/show/202-trailer/"></a>
        """
        let titles = DailymeFilmSource.parseIndex(html)
        XCTAssertEqual(titles.map(\.name), ["Beispiel", "Sommer & Herbst"])
        XCTAssertTrue(titles.allSatisfy { $0.kind == .movie && $0.id == $0.sourceHref && $0.poster != nil })
        XCTAssertEqual(titles.first?.sourceHref, href)
    }

    private func parse(_ html: String) throws -> FilmPortalPage {
        let title = CatalogTitle(id: href, remoteID: 0, kind: .movie, name: "Beispiel",
                                 sourceHref: href, moduleID: GermanFilmCatalog.moduleID, filmChannel: "dailyme")
        return try DailymeFilmSource.parsePage(html, title: title)
    }

    private var page: String {
        """
        <script type="application/ld+json">
        {"@type":"Movie","@id":"\(href)#film","name":"Beispiel","duration":"PT1H44M54S",
         "copyrightYear":"2015","description":"Inhalt","isAccessibleForFree":true}
        </script>
        <script type="application/ld+json">
        {"@type":"VideoObject","@id":"\(href)#video","isAccessibleForFree":true,
         "embedUrl":"\(player)","inLanguage":["de-DE","en"]}
        </script>
        """
    }

    func testUsesOfficialPlayerAndPreservesCanonicalFilmIdentity() throws {
        let result = try parse(page)
        XCTAssertEqual(result.playerURL.absoluteString, player)
        XCTAssertEqual(result.title.id, href)
        XCTAssertEqual(result.title.durationMinutes, 105)
        XCTAssertEqual(result.title.synopsis, "Inhalt")
        XCTAssertEqual(result.title.year, "2015")
        XCTAssertEqual(result.audioLanguage, "de")
        XCTAssertEqual(result.title.filmAudio, "de")
    }

    func testGermanPriorityAndExplicitEnglishFallback() throws {
        let both = page.replacingOccurrences(of: #"["de-DE","en"]"#, with: #"["en","de-AT"]"#)
        XCTAssertEqual(try parse(both).audioLanguage, "de")
        let english = page.replacingOccurrences(of: #"["de-DE","en"]"#, with: #""en-GB""#)
        XCTAssertEqual(try parse(english).audioLanguage, "en")
        XCTAssertEqual(try parse(english).title.filmAudio, "en")
        let conflict = english.replacingOccurrences(of: #""name":"Beispiel""#, with: #""name":"Beispiel","inLanguage":"de""#)
        XCTAssertThrowsError(try parse(conflict))
        let absent = page.replacingOccurrences(of: #","inLanguage":["de-DE","en"]"#, with: "")
        XCTAssertNil(try parse(absent).title.filmAudio)
        XCTAssertThrowsError(try parse(english.replacingOccurrences(of: "en-GB", with: "unknown")))
        XCTAssertThrowsError(try parse(english.replacingOccurrences(of: "true", with: "false")))
    }

    func testRejectsForeignUnrelatedAndRestrictedPages() {
        XCTAssertFalse(DailymeFilmSource.accepts(href + "?redirect=other"))
        XCTAssertFalse(DailymeFilmSource.accepts(player))
        for alternative in [
            player.replacingOccurrences(of: "dailyme.de", with: "dailyme.de.example.org"),
            player.replacingOccurrences(of: "123-beispiel", with: "1234-anderer-film"),
            player + "/../andere-seite"
        ] {
            XCTAssertThrowsError(try parse(page.replacingOccurrences(of: player, with: alternative)))
        }
        XCTAssertThrowsError(try parse(page.replacingOccurrences(of: "Movie", with: "TVEpisode")))
        XCTAssertThrowsError(try parse(page.replacingOccurrences(of: "true", with: "false")))
        XCTAssertThrowsError(try parse(page.replacingOccurrences(of: #"["de-DE","en"]"#, with: #"["fr","it"]"#)))
    }
}

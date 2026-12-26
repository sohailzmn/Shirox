import XCTest
@testable import Shirox

@MainActor
final class NetzkinoFilmSourceTests: XCTestCase {
    private let href = "https://www.netzkino.de/details/film-eins"
    private let image = "https://d3owf1x34yi7gd.cloudfront.net/image/cover.jpg"

    private func movie(_ slug: String = "film-eins", values: [String: Any] = [:]) -> [String: Any] {
        let fields: [String: Any] = [
            "activeCountries": ["DE", "AT"], "Jahr": ["2001"], "Duration": ["5400"],
            "licenseStart": "2020-01-01T00:00:00+00:00", "licenseEnd": "2100-01-01T00:00:00+00:00",
            "featured_img_all": [image], "drm": true
        ]
        return ["title": "Film Eins", "slug": slug, "content": "Handlung", "properties": ["svod", "avod"],
                "thumbnail": image, "custom_fields": fields.merging(values) { _, value in value }]
    }

    func testHomeRetainsOnlyFreeCurrentlyAvailableTitlesAndRemovesDuplicates() async throws {
        var paid = movie("paid")
        paid["properties"] = ["svod"]
        var trailer = movie("trailer")
        trailer["title"] = "Film Trailer"
        let rows: [Any] = [
            movie(), movie("expired", values: ["licenseEnd": "2020-12-01T12:00:00+00:00"]),
            movie("future", values: ["licenseStart": "2090-10-10T12:00:00+00:00"]),
            movie("other", values: ["activeCountries": ["AT"]]), paid, trailer, NSNull()
        ]
        let data = try JSONSerialization.data(withJSONObject: ["posts": rows])
        let source = NetzkinoFilmSource { _ in data }
        let titles = try await source.films(query: nil)
        XCTAssertEqual(titles.map(\.id), [href])
        let title = try XCTUnwrap(titles.first)
        XCTAssertEqual(title.poster, image)
        XCTAssertEqual(title.backdrop, image)
        XCTAssertEqual(title.year, "2001")
        XCTAssertEqual(title.durationMinutes, 90)
        XCTAssertEqual(title.filmChannel, "Netzkino")
        XCTAssertEqual(title.moduleID, GermanFilmCatalog.moduleID)
    }

    func testExactMovieIsFoundWhenMissingFromSearchAndResolvesToOfficialPage() async throws {
        let detail = try JSONSerialization.data(withJSONObject: movie())
        let source = NetzkinoFilmSource { url in
            XCTAssertEqual(url.host, "api.netzkino.de.simplecache.net")
            if url.lastPathComponent == "search" {
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                XCTAssertEqual(query, [URLQueryItem(name: "q", value: "Film Eins")])
                return Data(#"{"posts":[]}"#.utf8)
            }
            XCTAssertEqual(url.lastPathComponent, "film-eins.json")
            return detail
        }
        let titles = try await source.films(query: " Film Eins ")
        let film = try XCTUnwrap(titles.first)
        let page = try await source.resolve(film)
        XCTAssertEqual(page.playerURL.absoluteString, href)
        XCTAssertEqual(page.title.id, film.id)
    }

    func testMismatchedMovieCannotReplaceSavedFilm() async throws {
        let detail = try JSONSerialization.data(withJSONObject: movie("another"))
        let source = NetzkinoFilmSource { _ in detail }
        let film = CatalogTitle(id: href, remoteID: 0, kind: .movie, name: "Film Eins",
                                sourceHref: href, moduleID: GermanFilmCatalog.moduleID)
        do {
            _ = try await source.resolve(film)
            XCTFail("Should reject a different film")
        } catch FilmPlaybackError.unavailable {}
    }

    func testOnlyCanonicalFilmPagesAreAccepted() {
        XCTAssertTrue(NetzkinoFilmSource.accepts(href))
        XCTAssertTrue(NetzkinoFilmSource.accepts("https://www.netzkino.de/details/vendetta_aftermath"))
        XCTAssertFalse(NetzkinoFilmSource.accepts("https://www.netzkino.de/details/"))
        XCTAssertFalse(NetzkinoFilmSource.accepts("https://www.netzkino.de.evil.example/details/film"))
        XCTAssertFalse(NetzkinoFilmSource.accepts("https://www.netzkino.de/details/../outside"))
        XCTAssertFalse(NetzkinoFilmSource.accepts(href + "?redirect=yes"))
        XCTAssertFalse(NetzkinoFilmSource.accepts(href + "%2Fother"))
    }
}

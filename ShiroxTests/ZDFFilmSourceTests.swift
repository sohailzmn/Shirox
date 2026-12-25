import XCTest
@testable import Shirox

@MainActor
final class ZDFFilmSourceTests: XCTestCase {
    private let page = "https://www.3sat.de/film/spielfilm/beispiel-100.html"
    private let video = "https://nrodlzdf-a.akamaihd.net/dach/3sat/beispiel_a1a2_hd.mp4"

    private func row(_ overrides: [String: Any] = [:]) -> [String: Any] {
        let base: [String: Any] = [
            "title": "Beispiel - Der Film - Spielfilm, Deutschland 2023", "duration": 5400,
            "channel": "3Sat", "url_website": page, "description": "Inhalt",
            "url_video_hd": video, "url_video": video, "url_video_low": "https://rodlzdf-a.akamaihd.net/low.mp4"
        ]
        return base.merging(overrides) { _, value in value }
    }

    private func response(_ rows: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["result": ["results": rows]])
    }

    func testHomeFiltersAlternateAudioBeforeDedupAndCachesVariants() async throws {
        let data = try response([
            row(["title": "Beispiel (Audiodeskription)"]), row(["title": "Beispiel (Englisch)"]), row(), row()
        ])
        var calls = 0
        let source = ZDFFilmSource { request in
            calls += 1
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.host, "mediathekviewweb.de")
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
            let query = (body?["queries"] as? [[String: Any]])?.first
            XCTAssertEqual(query?["fields"] as? [String], ["topic"])
            XCTAssertEqual(query?["query"] as? String, "Spielfilm")
            XCTAssertEqual(body?["future"] as? Bool, false)
            XCTAssertEqual(body?["duration_min"] as? Int, 3600)
            return data
        }
        let titles = try await source.films(query: nil)
        XCTAssertEqual(titles.count, 1)
        let film = try XCTUnwrap(titles.first)
        XCTAssertEqual(film.name, "Beispiel - Der Film")
        XCTAssertEqual(film.sourceHref, page)
        XCTAssertEqual(film.filmChannel, "3sat")
        XCTAssertEqual(film.year, "2023")
        XCTAssertEqual(film.durationMinutes, 90)
        XCTAssertEqual(film.moduleID, GermanFilmCatalog.moduleID)
        let streams = try await source.streams(for: film)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(streams.count, 2)
        XCTAssertEqual(streams.first?.url.absoluteString, video)
        XCTAssertTrue(streams.allSatisfy { $0.audioLanguage == "de" && $0.expiresAt != nil })
    }

    func testColdStartResolvesOnlyExactBroadcasterPage() async throws {
        let href = "https://www.zdf.de/video/filme/beispiel-movie-100/beispiel-100"
        let title = CatalogTitle(id: href, remoteID: 0, kind: .movie, name: "Beispiel",
                                 sourceHref: href, moduleID: GermanFilmCatalog.moduleID)
        let other = row(["title": "Beispiel"])
        let selected = row(["title": "Beispiel", "channel": "ZDFneo", "url_website": href,
                            "url_video_hd": "", "url_video": "https://nrodlzdf-a.akamaihd.net/de/zdf/test.mp4"])
        let data = try response([other, selected])
        let source = ZDFFilmSource { request in
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
            let query = (body?["queries"] as? [[String: Any]])?.first
            XCTAssertEqual(query?["fields"] as? [String], ["title"])
            XCTAssertEqual(query?["query"] as? String, "Beispiel")
            return data
        }
        let streams = try await source.streams(for: title)
        XCTAssertEqual(streams.first?.url.lastPathComponent, "test.mp4")
        let missing = try response([other])
        let noMatch = try await ZDFFilmSource { _ in missing }.streams(for: title)
        XCTAssertTrue(noMatch.isEmpty)
    }

    func testRejectsClipsEpisodesAndUntrustedURLs() async throws {
        let data = try response([
            row(["duration": 60]), row(["title": "Beispiel Trailer"]), row(["title": "Beispiel (S04/E03)"]),
            row(["title": "Beispiel (OV)"]), row(["title": "Beispiel (OmU)"]), row(["channel": "Sonstiges"]),
            row(["url_video_hd": "https://nrodlzdf-a.akamaihd.net.evil.example/a.mp4",
                 "url_video": "http://rodlzdf-a.akamaihd.net/a.mp4",
                 "url_video_low": "https://rodlzdf-a.akamaihd.net/test_a3a4_low.mp4"])
        ])
        let films = try await ZDFFilmSource { _ in data }.films(query: "Beispiel")
        XCTAssertTrue(films.isEmpty)
        XCTAssertTrue(ZDFFilmSource.accepts("https://www.zdf.de/filme/beispiel-movie-100"))
        XCTAssertFalse(ZDFFilmSource.accepts("https://www.zdf.de/video/serien/beispiel"))
        XCTAssertFalse(ZDFFilmSource.accepts("https://www.zdf.de.example/filme/beispiel"))
        XCTAssertFalse(ZDFFilmSource.accepts("https://www.zdf.de@evil.example/filme/beispiel"))
        XCTAssertFalse(ZDFFilmSource.accepts("http://www.3sat.de/film/spielfilm/beispiel.html"))
    }

    func testPosterOnlyAcceptsBroadcasterAssets() {
        let image = "https://www.3sat.de/assets/test~1280x720?cb=123"
        XCTAssertEqual(ZDFFilmSource.imageURL(in: #"<meta property="og:image" content="\#(image)"/>"#), image)
        XCTAssertNil(ZDFFilmSource.imageURL(in: #"<meta property="og:image" content="https://evil.example/x"/>"#))
    }
}

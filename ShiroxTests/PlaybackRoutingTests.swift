import XCTest
import AVFoundation
#if os(iOS)
import SwiftUI
import UIKit
import WebKit
#endif
@testable import Shirox

/// Tests for where a transport command actually goes, and what the system player controls
/// are told about it.
///
/// TWO REPORTED BUGS LIVE HERE.
///
/// 1. "When the next episode is played the app plays it on the phone, not on the TV."
///    `swapStream` was unconditionally local — it called `replaceCurrentItem` and then
///    `player.rate = speed` with no idea a cast was in progress. So the phone started playing
///    episode 2 out loud while the Chromecast sat on the finished episode 1.
///
/// 2. "Play/pause doesn't work as expected and sometimes doesn't affect Control Center."
///    Part of that is routing: while casting, the remote commands drove the *local* player,
///    which is deliberately parked and silent during a cast, so the TV ignored them entirely.
///    Now Playing had the same problem in reverse — it published the local player's rate and
///    clock, so Control Center showed "paused, 0:00" over a movie the TV was happily playing.
final class PlaybackRoutingTests: XCTestCase {
    func testFilmPortalsPreferExactAndDirectMatches() throws {
        func film(_ name: String, _ id: String, _ channel: String) -> CatalogTitle {
            CatalogTitle(id: id, remoteID: 0, kind: .movie, name: name,
                         sourceHref: id, moduleID: GermanFilmCatalog.moduleID, filmChannel: channel)
        }
        let first = film("Drei Städte", "nk", "Netzkino")
        let similar = film("Drei Städte im Winter", "two", "dailyme")
        let second = film("Drei Städte", "dm", "dailyme")
        let result = GermanFilmCatalog.merge([similar, first, second, first], query: "drei städte")
        XCTAssertEqual(result.map(\.id), ["dm", "nk", "two"])
    }

    func testFreeFilmPageDoesNotAcceptAnotherPackageOrMovie() throws {
        let href = "https://www.justwatch.com/de/Film/Twixt-Virginias-Geheimnis"
        let title = CatalogTitle(id: href, remoteID: 0, kind: .movie, name: "Twixt",
                                 sourceHref: href, moduleID: GermanFilmCatalog.moduleID,
                                 filmChannel: "JustWatch TV Free", durationMinutes: 88)
        let page = FilmPortalPage(title: title, playerURL: try XCTUnwrap(URL(string: href + "?package=jwt")))
        XCTAssertTrue(page.accepts(page.playerURL))
        XCTAssertTrue(page.accepts(try XCTUnwrap(URL(string: href))))
        XCTAssertFalse(page.accepts(try XCTUnwrap(URL(string: href + "?package=plus"))))
        XCTAssertFalse(page.accepts(try XCTUnwrap(URL(string: href + "-2"))))
        let item = try XCTUnwrap(page.progress(id: UUID(), seconds: 456, duration: 5295))
        XCTAssertEqual(GermanFilmCatalog.title(for: item)?.filmChannel, "JustWatch TV Free")
        XCTAssertEqual(page.position(item), 456)
    }

    func testFilmPortalNeverRecordsTrailersOrAnotherMovie() throws {
        let href = "https://www.dailyme.de/content/show/123-beispiel/"
        let player = try XCTUnwrap(URL(string: "https://www.dailyme.de/content/player/123-beispiel/456-beispiel"))
        let title = CatalogTitle(id: href, remoteID: 0, kind: .movie, name: "Beispiel",
                                 sourceHref: href, moduleID: GermanFilmCatalog.moduleID,
                                 filmChannel: "dailyme", durationMinutes: 90)
        let page = FilmPortalPage(title: title, playerURL: player)
        XCTAssertTrue(page.accepts(player))
        XCTAssertFalse(page.accepts(try XCTUnwrap(URL(string: "https://www.dailyme.de/content/player/123-beispiel/457-other"))))
        XCTAssertFalse(page.accepts(try XCTUnwrap(URL(string: "https://example.org/content/player/123-beispiel/456-beispiel"))))
        XCTAssertNil(page.progress(id: UUID(), seconds: 12, duration: 30))
        XCTAssertNil(page.progress(id: UUID(), seconds: 15, duration: 3300))
        XCTAssertNil(page.progress(id: UUID(), seconds: .nan, duration: 5400))
        let item = try XCTUnwrap(page.progress(id: UUID(), seconds: 556, duration: 5400))
        XCTAssertEqual(page.position(item), 556)
        XCTAssertTrue(item.streamUrl.isEmpty)
        XCTAssertEqual(item.detailHref, href)
        XCTAssertEqual(item.sourceReferenceOnly, true)
        XCTAssertEqual(GermanFilmCatalog.title(for: item)?.id, href)
        let other = "https://www.netzkino.de/details/beispiel"
        let alt = FilmPortalPage(title: CatalogTitle(id: other, remoteID: 0, kind: .movie, name: title.name,
            sourceHref: other, moduleID: GermanFilmCatalog.moduleID), playerURL: try XCTUnwrap(URL(string: other)))
        XCTAssertTrue(alt.accepts(alt.playerURL))
        XCTAssertNil(alt.position(item))
    }

    @MainActor func testSourceRefreshPreservesArtworkAndLastSuccessfulRows() throws {
        let catalog = SourceCatalog()
        var title = CatalogTitle(id: "source-id", remoteID: 0, kind: .series, name: "Serie",
                                 poster: "poster", backdrop: "hero", synopsis: "Inhalt")
        catalog.publish([title], kind: .series)
        catalog.publish([], kind: .series)
        XCTAssertEqual(catalog.rows.first?.titles.first?.name, "Serie")
        XCTAssertEqual(catalog.errors.count, 1)
        title.poster = ""; title.backdrop = nil; title.synopsis = "Aktuell"
        catalog.publish([title, title], kind: .series)
        let row = try XCTUnwrap(catalog.rows.first)
        XCTAssertEqual(row.titles.count, 1)
        XCTAssertEqual(row.titles.first?.poster, "poster")
        XCTAssertEqual(row.titles.first?.backdrop, "hero")
        XCTAssertEqual(row.titles.first?.synopsis, "Aktuell")
    }

    func testBufferingCannotMoveTheLastCheckpointOrOverwriteResume() {
        var saved = 845.0
        func check(_ position: Double, pending: Double? = nil, periodic: Bool = true) -> Double? {
            PlaybackRouting.checkpoint(position: position, duration: 1422,
                lastSaved: saved, pendingResume: pending, periodic: periodic)
        }
        for sample in [0, 0.1, 0, Double.nan, Double.infinity] {
            if let value = check(sample) { saved = value }
        }
        XCTAssertEqual(saved, 845)
        XCTAssertEqual(PlaybackRouting.recoveryPosition(position: 0, lastSaved: saved, pendingResume: nil), 845)
        XCTAssertEqual(PlaybackRouting.recoveryPosition(position: 0, lastSaved: saved, pendingResume: 940), 940)
        XCTAssertNil(check(2, pending: 845, periodic: false))
        XCTAssertNil(check(849))
        XCTAssertEqual(check(849, periodic: false), 849)
        XCTAssertEqual(check(50), 50)
    }

    func testNextAndRecoveryPreferGermanToAMatchingHostOrSubtitleFlag() throws {
        let url = try XCTUnwrap(URL(string: "https://media.example/streams"))
        let current = StreamResult(title: "A", url: url, headers: [:], audioLanguage: "de")
        let sub = StreamResult(title: "A", url: url.appendingPathComponent("sub"), headers: [:],
                               audioLanguage: "ja", subtitleLanguage: "de", isHardsub: true)
        let dubbed = StreamResult(title: "B", url: url.appendingPathComponent("dub"), headers: [:], audioLanguage: "de")
        let english = StreamResult(title: "A", url: url.appendingPathComponent("en"), headers: [:],
                                   audioLanguage: "ja", subtitleLanguage: "en", isHardsub: true)
        for recovering in [true, false] {
            XCTAssertEqual(PlaybackLanguagePolicy.preferredStream(in: [sub, dubbed], current: current, recovering: recovering)?.url, dubbed.url)
            XCTAssertEqual(PlaybackLanguagePolicy.preferredStream(in: [english, sub], current: current, recovering: recovering)?.url, sub.url)
        }
        XCTAssertFalse(PlaybackLanguagePolicy.needsBackfill(dubbed, availableCount: 1))
        XCTAssertFalse(PlaybackLanguagePolicy.needsBackfill(sub, availableCount: 1))
        XCTAssertTrue(PlaybackLanguagePolicy.needsBackfill(StreamResult(title: "old", url: url, headers: [:]), availableCount: 1))
        XCTAssertNil(PlaybackLanguagePolicy.preferredStream(in: [], current: current))
    }

    func testSubtitleSelectionRespectsVerifiedFallbackAndNeverCarriesAnOldTrack() throws {
        let url = try XCTUnwrap(URL(string: "https://media.example/1"))
        let de = SubtitleTrack(title: "Deutsch", url: url.appendingPathComponent("de"), headers: [:])
        let en = SubtitleTrack(title: "English", url: url.appendingPathComponent("en"), headers: [:])
        var stream = StreamResult(title: "B", url: url, headers: [:])
        XCTAssertEqual(PlaybackLanguagePolicy.defaultTrack(stream: stream, tracks: [en, de]), de)
        stream.isHardsub = true
        XCTAssertNil(PlaybackLanguagePolicy.defaultTrack(stream: stream, tracks: [en, de]))
        let verified = StreamResult(title: "A", url: url, headers: [:], subtitle: en.url.absoluteString)
        XCTAssertEqual(PlaybackLanguagePolicy.defaultTrack(stream: verified, tracks: [de, en]), en)
        XCTAssertNil(PlaybackLanguagePolicy.defaultTrack(stream: verified, tracks: [de]))
    }

    func testOfflineResumeAndNextNeverTakeTheSameNumberInAnotherSeason() {
        let show = "https://serienstream.to/serie/example"
        func file(season: Int, number: Int) -> DownloadItem {
            DownloadItem(id: UUID(), mediaTitle: "Example", episodeNumber: number, episodeTitle: nil,
                imageUrl: "", aniListID: nil, moduleId: "test", detailHref: show,
                episodeHref: "\(show)/staffel-\(season)/episode-\(number)", streamTitle: "A",
                streamURL: nil, headers: [:], subtitleURL: nil, subtitleHeaders: nil, state: .completed,
                progress: 1, error: nil, fileName: "file", relativeSubtitlePath: nil, createdAt: .now,
                completedAt: nil, taskIdentifier: nil)
        }
        let first = file(season: 1, number: 2)
        let second = file(season: 2, number: 2)
        let alias = "https://s.to/serie/stream/example/staffel-2/episode-2"
        func match(_ items: [DownloadItem], href: String? = nil, following: String? = nil) -> UUID? {
            DownloadEpisodeMatch.find(in: items, mediaTitle: "Example", episodeNumber: 2, aniListID: nil,
                                      moduleId: "test", episodeHref: href, following: following)?.id
        }
        XCTAssertEqual(match([first, second], href: alias), second.id)
        XCTAssertNil(match([first], href: alias))
        XCTAssertNil(match([first, second]))
        XCTAssertEqual(match([first]), first.id)
        XCTAssertEqual(match([first, second], following: show + "/staffel-2/episode-1"), second.id)
        XCTAssertNil(match([first], following: show + "/staffel-2/episode-1"))
        XCTAssertNil(match([first, second], following: show + "-other/staffel-2/episode-1"))
    }

    @MainActor func testAniSkipFillsMissingChaptersFromNearbyCutsWithoutTrustingThemForAutomaticSeek() async throws {
        let exact = Data("""
            {"found": true, "results": [
              {"skipType": "op", "episodeLength": 1296, "interval": {"startTime": 42, "endTime": 132}}
            ]}
            """.utf8)
        let alternate = Data("""
            {"found": true, "results": [
              {"skipType": "op", "episodeLength": 1296, "interval": {"startTime": 6, "endTime": 96}},
              {"skipType": "ed", "episodeLength": 1296, "interval": {"startTime": 509, "endTime": 599}},
              {"skipType": "ed", "episodeLength": 1296, "interval": {"startTime": 1250, "endTime": 1297}},
              {"skipType": "mixed-ed", "episodeLength": 1300, "interval": {"startTime": 1202, "endTime": 1294}}
            ]}
            """.utf8)
        var requests: [Double] = []

        var opening: SkipSegments?
        let resolved = await SkipTimestampsService.resolveAniSkipSegments(playbackDuration: 1296, onOpening: { opening = $0 }) { length in
            if length == 0 {
                XCTAssertEqual(opening?.intro?.startMs, 42_000)
                XCTAssertNil(opening?.credits)
                XCTAssertEqual(opening?.isDurationVerified, true)
            }
            requests.append(length)
            return length == 0 ? alternate : exact
        }
        let chapters = try XCTUnwrap(resolved)

        XCTAssertEqual(requests, [1296, 0])
        XCTAssertEqual(chapters.intro?.startMs, 42_000)
        XCTAssertEqual(chapters.credits?.startMs, 1_202_000)
        XCTAssertTrue(chapters.autoSkipIntro)
        XCTAssertFalse(chapters.autoNextCredits)
        XCTAssertTrue(chapters.isDurationVerified)
    }

    @MainActor func testEpisodeResumeRespectsConfiguredCompletionPercentage() {
        let defaults = UserDefaults.standard
        let key = "watchedPercentage"
        let previous = defaults.object(forKey: key)
        defer { defaults.set(previous, forKey: key) }

        let saved = ContinueWatchingItem(id: UUID(), mediaTitle: "Fixture", episodeNumber: 1,
            episodeTitle: nil, imageUrl: "", streamUrl: "https://media.example/episode.m3u8", headers: nil,
            subtitle: nil, streamTitle: nil, aniListID: nil, malID: nil, moduleId: "fixture",
            detailHref: nil, watchedSeconds: 970, totalSeconds: 1_000, lastWatchedAt: .now)
        let progress = EpisodePlaybackProgress(saved)

        defaults.set(100.0, forKey: key)
        XCTAssertEqual(progress.resumeSeconds, 970)
        defaults.set(97.0, forKey: key)
        XCTAssertNil(progress.resumeSeconds)
    }

    @MainActor func testSourceLookupPreservesVerificationAndNetworkErrors() throws {
        XCTAssertThrowsError(try ModuleJSRunner.decodeSourceRows("{\"items\":[],\"blockedReason\":\"website_verification_required\"}")) { error in
            XCTAssertTrue(error is ModuleStreamResolutionError)
        }
        XCTAssertThrowsError(try ModuleJSRunner.decodeSourceRows("{\"items\":[],\"errorCode\":\"source_unavailable\"}")) { error in
            XCTAssertTrue(error is SourceRequestError)
        }
        XCTAssertTrue(try ModuleJSRunner.decodeSourceRows("[]").isEmpty)
    }
    func testRemoteDemoClipsCannotStandInForAnEpisode() {
        XCTAssertTrue(StreamPreflight.isPreviewURL(URL(string:"https://test-videos.co.uk/bigbuckbunny/mp4-h264.mp4")!))
        XCTAssertFalse(StreamPreflight.isEpisodeLength(10))
        XCTAssertFalse(StreamPreflight.isEpisodeLength(.nan))
        XCTAssertTrue(StreamPreflight.isEpisodeLength(1200))
    }
    func testProviderNewTabReusesCaptureButHosterPopupsAreNotFollowed() {
        let player = URL(string:"https://voe.sx/e/example")!
        XCTAssertTrue(SourceCatalogRouting.canFollowPlayerWindow(from: URL(string:"https://serienstream.to/r?t=opaque"), to: player))
        XCTAssertFalse(SourceCatalogRouting.canFollowPlayerWindow(from: URL(string:"https://serienstream.to/serie/dexter"), to: URL(string:"https://ads.example/popup")!))
        XCTAssertFalse(SourceCatalogRouting.canFollowPlayerWindow(from: player, to: URL(string:"https://ads.example/popup")!))
        XCTAssertFalse(SourceCatalogRouting.canFollowPlayerWindow(from: URL(string:"https://serienstream.to/r"), to: URL(string:"https://127.0.0.1/private")!))
    }
    func testAnimeAndSeriesNeverUseEachOthersCatalogue() {
        XCTAssertTrue(SourceCatalogRouting.accepts("https://aniworld.to/anime/stream/spy-x-family", kind: .anime))
        XCTAssertFalse(SourceCatalogRouting.accepts("https://aniworld.to/anime/stream/spy-x-family", kind: .series))
        XCTAssertTrue(SourceCatalogRouting.accepts("https://serienstream.cx/serie/dexter", kind: .series))
        XCTAssertFalse(SourceCatalogRouting.accepts("https://serienstream.to/serie/dexter", kind: .anime))
        XCTAssertTrue(DetailViewModel.isSeriesSource("https://serienstream.cx/serie/dexter"))
        XCTAssertFalse(SourceCatalogRouting.accepts("https://aniworld.to.evil.example/anime/stream/test", kind: .anime))
    }

    @MainActor func testLiveAniWorldPlaybackProbe() async throws {
        guard ProcessInfo.processInfo.environment["SHIROX_LIVE_SOURCE_PROBE"] == "1" else {
            throw XCTSkip("Live provider probe is opt-in; fixture tests are not evidence of live playback.")
        }
        let started = Date()
        let module = try XCTUnwrap(BundledUnifiedSource.module)
        let runner = ModuleJSRunner(); runner.allowsVerificationPrompt = false; try await runner.load(module: module)
        let streams = try await PlaybackDeadline.run(seconds: 90) {
            try await runner.fetchStreams(episodeUrl: "https://aniworld.to/anime/stream/spy-x-family/staffel-1/episode-1")
        }
        XCTAssertFalse(streams.isEmpty, "The real source did not return a preflight-verified stream.")
        XCTAssertTrue(streams.contains { PlaybackLanguagePolicy.priority($0) == 0 }, "Known German episode must keep German audio before subtitle fallbacks.")
        print("LIVE_ANIWORLD_PREFLIGHT streams=\(streams.count) german=\(streams.contains { PlaybackLanguagePolicy.priority($0) == 0 })")
        try await verifyLivePlayer(streams, source: "ANIWORLD")
        print("LIVE_ANIWORLD_TOTAL_SECONDS=\(Date().timeIntervalSince(started))")
    }
    @MainActor func testLiveSerienStreamVerificationDeadlineDiagnostic() async throws {
        guard ProcessInfo.processInfo.environment["SHIROX_LIVE_SOURCE_PROBE"] == "1" else { throw XCTSkip("Live source diagnostic") }
        let monitor = NetworkFetchMonitor()
        let started = Date()
        #if os(iOS)
        let snapshotTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled,
                  let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                    .flatMap({ $0.windows }).first(where: { $0.isKeyWindow }) else { return }
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            if let data = image.pngData(), let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                try? data.write(to: directory.appendingPathComponent("website-gate-ios.png"))
            }
        }
        defer { snapshotTask.cancel() }
        #endif
        let result: [String: Any] = await withCheckedContinuation { continuation in
            monitor.startMonitoring(urlString: "https://serienstream.to/serie/dexter-wiedererwachen/staffel-1/episode-1",
                options: NetworkFetchOptions(timeoutSeconds: 45, returnHTML: true,
                    clickSelectors: ["[data-provider-name=\"VOE\"][data-language-id=\"1\"]"],
                    waitForSelectors: ["[data-provider-name=\"VOE\"][data-language-id=\"1\"]"], maxWaitTime: 3), showsBrowser: true) { value in
                continuation.resume(returning: value)
            }
        }
        print("LIVE_SERIENSTREAM_VISIBLE_GATE seconds=\(Date().timeIntervalSince(started)) response=\(result["verificationResponsePresent"] ?? false) continued=\(result["verifiedContinuationClicked"] ?? false) errorCode=\(result["verificationErrorCode"] ?? "none") playerPayload=\((result["playerHTML"] as? String)?.isEmpty == false)")
    }

    @MainActor func testLiveSerienStreamPlaybackProbe() async throws {
        guard ProcessInfo.processInfo.environment["SHIROX_LIVE_SOURCE_PROBE"] == "1" else {
            throw XCTSkip("Live provider probe is opt-in.")
        }
        let module = try XCTUnwrap(BundledUnifiedSource.module)
        let runner = ModuleJSRunner(); runner.allowsVerificationPrompt = false; try await runner.load(module: module)
        do {
            let rows = try await PlaybackDeadline.run(seconds: 15) { try await runner.sourceCatalog(kind: .series) }
            print("LIVE_SERIENSTREAM_HOME titles=\(rows.count)")
        } catch { print("LIVE_SERIENSTREAM_HOME error=\(error.localizedDescription)") }

        let streams: [StreamResult] = try await PlaybackDeadline.run(seconds: 100) {
            let matches = try await runner.search(keyword: "Dexter: Resurrection", kind: .series)
            let match = try XCTUnwrap(matches.first { CatalogModuleTitleMatch.matches(candidateTitle: $0.title, requestedTitle: "Dexter: Resurrection") || CatalogModuleTitleMatch.matches(candidateTitle: $0.title, requestedTitle: "Dexter: Wiedererwachen") })
            XCTAssertTrue(SourceCatalogRouting.accepts(match.href, kind: .series))
            let episodes = try await runner.fetchEpisodes(url: match.href, season: 1)
            let episode = try XCTUnwrap(ModuleSeasonRouting.exactEpisode(episodes, season: 1, episode: 1))
            return try await runner.fetchStreams(episodeUrl: episode.href)
        }
        try await verifyLivePlayer(streams, source: "SERIENSTREAM")
    }

    @MainActor private func verifyLivePlayer(_ streams: [StreamResult], source: String) async throws {
        XCTAssertFalse(streams.isEmpty)
        var diagnostics: [String] = []
        for stream in streams.prefix(3) {
            let asset = AVURLAsset(url: stream.url, options: ["AVURLAssetHTTPHeaderFieldsKey": stream.headers])
            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = 0
            let player = AVPlayer(playerItem: item)
            // Match the app: remote HLS waits for a buffer instead of pausing
            // permanently if play() precedes the first downloaded segment.
            player.automaticallyWaitsToMinimizeStalling = true
            let layer = AVPlayerLayer(player: player)
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = scene.coordinateSpace.bounds
            let controller = UIViewController(); window.rootViewController = controller
            layer.frame = window.bounds; controller.view.layer.addSublayer(layer)
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            #endif
            defer { player.pause(); player.replaceCurrentItem(with:nil); layer.removeFromSuperlayer() }
            player.play()
            let deadline = Date().addingTimeInterval(45)
            while Date() < deadline {
                if item.status == .failed { break }
                if player.currentTime().seconds >= 2 && layer.isReadyForDisplay && item.duration.seconds >= 600 && item.duration.seconds.isFinite {
                    let audio = item.tracks.filter { $0.assetTrack?.mediaType == .audio }.count
                    XCTAssertGreaterThan(audio,0,"Playing media must include an audio track.")
                    print("LIVE_\(source)_PLAYBACK seconds=\(player.currentTime().seconds) duration=\(item.duration.seconds) videoReady=\(layer.isReadyForDisplay) audioTracks=\(audio)")
                    return
                }
                try await Task.sleep(nanoseconds: 200_000_000)
            }
            let errorCodes = item.errorLog()?.events.map { "\($0.errorDomain):\($0.errorStatusCode)" }.joined(separator:",") ?? "none"
            let entry = "candidate=\(stream.title) host=\(stream.url.host ?? "unknown") status=\(item.status.rawValue) control=\(player.timeControlStatus.rawValue) waiting=\(player.reasonForWaitingToPlay?.rawValue ?? "none") seconds=\(player.currentTime().seconds) duration=\(item.duration.seconds) videoReady=\(layer.isReadyForDisplay) errors=\(errorCodes)"
            diagnostics.append(entry); print("LIVE_\(source)_DIAGNOSTIC \(entry)")
        }
        XCTFail("No candidate rendered video and advanced: " + diagnostics.joined(separator:"; "))
    }

    func testRemoteResumeKeepsEpisodeAndPositionWithoutPersistingSignedMedia() throws {
        var item = ContinueWatchingItem(id:UUID(), mediaTitle:"Dexter", episodeNumber:6,
            episodeTitle:nil, imageUrl:"", streamUrl:"", headers:nil, subtitle:nil,
            streamTitle:nil, aniListID:nil, malID:nil, moduleId:"fixture-module",
            detailHref:"https://serienstream.to/serie/dexter", episodeHref:"https://serienstream.to/serie/dexter/staffel-2/episode-6",
            watchedSeconds:45, totalSeconds:1200, totalEpisodes:10, availableEpisodes:6, isAiring:true,
            lastWatchedAt:Date(), thumbnailUrl:nil)
        item.sourceReferenceOnly=true; item.sourceSeason=2; item.sourceEpisode=6
        let data=try JSONEncoder().encode(item)
        let restored=try JSONDecoder().decode(ContinueWatchingItem.self,from:data)
        XCTAssertFalse(restored.isPlaceholder)
        XCTAssertEqual(restored.watchedSeconds,45)
        XCTAssertEqual(restored.sourceSeason,2)
        XCTAssertEqual(restored.sourceEpisode,6)
        XCTAssertEqual(restored.streamUrl,"")
        XCTAssertNil(restored.headers)
        XCTAssertFalse(String(decoding:data,as:UTF8.self).contains(".m3u8"))
    }
    func testHLSPreflightRequiresMediaAndReachableSubtitle() async throws {
        let stream = StreamResult(title: "Fixture", url: URL(string: "https://media.example/master.m3u8")!, headers: [:],
                                  subtitle: "https://media.example/de.vtt", audioLanguage: "ja", subtitleLanguage: "de")
        let reader: StreamPreflight.Reader = { url, _ in
            let content: Data
            switch url.lastPathComponent {
            case "master.m3u8": content = Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900000\nmedia.m3u8\n".utf8)
            case "media.m3u8": content = Data("#EXTM3U\n#EXTINF:10,\nsegment.ts\n".utf8)
            case "de.vtt": content = Data("WEBVTT\n\n00:00:00.000 --> 00:00:01.000\nHallo".utf8)
            default: content = Data(repeating: 0x47, count: 188)
            }
            return (content, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let valid = try await StreamPreflight.check(stream, reader: reader)
        XCTAssertTrue(valid)
        let failedSubtitle: StreamPreflight.Reader = { url, headers in
            if url.pathExtension == "vtt" {
                return (Data("Forbidden".utf8), HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)!)
            }
            return try await reader(url, headers)
        }
        let invalid = try await StreamPreflight.check(stream, reader: failedSubtitle)
        XCTAssertFalse(invalid)
    }

    func testCrossHostPlaylistDoesNotForwardCredentials() {
        let original = URL(string: "https://a.example/master.m3u8")!
        let other = URL(string: "https://b.example/video.ts")!
        let headers = StreamPreflight.scopedHeaders(["Cookie":"private", "Authorization":"private", "Referer":"https://source.example/"], from: original, to: other)
        XCTAssertNil(headers["Cookie"])
        XCTAssertNil(headers["Authorization"])
        XCTAssertEqual(headers["Referer"], "https://source.example/")
    }

    func testEnglishSubtitleCanReplaceAnUnreachableGermanTrack() {
        let url = URL(string: "https://media.example/video.m3u8")!
        let german = SubtitleTrack(title: "Deutsch", url: URL(string:"https://media.example/de.vtt")!, headers:[:], language:"de")
        let english = SubtitleTrack(title: "English", url: URL(string:"https://media.example/en.vtt")!, headers:[:], language:"en")
        let stream = StreamResult(title:"Fixture", url:url, headers:[:], allSubtitles:[german,english], audioLanguage:"ja")
        let fallback = PlaybackLanguagePolicy.prepare(stream, preferredSubtitleLanguage:"en")
        XCTAssertEqual(fallback.subtitleLanguage,"en")
        XCTAssertEqual(PlaybackLanguagePolicy.prepare(fallback).subtitleLanguage,"en")
    }

    #if os(iOS)
    @MainActor func testCatalogueDetailVisualSnapshot() async throws {
        let title = CatalogTitle(id:"fixture-series", remoteID:1, kind:.series, name:"Serienvorschau", synopsis:"Deutsche Beschreibung für die visuelle Prüfung der neuen Detailseite.", year:"2026")
        let manager = ContinueWatchingManager.shared
        let original = try XCTUnwrap(ProgressBackupSection().export())
        defer { manager.restore(items: original.continueWatching, watchedKeys: original.watchedKeys,
            watchedHrefKeys: original.watchedHrefKeys, episodeProgress: original.episodeProgress ?? [:]) }
        var saved = ContinueWatchingItem(id: UUID(), mediaTitle: title.name, episodeNumber: 13, episodeTitle: nil,
            imageUrl: "", streamUrl: "", headers: nil, subtitle: nil, streamTitle: "VOE",
            aniListID: nil, malID: nil, moduleId: "fixture", detailHref: "https://serienstream.to/serie/preview",
            episodeHref: "https://serienstream.to/serie/preview/staffel-2/episode-3",
            watchedSeconds: 840, totalSeconds: 3600, lastWatchedAt: .now)
        saved.sourceReferenceOnly = true; saved.sourceSeason = 2; saved.sourceEpisode = 3
        manager.save(saved)
        for size in [CGSize(width:390,height:844), CGSize(width:500,height:768), CGSize(width:1024,height:768)] {
            let controller = UIHostingController(rootView: NavigationStack { CatalogDetailScreen(title:title) }
                .environment(\.horizontalSizeClass, size.width < 600 ? .compact : .regular).preferredColorScheme(.dark))
            let window = UIWindow(frame:CGRect(origin:.zero,size:size))
            window.rootViewController=controller
            window.isHidden=false
            controller.view.frame=window.bounds
            controller.view.layoutIfNeeded()
            try await Task.sleep(nanoseconds:100_000_000)
            let image = UIGraphicsImageRenderer(size:size).image { _ in
                controller.view.drawHierarchy(in:controller.view.bounds,afterScreenUpdates:true)
            }
            XCTAssertEqual(image.size.width,size.width)
            let data = try XCTUnwrap(image.pngData())
            let name = size.width == 1024 ? "catalog-detail-ipad.png" : "catalog-detail-\(Int(size.width)).png"
            let path = FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent(name)
            try data.write(to:path)
            let attachment=XCTAttachment(image:image); attachment.name=name; attachment.lifetime = .keepAlways; add(attachment)
            window.isHidden=true; window.rootViewController=nil
        }
    }

    private var featureFilm: CatalogTitle {
        let href = "https://www.justwatch.com/de/Film/Avengers-The-Kang-Dynasty"
        return CatalogTitle(id: href, remoteID: 0, kind: .movie, name: "Avengers: Doomsday", year: "2026",
                            sourceHref: href, moduleID: GermanFilmCatalog.moduleID,
                            filmChannel: JustWatchFilmSource.listingChannel, durationMinutes: 152)
    }

    @MainActor func testAutomaticFilmStartUsesGermanTrackAndRejectsTrailerInWebKit() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let browser = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        defer { browser.stopLoading() }
        let base = try XCTUnwrap(URL(string: "https://kinox.fans/"))
        let html = """
            <a href="/11-film.html">Avengers: Doomsday (2026)</a>
            <a style="display:none" href="/22-film.html">Avengers: Doomsday (2026)</a>
            <a href="/33-film.html">Doomsday (2008)</a>
            <a href="https://example.org/11-film.html">Avengers: Doomsday (2026)</a>
            """
        browser.loadHTMLString(html, baseURL: base)
        var rows: [[String]] = []
        for _ in 0..<80 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if let visible = try? await browser.evaluateJavaScript(FilmPlaybackScripts.visibleTitles) as? [[String]],
               !visible.isEmpty { rows = visible; break }
        }
        let pages = KinoXFilmSearch.candidates(rows, for: featureFilm)
        XCTAssertEqual(pages.map(\.title.id), ["https://kinox.fans/11-film.html"])
        let limits = try XCTUnwrap(pages.first).runtimeRange

        // Simulate the video DOM only. No movie or third-party media is loaded.
        let fixture = """
            const v = { paused:true, duration:seconds, currentTime:0, readyState:3,
                audioTracks:languages.map(language => ({language,enabled:false})),
                getClientRects:()=>[1],getAttribute:()=>null,scrollIntoView:()=>{},
                pause(){ this.paused=true; },async play(){ this.paused=false; this.currentTime=1; }};
            const document = { querySelectorAll: selector => selector === "video" ? [v] : [] };
            const status = await (async () => {
                \(FilmPlaybackScripts.startMovie)
            })();
            return [status, v.audioTracks.find(t => t.enabled)?.language || "-", v.paused ? "paused" : "started"];
            """
        let response = try await FilmPlaybackScripts.run("return await Promise.resolve(language);", on: browser,
            arguments: ["language": "en"], as: String.self)
        XCTAssertEqual(response, "en")
        let cases: [(Int, [String], Bool, [String])] = [
            (9120, ["en","de"], false, ["de","de","started"]),
            (9120, ["de","en"], true, ["de","de","started"]),
            (9120, ["en"], true, ["defer-en","-","paused"]),
            (9120, ["en-US"], false, ["en","en-US","started"]),
            (9120, ["fr"], false, ["foreign","-","paused"]),
            (8500, ["en","de"], false, ["de","de","started"]),
            (8500, ["en"], false, ["en","en","started"]),
            (8500, [], false, ["audio","-","paused"]),
            (8120, ["de"], false, ["runtime","-","paused"]),
            (120, ["de"], false, ["runtime","-","paused"])
        ]
        for (seconds, languages, deferEnglish, expected) in cases {
            let result = try await FilmPlaybackScripts.run(fixture, on: browser,
                arguments: ["seconds": seconds, "languages": languages, "minimum": limits.lowerBound,
                            "maximum": limits.upperBound, "deferEnglish": deferEnglish],
                as: [String].self)
            XCTAssertEqual(result, expected)
        }
    }

    @MainActor func testWebKitDecodesLocalVideoAndSwitchesToGerman() async throws {
        // Generated blue H.264 frames and two silent AAC tracks (eng default, deu).
        // The sparse final frames give it the duration of a shorter cut. No film data.
        let sample = try XCTUnwrap(Bundle(for: PlaybackRoutingTests.self)
            .url(forResource: "RuntimeSample", withExtension: "mp4"))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.copyItem(at: sample, to: directory.appendingPathComponent("sample.mp4"))
        let index = directory.appendingPathComponent("index.html")
        try Data(#"<video controls preload="none" playsinline width="320" height="180" src="sample.mp4"></video>"#.utf8)
            .write(to: index)
        let rows = [["Avengers: Doomsday (2026)", "https://kinox.fans/11-film.html"]]
        let page = try XCTUnwrap(KinoXFilmSearch.candidates(rows, for: featureFilm).first)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let controller = UIViewController()
        let browser = WKWebView(frame: window.bounds, configuration: config)
        controller.view.addSubview(browser)
        window.rootViewController = controller
        window.isHidden = false
        defer { browser.stopLoading(); window.isHidden = true; window.rootViewController = nil }
        browser.loadFileURL(index, allowingReadAccessTo: directory)
        var result = ""
        for _ in 0..<90 {
            try await Task.sleep(nanoseconds: 150_000_000)
            guard browser.url == index, !browser.isLoading else { continue }
            result = try await FilmPlaybackScripts.start(on: browser, page: page, deferEnglish: false)
            if result == "de" || result == "en" { break }
        }
        let probe = """
            const video = document.querySelector("video");
            return [video.currentTime, video.duration, video.videoWidth, video.paused ? 0 : 1,
                    Array.from(video.audioTracks).findIndex(track => track.enabled)];
            """
        let a = try await FilmPlaybackScripts.run(probe, on: browser, arguments: [:], as: [Double].self)
        try await Task.sleep(nanoseconds: 750_000_000)
        let b = try await FilmPlaybackScripts.run(probe, on: browser, arguments: [:], as: [Double].self)
        print("LOCAL_MP4 language=\(result) first=\(a) second=\(b)")
        XCTAssertEqual(result, "de")
        guard a.count == 5, b.count == 5 else { return XCTFail("Missing playback metrics") }
        XCTAssertEqual(b[1], 8500, accuracy: 1)
        XCTAssertEqual(b[2], 64)
        XCTAssertEqual(b[3], 1)
        XCTAssertEqual(b[4], 1, "The second audio track is German")
        XCTAssertGreaterThan(b[0], a[0])
        XCTAssertNotNil(page.progress(id: UUID(), seconds: b[0], duration: b[1]))
    }

    @MainActor func testLiveFilmPlaybackInApp() async throws {
        guard ProcessInfo.processInfo.environment["SHIROX_LIVE_FILM_PROBE"] == "1" else {
            throw XCTSkip("Live film check is opt-in.")
        }
        let movie = featureFilm
        let url = try XCTUnwrap(KinoXFilmSearch.request(for: movie))
        let state = CatalogAvailabilityStore.shared
        let previous = state.state(movie.id)
        state.set(id: movie.id, state: .unknown)
        let player = MovieLookupPlayer(title: movie, searchURL: url, saved: nil, englishBackup: nil, close: {})
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1024, height: 768))
        window.rootViewController = UIHostingController(rootView: player)
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil; state.set(id: movie.id, state: previous) }
        let started = Date()
        var first: Double?
        // The real player saves at most once per 12 s. Require two fresh samples,
        // not a successful HTTP response, a catalogue hit or an old history item.
        for _ in 0..<160 {
            try await Task.sleep(nanoseconds: 500_000_000)
            if state.state(movie.id) == .unavailable {
                throw XCTSkip("LIVE_FILM unavailable in the app. No playback verified. See FILM_LOOKUP.")
            }
            guard state.state(movie.id) == .played,
                  let item = ContinueWatchingManager.shared.latestItem(aniListID: nil, moduleId: movie.moduleID,
                      mediaTitle: movie.name, detailHref: movie.sourceHref),
                  item.lastWatchedAt >= started, item.detailHref == movie.sourceHref, item.filmYear == movie.year,
                  let audio = item.audioLanguage, ["de", "en"].contains(audio) else { continue }
            if let first, item.watchedSeconds > first + 1 {
                print("LIVE_FILM verified language=\(audio) seconds=\(first)->\(item.watchedSeconds) duration=\(item.totalSeconds)")
                return
            }
            if first == nil { first = item.watchedSeconds }
        }
        XCTFail("LIVE_FILM unable to verify advancing playback in the app.")
    }

    @MainActor func testGermanFilmDetailSnapshot() async throws {
        let title = CatalogTitle(id: "preview", remoteID: 0, kind: .movie, name: "Der letzte Sommertag",
            synopsis: "Zwei Freunde treffen sich nach vielen Jahren an einem kleinen See wieder.",
            year: "2025", sourceHref: "preview", moduleID: GermanFilmCatalog.moduleID,
            filmChannel: "dailyme", durationMinutes: 94)
        try await captureFilm(title, width: 1024, name: "catalog-detail-film-ipad.png")
    }

    @MainActor func testMovieListingSnapshots() async throws {
        let listing = CatalogTitle(id: "fixture-listing", remoteID: 0, kind: .movie, name: "Avengers: Doomsday",
            synopsis: "Vorschau der Filmseite mit einer deutschen Beschreibung und automatischer Quellenwahl.",
            year: "2026", sourceHref: "fixture-listing", moduleID: GermanFilmCatalog.moduleID,
            filmChannel: JustWatchFilmSource.listingChannel, durationMinutes: 152)
        for width in [390, 1024] {
            try await captureFilm(listing, width: CGFloat(width), name: "catalog-detail-listing-\(width).png")
        }
    }

    @MainActor private func captureFilm(_ title: CatalogTitle, width: CGFloat, name: String) async throws {
        let size = CGSize(width: width, height: width < 600 ? 844 : 768)
        let controller = UIHostingController(rootView: NavigationStack { CatalogDetailScreen(title: title) }
            .environment(\.horizontalSizeClass, width < 600 ? .compact : .regular).preferredColorScheme(.dark))
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 150_000_000)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
        }
        let path = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(name)
        try XCTUnwrap(image.pngData()).write(to: path)
    }

    @MainActor func testEpisodeProgressVisualSnapshot() async throws {
        let saved = ContinueWatchingItem(id: UUID(), mediaTitle: "Serienvorschau", episodeNumber: 3,
            episodeTitle: nil, imageUrl: "", streamUrl: "https://media.example/unused", headers: nil,
            subtitle: nil, streamTitle: "VOE", aniListID: nil, malID: nil, moduleId: "fixture",
            detailHref: nil, watchedSeconds: 840, totalSeconds: 3600, lastWatchedAt: .now)
        let record = EpisodePlaybackProgress(saved)
        for width in [CGFloat(390), CGFloat(1024)] {
            let size = CGSize(width: width, height: 680)
            let root = VStack(alignment: .leading, spacing: 20) {
                Text("Staffel 2 · Folge 3").font(.title.bold())
                ContinueWatchingCardDisplay(item: saved, info: ContinueWatchingCardInfo(saved))
                    .frame(width: 212)
                EpisodeProgressIndicator(record: record)
                EpisodeRowView(episode: EpisodeLink(number: 3, href: "fixture/episode-3"),
                    progress: record.fraction, progressDetail: record, onTap: {})
                ThumbnailEpisodeRow(number: 4, title: "Bereits angesehen", progress: 1, onTap: {})
            }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).preferredColorScheme(.dark)
            let controller = UIHostingController(rootView: root)
            let window = UIWindow(frame: CGRect(origin: .zero, size: size))
            window.rootViewController = controller; window.isHidden = false
            controller.view.frame = window.bounds; controller.view.layoutIfNeeded()
            try await Task.sleep(nanoseconds: 100_000_000)
            let image = UIGraphicsImageRenderer(size: size).image { _ in controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true) }
            let name = "catalog-detail-progress-\(Int(width)).png"
            let path = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(name)
            try XCTUnwrap(image.pngData()).write(to: path)
            let attachment = XCTAttachment(image: image); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
            window.isHidden = true; window.rootViewController = nil
        }
    }
    #endif
    func testLanguageOrderAndUnknownAudio() {
        let url = URL(string: "https://media.example/video.m3u8")!
        let german = StreamResult(title: "Hoster", url: url, headers: [:], audioLanguage: "de")
        let germanSub = StreamResult(title: "Hoster", url: url, headers: [:], subtitleLanguage: "de", isHardsub: true)
        let englishSub = StreamResult(title: "Hoster", url: url, headers: [:], subtitleLanguage: "en", isHardsub: true)
        XCTAssertEqual(PlaybackLanguagePolicy.priority(german), 0)
        XCTAssertEqual(PlaybackLanguagePolicy.priority(germanSub), 1)
        XCTAssertEqual(PlaybackLanguagePolicy.priority(englishSub), 2)
        XCTAssertNil(PlaybackLanguagePolicy.priority(StreamResult(title: "Hoster", url: url, headers: [:])))
    }

    func testPerStreamSubtitleMetadataAndAutomaticSelection() throws {
        let streams = parseStreamResults(from: ["streams": [[
            "streamUrl": "https://media.example/video.m3u8", "audioLanguage": "ja",
            "allSubtitles": [
                ["url": "https://media.example/en.vtt", "lang": "en", "label": "English"],
                ["url": "https://media.example/de.vtt", "lang": "de", "label": "Deutsch"]
            ]
        ]]])
        let selected = PlaybackLanguagePolicy.prepare(try XCTUnwrap(streams.first))
        XCTAssertEqual(selected.subtitleLanguage, "de")
        XCTAssertEqual(selected.subtitleURL?.lastPathComponent, "de.vtt")
        XCTAssertEqual(PlaybackLanguagePolicy.priority(selected), 1)
    }

    func testSubtitleLanguageRoundTripsAndLegacyBackupDecodes() throws {
        let legacy = Data(#"{"id":"A52B0712-0413-4E90-B8B8-897CE7CC7197","title":"English","url":"https://media.example/en.vtt","headers":{}}"#.utf8)
        let track = try JSONDecoder().decode(SubtitleTrack.self, from: legacy)
        XCTAssertNil(track.language)
        XCTAssertEqual(PlaybackLanguagePolicy.code(track.title), "en")
    }

    func testPreflightRejectsHTMLAndPrivateURLs() {
        XCTAssertFalse(StreamPreflight.mediaBytes(Data("<html>Not a video</html>".utf8)))
        XCTAssertFalse(StreamPreflight.isPlaylist(Data("<html>#EXTM3U</html>".utf8)))
        XCTAssertTrue(StreamPreflight.isPlaylist(Data("#EXTM3U\n#EXTINF:10,\nsegment.ts".utf8)))
        XCTAssertFalse(StreamPreflight.validRemoteURL(URL(string: "https://127.0.0.1/video.mp4")!))
        XCTAssertFalse(StreamPreflight.validRemoteURL(URL(string: "https://user:secret@media.example/video.mp4")!))
        XCTAssertTrue(StreamPreflight.validRemoteURL(URL(string: "https://media.example/video.m3u8?token=opaque")!))
    }

    @MainActor func testDeadlineReturnsWithoutWaitingForSlowOperation() async {
        do {
            let _: String = try await PlaybackDeadline.run(seconds: 0.01) {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                return "late"
            }
            XCTFail("Slow operation must time out")
        } catch { XCTAssertTrue(error is AutomaticPlaybackError) }
    }

    @MainActor func testAvailabilityRankingPreservesChartOrderAndRequiresFirstFrameForPlayed() {
        let a = CatalogTitle(id: UUID().uuidString, remoteID: 1, kind: .series, name: "A")
        let b = CatalogTitle(id: UUID().uuidString, remoteID: 2, kind: .series, name: "B")
        let c = CatalogTitle(id: UUID().uuidString, remoteID: 3, kind: .anime, name: "C")
        let store = CatalogAvailabilityStore.shared
        store.set(id: c.id, state: .reachable)
        XCTAssertEqual(store.rank([a,b,c]).map(\.id), [c.id,a.id,b.id])
        XCTAssertEqual(store.state(c.id), .reachable)
        XCTAssertNotEqual(store.state(c.id), .played)
    }

    func testTMDBAndAnimeIDsCannotCollide() throws {
        let data = Data(#"{"id":42,"name":"Titel","original_name":"Title","overview":"Deutsche Beschreibung"}"#.utf8)
        let title = try JSONDecoder().decode(UnifiedCatalog.TMDBTitle.self, from: data)
        XCTAssertEqual(title.mapped(kind: .series).id, "tmdb-tv-42")
        XCTAssertEqual(title.mapped(kind: .movie).id, "tmdb-movie-42")
        XCTAssertNotEqual(title.mapped(kind: .series).id, "anilist-42")
    }

    func testBundledResolverMatchesAppLanguageContract() throws {
        let bundled = try XCTUnwrap(BundledUnifiedSource.module)
        XCTAssertEqual(bundled.version, "2.3.3")
        XCTAssertTrue(bundled.scriptContent?.contains("__SHIROX_LANGUAGE_CONTRACT_V2") == true)
    }

    private func sourceRevision(_ version: String, scriptURL: String? = nil) throws -> ModuleDefinition {
        let bundled = try XCTUnwrap(BundledUnifiedSource.module)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(bundled)) as? [String: Any])
        json["version"] = version
        json["sourceName"] = "Shirox Unified GER (AniWorld + S.to)"
        json["scriptContent"] = "old cached resolver"
        if let scriptURL { json["scriptUrl"] = scriptURL }
        return try JSONDecoder().decode(ModuleDefinition.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @MainActor
    func testLaunchUpdateCannotDowngradeBundledResolverToPublicMain() throws {
        let bundled = try XCTUnwrap(BundledUnifiedSource.module)
        let publicMain = try sourceRevision("1.1.1")
        XCTAssertFalse(SourceModuleRevision.acceptsRemote(publicMain, replacing: bundled))
        XCTAssertFalse(SourceModuleRevision.acceptsRemote(publicMain, replacing: publicMain))
        let loaded = SourceModuleRevision.effective(publicMain)
        XCTAssertEqual(loaded.version, bundled.version)
        XCTAssertEqual(loaded.scriptContent, bundled.scriptContent)
        XCTAssertEqual(loaded.id, publicMain.id)
    }

    @MainActor
    func testDetailSnapshotCannotRunOldOrMismatchedCachedSource() throws {
        let bundled = try XCTUnwrap(BundledUnifiedSource.module)
        for version in ["1.1.1", bundled.version] {
            let stale = try sourceRevision(version)
            XCTAssertEqual(SourceModuleRevision.effective(stale).scriptContent, bundled.scriptContent)
        }
    }

    @MainActor
    func testNewerUnifiedResolverIsPreservedAndComparedNumerically() throws {
        let newer = try sourceRevision("2.10.0")
        let bundled = try XCTUnwrap(BundledUnifiedSource.module)
        XCTAssertTrue(SourceModuleRevision.acceptsRemote(newer, replacing: bundled))
        XCTAssertEqual(SourceModuleRevision.effective(newer), newer)
        XCTAssertFalse(SourceModuleRevision.acceptsRemote(bundled, replacing: newer))
        XCTAssertFalse(SourceModuleRevision.acceptsRemote(newer, replacing: newer))
    }

    @MainActor
    func testResolverFloorDoesNotReplaceUnrelatedModules() throws {
        let unrelated = try sourceRevision("1.0", scriptURL: "https://example.com/UnifiedGerman_v1.js")
        XCTAssertEqual(SourceModuleRevision.effective(unrelated), unrelated)
        XCTAssertFalse(SourceModuleRevision.acceptsRemote(try XCTUnwrap(BundledUnifiedSource.module), replacing: unrelated))
    }
    func testWebsiteChallengeIsNotAnEmptyVideoResult() {
        XCTAssertThrowsError(try parseResolvedStreamResults(from: [
            "streams": [], "blockedReason": "website_verification_required"
        ])) { error in
            guard case ModuleStreamResolutionError.websiteVerificationRequired = error else {
                return XCTFail("Expected a website verification error, got \(error)")
            }
        }
    }

    func testPlayableMirrorWinsOverBlockedMirror() throws {
        let streams = try parseResolvedStreamResults(from: [
            "streams": [["streamUrl": "https://media.example/video.m3u8"]],
            "blockedReason": "website_verification_required"
        ])
        XCTAssertEqual(streams.count, 1)
    }

    func testOrdinaryEmptyResultDoesNotClaimWebsiteVerification() throws {
        XCTAssertTrue(try parseResolvedStreamResults(from: ["streams": []]).isEmpty)
    }

    func testSeriesSourceDoesNotUseAnimeMetadataMatching() {
        XCTAssertTrue(DetailViewModel.isSeriesSource("https://serienstream.to/serie/dexter"))
        XCTAssertTrue(DetailViewModel.isSeriesSource("https://s.to/serie/stream/dexter"))
        XCTAssertFalse(DetailViewModel.isSeriesSource("https://aniworld.to/anime/stream/naruto"))
        XCTAssertFalse(DetailViewModel.isSeriesSource("https://serienstream.to.evil.example/serie/dexter"))
    }

    func testDexterSourceEpisodeNumberPreservesProgressIdentity() {
        let context = PlayerContext(
            mediaTitle: "Dexter", episodeNumber: 12, episodeTitle: nil, imageUrl: "",
            aniListID: nil, malID: nil, moduleId: nil, totalEpisodes: nil,
            availableEpisodes: nil, isAiring: nil, resumeFrom: nil, detailHref: nil,
            episodeHref: "https://serienstream.to/serie/dexter/staffel-2/episode-6",
            streamTitle: nil, workingDetailHref: nil, thumbnailUrl: nil)
        XCTAssertEqual(context.sourceEpisodeNumber, 6)
        XCTAssertEqual(context.episodeNumber, 12)
    }
    // MARK: - Premature end-of-item (the interrupted-playback data loss)

    /// THE BUG: a stream that died mid-episode posted `didPlayToEndTime`, the player took it
    /// as an ending and skipped to the next episode, and the swap then wrote the abandoned
    /// episode's progress as 0. Reported as "came back from a phone call, it had skipped to
    /// the next episode and ep 207 shows no progress".
    func testDeadStreamMidEpisodeIsNotAnEnding() {
        XCTAssertFalse(PlaybackRouting.isGenuineEnd(position: 640, duration: 1463))
    }

    func testPlayheadAtTheEndIsAnEnding() {
        XCTAssertTrue(PlaybackRouting.isGenuineEnd(position: 1463, duration: 1463))
    }

    /// HLS leaves rounding on the final segment, so an episode can "end" a beat short.
    func testEndingWithinToleranceStillCounts() {
        XCTAssertTrue(PlaybackRouting.isGenuineEnd(position: 1459, duration: 1463))
    }

    func testJustOutsideToleranceDoesNotCount() {
        XCTAssertFalse(PlaybackRouting.isGenuineEnd(position: 1457, duration: 1463))
    }

    /// An unverifiable duration can't be called an ending — that is the state a freshly dead
    /// item reports, and treating it as one is what skipped the episode.
    func testUnknownDurationIsNeverAnEnding() {
        XCTAssertFalse(PlaybackRouting.isGenuineEnd(position: 0, duration: 0))
        XCTAssertFalse(PlaybackRouting.isGenuineEnd(position: 900, duration: 0))
    }

    func testNonFinitePositionIsNeverAnEnding() {
        XCTAssertFalse(PlaybackRouting.isGenuineEnd(position: .nan, duration: 1463))
    }

    // MARK: - Collapsed clock (the progress wipe)

    /// A dead item reads 0 while its duration stays real. Saving that erased the episode.
    func testZeroPositionAfterRealProgressIsDiscarded() {
        XCTAssertTrue(PlaybackRouting.shouldDiscardPositionWrite(position: 0, lastSaved: 1200))
    }

    /// Ordinary playback near the start still saves — the guard must not freeze progress for
    /// someone who genuinely just began an episode.
    func testEarlyPlaybackStillSaves() {
        XCTAssertFalse(PlaybackRouting.shouldDiscardPositionWrite(position: 12, lastSaved: 8))
    }

    /// Rewinding a long way is a real user action and must be recorded.
    func testLargeRewindStillSaves() {
        XCTAssertFalse(PlaybackRouting.shouldDiscardPositionWrite(position: 60, lastSaved: 1200))
    }

    /// Nothing worth protecting yet.
    func testZeroPositionWithNoPriorProgressSaves() {
        XCTAssertFalse(PlaybackRouting.shouldDiscardPositionWrite(position: 0, lastSaved: 0))
    }


    // MARK: - Where does a command go?

    /// THE BUG (next episode): while casting, playback belongs to the receiver. Anything that
    /// starts media — including an episode swap — has to go there, not to the local player.
    func testCastingRoutesToReceiver() {
        XCTAssertEqual(PlaybackRouting.target(isCasting: true, hasLocalPlayer: true), .cast)
    }

    /// A cast session with no local player still routes to the receiver — the local player is
    /// irrelevant to the TV.
    func testCastingRoutesToReceiverEvenWithoutLocalPlayer() {
        XCTAssertEqual(PlaybackRouting.target(isCasting: true, hasLocalPlayer: false), .cast)
    }

    func testNotCastingRoutesToLocalPlayer() {
        XCTAssertEqual(PlaybackRouting.target(isCasting: false, hasLocalPlayer: true), .local)
    }

    /// Nothing to drive. Commands must be dropped rather than sent somewhere arbitrary.
    func testNoPlayerAndNoCastRoutesNowhere() {
        XCTAssertEqual(PlaybackRouting.target(isCasting: false, hasLocalPlayer: false), .none)
    }

    // MARK: - Toggle must be a decision, not a re-read

    /// THE BUG (play/pause): the old toggle handler re-read the player's live state. With two
    /// handlers accidentally registered, the first paused, the second saw "paused" and played
    /// again — a net no-op, which is exactly "the button does nothing". Resolving the toggle
    /// to a concrete intent up front makes a repeated dispatch idempotent instead of cancelling.
    func testToggleResolvesToConcreteIntent() {
        XCTAssertEqual(PlaybackRouting.toggleIntent(isPlaying: true), .pause)
        XCTAssertEqual(PlaybackRouting.toggleIntent(isPlaying: false), .play)
    }

    func testRepeatedIntentIsIdempotent() {
        // Applying `.pause` twice must still mean paused — the property the old
        // re-read-the-player toggle did not have.
        let first = PlaybackRouting.toggleIntent(isPlaying: true)
        let second = PlaybackRouting.toggleIntent(isPlaying: false)
        XCTAssertNotEqual(first, second, "a fresh read flips; that is why intent must be captured once")
        XCTAssertEqual(first, .pause)
    }

    // MARK: - What Control Center is told

    /// THE BUG: Now Playing published the local player's rate. During a cast that player is
    /// parked at rate 0, so Control Center showed a paused button over a playing TV — and
    /// tapping it did the opposite of what the glyph promised.
    func testCastingPublishesReceiverRateNotLocalRate() {
        XCTAssertEqual(PlaybackRouting.nowPlayingRate(target: .cast, isPlaying: true, playbackSpeed: 1.0), 1.0)
        XCTAssertEqual(PlaybackRouting.nowPlayingRate(target: .cast, isPlaying: false, playbackSpeed: 1.0), 0.0)
    }

    /// A paused player advertises rate 0; that is what makes Control Center draw ▶.
    func testPausedPublishesZeroRate() {
        XCTAssertEqual(PlaybackRouting.nowPlayingRate(target: .local, isPlaying: false, playbackSpeed: 1.5), 0.0)
    }

    /// The user's speed setting has to reach Control Center, otherwise its scrubber advances
    /// at the wrong pace and drifts out of sync with the picture.
    func testPlayingPublishesUserPlaybackSpeed() {
        XCTAssertEqual(PlaybackRouting.nowPlayingRate(target: .local, isPlaying: true, playbackSpeed: 1.5), 1.5)
        XCTAssertEqual(PlaybackRouting.nowPlayingRate(target: .cast, isPlaying: true, playbackSpeed: 2.0), 2.0)
    }

    func testNoTargetPublishesZeroRate() {
        XCTAssertEqual(PlaybackRouting.nowPlayingRate(target: .none, isPlaying: true, playbackSpeed: 1.0), 0.0)
    }

    /// THE BUG: elapsed time came from the local player's clock, which is frozen during a cast.
    func testCastingPublishesReceiverPosition() {
        XCTAssertEqual(PlaybackRouting.nowPlayingElapsed(target: .cast, castPosition: 743, localPosition: 0), 743)
    }

    func testLocalPublishesLocalPosition() {
        XCTAssertEqual(PlaybackRouting.nowPlayingElapsed(target: .local, castPosition: 0, localPosition: 128), 128)
    }

    /// A non-finite clock (an item that hasn't loaded) must not reach Now Playing — it renders
    /// as a garbage scrubber rather than simply being absent.
    func testNonFiniteElapsedIsClampedToZero() {
        XCTAssertEqual(PlaybackRouting.nowPlayingElapsed(target: .local, castPosition: 0, localPosition: .nan), 0)
        XCTAssertEqual(PlaybackRouting.nowPlayingElapsed(target: .local, castPosition: 0, localPosition: -3), 0)
    }
    // MARK: - Bounded automatic stream recovery

    func testAutomaticRefetchBudgetIsFinite() {
        XCTAssertTrue(PlaybackRouting.canAttemptStreamRefetch(attempts: 0))
        XCTAssertTrue(PlaybackRouting.canAttemptStreamRefetch(attempts: 1))
        XCTAssertTrue(PlaybackRouting.canAttemptStreamRefetch(attempts: 2))
        XCTAssertFalse(PlaybackRouting.canAttemptStreamRefetch(attempts: 3))
        XCTAssertFalse(PlaybackRouting.canAttemptStreamRefetch(attempts: 99))
    }

    func testInvalidRecoveryBudgetsAreRejected() {
        XCTAssertFalse(PlaybackRouting.canAttemptStreamRefetch(attempts: -1))
        XCTAssertFalse(PlaybackRouting.canAttemptStreamRefetch(attempts: 0, limit: 0))
    }

    func testManualRetryCanBeginNewCycle() {
        let exhaustedAttempts = 3
        XCTAssertFalse(PlaybackRouting.canAttemptStreamRefetch(attempts: exhaustedAttempts))
        // The player clears its attempt counter only for user Retry/new episode.
        let attemptsAfterExplicitRetry = 0
        XCTAssertTrue(PlaybackRouting.canAttemptStreamRefetch(attempts: attemptsAfterExplicitRetry))
    }

    func testFiveSecondRemoteClipIsNotValidFullEpisode() {
        XCTAssertTrue(PlaybackRouting.isClearlyTruncatedEpisode(
            duration: 5, hasEpisodeContext: true, isLocalPlayback: false))
    }

    func testUnknownDurationDoesNotTriggerPrematureSourceRejection() {
        for duration in [0.0, Double.nan, Double.infinity] {
            XCTAssertFalse(PlaybackRouting.isClearlyTruncatedEpisode(
                duration: duration, hasEpisodeContext: true, isLocalPlayback: false))
        }
    }

    func testShortLocalVideosRemainAllowed() {
        XCTAssertFalse(PlaybackRouting.isClearlyTruncatedEpisode(
            duration: 5, hasEpisodeContext: true, isLocalPlayback: true))
        XCTAssertFalse(PlaybackRouting.isClearlyTruncatedEpisode(
            duration: 5, hasEpisodeContext: false, isLocalPlayback: false))
        XCTAssertFalse(PlaybackRouting.isClearlyTruncatedEpisode(
            duration: 1440, hasEpisodeContext: true, isLocalPlayback: false))
    }

    @MainActor
    func testSourceAnimeSkipIdentityRequiresAnExactTitleOrAlias() throws {
        let data = Data(#"[{"id":1,"idMal":11,"title":{"english":"Naruto"},"coverImage":{},"format":"TV","seasonYear":2002},{"id":2,"idMal":22,"title":{"english":"Naruto Shippuden"},"coverImage":{},"format":"TV","seasonYear":2007},{"id":3,"idMal":33,"title":{"romaji":"Detective Conan"},"synonyms":["Detektiv Conan"],"coverImage":{},"format":"TV","seasonYear":1996}]"#.utf8)
        let candidates = try JSONDecoder().decode([AniListMedia].self, from: data)
        XCTAssertEqual(SourceAnimeSkipIdentity.exactMatch(candidates, title: "Naruto: Shippūden")?.id, 2)
        XCTAssertEqual(SourceAnimeSkipIdentity.exactMatch(candidates, title: "Detektiv Conan")?.idMal, 33)
        XCTAssertNil(SourceAnimeSkipIdentity.exactMatch(candidates, title: "Naruto Movie"))
        XCTAssertNil(SourceAnimeSkipIdentity.exactMatch(candidates, title: "Dexter"))
    }

    @MainActor
    func testSourceOnlyAnimeCanRequestSkipMetadataButLiveActionCannot() {
        func context(_ href: String) -> PlayerContext {
            PlayerContext(mediaTitle: "Test", episodeNumber: 1, episodeTitle: nil, imageUrl: "",
                aniListID: nil, malID: nil, moduleId: nil, totalEpisodes: nil,
                availableEpisodes: nil, isAiring: nil, resumeFrom: nil,
                detailHref: href, episodeHref: nil, streamTitle: nil, workingDetailHref: nil, thumbnailUrl: nil)
        }
        XCTAssertTrue(SourceAnimeSkipIdentity.canResolve(context("https://aniworld.to/anime/stream/naruto")))
        XCTAssertFalse(SourceAnimeSkipIdentity.canResolve(context("https://serienstream.to/serie/dexter")))
        XCTAssertFalse(SourceAnimeSkipIdentity.canResolve(context("https://www.southpark.de/seasons/south-park")))
        XCTAssertFalse(SourceAnimeSkipIdentity.canResolve(context("https://aniworld.to.evil.example/anime/stream/naruto")))
    }

    func testOfficialSouthParkKeepsSeasonEpisodeAndResumeIdentity() {
        let href = "https://www.southpark.de/folgen/940f8z/south-park-cartman-und-die-analsonde-staffel-1-ep-1"
        XCTAssertEqual(ModuleSeasonRouting.seasonNumber(for: href), 1)
        XCTAssertEqual(ModuleSeasonRouting.episodeNumber(for: href), 1)
        XCTAssertEqual(SourceCatalogRouting.kind(for: href), .series)
        XCTAssertTrue(DetailViewModel.isSeriesSource(href))
        XCTAssertEqual(PlaybackHistoryIdentity.show(href), "https://www.southpark.de/seasons/south-park")
        XCTAssertNil(SourceCatalogRouting.kind(for: "https://www.southpark.de.evil.example/folgen/test"))
    }

    func testSkipButtonsUseGermanLabelsAndRecapsRemainManuallySkippable() {
        XCTAssertEqual(SkipSegmentType.intro.label, "Intro überspringen")
        XCTAssertEqual(SkipSegmentType.credits.label, "Abspann überspringen")
        XCTAssertEqual(SkipSegmentType.recap.label, "Rückblick überspringen")
        let chapters = SkipSegments(recap: .init(startMs: 0, endMs: 40_000))
        XCTAssertEqual(PlayerChapterTiming.activeSegment(at: 12, segments: chapters), .recap)
        XCTAssertFalse(PlayerChapterTiming.shouldAutoSkip(.recap, segments: chapters))
    }

    func testDifferentLanguageCutsKeepManualChaptersWithoutAuthorizingAutoSkip() {
        XCTAssertTrue(PlayerChapterTiming.matchesRuntime(1442, playbackDuration: 1440))
        XCTAssertFalse(PlayerChapterTiming.matchesRuntime(1500, playbackDuration: 1440))
        XCTAssertTrue(PlayerChapterTiming.canOfferManualChapter(1500, playbackDuration: 1440))
        XCTAssertFalse(PlayerChapterTiming.canOfferManualChapter(2400, playbackDuration: 1440))
        XCTAssertFalse(PlayerChapterTiming.matchesRuntime(nil, playbackDuration: 1440))
        XCTAssertTrue(PlayerChapterTiming.canOfferManualChapter(nil, playbackDuration: 1440))
        XCTAssertFalse(PlayerChapterTiming.canOfferManualChapter(.nan, playbackDuration: 1440))
        XCTAssertFalse(PlayerChapterTiming.canOfferManualChapter(1440, playbackDuration: .infinity))
    }

    func testAniWorldV2RoutesPreserveExistingEpisodeHistory() {
        let old = "https://aniworld.to/anime/stream/naruto/staffel-2/episode-3"
        let current = "https://aniworld.to/anime/naruto/staffel-2/episode-3"
        XCTAssertEqual(SourceCatalogRouting.kind(for: current), .anime)
        XCTAssertEqual(PlaybackHistoryIdentity.canonical(old), PlaybackHistoryIdentity.canonical(current))
        XCTAssertEqual(PlaybackHistoryIdentity.show(old), PlaybackHistoryIdentity.show(current))
        XCTAssertNil(SourceCatalogRouting.kind(for: "https://aniworld.to.evil.example/anime/naruto"))
    }

    @MainActor
    func testSourceUpdateRejectsBrokenScriptBeforeReplacingWorkingCopy() throws {
        XCTAssertFalse(ModuleManager.validUnifiedScript("<html>503 unavailable</html>"))
        XCTAssertFalse(ModuleManager.validUnifiedScript("function searchResults() {}"))
        XCTAssertFalse(ModuleManager.validUnifiedScript("throw new Error('broken update')"))
        XCTAssertTrue(ModuleManager.validUnifiedScript(try XCTUnwrap(BundledUnifiedSource.module?.scriptContent)))
    }

}

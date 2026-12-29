#if ORBIT_SMOKE && targetEnvironment(simulator)
import Foundation
import WebKit

@MainActor
enum Smoke {
    // Keep the entire fixture on this simulator. The base URL gives the local
    // document a real episode path without making a request to the site.
    private static let page = URL(string: "https://aniworld.to/anime/stream/test/staffel-1/episode-1")!
    private static let second = URL(string: "https://aniworld.to/anime/stream/test/staffel-1/episode-2")!
    private static let fixture = """
        <!doctype html><html lang="de"><head>
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        <title>Orbit Test</title>
        <style>body{background:#121721;color:white;font:16px sans-serif}a{color:#8edbff}</style>
        </head><body>
        <h1>Test</h1>
        <div id="ad" class="ad-slot">Werbung</div>
        <video playsinline muted id="sample" width="300" height="180" preload="auto"></video>
        <p><a id="next" rel="next" href="/anime/stream/test/staffel-1/episode-2">Nächste Folge</a></p>
        <a hidden href="/anime/stream/test/staffel-1/episode-3">Ausgeblendet</a>
        </body></html>
        """

    static func run(tab: BrowserTab) async {
        var log = [String]()
        var passed = true
        func check(_ success: Bool, _ message: String) {
            passed = passed && success
            let line = (success ? "OK " : "FAIL ") + message
            log.append(line)
            print("ORBIT_SMOKE " + line)
        }
        defer {
            let result = ([passed ? "PASS" : "FAIL"] + log).joined(separator: "\n") + "\n"
            let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("smoke.txt")
            do { try result.write(to: file, atomically: true, encoding: .utf8) }
            catch { print("ORBIT_SMOKE Could not save results: \(error)") }
        }
        let filters = Filters.shared
        filters.start()
        let ready = await wait(50) { filters.ready || filters.message.contains("nicht geladen") }
        check(ready && filters.ready && filters.lists.count == 2 && filters.hosts.count >= 3000,
              "WebKit lists=\(filters.lists.count) hosts=\(filters.hosts.count) \(filters.message)")
        guard filters.ready else { return }

        let web = tab.web
        tab.location = page
        let shown = await wait(5) { web.window != nil && web.bounds.width > 0 }
        check(shown, "Web view visible")
        web.loadHTMLString(fixture, baseURL: page)
        let loaded = await wait(10) { web.url == page && !web.isLoading && tab.episode?.number == 1 }
        check(loaded, "Episode loaded \(web.url?.absoluteString ?? "nil") \(tab.failure ?? "")")
        guard loaded else { return }
        let found = await wait(3) { tab.next == second }
        check(found, "Next episode \(tab.next?.absoluteString ?? "nil")")

        do {
            let css = try await evaluate("""
                const ad = document.getElementById("ad");
                const visible = document.getElementById("next").getClientRects().length > 0;
                return getComputedStyle(ad).display + "/" + String(visible);
                """, on: web)
            check(css == "none/true", "WebKit ad CSS and visible episode link \(css)")
            let beforePopup = tab.blocked
            let popup = try await evaluate("""
                return await new Promise(resolve => setTimeout(() => {
                    const child = window.open("https://target.invalid/popup", "_blank");
                    resolve(child === null ? "blocked" : "opened");
                }, 100));
                """, on: web)
            check((popup == "blocked" || tab.blocked > beforePopup) && web.url == page, "Popup \(popup)")
            let before = tab.blocked
            _ = try await evaluate("""
                setTimeout(() => location.assign("https://target.invalid/redirect"), 50);
                return "scheduled";
                """, on: web)
            let rejected = await wait(3) { tab.blocked > before }
            check(rejected && web.url == page && tab.location == page && tab.failure == nil,
                  "Native cross-site redirect rejection \(before) -> \(tab.blocked)")
        } catch { check(false, "Protection probe \(error)") }

        do {
            guard let url = Bundle.main.url(forResource: "sample", withExtension: "mp4") else {
                check(false, "Missing simulator sample.mp4")
                return
            }
            let bytes = try Data(contentsOf: url)
            let playback = try await evaluate("""
                const video = document.getElementById("sample");
                video.muted = true;
                const chapters = video.addTextTrack("chapters", "Kapitel", "de");
                chapters.mode = "hidden";
                chapters.addCue(new VTTCue(0, 12, "Intro"));
                const start = () => Promise.race([
                    video.play().then(() => "playing", error => error.name),
                    new Promise(resolve => setTimeout(() => resolve("timeout"), 5000))
                ]);
                video.src = "data:video/mp4;base64," + sample;
                let result = await start();
                if (result !== "playing") {
                    const bytes = Uint8Array.from(atob(sample), c => c.charCodeAt(0));
                    video.src = URL.createObjectURL(new Blob([bytes], {type:"video/mp4"}));
                    result = await start();
                }
                return result;
                """, on: web, arguments: ["sample": bytes.base64EncodedString()])
            check(playback == "playing", "HTML5 sample \(playback)")
            let connected = await wait(6) { tab.playing && abs(tab.duration - 1440) < 1 }
            let start = tab.position
            let advanced = await wait(4) { tab.position > start + 0.1 && tab.playing }
            check(connected && advanced, "Video bridge \(start) -> \(tab.position), duration \(tab.duration)")
            let intro = tab.skip
            check(intro?.kind == "intro" && intro?.end == 12, "Declared intro \(String(describing: intro))")
            if let intro, intro.end == 12 {
                tab.seek(intro.end)
                try await Task.sleep(nanoseconds: 750_000_000)
                let metrics = try await evaluate("""
                    const video = document.getElementById("sample");
                    return video.videoWidth + "/" + video.currentTime;
                    """, on: web)
                let values = metrics.split(separator: "/").compactMap { Double($0) }
                check(values.count == 2 && values[0] > 0 && values[1] >= 11.9, "Decoded width/seek time \(metrics)")
                tab.save()
                let saved = tab.library.visits.first { $0.url == page }
                check(saved?.next == second && (saved?.current ?? 0) >= 11.9, "Saved episode and next link")
            }
        } catch { check(false, "Video probe \(error)") }
    }

    private static func wait(_ seconds: Int, until test: () -> Bool) async -> Bool {
        for _ in 0..<(seconds * 10) {
            if test() { return true }
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return false }
        }
        return test()
    }

    private static func evaluate(_ source: String, on web: WKWebView,
                                 arguments: [String: Any] = [:]) async throws -> String {
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<String, Error>) in
            web.callAsyncJavaScript(source, arguments: arguments, in: nil, in: .defaultClient) { result in
                switch result {
                case .success(let value):
                    if let text = value as? String { reply.resume(returning: text) }
                    else { reply.resume(throwing: URLError(.cannotDecodeContentData)) }
                case .failure(let error): reply.resume(throwing: error)
                }
            }
        }
    }
}
#endif

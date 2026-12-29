#if ORBIT_SMOKE && targetEnvironment(simulator)
import Foundation
import WebKit
import UIKit

@MainActor
enum Smoke {
    // Keep the entire fixture on this simulator. The base URL gives the local
    // document a real episode path without making a request to the site.
    private static let page = URL(string: "https://aniworld.to/anime/stream/nachthimmel/staffel-1/episode-1")!
    private static let second = URL(string: "https://aniworld.to/anime/stream/nachthimmel/staffel-1/episode-2")!
    private static let fixture = """
        <!doctype html><html lang="de"><head>
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        <title>Nachthimmel</title>
        <style>body{background:#121721;color:white;font:16px sans-serif}a{color:#8edbff}</style>
        </head><body>
        <h1>Nachthimmel</h1>
        <div id="ad" class="ad-slot">Werbung</div>
        <div class="plyr">
            <video playsinline muted controls id="sample" width="300" height="180" preload="auto"></video>
            <div class="plyr__controls">
                <button class="plyr__control" data-plyr="fullscreen" aria-label="Vollbild">Vollbild</button>
            </div>
        </div>
        <p><a id="next" rel="next" href="/anime/stream/nachthimmel/staffel-1/episode-2">Nächste Folge</a></p>
        <a hidden href="/anime/stream/nachthimmel/staffel-1/episode-3">Ausgeblendet</a>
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
        check((StartBackground.photo?.size.width ?? 0) > 1000, "Start page photo decoded from the installed bundle")
        filters.start()
        let ready = await wait(50) { filters.ready || filters.message.contains("nicht geladen") }
        check(ready && filters.ready && filters.lists.count == 2 && filters.hosts.count >= 3000,
              "WebKit lists=\(filters.lists.count) hosts=\(filters.hosts.count) \(filters.message)")
        guard filters.ready else { return }

        // Capture the real, already mounted start page before navigating.
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
           let home = scene.windows.first(where: { $0.isKeyWindow }) {
            let image = UIGraphicsImageRenderer(bounds: home.bounds).image { _ in
                home.drawHierarchy(in: home.bounds, afterScreenUpdates: true)
            }
            let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("home.png")
            try? image.pngData()?.write(to: file)
        }
        let web = tab.web
        tab.location = page
        let shown = await wait(5) { web.window != nil && web.bounds.width > 0 }
        check(shown, "Web view visible")
        web.loadHTMLString(fixture, baseURL: page)
        let loaded = await wait(10) { web.url == page && !web.isLoading && tab.episode?.number == 1 }
        check(loaded, "Episode loaded \(web.url?.absoluteString ?? "nil") \(tab.failure ?? "")")
        guard loaded else { return }
        if let scene = web.window?.windowScene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { error in
                print("Simulator orientation unchanged: \(error)")
            }
        }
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
            // A programmatic click must never gain the privileges of a trusted
            // tap. Exercise its production player entry point explicitly below.
            let button = try await evaluate("""
                const button = document.querySelector("button[data-plyr=fullscreen]");
                if (!button?.getClientRects().length) return "hidden";
                button.dispatchEvent(new MouseEvent("click", {bubbles:true, cancelable:true, composed:true}));
                return "visible";
                """, on: web)
            try await Task.sleep(nanoseconds: 300_000_000)
            check(button == "visible" && !tab.expanded, "Untrusted website fullscreen request ignored")
            let request = try await evaluate("return String(globalThis.orbitPlayer.enterFullscreen());", on: web)
            let entered = await wait(4) { tab.expanded }
            check(entered, "Orbit fullscreen bridge \(request)")
            let full = try await viewport(web, expanded: true)
            check(full.hasPrefix("ok "), "Inline fullscreen \(full)")
            tab.setRate(1.5)
            let rateChanged = await wait(3) { abs(tab.rate - 1.5) < 0.01 }
            let rate = try await evaluate("return String(document.querySelector('video').playbackRate);", on: web)
            check(rateChanged && Double(rate) == 1.5 && tab.expanded, "Fullscreen playback rate \(rate)")
            if tab.playing { tab.toggle() }
            let paused = await wait(3) { !tab.playing }
            let pauseState = try await evaluate("return String(document.querySelector('video').paused);", on: web)
            check(paused && pauseState == "true" && tab.expanded, "Fullscreen pause")
            if let intro, intro.end == 12 {
                tab.seek(intro.end)
                try await Task.sleep(nanoseconds: 750_000_000)
                let metrics = try await evaluate("""
                    const video = document.getElementById("sample");
                    return video.videoWidth + "/" + video.currentTime;
                    """, on: web)
                let values = metrics.split(separator: "/").compactMap { Double($0) }
                check(tab.expanded && values.count == 2 && values[0] > 0 && abs(values[1] - intro.end) < 0.2,
                      "Decoded width/fullscreen seek time \(metrics)")
                tab.save()
                let saved = tab.library.visits.first { $0.url == page }
                check(saved?.next == second && (saved?.current ?? 0) >= 11.9, "Saved episode and next link")
            }
            if tab.expanded { tab.enlarge() }
            let exited = await wait(4) { !tab.expanded }
            let restored = try await viewport(web, expanded: false)
            check(exited && restored.hasPrefix("ok "), "Page player restored \(restored)")

            // Leave an actual paused frame and the chapter control on screen for CI.
            tab.setRate(1)
            tab.seek(4)
            let reset = await wait(3) { abs(tab.position - 4) < 0.2 && abs(tab.rate - 1) < 0.01 }
            if !tab.expanded { tab.enlarge() }
            let returned = await wait(4) { tab.expanded && !tab.playing && tab.skip?.kind == "intro" }
            let final = try await viewport(web, expanded: true)
            let frame = try await evaluate("""
                const video = document.querySelector("video");
                return String(video.paused && video.readyState >= 2 && Math.abs(video.currentTime - 4) < 0.2);
                """, on: web)
            check(reset && returned && frame == "true" && final.hasPrefix("ok "),
                  "Paused intro at \(tab.position)s, \(final)")
        } catch { check(false, "Video probe \(error)") }
    }

    private static func viewport(_ web: WKWebView, expanded: Bool) async throws -> String {
        // SwiftUI, the compositor and WebKit resize asynchronously. Require
        // stable agreement across two samples, including the actual window.
        var last = "no measurements"
        var consecutive = 0
        for _ in 0..<32 {
            try await Task.sleep(nanoseconds: 250_000_000)
            let bounds = web.bounds.size
            let window = web.window?.bounds.size ?? .zero
            let fullSize = window.width > 0 && abs(window.width - bounds.width) <= 2 &&
                abs(window.height - bounds.height) <= 2
            let measurement = try await evaluate("""
            const video = document.getElementById("sample");
            const rect = video.getBoundingClientRect();
            const native = !!(document.fullscreenElement || document.webkitFullscreenElement ||
                video.webkitDisplayingFullscreen || video.webkitPresentationMode === "fullscreen");
            const covers = Math.abs(rect.left) <= innerWidth * .05 && Math.abs(rect.top) <= innerHeight * .05 &&
                Math.abs(rect.width - innerWidth) <= innerWidth * .05 &&
                Math.abs(rect.height - innerHeight) <= innerHeight * .05;
            const normal = Math.abs(rect.width - 300) <= 1 && Math.abs(rect.height - 180) <= 1;
            const aligned = Math.abs(innerHeight - height) < 3 && Math.abs(innerWidth - width) < 3;
            const ok = !native && aligned && (expanded ? covers && !video.controls : normal && video.controls);
            return (ok ? "ok " : "unexpected ") + JSON.stringify({
                rect:[rect.left,rect.top,rect.width,rect.height],
                viewport:[innerWidth,innerHeight], native, controls:video.controls
            });
            """, on: web, arguments: ["expanded": expanded, "height": Double(bounds.height), "width": Double(bounds.width)])
            last = measurement + " web=\(bounds) window=\(window)"
            if measurement.contains("\"native\":true") { return last }
            if measurement.hasPrefix("ok ") && (!expanded || fullSize) {
                consecutive += 1
                if consecutive >= 2 { return last }
            } else { consecutive = 0 }
        }
        return "unstable " + last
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

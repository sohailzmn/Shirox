#if os(iOS)
import SwiftUI
import WebKit

/// The provider's player handles video, consent and advertising.
struct FilmPortalPlayer: View {
    let page: FilmPortalPage
    let saved: ContinueWatchingItem?
    let close: () -> Void
    var deferEnglish = false
    var onMissingVideo: ((FilmLookupIssue) -> Void)? = nil
    @State private var failure: String?
    @State private var loading = true
    @State private var language: String?
    @State private var attempt = UUID()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Button(action: close) {
                    Image(systemName: "xmark").font(.headline).frame(width: 44, height: 44)
                }.accessibilityLabel("Film schließen")
                VStack(alignment: .leading, spacing: 2) {
                    Text(page.title.name).font(.headline).lineLimit(1)
                    Text([page.title.filmChannel ?? "Film", language.map { $0 == "en" ? "Englisch" : "Deutsch" }]
                        .compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if loading { ProgressView().tint(.white) }
                Button(action: retry) {
                    Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
                }.accessibilityLabel("Player neu laden")
                if !page.isKinoX {
                    Link(destination: page.playerURL) {
                        Image(systemName: "safari").frame(width: 44, height: 44)
                    }.accessibilityLabel("Beim Anbieter öffnen")
                }
            }.padding(.horizontal, 8)
            if let failure {
                Spacer()
                VStack(spacing: 18) {
                    Image(systemName: "film").font(.largeTitle)
                    Text(failure).multilineTextAlignment(.center)
                    Button("Erneut versuchen", action: retry).buttonStyle(.borderedProminent)
                    if !page.isKinoX { Link("Beim Anbieter öffnen", destination: page.playerURL) }
                }.padding(24)
                Spacer()
            } else {
                ZStack {
                    PortalWebView(page: page, saved: saved, loading: $loading, failure: $failure,
                                  language: $language, deferEnglish: deferEnglish, onMissingVideo: onMissingVideo)
                        .id(attempt)
                    if page.isKinoX && loading {
                        Color.black
                        ProgressView("Tonspur wird geprüft …").tint(.white)
                    }
                }
            }
        }.foregroundStyle(.white).background(Color.black.ignoresSafeArea()).preferredColorScheme(.dark)
    }

    private func retry() {
        failure = nil
        language = nil
        loading = true
        attempt = UUID()
    }
}

private struct PortalWebView: UIViewRepresentable {
    let page: FilmPortalPage
    let saved: ContinueWatchingItem?
    @Binding var loading: Bool
    @Binding var failure: String?
    @Binding var language: String?
    let deferEnglish: Bool
    let onMissingVideo: ((FilmLookupIssue) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        if page.isKinoX {
            config.websiteDataStore = .nonPersistent()
            config.preferences.javaScriptCanOpenWindowsAutomatically = false
        }
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.isOpaque = false
        web.backgroundColor = .black
        web.scrollView.backgroundColor = .black
        if page.isKinoX { context.coordinator.startTimeout() }
        web.load(URLRequest(url: page.playerURL, timeoutInterval: page.isKinoX ? 10 : 20))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.stop()
        web.navigationDelegate = nil
        web.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        private let owner: PortalWebView
        private let id: UUID
        private var position: Double?
        private var needsPlay = true
        private var playChecks = 0
        private var lastIssue: FilmLookupIssue = .missing
        private var monitor: Task<Void, Never>?
        private var deadline: Task<Void, Never>?
        private var last: ContinueWatchingItem?
        private var lastSave = Date.distantPast
        private var active = true

        init(_ view: PortalWebView) {
            owner = view
            let title = view.page.historyTitle
            let recent = ContinueWatchingManager.shared.latestItem(aniListID: nil, moduleId: title.moduleID,
                mediaTitle: title.name, detailHref: title.sourceHref)
            let item = [recent, view.saved].compactMap { $0 }.first {
                $0.detailHref == title.sourceHref && $0.moduleId == title.moduleID &&
                ($0.filmYear == nil || title.year == nil || title.year == $0.filmYear)
            }
            position = view.page.position(item)
            id = item?.id ?? UUID()
            super.init()
        }

        func stop() {
            active = false
            deadline?.cancel()
            monitor?.cancel()
            if let last { ContinueWatchingManager.shared.save(last) }
        }

        func startTimeout() {
            deadline = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 12_000_000_000) } catch { return }
                guard let self else { return }
                self.noVideo(self.lastIssue)
            }
        }

        private func noVideo(_ issue: FilmLookupIssue = .missing) {
            guard active, owner.loading else { return }
            stop()
            if let advance = owner.onMissingVideo { advance(issue); return }
            owner.loading = false
            owner.failure = issue.message
            CatalogAvailabilityStore.shared.set(id: owner.page.historyTitle.id, state: .unavailable)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard owner.page.isKinoX else { decisionHandler(.allow); return }
            guard let frame = action.targetFrame, let url = action.request.url else { decisionHandler(.cancel); return }
            decisionHandler((frame.isMainFrame ? owner.page.accepts(url) : url.scheme == "https") ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            guard owner.page.isKinoX, response.isForMainFrame else { decisionHandler(.allow); return }
            let status = (response.response as? HTTPURLResponse)?.statusCode
            if status == 200, let url = response.response.url, owner.page.accepts(url) {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
                noVideo(status == 401 || status == 403 ? .denied : .missing)
            }
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            // Don't wait for unrelated images or subframes to finish loading.
            if owner.page.isKinoX { beginMonitoring(webView) }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard active else { return }
            if !owner.page.isKinoX { owner.loading = false }
            if !owner.page.isKinoX || monitor == nil { beginMonitoring(webView) }
        }

        private func beginMonitoring(_ webView: WKWebView) {
            guard active, let url = webView.url, owner.page.accepts(url) else { return }
            monitor?.cancel()
            // A loaded website may still be showing a disabled player or an
            // error page. Only the running feature below confirms playback.
            monitor = Task { [weak self, weak webView] in
                while !Task.isCancelled {
                    guard let self, let webView, self.active else { return }
                    await self.observe(webView)
                    let delay: UInt64 = self.needsPlay ? (self.owner.page.isKinoX ? 400_000_000 : 800_000_000) : 3_000_000_000
                    do { try await Task.sleep(nanoseconds: delay) } catch { return }
                }
            }
        }

        // Only a playing, feature-length HTML video on the selected film page
        // is eligible for progress. A preview or advertisement must never
        // overwrite a position. Cross-origin players keep their own progress.
        private func observe(_ web: WKWebView) async {
            guard let url = web.url, owner.page.accepts(url) else { return }
            if owner.page.isKinoX && needsPlay {
                // Only a public HTML video with a supported audio track is eligible.
                // No capture of media URLs or navigation into third-party frames.
                let status = try? await FilmPlaybackScripts.start(on: web, page: owner.page, deferEnglish: owner.deferEnglish)
                guard !Task.isCancelled, active, web.url == url else { return }
                if status == "de" || status == "en" {
                    owner.language = status
                    needsPlay = false
                    deadline?.cancel()
                    owner.loading = false
                } else {
                    switch status {
                    case "defer-en": noVideo(.englishOnly)
                    case "foreign": noVideo(.audio)
                    case "no-player": lastIssue = .noPlayer
                    case "runtime": lastIssue = .runtime
                    case "audio": lastIssue = .audio
                    case "starting": lastIssue = .stalled
                    default: lastIssue = .missing
                    }
                    // A player can appear well before its metadata or audio
                    // tracks arrive. Give it the full deadline in that case.
                    if !web.isLoading && (status == "no-player" || status == "runtime") {
                        playChecks += 1
                        if playChecks >= 15 { noVideo(lastIssue) }
                    } else { playChecks = 0 }
                    return
                }
            } else if needsPlay {
                // Forward the user's single Play request once, and only to an
                // enabled, unobscured play control. Consent stays with the user.
                let start = """
                    (() => {
                        if ([...document.querySelectorAll('[role="dialog"], [aria-modal="true"]')]
                            .some(el => el.getClientRects().length > 0)) return false;
                        if ([...document.querySelectorAll('video')].some(v => !v.paused)) return true;
                        const host = location.hostname;
                        let targets = [];
                        if (host === 'www.justwatch.com') {
                            // The Plus trial can have the same label. Only the
                            // dedicated free film hero can start automatically.
                            targets = Array.from(document.querySelectorAll('.avod-hero__play-button .jwt-play'))
                                .filter(el => el.querySelector('img[alt="JustWatch TV Free"]') &&
                                    el.innerText.trim() === 'Gratis streamen' && !el.closest('a, [clickouttype]'));
                        } else if (host === 'www.netzkino.de') {
                            targets = document.querySelectorAll('main [role="button"][aria-label="Jetzt abspielen"], main button[aria-label="Jetzt abspielen"]');
                        } else if (host === 'www.dailyme.de') {
                            targets = document.querySelectorAll('img[alt="Play"]');
                        }
                        if (targets.length !== 1) return false;
                        const target = targets[0];
                        if (target.closest('[disabled], [aria-disabled="true"], [inert]')) return false;
                        const rect = target.getBoundingClientRect();
                        const center = document.elementFromPoint(rect.x + rect.width / 2, rect.y + rect.height / 2);
                        if (!rect.width || !rect.height || !target.contains(center)) return false;
                        target.click();
                        return true;
                    })()
                    """
                let started = try? await web.evaluateJavaScript(start) as? Bool
                playChecks += 1
                if started == true || playChecks >= 45 { needsPlay = false }
                guard active, !Task.isCancelled, web.url == url else { return }
            }
            let limits = owner.page.runtimeRange
            let videos = owner.page.isKinoX ? FilmPlaybackScripts.pageVideos : "Array.from(document.querySelectorAll('video'))"
            let script = """
                (() => {
                    const matching = \(videos).filter(
                        el => !el.paused && el.readyState >= 2 && Number.isFinite(el.duration)
                            && el.duration >= \(limits.lowerBound) && el.duration <= \(limits.upperBound) && el.currentTime > 0);
                    const v = matching.length === 1 && matching[0];
                    return v ? [v.currentTime, v.duration] : [];
                })()
                """
            guard let values = try? await web.evaluateJavaScript(script) as? [Double],
                  values.count == 2, !Task.isCancelled, active, web.url == url,
                  var record = owner.page.progress(id: id, seconds: values[0], duration: values[1]) else { return }
            if owner.language == nil {
                let audio = try? await FilmPlaybackScripts.run(FilmPlaybackScripts.selectFeatureAudio, on: web,
                    arguments: ["seconds": values[1]], as: String.self)
                guard !Task.isCancelled, active, web.url == url else { return }
                if audio == "foreign" {
                    stop()
                    owner.failure = "Dieser Film hat weder deutschen noch englischen Ton."
                    return
                }
                owner.language = (audio == "de" || audio == "en") ? audio : owner.page.audioLanguage
            }
            record.audioLanguage = owner.language ?? owner.page.audioLanguage
            if let resume = position {
                if values[0] < 12, resume > values[0] + 5, resume < values[1] {
                    let seek = """
                        (() => {
                            const v = \(videos).find(
                                el => !el.paused && el.duration === \(values[1]) && el.currentTime < 12);
                            if (v && v.seekable.length && v.seekable.end(v.seekable.length-1) >= \(resume)) {
                                v.currentTime = \(resume);
                                return true;
                            }
                            return false;
                        })()
                        """
                    if (try? await web.evaluateJavaScript(seek) as? Bool) == true { position = nil }
                    return
                }
                position = nil
            }
            last = record
            let availability = CatalogAvailabilityStore.shared
            if availability.state(owner.page.historyTitle.id) != .played {
                availability.set(id: owner.page.historyTitle.id, state: .played)
            }
            if Date().timeIntervalSince(lastSave) >= 12 {
                ContinueWatchingManager.shared.save(record)
                lastSave = Date()
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { failed(nil) }

        private func failed(_ error: Error?) {
            guard active, (error as NSError?)?.code != NSURLErrorCancelled else { return }
            if owner.page.isKinoX && owner.loading { noVideo(); return }
            stop()
            owner.loading = false
            owner.failure = "Der Filmplayer konnte nicht geladen werden. Du kannst es erneut versuchen oder den Film beim Anbieter öffnen."
        }
    }
}

enum FilmPlaybackScripts {
    @MainActor static func start(on browser: WKWebView, page: FilmPortalPage, deferEnglish: Bool) async throws -> String {
        let limits = page.runtimeRange
        return try await run(startMovie, on: browser,
            arguments: ["minimum": limits.lowerBound, "maximum": limits.upperBound, "deferEnglish": deferEnglish],
            as: String.self)
    }

    // The two "in:" labels select WebKit's callback API, even after "await".
    // Always consume its Result explicitly and resume with the promised type.
    @MainActor static func run<Value: Sendable>(_ script: String, on browser: WKWebView,
                                                arguments: [String: Any], as: Value.Type) async throws -> Value {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, Error>) in
            browser.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .defaultClient) { result in
                switch result {
                case .success(let value):
                    if let typed = value as? Value {
                        continuation.resume(returning: typed)
                    } else {
                        continuation.resume(throwing: FilmPlaybackError.connection)
                    }
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static let visibleTitles = """
        Array.from(document.querySelectorAll('a[href]')).filter(a =>
            a.getClientRects().length && a.innerText.trim() && a.origin === new URL(document.baseURI).origin)
            .slice(0, 500).map(a => [a.innerText.trim(), a.href])
        """

    /// Runs on the selected feature only, never on a preview or an ad.
    private static let chooseAudio = #"""
        function chooseAudio(video, deferEnglish) {
            const code = value => {
                const tag = (value || "").trim().toLowerCase();
                if (/^(de(?:[-_][a-z]+)?|ger|deu|deutsch|german)$/.test(tag)) return "de";
                if (/^(en(?:[-_][a-z]+)?|eng|english|englisch)$/.test(tag)) return "en";
                return !tag || tag === "und" ? "" : "foreign";
            };
            const tracks = Array.from(video.audioTracks || []);
            const language = t => code(t.language) || code(t.label);
            const match = tracks.find(t => language(t) === "de") || tracks.find(t => language(t) === "en");
            const declared = video.getAttribute("data-audio-language") || video.getAttribute("lang");
            const audio = match ? language(match) : tracks.some(t => code(t.language)) ? "foreign" : code(declared);
            if (audio === "foreign") { video.pause(); return "foreign"; }
            if (audio === "en" && deferEnglish) { video.pause(); return "defer-en"; }
            if (match) {
                for (const t of tracks) t.enabled = t === match;
                if (!match.enabled) return "";
            } else if (tracks.length > 1) { return ""; }
            return audio;
        }
        """#

    static let selectFeatureAudio = chooseAudio + """

        const video = Array.from(document.querySelectorAll("video")).find(v =>
            v.duration === seconds && !v.paused && v.readyState >= 2 && v.currentTime > 0);
        return video ? chooseAudio(video, false) : "";
        """

    // contentDocument is only available to same-origin documents. Leave
    // third-party players and their access controls entirely to their owners.
    static let pageVideos = #"""
        [document, ...Array.from(document.querySelectorAll("iframe"))
            .filter(frame => frame.getClientRects().length)
            .map(frame => frame.contentDocument).filter(Boolean)]
            .flatMap(doc => Array.from(doc.querySelectorAll("video")))
            .filter(v => v.getClientRects().length)
        """#

    static let startMovie = chooseAudio + #"""

        const blocked = doc => Array.from(doc.querySelectorAll('[role="dialog"], [aria-modal="true"]'))
            .some(el => el.getClientRects().length > 0);
        if (blocked(document)) return "waiting";
        const visible = \#(pageVideos);
        if (!visible.length) return "no-player";
        if (visible.some(v => v.ownerDocument && blocked(v.ownerDocument))) return "waiting";
        const only = visible.length === 1 && visible[0];
        if (only && only.readyState === 0 && only.preload === "none" && !only.error &&
            (only.currentSrc || only.getAttribute("src") || only.querySelector("source[src]"))) {
            only.preload = "metadata";
            only.load();
            return "waiting";
        }
        const available = visible.filter(v => v.readyState >= 1 && Number.isFinite(v.duration));
        const videos = available.filter(v => v.duration >= minimum && v.duration <= maximum);
        if (!videos.length && available.length === visible.length) return "runtime";
        if (videos.length !== 1) return "waiting";
        const video = videos[0];
        const audio = chooseAudio(video, deferEnglish);
        if (!audio) { video.pause(); return "audio"; }
        if (audio !== "de" && audio !== "en") return audio;
        video.controls = true;
        video.playsInline = true;
        video.muted = false;
        if (video.paused) {
            try { await video.play(); } catch { return "starting"; }
        }
        if (video.paused || video.readyState < 2 || video.currentTime <= 0) return "starting";
        video.ownerDocument?.defaultView?.frameElement?.scrollIntoView({block:"center"});
        video.scrollIntoView({block:"center"});
        return audio;
        """#
}
/// One Play action starts the public title lookup. The catalogue itself never
/// becomes a playback or history URL. Do not retry denied requests.
struct MovieLookupPlayer: View {
    let title: CatalogTitle
    let searchURL: URL
    let saved: ContinueWatchingItem?
    let englishBackup: FilmPortalPage?
    let close: () -> Void
    @State private var choices: [FilmPortalPage] = []
    @State private var lastIssue: FilmLookupIssue = .missing
    @State private var failure: String?
    @State private var attempt = UUID()

    var body: some View {
        if let page = choices.first {
            FilmPortalPlayer(page: page, saved: saved, close: close,
                deferEnglish: choices.count > 1, onMissingVideo: advance)
                .id(page.playerURL)
        } else {
            ZStack {
                Color.black.ignoresSafeArea()
                if failure == nil {
                    MovieLookupBrowser(searchURL: searchURL) { result in
                        switch result {
                        case .success(let rows):
                            choices = KinoXFilmSearch.candidates(rows, for: title) + [englishBackup].compactMap { $0 }
                            #if DEBUG
                            print("FILM_LOOKUP titles=\(rows.count) matches=\(choices.count)")
                            #endif
                            if choices.isEmpty { failure = "Keine passende Fassung auf Deutsch oder Englisch gefunden." }
                        case .failure(let reason):
                            #if DEBUG
                            print("FILM_LOOKUP failure=\(reason)")
                            #endif
                            if let englishBackup { choices = [englishBackup] }
                            else {
                                failure = reason == .restricted
                                    ? "KinoX hat den Zugriff abgelehnt. Keine andere passende Fassung gefunden."
                                    : "Die Filmquelle ist gerade nicht erreichbar."
                            }
                        }
                        if failure != nil { CatalogAvailabilityStore.shared.set(id: title.id, state: .unavailable) }
                    }
                    .id(attempt)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                VStack(spacing: 18) {
                    HStack {
                        Button(action: close) {
                            Image(systemName: "xmark").frame(width: 44, height: 44)
                        }.accessibilityLabel("Film schließen")
                        Spacer()
                    }
                    Spacer()
                    Text(title.name).font(.title2.bold())
                    if let failure {
                        Text(failure).multilineTextAlignment(.center)
                        Button("Erneut versuchen") {
                            attempt = UUID()
                            lastIssue = .missing
                            self.failure = nil
                        }.buttonStyle(.borderedProminent)
                    } else {
                        ProgressView().tint(.white)
                        Text("Deutsch und Englisch werden geprüft …").foregroundStyle(.secondary)
                    }
                    Spacer()
                }.padding().frame(maxWidth: .infinity, maxHeight: .infinity).background(.black)
            }.foregroundStyle(.white).preferredColorScheme(.dark)
        }
    }

    private func advance(_ issue: FilmLookupIssue) {
        guard let current = choices.first else { return }
        #if DEBUG
        print("FILM_LOOKUP player=\(issue)")
        #endif
        if issue.rawValue > lastIssue.rawValue { lastIssue = issue }
        choices = FilmPortalPage.remaining(after: issue, in: choices)
        if choices.isEmpty {
            failure = lastIssue.message
            CatalogAvailabilityStore.shared.set(id: current.historyTitle.id, state: .unavailable)
        }
    }

}

/// Read only visible public film titles from the normal results document.
/// Never submit forms, accept prompts, follow external redirects or import a session.
struct MovieLookupBrowser: UIViewRepresentable {
    let searchURL: URL
    let finished: (Result<[[String]], FilmPlaybackError>) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let browser = WKWebView(frame: .zero, configuration: config)
        browser.navigationDelegate = context.coordinator
        browser.load(URLRequest(url: searchURL, timeoutInterval: 8))
        context.coordinator.startTimer()
        return browser
    }

    func updateUIView(_ browser: WKWebView, context: Context) {}
    static func dismantleUIView(_ browser: WKWebView, coordinator: Coordinator) {
        coordinator.cancel()
        browser.navigationDelegate = nil
        browser.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        private let owner: MovieLookupBrowser
        private var done = false
        private var timer: Task<Void, Never>?

        init(_ owner: MovieLookupBrowser) { self.owner = owner }
        func startTimer() {
            timer = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 10_000_000_000) } catch { return }
                self?.finish(.failure(.connection))
            }
        }
        func cancel() { done = true; timer?.cancel() }
        private func finish(_ result: Result<[[String]], FilmPlaybackError>) {
            guard !done else { return }
            cancel()
            owner.finished(result)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let allowed = !done && action.targetFrame?.isMainFrame == true && action.request.url == owner.searchURL
            decisionHandler(allowed ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            let status = (response.response as? HTTPURLResponse)?.statusCode
            let allowed = response.response.url == owner.searchURL && status == 200 && response.canShowMIMEType
            decisionHandler(allowed ? .allow : .cancel)
            if !allowed { finish(.failure(status == 403 || status == 401 ? .restricted : .connection)) }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !done, webView.url == owner.searchURL else { return }
            webView.evaluateJavaScript(FilmPlaybackScripts.visibleTitles) { [weak self] value, _ in
                if let rows = value as? [[String]] { self?.finish(.success(rows)) }
                else { self?.finish(.failure(.connection)) }
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            finish(.failure(.connection))
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            finish(.failure(.connection))
        }
    }
}

#endif

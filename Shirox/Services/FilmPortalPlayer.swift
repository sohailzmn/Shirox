#if os(iOS)
import SwiftUI
import WebKit

/// The rights holder's own player handles video, consent, ads and audio.
struct FilmPortalPlayer: View {
    let page: FilmPortalPage
    let saved: ContinueWatchingItem?
    let close: () -> Void
    @State private var failure: String?
    @State private var loading = true
    @State private var attempt = UUID()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Button(action: close) {
                    Image(systemName: "xmark").font(.headline).frame(width: 44, height: 44)
                }.accessibilityLabel("Film schließen")
                VStack(alignment: .leading, spacing: 2) {
                    Text(page.title.name).font(.headline).lineLimit(1)
                    Text(page.title.filmChannel ?? "Film").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if loading { ProgressView().tint(.white) }
                Button(action: retry) {
                    Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
                }.accessibilityLabel("Player neu laden")
                Link(destination: page.playerURL) {
                    Image(systemName: "safari").frame(width: 44, height: 44)
                }.accessibilityLabel("Beim Anbieter öffnen")
            }.padding(.horizontal, 8)
            if let failure {
                Spacer()
                VStack(spacing: 18) {
                    Image(systemName: "film").font(.largeTitle)
                    Text(failure).multilineTextAlignment(.center)
                    Button("Erneut versuchen", action: retry).buttonStyle(.borderedProminent)
                    Link("Beim Anbieter öffnen", destination: page.playerURL)
                }.padding(24)
                Spacer()
            } else {
                PortalWebView(page: page, saved: saved, loading: $loading, failure: $failure)
                    .id(attempt)
            }
        }.foregroundStyle(.white).background(Color.black.ignoresSafeArea()).preferredColorScheme(.dark)
    }

    private func retry() {
        failure = nil
        loading = true
        attempt = UUID()
    }
}

private struct PortalWebView: UIViewRepresentable {
    let page: FilmPortalPage
    let saved: ContinueWatchingItem?
    @Binding var loading: Bool
    @Binding var failure: String?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.isOpaque = false
        web.backgroundColor = .black
        web.scrollView.backgroundColor = .black
        web.load(URLRequest(url: page.playerURL, timeoutInterval: 20))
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
        private var monitor: Task<Void, Never>?
        private var last: ContinueWatchingItem?
        private var lastSave = Date.distantPast
        private var active = true

        init(_ view: PortalWebView) {
            owner = view
            let title = view.page.title
            let recent = ContinueWatchingManager.shared.latestItem(aniListID: nil, moduleId: title.moduleID,
                mediaTitle: title.name, detailHref: title.sourceHref)
            let item = recent ?? view.saved
            position = view.page.position(item)
            id = item?.id ?? UUID()
            super.init()
        }

        func stop() {
            active = false
            monitor?.cancel()
            if let last { ContinueWatchingManager.shared.save(last) }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard active else { return }
            owner.loading = false
            monitor?.cancel()
            guard let url = webView.url, owner.page.accepts(url) else { return }
            // A loaded website may still be showing a disabled player or an
            // error page. Only the running feature below confirms playback.
            monitor = Task { [weak self, weak webView] in
                while !Task.isCancelled {
                    guard let self, let webView, self.active else { return }
                    await self.observe(webView)
                    let delay: UInt64 = self.needsPlay ? 800_000_000 : 3_000_000_000
                    do { try await Task.sleep(nanoseconds: delay) } catch { return }
                }
            }
        }

        // Only a playing, feature-length HTML video on the selected film page
        // is eligible for progress. A preview or advertisement must never
        // overwrite a position. Cross-origin players keep their own progress.
        private func observe(_ web: WKWebView) async {
            guard let url = web.url, owner.page.accepts(url) else { return }
            if needsPlay {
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
            let script = """
                (() => {
                    const v = Array.from(document.querySelectorAll('video')).find(
                        el => !el.paused && el.readyState >= 2 && Number.isFinite(el.duration)
                            && el.duration >= 2700 && el.currentTime > 0);
                    return v ? [v.currentTime, v.duration] : [];
                })()
                """
            guard let values = try? await web.evaluateJavaScript(script) as? [Double],
                  values.count == 2, !Task.isCancelled, active, web.url == url,
                  let record = owner.page.progress(id: id, seconds: values[0], duration: values[1]) else { return }
            if let resume = position {
                if values[0] < 12, resume > values[0] + 5, resume < values[1] {
                    let seek = """
                        (() => {
                            const v = Array.from(document.querySelectorAll('video')).find(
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
            if availability.state(owner.page.title.id) != .played {
                availability.set(id: owner.page.title.id, state: .played)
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
            owner.loading = false
            owner.failure = "Der Filmplayer konnte nicht geladen werden. Du kannst es erneut versuchen oder den Film beim Anbieter öffnen."
        }
    }
}
#endif

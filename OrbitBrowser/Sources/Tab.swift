import SwiftUI
import WebKit

private final class Bridge: NSObject, WKScriptMessageHandler {
    weak var owner: BrowserTab?
    @MainActor func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        owner?.receive(message)
    }
}

@MainActor final class BrowserTab: NSObject, ObservableObject, Identifiable, WKNavigationDelegate, WKUIDelegate {
    let id = UUID()
    let web: WKWebView
    let library: Library
    @Published var location: URL?
    @Published var pageTitle = ""
    @Published var loading = false
    @Published var back = false
    @Published var forward = false
    @Published var blocked = 0
    @Published var failure: String?
    @Published var notice: String?
    @Published var episode: Episode?
    @Published var next: URL?
    @Published var playing = false
    @Published var duration = 0.0
    @Published var position = 0.0
    @Published var audio = ""
    @Published var expanded = false
    @Published var rate = 1.0
    @Published var muted = false
    @Published var buffering = false
    @Published var captions = false
    @Published var canCaption = false
    @Published var canPiP = false
    @Published var pip = false
    @Published var filled = false
    @Published var manualResume: Double?
    @Published var cues: [SkipRange] = []
    private var nativeCues: [SkipRange] = []
    private var onlineCues: [SkipRange] = []
    private var malID: Int?
    private var chapterKey: String?
    private var chapterRequest: Task<Void, Never>?
    private var playerFrame: WKFrameInfo?
    private var childFrames = [WKFrameInfo]()
    private var presentationID = UUID()
    private var entering = false
    private var continueInPlayer: String?
    private var lastSave = Date.distantPast
    private var lastPlaying = Date.distantPast
    private var hideNotice: Task<Void, Never>?
    private var initial: URL?
    private var committed: URL?
    private var allowedResponse: URL?
    private var observedLink: (url: URL, date: Date)?
    private var ready = false
    private var restored = false
    private var pendingAutoNext: Task<Void, Never>?
    private var observation: NSKeyValueObservation?
    private var navID = UUID()

    init(library: Library) {
        self.library = library
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        #if ORBIT_SMOKE && targetEnvironment(simulator)
        config.mediaTypesRequiringUserActionForPlayback = []
        #endif
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let bridge = Bridge()
        let scripts = config.userContentController
        scripts.add(bridge, contentWorld: .defaultClient, name: "orbit")
        let trustedTap = """
        document.addEventListener("click", event => {
            if (!event.isTrusted) return;
            const anchor = event.composedPath().find(el => el.tagName === "A" && el.href);
            if (anchor && anchor.href.length < 4096)
                webkit.messageHandlers.orbit.postMessage({type:"tap",href:anchor.href});
        },true);
        """
        scripts.addUserScript(WKUserScript(source: trustedTap, injectionTime: .atDocumentStart,
                                         forMainFrameOnly: true, in: .defaultClient))
        if let source = Bundle.main.url(forResource: "PlayerScript", withExtension: "js"),
           let js = try? String(contentsOf: source, encoding: .utf8) {
            scripts.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentEnd,
                                               forMainFrameOnly: false, in: .defaultClient))
        }
        web = WKWebView(frame: .zero, configuration: config)
        super.init()
        bridge.owner = self
        web.navigationDelegate = self
        web.uiDelegate = self
        web.isOpaque = false
        web.backgroundColor = UIColor(red: 0.045, green: 0.055, blue: 0.08, alpha: 1)
        web.scrollView.backgroundColor = web.backgroundColor
        web.allowsBackForwardNavigationGestures = true
        observation = web.observe(\.url, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, !self.web.isLoading, let url = self.web.url,
                      url.host == self.committed?.host, self.location != nil else { return }
                self.commit(url)
            }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(filtersChanged), name: .orbitFiltersChanged, object: nil)
        Filters.shared.whenReady { [weak self] in
            guard let self else { return }
            self.filtersChanged()
            self.ready = true
            if let url = self.initial { self.open(url) }
        }
    }

    @objc private func filtersChanged() {
        let c = web.configuration.userContentController
        c.removeAllContentRuleLists()
        Filters.shared.lists.forEach { c.add($0) }
    }

    func notify(_ text: String) {
        notice = text
        hideNotice?.cancel()
        hideNotice = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 2_500_000_000) } catch { return }
            self?.notice = nil
        }
    }

    func submit(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if text.contains("://") || (text.contains(".") && !text.contains(" ")) {
            guard let url = URL(string: text.contains("://") ? text : "https://" + text) else {
                notify("Ungültige Adresse"); return
            }
            open(url)
        } else {
            var c = URLComponents(string: "https://duckduckgo.com/")!
            c.queryItems = [URLQueryItem(name: "q", value: text)]
            if let url = c.url { open(url) }
        }
    }

    func open(_ url: URL) {
        guard permitted(url, from: nil, direct: true, main: true) else { reject(); return }
        initial = url
        guard ready else { notify(Filters.shared.message); return }
        continueInPlayer = expanded && url == next ? Episode.parse(url)?.key : nil
        resetPlayer()
        episode = nil
        location = url
        loading = true
        failure = nil
        pageTitle = ""
        web.load(URLRequest(url: url, timeoutInterval: 30))
    }

    func pauseTab() {
        save()
        pendingAutoNext?.cancel()
        web.pauseAllMediaPlayback(completionHandler: nil)
    }

    func close() {
        pauseTab()
        web.stopLoading()
        resetPlayer()
        web.navigationDelegate = nil
        web.uiDelegate = nil
        observation = nil
    }

    func reload() {
        if let url = location { open(url) }
    }

    func history(_ goBack: Bool) {
        guard let item = goBack ? web.backForwardList.backItem : web.backForwardList.forwardItem else { return }
        initial = item.url
        failure = nil
        web.go(to: item)
    }

    private func permitted(_ url: URL, from source: URL?, direct: Bool, main: Bool) -> Bool {
        WebProtection.allow(url, from: source, userInitiated: direct, isMainFrame: main, newWindow: false, enabled: true)
            && !AdDomains.blocks(url, hosts: Filters.shared.hosts)
    }

    private func reject(main: Bool = true) {
        blocked += 1
        if main { notify("Weiterleitung blockiert") }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url, let frame = action.targetFrame, ready else {
            blocked += 1
            decisionHandler(.cancel)
            return
        }
        let main = frame.isMainFrame
        let typed = main && initial == url
        let tap = action.sourceFrame.isMainFrame && action.navigationType == .linkActivated &&
            observedLink?.url == url && Date().timeIntervalSince(observedLink?.date ?? .distantPast) < 1.5
        // On episode pages even a tap may have landed on an invisible advertising
        // link. Keep playback inside the site unless navigation came from Orbit.
        let direct = typed || (main && tap && episode == nil) || action.navigationType == .backForward
        if main { initial = nil; observedLink = nil }
        guard !action.shouldPerformDownload,
              permitted(url, from: committed ?? location, direct: direct, main: main),
              !main || action.sourceFrame.isMainFrame || typed else {
            reject(main: main)
            decisionHandler(.cancel)
            return
        }
        if main {
            allowedResponse = url
            failure = nil
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        guard response.isForMainFrame else { decisionHandler(.allow); return }
        guard let url = response.response.url,
              permitted(url, from: allowedResponse ?? committed ?? location, direct: false, main: true),
              response.canShowMIMEType else {
            reject()
            loading = false
            if committed == nil { failure = "Dieses Ziel wurde vom Schutz gestoppt." }
            else { location = committed }
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        guard let url = webView.url,
              !permitted(url, from: allowedResponse ?? committed ?? location, direct: false, main: true) else { return }
        webView.stopLoading()
        reject()
        loading = false
        if committed == nil { failure = "Externe Weiterleitung blockiert." }
        else { location = committed }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        blocked += 1
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        blocked += 1; completionHandler()
    }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        blocked += 1; completionHandler(false)
    }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        blocked += 1; completionHandler(nil)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { loading = true }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard let url = webView.url else { return }
        resetPlayer()
        episode = nil
        commit(url)
    }
    private func commit(_ url: URL) {
        let ep = Episode.parse(url)
        if episode?.key != ep?.key { resetPlayer() }
        episode = ep
        location = url
        committed = url
        back = web.canGoBack
        forward = web.canGoForward
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let url = webView.url { commit(url) }
        pageTitle = webView.title ?? ""
        loading = false
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        resetPlayer()
        loading = false; failure = "Der Tab wurde beendet. Bitte lade die Seite erneut."
    }
    private func failed(_ error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        loading = false
        failure = "Seite nicht erreichbar. " + error.localizedDescription
    }


    func save() {
        guard let episode, duration > 0, manualResume == nil else { return }
        library.save(episode, current: position, duration: duration, next: next)
        lastSave = Date()
    }

    private func resetPlayer() {
        save()
        leavePlayer()
        navID = UUID()
        pendingAutoNext?.cancel()
        chapterRequest?.cancel()
        chapterKey = nil
        malID = nil
        next = nil
        playerFrame = nil
        childFrames.removeAll()
        rate = 1
        muted = false
        buffering = false
        captions = false
        canCaption = false
        canPiP = false
        pip = false
        observedLink = nil
        nativeCues = []
        onlineCues = []
        cues = []
        audio = ""
        position = 0
        duration = 0
        playing = false
        expanded = false
        restored = false
        manualResume = nil
        lastSave = .distantPast
        lastPlaying = .distantPast
    }

    func receive(_ event: WKScriptMessage) {
        guard event.webView === web, let info = event.body as? [String: Any],
              let type = info["type"] as? String else { return }
        let frame = event.frameInfo
        if type == "tap", frame.isMainFrame, let s = info["href"] as? String, let dest = URL(string: s) {
            observedLink = (dest, Date())
            return
        }
        guard let current = web.url, Episode.supports(current),
              let ep = Episode.parse(current), committed?.host == current.host else { return }
        if ep.key != episode?.key { commit(current) }
        if type == "ready", !frame.isMainFrame, frame.securityOrigin.protocol == "https" {
            if childFrames.count >= 48 { childFrames.removeFirst() }
            childFrames.append(frame)
            web.evaluateJavaScript("globalThis.orbitPlayer?.activate()", in: frame, in: .defaultClient) { _ in }
            return
        }
        if type == "fullscreen", let value = info["expanded"] as? Bool,
           let playerFrame, playerFrame.isMainFrame == frame.isMainFrame,
           playerFrame.securityOrigin.host == frame.securityOrigin.host {
            if value { enterPlayer() } else { leavePlayer() }
            return
        }
        if type == "page", frame.isMainFrame {
            let links = (info["links"] as? [[String:Any]] ?? []).prefix(500).compactMap { row -> URL? in
                guard let href = row["href"] as? String, href.count < 600 else { return nil }
                return URL(string: href)
            }
            next = ep.next(in: links)
            malID = (info["malID"] as? NSNumber)?.intValue
            checkChapters()
            return
        }
        guard type == "video", info["visible"] as? Bool == true,
              let seconds = (info["currentTime"] as? NSNumber)?.doubleValue,
              let length = (info["duration"] as? NSNumber)?.doubleValue,
              (180...14400).contains(length), (0...length).contains(seconds) else { return }
        let active = info["playing"] as? Bool == true
        let same = playerFrame?.securityOrigin.host == frame.securityOrigin.host && abs(duration-length) < 1
        if !same && (!active || (playing && Date().timeIntervalSince(lastPlaying) < 2)) { return }
        if active { lastPlaying = Date() }
        playerFrame = frame
        let wasPlaying = playing
        playing = active
        duration = length
        position = seconds
        if let speed = (info["rate"] as? NSNumber)?.doubleValue, speed.isFinite { rate = speed }
        muted = info["muted"] as? Bool == true
        buffering = info["buffering"] as? Bool == true
        captions = info["captions"] as? Bool == true
        canCaption = info["hasCaptions"] as? Bool == true
        canPiP = info["canPiP"] as? Bool == true
        pip = info["pip"] as? Bool == true
        if active, continueInPlayer == ep.key { continueInPlayer = nil; enterPlayer() }
        audio = String((info["language"] as? String ?? "").prefix(6))
        if let values = info["segments"] as? [[String:Any]] {
            nativeCues = values.prefix(20).compactMap { row in
                guard let kind = row["kind"] as? String, let start = row["start"] as? Double,
                      let end = row["end"] as? Double else { return nil }
                return SkipRange(kind: kind, start: start, end: end)
            }
        }
        checkChapters()
        if !restored && active {
            restored = true
            if let visit = library.visits.first(where: { $0.id == ep.key }),
               !visit.finished, visit.current > 8, abs(visit.duration - length) <= 12, seconds < 6 {
                manualResume = visit.current
                seek(visit.current)
                return
            }
        }
        if let resume = manualResume {
            if abs(seconds - resume) < 6 || seconds >= resume { manualResume = nil }
            else { return }
        }
        if Date().timeIntervalSince(lastSave) >= 5 || wasPlaying != playing { save() }
        if info["ended"] as? Bool == true, seconds >= length - 1, let next,
           UserDefaults.standard.bool(forKey: "autoNext"), web.window != nil {
            let token = navID
            pendingAutoNext?.cancel()
            pendingAutoNext = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 800_000_000) } catch { return }
                guard let self, self.navID == token, self.web.window != nil, !self.playing else { return }
                self.open(next)
            }
        }
    }

    func checkChapters() {
        let online = UserDefaults.standard.bool(forKey: "chapters")
        if !online { chapterRequest?.cancel(); chapterKey = nil; onlineCues = [] }
        cues = nativeCues + onlineCues.filter { marker in !nativeCues.contains { $0.kind == marker.kind } }
        guard online, let episode, episode.isAnime, duration > 0 else { return }
        let key = episode.key + "-\(malID ?? 0)-\(Int(duration))"
        if chapterKey == key { return }
        chapterKey = key
        chapterRequest?.cancel()
        let length = duration, mal = malID
        chapterRequest = Task { [weak self] in
            let ranges = await AniChapters.fetch(episode: episode, duration: length, malID: mal)
            guard !Task.isCancelled, let self, self.chapterKey == key else { return }
            self.onlineCues = ranges
            self.checkChapters()
        }
    }

    var skip: SkipRange? {
        guard let episode else { return nil }
        return EpisodeSkips.ranges(duration: duration, episode: episode, cues: cues)
            .first { $0.start <= position && position < $0.end - 0.5 }
    }

    private func command(_ expression: String, onSuccess: (() -> Void)? = nil) {
        guard let frame = playerFrame else { return }
        let token = navID
        web.evaluateJavaScript("globalThis.orbitPlayer?." + expression, in: frame, in: .defaultClient) { [weak self] result in
            guard let self, token == self.navID else { return }
            if case let .success(value) = result, value as? Bool == true { onSuccess?() }
            else { self.notify("Der Player unterstützt diese Aktion gerade nicht.") }
        }
    }

    func seek(_ seconds: Double) {
        guard seconds.isFinite, duration > 0 else { return }
        let target = min(duration, max(0, seconds))
        command("seek(\(target))") { [weak self] in self?.position = target }
    }
    func toggle() { command("toggle()") }
    func setRate(_ value: Double) {
        guard (0.5...2).contains(value) else { return }
        command("setRate(\(value))") { [weak self] in self?.rate = value }
    }
    func toggleMute() {
        let value = !muted
        command("setMuted(\(value))") { [weak self] in self?.muted = value }
    }
    func toggleCaptions() {
        let value = !captions
        command("setCaptions(\(value))") { [weak self] in self?.captions = value }
    }
    func togglePiP() { command("togglePiP()") }
    func toggleFill() {
        let value = !filled
        command(value ? "setFit('cover')" : "setFit('contain')") { [weak self] in self?.filled = value }
    }
    func enlarge() {
        if expanded || entering { leavePlayer() } else { enterPlayer() }
    }

    // Keep the original web player in place. Each frame can only resize its
    // own document. The token links a child to its parent for this tap only.
    private func prepareFrames(_ token: String, completion: @escaping () -> Void) {
        let pending = DispatchGroup()
        let script = "globalThis.orbitPlayer?.armFullscreen('\(token)')"
        for frame in [nil as WKFrameInfo?] + childFrames.map({ Optional($0) }) {
            pending.enter()
            web.evaluateJavaScript(script, in: frame, in: .defaultClient) { _ in pending.leave() }
        }
        pending.notify(queue: .main, execute: completion)
    }

    private func enterPlayer() {
        guard let frame = playerFrame, !expanded, !entering, !pip, duration > 0 else { return }
        entering = true
        let id = UUID()
        presentationID = id
        let token = id.uuidString
        let enter = { [weak self] in
            guard let self, self.presentationID == id else { return }
            let script = "globalThis.orbitPlayer?.setExpanded(true,'\(token)')"
            self.web.evaluateJavaScript(script, in: frame, in: .defaultClient) { [weak self] result in
                guard let self, self.presentationID == id else { return }
                guard case let .success(value) = result, value as? Bool == true else {
                    self.leavePlayer()
                    self.notify("Vollbild ist für diesen Player gerade nicht verfügbar.")
                    return
                }
                self.entering = false
                self.web.scrollView.isScrollEnabled = false
                self.web.scrollView.contentInsetAdjustmentBehavior = .never
                self.expanded = true
                if !frame.isMainFrame { self.verifyContainer(id) }
            }
        }
        if frame.isMainFrame { enter() } else { prepareFrames(token, completion: enter) }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, self.entering, self.presentationID == id else { return }
            self.leavePlayer()
            self.notify("Der Player reagiert gerade nicht.")
        }
    }

    private func verifyContainer(_ id: UUID) {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard let self, self.expanded, self.presentationID == id else { return }
            self.web.evaluateJavaScript("globalThis.orbitPlayer?.isExpanded()", in: nil, in: .defaultClient) { [weak self] result in
                guard let self, self.presentationID == id, self.expanded else { return }
                if case let .success(value) = result, value as? Bool == true { return }
                self.leavePlayer()
                self.notify("Der eingebettete Player lässt sich nicht vergrößern.")
            }
        }
    }

    func leavePlayer() {
        guard expanded || entering else { return }
        presentationID = UUID()
        entering = false
        expanded = false
        filled = false
        web.scrollView.isScrollEnabled = true
        web.scrollView.contentInsetAdjustmentBehavior = .automatic
        if let frame = playerFrame {
            web.evaluateJavaScript("globalThis.orbitPlayer?.setExpanded(false)", in: frame, in: .defaultClient) { _ in }
        }
        for frame in [nil as WKFrameInfo?] + childFrames.map({ Optional($0) }) {
            web.evaluateJavaScript("globalThis.orbitPlayer?.armFullscreen(false)", in: frame, in: .defaultClient) { _ in }
        }
    }
}

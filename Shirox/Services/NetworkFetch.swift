import Combine
#if os(iOS)
import UIKit
#endif

#if os(tvOS)
    import FakeWebKit
#else
    import WebKit
#endif

@preconcurrency import JavaScriptCore

// MARK: - Date Formatting Extensions

extension Date {
    func timeAgo() -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f.localizedString(for: self, relativeTo: Date())
    }
}

extension Int {
    func toTimeAgo() -> String {
        Date(timeIntervalSince1970: TimeInterval(self)).timeAgo()
    }
}

// MARK: - URLSession User Agent

extension URLSession {
    static var randomUserAgent: String {
        let agents = [
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
            "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        ]
        return agents.randomElement() ?? agents[0]
    }
}

// MARK: - NetworkFetchOptions

struct NetworkFetchOptions {
    let timeoutSeconds: Int
    let headers: [String: String]
    let cutoff: String?
    let returnHTML: Bool
    let returnCookies: Bool
    let clickSelectors: [String]
    let waitForSelectors: [String]
    let maxWaitTime: Int
    let htmlContent: String?

    init(
        timeoutSeconds: Int = 10,
        headers: [String: String] = [:],
        cutoff: String? = nil,
        returnHTML: Bool = false,
        returnCookies: Bool = true,
        clickSelectors: [String] = [],
        waitForSelectors: [String] = [],
        maxWaitTime: Int = 5,
        htmlContent: String? = nil
    ) {
        self.timeoutSeconds = timeoutSeconds
        self.headers = headers
        self.cutoff = cutoff
        self.returnHTML = returnHTML
        self.returnCookies = returnCookies
        self.clickSelectors = clickSelectors
        self.waitForSelectors = waitForSelectors
        self.maxWaitTime = maxWaitTime
        self.htmlContent = htmlContent
    }
}

// MARK: - JSContext Extensions

extension JSContext {
    @MainActor
    func setupNetworkFetch() {
        let networkFetchNativeFunction: @convention(block) (String, JSValue?, JSValue, JSValue) -> Void = { urlString, optionsValue, resolve, reject in
            Task { @MainActor in
                var options = NetworkFetchOptions()

                if let optionsDict = optionsValue?.toDictionary() {
                    let timeoutSeconds = optionsDict["timeoutSeconds"] as? Int ?? 10
                    let headers = optionsDict["headers"] as? [String: String] ?? [:]
                    let cutoff = optionsDict["cutoff"] as? String
                    let returnHTML = optionsDict["returnHTML"] as? Bool ?? false
                    let returnCookies = optionsDict["returnCookies"] as? Bool ?? true
                    let clickSelectors = optionsDict["clickSelectors"] as? [String] ?? []
                    let waitForSelectors = optionsDict["waitForSelectors"] as? [String] ?? []
                    let maxWaitTime = optionsDict["maxWaitTime"] as? Int ?? 5
                    let htmlContent = optionsDict["htmlContent"] as? String

                    options = NetworkFetchOptions(
                        timeoutSeconds: timeoutSeconds,
                        headers: headers,
                        cutoff: cutoff,
                        returnHTML: returnHTML,
                        returnCookies: returnCookies,
                        clickSelectors: clickSelectors,
                        waitForSelectors: waitForSelectors,
                        maxWaitTime: maxWaitTime,
                        htmlContent: htmlContent
                    )
                }

                NetworkFetchManager.shared.performNetworkFetch(
                    urlString: urlString,
                    options: options,
                    resolve: resolve,
                    reject: reject
                )
            }
        }

        self.setObject(networkFetchNativeFunction, forKeyedSubscript: "networkFetchNative" as NSString)

        let networkFetchDefinition = """
            function networkFetch(url, options = {}) {
                if (typeof options === 'number') {
                    const timeoutSeconds = options;
                    const headers = arguments[2] || {};
                    const cutoff = arguments[3] || null;
                    options = { timeoutSeconds, headers, cutoff };
                }

                const finalOptions = {
                    timeoutSeconds: options.timeoutSeconds || 10,
                    headers: options.headers || {},
                    cutoff: options.cutoff || null,
                    returnHTML: options.returnHTML || false,
                    returnCookies: options.returnCookies !== undefined ? options.returnCookies : true,
                    clickSelectors: options.clickSelectors || [],
                    waitForSelectors: options.waitForSelectors || [],
                    maxWaitTime: options.maxWaitTime || 5,
                    htmlContent: options.htmlContent || null
                };

                return new Promise(function(resolve, reject) {
                    networkFetchNative(url, finalOptions, function(result) {
                        resolve({
                            url: result.originalUrl,
                            originalUrl: result.originalUrl,
                            mediaPageURL: result.mediaPageURL || null,
                            playerPageURL: result.playerPageURL || null,
                            playerHTML: result.playerHTML || null,
                            verificationErrorCode: result.verificationErrorCode || null,
                            verificationResponsePresent: result.verificationResponsePresent || false,
                            verifiedContinuationClicked: result.verifiedContinuationClicked || false,
                            verificationProviderActivated: result.verificationProviderActivated || false,
                            verificationContextMatches: result.verificationContextMatches || false,
                            verificationProofState: result.verificationProofState || null,
                            requests: result.requests,
                            html: result.html || null,
                            cookies: result.cookies || null,
                            success: result.success,
                            error: result.error || null,
                            totalRequests: result.requests.length,
                            cutoffTriggered: result.cutoffTriggered || false,
                            cutoffUrl: result.cutoffUrl || null,
                            htmlCaptured: result.htmlCaptured || false,
                            cookiesCaptured: result.cookiesCaptured || false,
                            elementsClicked: result.elementsClicked || [],
                            waitResults: result.waitResults || {}
                        });
                    }, reject);
                });
            }

            function networkFetchWithHTML(url, timeoutSeconds = 10) {
                return networkFetch(url, {
                    timeoutSeconds: timeoutSeconds,
                    returnHTML: true,
                    returnCookies: true
                });
            }

            function networkFetchWithCutoff(url, cutoff, timeoutSeconds = 10) {
                return networkFetch(url, {
                    timeoutSeconds: timeoutSeconds,
                    cutoff: cutoff,
                    returnCookies: true
                });
            }

            function networkFetchWithClicks(url, clickSelectors, options = {}) {
                return networkFetch(url, {
                    timeoutSeconds: options.timeoutSeconds || 10,
                    headers: options.headers || {},
                    cutoff: options.cutoff || null,
                    returnHTML: options.returnHTML || false,
                    returnCookies: options.returnCookies !== undefined ? options.returnCookies : true,
                    clickSelectors: Array.isArray(clickSelectors) ? clickSelectors : [clickSelectors],
                    waitForSelectors: options.waitForSelectors || [],
                    maxWaitTime: options.maxWaitTime || 5
                });
            }

            function networkFetchWithWaitAndClick(url, waitForSelectors, clickSelectors, options = {}) {
                return networkFetch(url, {
                    timeoutSeconds: options.timeoutSeconds || 10,
                    headers: options.headers || {},
                    cutoff: options.cutoff || null,
                    returnHTML: options.returnHTML || false,
                    returnCookies: options.returnCookies !== undefined ? options.returnCookies : true,
                    clickSelectors: Array.isArray(clickSelectors) ? clickSelectors : [clickSelectors],
                    waitForSelectors: Array.isArray(waitForSelectors) ? waitForSelectors : [waitForSelectors],
                    maxWaitTime: options.maxWaitTime || 5
                });
            }

            function networkFetchFromHTML(htmlContent, options = {}) {
                return networkFetch('', {
                    timeoutSeconds: options.timeoutSeconds || 10,
                    headers: options.headers || {},
                    cutoff: options.cutoff || null,
                    returnHTML: options.returnHTML || false,
                    returnCookies: options.returnCookies !== undefined ? options.returnCookies : true,
                    clickSelectors: options.clickSelectors || [],
                    waitForSelectors: options.waitForSelectors || [],
                    maxWaitTime: options.maxWaitTime || 5,
                    htmlContent: htmlContent
                });
            }
            """

        self.evaluateScript(networkFetchDefinition)
    }

    @MainActor
    func setupNetworkFetchSimple() {
        let networkFetchSimpleNativeFunction: @convention(block) (String, JSValue?, JSValue, JSValue) -> Void = { urlString, optionsValue, resolve, reject in
            Task { @MainActor in
                var timeoutSeconds = 5
                var htmlContent: String? = nil
                var headers: [String: String] = [:]
                if let optionsDict = optionsValue?.toDictionary() {
                    timeoutSeconds = optionsDict["timeoutSeconds"] as? Int ?? 5
                    htmlContent = optionsDict["htmlContent"] as? String
                    headers = optionsDict["headers"] as? [String: String] ?? [:]
                }
                NetworkFetchSimpleManager.shared.performNetworkFetch(
                    urlString: urlString,
                    timeoutSeconds: timeoutSeconds,
                    htmlContent: htmlContent,
                    headers: headers,
                    resolve: resolve,
                    reject: reject
                )
            }
        }
        self.setObject(networkFetchSimpleNativeFunction, forKeyedSubscript: "networkFetchSimpleNative" as NSString)
        let networkFetchSimpleDefinition = """
            function networkFetchSimple(url, options = {}) {
                if (typeof options === 'number') {
                    const timeoutSeconds = options;
                    options = { timeoutSeconds };
                }
                const finalOptions = {
                    timeoutSeconds: options.timeoutSeconds || 5,
                    htmlContent: options.htmlContent || null,
                    headers: options.headers || {}
                };
                return new Promise(function(resolve, reject) {
                    networkFetchSimpleNative(url, finalOptions, function(result) {
                        resolve({
                            url: result.originalUrl,
                            requests: result.requests,
                            success: result.success,
                            error: result.error || null,
                            totalRequests: result.requests.length
                        });
                    }, reject);
                });
            }
            function networkFetchSimpleFromHTML(htmlContent, options = {}) {
                return networkFetchSimple('', {
                    timeoutSeconds: options.timeoutSeconds || 5,
                    htmlContent: htmlContent,
                    headers: options.headers || {}
                });
            }
            """
        self.evaluateScript(networkFetchSimpleDefinition)
    }
}

// MARK: - NetworkFetchSimpleManager

@MainActor
class NetworkFetchSimpleManager: NSObject, ObservableObject {
    static let shared = NetworkFetchSimpleManager()

    private var activeMonitors: [String: NetworkFetchSimpleMonitor] = [:]

    private override init() {
        super.init()
    }

    func performNetworkFetch(urlString: String, timeoutSeconds: Int, htmlContent: String? = nil, headers: [String: String] = [:], resolve: JSValue, reject: JSValue) {
        let monitorId = UUID().uuidString
        let monitor = NetworkFetchSimpleMonitor()
        activeMonitors[monitorId] = monitor
        monitor.startMonitoring(
            urlString: urlString,
            timeoutSeconds: timeoutSeconds,
            htmlContent: htmlContent,
            headers: headers
        ) { [weak self] result in
            self?.activeMonitors.removeValue(forKey: monitorId)
            if !resolve.isUndefined {
                resolve.call(withArguments: [result])
            }
        }
    }
}

// MARK: - NetworkFetchSimpleMonitor

@MainActor
class NetworkFetchSimpleMonitor: NSObject, ObservableObject {
    private var webView: WKWebView?
    private var completionHandler: (([String: Any]) -> Void)?
    private var timer: Timer?

    @Published private(set) var networkRequests: [String] = []

    private var originalUrlString: String = ""

    func startMonitoring(urlString: String, timeoutSeconds: Int, htmlContent: String? = nil, headers: [String: String] = [:], completion: @escaping ([String: Any]) -> Void) {
        originalUrlString = urlString
        completionHandler = completion
        networkRequests.removeAll()
        if let htmlContent = htmlContent, !htmlContent.isEmpty {
            setupWebView()
            loadHTMLContent(htmlContent)
        } else {
            guard let url = URL(string: urlString) else {
                completion([
                    "originalUrl": urlString,
                    "requests": [],
                    "success": false,
                    "error": "Invalid URL format"
                ])
                return
            }
            if HostBlocklist.shared.isBlocked(url) {
                completion([
                    "originalUrl": urlString,
                    "requests": [],
                    "success": false,
                    "error": "Blocked host"
                ])
                return
            }
            setupWebView()
            loadURL(url: url, headers: headers)
        }
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(timeoutSeconds), repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in self?.stopMonitoring() }
        }
    }

    private func loadHTMLContent(_ htmlContent: String) {
        guard let webView = webView else { return }
        addRequest("data:text/html;charset=utf-8,<html_content>")
        webView.loadHTMLString(htmlContent, baseURL: nil)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            self?.simulateUserInteraction()
        }
    }

    private func setupWebView() {
        let config = WKWebViewConfiguration()
        // Use default (shared) store so cookies are preserved across sequential networkFetch calls within one module session
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif
        config.mediaTypesRequiringUserActionForPlayback = []

        let jsCode = """
        (function() {
            const originalFetch = window.fetch;
            const originalXHROpen = XMLHttpRequest.prototype.open;
            const originalXHRSend = XMLHttpRequest.prototype.send;

            window.fetch = function() {
                const url = arguments[0];
                const options = arguments[1] || {};
                try {
                    const fullUrl = new URL(url, window.location.href).href;
                    window.webkit.messageHandlers.networkLogger.postMessage({ type: 'fetch', url: fullUrl });
                } catch(e) {
                    window.webkit.messageHandlers.networkLogger.postMessage({ type: 'fetch', url: url.toString() });
                }
                return originalFetch.apply(this, arguments);
            };

            XMLHttpRequest.prototype.open = function() {
                const method = arguments[0];
                const url = arguments[1];
                try {
                    this._url = new URL(url, window.location.href).href;
                } catch(e) {
                    this._url = url;
                }
                window.webkit.messageHandlers.networkLogger.postMessage({ type: 'xhr-open', url: this._url });
                const self = this;
                const originalOnReadyStateChange = this.onreadystatechange;
                this.onreadystatechange = function() {
                    if (this.readyState === 4) {
                        if (this.responseURL) {
                            window.webkit.messageHandlers.networkLogger.postMessage({ type: 'xhr-response', url: this.responseURL });
                        }
                        try {
                            const responseText = this.responseText;
                            if (responseText) {
                                const urlRegex = /(https?:\\/\\/[^\\s"'<>]+\\.(m3u8|ts|mp4|webm|mkv))/gi;
                                const matches = responseText.match(urlRegex);
                                if (matches) {
                                    matches.forEach(function(match) {
                                        window.webkit.messageHandlers.networkLogger.postMessage({ type: 'response-content', url: match });
                                    });
                                }
                            }
                        } catch(e) {}
                    }
                    if (originalOnReadyStateChange) { originalOnReadyStateChange.apply(this, arguments); }
                };
                return originalXHROpen.apply(this, arguments);
            };

            XMLHttpRequest.prototype.send = function() {
                if (this._url) {
                    window.webkit.messageHandlers.networkLogger.postMessage({ type: 'xhr-send', url: this._url });
                }
                return originalXHRSend.apply(this, arguments);
            };

            const originalWebSocket = window.WebSocket;
            window.WebSocket = function(url, protocols) {
                window.webkit.messageHandlers.networkLogger.postMessage({ type: 'websocket', url: url });
                return new originalWebSocket(url, protocols);
            };

            const hookUrlProperties = function(obj, properties) {
                properties.forEach(function(prop) {
                    if (obj && obj.prototype) {
                        const descriptor = Object.getOwnPropertyDescriptor(obj.prototype, prop) || {};
                        const originalSetter = descriptor.set;
                        if (originalSetter) {
                            Object.defineProperty(obj.prototype, prop, {
                                set: function(value) {
                                    if (typeof value === 'string' && (value.includes('http') || value.includes('.m3u8') || value.includes('.ts'))) {
                                        window.webkit.messageHandlers.networkLogger.postMessage({ type: 'property-set', url: value });
                                    }
                                    return originalSetter.call(this, value);
                                },
                                get: descriptor.get,
                                configurable: true
                            });
                        }
                    }
                });
            };

            hookUrlProperties(HTMLVideoElement, ['src']);
            hookUrlProperties(HTMLSourceElement, ['src']);
            hookUrlProperties(HTMLScriptElement, ['src']);
            hookUrlProperties(HTMLImageElement, ['src']);

            let jwHookAttempts = 0;
            const aggressiveJWHook = function() {
                jwHookAttempts++;
                if (window.jwplayer) {
                    const originalJWPlayer = window.jwplayer;
                    window.jwplayer = function(id) {
                        const player = originalJWPlayer.apply(this, arguments);
                        if (player && player.setup) {
                            const originalSetup = player.setup;
                            player.setup = function(config) {
                                const extractUrls = function(obj, path = '') {
                                    if (!obj) return;
                                    if (typeof obj === 'string' && (obj.includes('http') || obj.includes('.m3u8') || obj.includes('.ts'))) {
                                        window.webkit.messageHandlers.networkLogger.postMessage({ type: 'jwplayer-config', url: obj });
                                    } else if (typeof obj === 'object' && obj !== null) {
                                        Object.keys(obj).forEach(function(key) { extractUrls(obj[key], path + '.' + key); });
                                    }
                                };
                                extractUrls(config);
                                return originalSetup.call(this, config);
                            };
                        }
                        return player;
                    };
                    Object.keys(originalJWPlayer).forEach(function(key) { window.jwplayer[key] = originalJWPlayer[key]; });
                }
                if (jwHookAttempts < 20) { setTimeout(aggressiveJWHook, 200); }
            };
            aggressiveJWHook();

            const nuclearScan = function() {
                Object.keys(window).forEach(function(key) {
                    try {
                        const value = window[key];
                        if (typeof value === 'string' && (value.includes('.m3u8') || value.includes('.ts') || (value.includes('http') && value.includes('.')))) {
                            window.webkit.messageHandlers.networkLogger.postMessage({ type: 'global-variable', url: value });
                        }
                    } catch(e) {}
                });
                document.querySelectorAll('script').forEach(function(script) {
                    if (script.textContent) {
                        const urlRegex = /(https?:\\/\\/[^\\s"'<>]+\\.(m3u8|ts|mp4))/gi;
                        const matches = script.textContent.match(urlRegex);
                        if (matches) {
                            matches.forEach(function(match) {
                                window.webkit.messageHandlers.networkLogger.postMessage({ type: 'script-content', url: match });
                            });
                        }
                    }
                });
                const clickableSelectors = ['button', '.play', '.play-button', '[data-play]', '.video-play', '.jwplayer', '.player', '[id*="player"]', '[class*="play"]', 'div[onclick]', 'span[onclick]', 'a[onclick]'];
                clickableSelectors.forEach(function(selector) {
                    document.querySelectorAll(selector).forEach(function(el) {
                        try { el.click(); } catch(e) {}
                    });
                });
            };
            setTimeout(nuclearScan, 500);
            setTimeout(nuclearScan, 1500);
            setTimeout(nuclearScan, 3000);
        })();
        """

        let userScript = WKUserScript(source: jsCode, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        config.userContentController.addUserScript(userScript)
        #if !os(tvOS)
        config.userContentController.add(self, name: "networkLogger")
        #endif

        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), configuration: config)
        #if !os(tvOS)
        webView?.navigationDelegate = self
        #endif
    }

    private func loadURL(url: URL, headers: [String: String] = [:]) {
        guard let webView = webView else { return }
        var headers = headers
        if let host = url.host {
            let manager = CloudflareBypassManager.shared
            if let cookie = manager.fullCookieHeader(for: host) {
                headers = headers.filter { $0.key.lowercased() != "cookie" && $0.key.lowercased() != "user-agent" }
                headers["Cookie"] = cookie
                if let ua = manager.bypassUserAgent(for: host) { headers["User-Agent"] = ua }
            }
        }
        webView.customUserAgent = headers.first { $0.key.lowercased() == "user-agent" }?.value
        addRequest(url.absoluteString)
        var request = URLRequest(url: url)
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,image/webp,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.5", forHTTPHeaderField: "Accept-Language")
        request.setValue("gzip, deflate, br", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("upgrade-insecure-requests", forHTTPHeaderField: "Upgrade-Insecure-Requests")
        request.setValue("same-origin", forHTTPHeaderField: "Sec-Fetch-Site")
        request.setValue("navigate", forHTTPHeaderField: "Sec-Fetch-Mode")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let randomReferers = ["https://www.google.com/", "https://www.youtube.com/", "https://twitter.com/", "https://www.reddit.com/", "https://www.facebook.com/"]
        if request.value(forHTTPHeaderField: "Referer") == nil {
            request.setValue(randomReferers.randomElement() ?? "https://www.google.com/", forHTTPHeaderField: "Referer")
        }

        // WKWebView ignores Cookie headers on URLRequest. Inject via a WKUserScript at
        // document start so cookies are visible to the page's own JavaScript before it runs.
        let ucc = webView.configuration.userContentController

        #if !os(tvOS)
        // TODO: implement in FakeWebKit
        ucc.removeAllUserScripts()
        #endif
        
        if let cookieHeader = headers["Cookie"] ?? headers["cookie"], !cookieHeader.isEmpty {
            let cookieJS = cookieHeader
                .components(separatedBy: ";")
                .compactMap { pair -> String? in
                    let kv = pair.trimmingCharacters(in: .whitespaces)
                    guard !kv.isEmpty else { return nil }
                    let escaped = kv.replacingOccurrences(of: "'", with: "\\'")
                    return "document.cookie = '\(escaped); path=/; SameSite=Lax';"
                }
                .joined(separator: "\n")
            let script = WKUserScript(source: cookieJS, injectionTime: .atDocumentStart, forMainFrameOnly: false)
            ucc.addUserScript(script)
        }
        webView.load(request)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            self?.simulateUserInteraction()
        }
    }

    private func simulateUserInteraction() {
        guard let webView = webView else { return }
        let jsInteraction = """
        setTimeout(function() {
            const playButtons = document.querySelectorAll('button, div, span, a');
            const filteredButtons = Array.from(playButtons).filter(function(el) {
                const text = el.textContent || el.innerText || '';
                const classes = el.className || '';
                const id = el.id || '';
                return text.toLowerCase().includes('play') ||
                       classes.toLowerCase().includes('play') ||
                       id.toLowerCase().includes('play') ||
                       el.getAttribute('aria-label')?.toLowerCase().includes('play');
            });
            filteredButtons.forEach(function(btn, index) {
                setTimeout(function() {
                    try { btn.click(); } catch(e) {}
                }, index * 200);
            });
            window.scrollTo(0, document.body.scrollHeight / 2);
            setTimeout(function() { window.scrollTo(0, 0); }, 500);
            document.querySelectorAll('video').forEach(function(video) {
                if (video.play && typeof video.play === 'function') {
                    video.play().catch(function(e) {});
                }
            });
            if (window.jwplayer) {
                try {
                    const players = window.jwplayer().getInstances?.() || [];
                    players.forEach(function(player) { if (player.play) { player.play(); } });
                } catch(e) {}
            }
            if (window.videojs) {
                try {
                    window.videojs.getAllPlayers?.().forEach(function(player) { if (player.play) { player.play(); } });
                } catch(e) {}
            }
        }, 1000);
        """
        webView.evaluateJavaScript(jsInteraction, completionHandler: nil)
    }

    private func stopMonitoring() {
        timer?.invalidate()
        timer = nil

        webView?.stopLoading()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "networkLogger")

        let originalUrl = networkRequests.first == "data:text/html;charset=utf-8,<html_content>" ?
            "data:text/html;charset=utf-8,<html_content>" :
            (webView?.url?.absoluteString ?? originalUrlString)

        let result: [String: Any] = [
            "originalUrl": originalUrl,
            "requests": networkRequests,
            "success": true
        ]

        webView = nil

        completionHandler?(result)
        completionHandler = nil
    }

    private func addRequest(_ urlString: String) {
        if !networkRequests.contains(urlString) {
            networkRequests.append(urlString)
        }
    }
}

#if !os(tvOS)
extension NetworkFetchSimpleMonitor: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {}
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {}
    @available(iOS 15.0, macOS 13.0, *)
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        if let url = navigationAction.request.url {
            if HostBlocklist.shared.isBlocked(url) { return .cancel }
            addRequest(url.absoluteString)
        }
        return .allow
    }
}
#endif

#if !os(tvOS)
extension NetworkFetchSimpleMonitor: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "networkLogger",
           let body = message.body as? [String: Any],
           let url = body["url"] as? String {
            addRequest(url)
        }
    }
}
#endif

// MARK: - NetworkFetchManager

@MainActor
class NetworkFetchManager: NSObject, ObservableObject {
    static let shared = NetworkFetchManager()

    private var activeMonitors: [String: NetworkFetchMonitor] = [:]
    private struct PendingCapture {
        let url: String
        let options: NetworkFetchOptions
        let resolve: JSValue
        let reject: JSValue
        let expires: Date
    }
    private var pending: [PendingCapture] = []

    private override init() {
        super.init()
    }

    func performNetworkFetch(urlString: String, options: NetworkFetchOptions, resolve: JSValue, reject: JSValue) {
        guard pending.count < 12 else {
            reject.call(withArguments: ["Die Quellenprüfung ist ausgelastet."])
            return
        }
        pending.append(PendingCapture(url: urlString, options: options, resolve: resolve, reject: reject,
                                      expires: Date().addingTimeInterval(Double(max(1, options.timeoutSeconds)))))
        startPendingCaptures()
    }

    private func startPendingCaptures() {
        while activeMonitors.count < 3, !pending.isEmpty {
            let next = pending.removeFirst()
            guard next.expires > Date() else {
                next.reject.call(withArguments: ["Die Quellenprüfung ist abgelaufen."])
                continue
            }
            startCapture(next)
        }
    }

    private func startCapture(_ next: PendingCapture) {
        let monitorId = UUID().uuidString
        let monitor = NetworkFetchMonitor()
        activeMonitors[monitorId] = monitor

        monitor.startMonitoring(urlString: next.url, options: next.options) { [weak self] result in
            self?.activeMonitors.removeValue(forKey: monitorId)
            if !next.resolve.isUndefined {
                next.resolve.call(withArguments: [result])
            }
            self?.startPendingCaptures()
        }
    }

    /// Clears all WKWebView cookies so a new module starts with a clean session.
    static func clearCookies() {
        Task { @MainActor in
            #if !os(tvOS)
            // TODO: add in FakeWebKit
            await WKWebsiteDataStore.default().removeData(
                ofTypes: [WKWebsiteDataTypeCookies],
                modifiedSince: .distantPast
            )
            #endif
        }
    }
}

// MARK: - NetworkFetchMonitor

@MainActor
class NetworkFetchMonitor: NSObject, ObservableObject {
    private var webView: WKWebView?
    private var completionHandler: (([String: Any]) -> Void)?
    private var timer: Timer?
    private var showsBrowser = false
    private var options: NetworkFetchOptions?
    private var elementsClicked: [String] = []
    private var waitResults: [String: Bool] = [:]
    private var cookies: [String: String] = [:]
    private var originalUrlString: String = ""
    private var playerPageURL: String?
    private var playerHTML: String?
    private var mediaPageURL: String?
    private var verificationErrorCode: Int?
    private var verificationResponsePresent = false
    private var verifiedContinuationClicked = false
    private var verificationProviderActivated = false
    private var verificationContextMatches = false
    private var verificationProofState: String?

    @Published private(set) var networkRequests: [String] = []
    @Published private(set) var cutoffTriggered = false
    @Published private(set) var cutoffUrl: String? = nil
    @Published private(set) var htmlContent: String? = nil
    @Published private(set) var htmlCaptured = false
    @Published private(set) var cookiesCaptured = false

    func startMonitoring(urlString: String, options: NetworkFetchOptions, showsBrowser: Bool = false, completion: @escaping ([String: Any]) -> Void) {
        self.showsBrowser = showsBrowser
        self.options = options
        originalUrlString = urlString
        mediaPageURL = nil
        playerPageURL = nil
        playerHTML = nil
        verificationErrorCode = nil
        verificationResponsePresent = false
        verifiedContinuationClicked = false
        verificationProviderActivated = false
        verificationContextMatches = false
        verificationProofState = nil
        completionHandler = completion
        networkRequests.removeAll()
        cutoffTriggered = false
        cutoffUrl = nil
        htmlContent = nil
        htmlCaptured = false
        cookiesCaptured = false
        elementsClicked.removeAll()
        waitResults.removeAll()
        cookies.removeAll()

        if let htmlContent = options.htmlContent, !htmlContent.isEmpty {
            setupWebView()
            loadHTMLContent(htmlContent)
        } else {
            guard let url = URL(string: urlString) else {
                completion([
                    "originalUrl": urlString,
                    "requests": [],
                    "html": NSNull(),
                    "cookies": NSNull(),
                    "success": false,
                    "error": "Invalid URL format",
                    "cutoffTriggered": false,
                    "cutoffUrl": NSNull(),
                    "htmlCaptured": false,
                    "cookiesCaptured": false,
                    "elementsClicked": [],
                    "waitResults": [:]
                ])
                return
            }
            if HostBlocklist.shared.isBlocked(url) {
                completion([
                    "originalUrl": urlString,
                    "requests": [],
                    "html": NSNull(),
                    "cookies": NSNull(),
                    "success": false,
                    "error": "Blocked host",
                    "cutoffTriggered": false,
                    "cutoffUrl": NSNull(),
                    "htmlCaptured": false,
                    "cookiesCaptured": false,
                    "elementsClicked": [],
                    "waitResults": [:]
                ])
                return
            }
            setupWebView()
            loadURL(url: url, headers: options.headers)
        }

        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(options.timeoutSeconds), repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                if options.returnHTML || options.returnCookies {
                    self?.captureDataThenComplete()
                } else {
                    self?.stopMonitoring(reason: "timeout")
                }
            }
        }
    }

    private func captureDataThenComplete() {
        guard let webView = webView, let options = options else {
            stopMonitoring(reason: "timeout")
            return
        }

        let shouldCaptureHTML = options.returnHTML
        let shouldCaptureCookies = options.returnCookies

        let totalTasks = (shouldCaptureHTML ? 1 : 0) + (shouldCaptureCookies ? 1 : 0)

        if totalTasks == 0 {
            extractCFClearanceCookie()
            stopMonitoring(reason: "timeout")
            return
        }

        // Use a class to hold mutable counter safely across @Sendable boundaries
        final class CaptureCounter: @unchecked Sendable {
            var count = 0
            let total: Int
            init(_ n: Int) { total = n }
        }
        let counter = CaptureCounter(totalTasks)

        if shouldCaptureHTML {
            webView.evaluateJavaScript("document.documentElement.outerHTML") { [weak self] result, error in
                let html = result as? String
                let failed = error != nil
                Task { @MainActor [weak self] in
                    if let html = html, !failed {
                        self?.htmlContent = html
                        self?.htmlCaptured = true
                    }
                    counter.count += 1
                    if counter.count >= counter.total {
                        self?.extractCFClearanceCookie()
                        self?.stopMonitoring(reason: "timeout_with_data")
                    }
                }
            }
        }

        if shouldCaptureCookies {
            captureCookies { [weak self] in
                Task { @MainActor [weak self] in
                    counter.count += 1
                    if counter.count >= counter.total {
                        self?.extractCFClearanceCookie()
                        self?.stopMonitoring(reason: "timeout_with_data")
                    }
                }
            }
        }
    }

    private func captureCookies(completion: @escaping @Sendable () -> Void) {
        guard let webView = webView else {
            completion()
            return
        }

        let cookieStore = webView.configuration.websiteDataStore.httpCookieStore

        cookieStore.getAllCookies { [weak self] cookies in
            let dict = cookies.reduce(into: [String: String]()) { $0[$1.name] = $1.value }
            Task { @MainActor [weak self] in
                self?.cookies = dict
                self?.cookiesCaptured = !dict.isEmpty
                completion()
            }
        }
    }

    private func setupWebView() {
        let config = WKWebViewConfiguration()
        // Use default (shared) store so cookies are preserved across sequential networkFetch calls within one module session
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif
        config.mediaTypesRequiringUserActionForPlayback = []

        let autoWaitSelectors = (options?.waitForSelectors ?? []).map { JSEngine.jsStringLiteral($0) }.joined(separator: ",")
        let autoClickSelectors = (options?.clickSelectors ?? []).map { JSEngine.jsStringLiteral($0) }.joined(separator: ",")
        let autoMaxWait = options?.maxWaitTime ?? 3
        let autoCaptureTimeout = options?.timeoutSeconds ?? 10
        let jsCode = """
        (function() {
            // Challenge frames (including their initial empty documents) must
            // retain the browser's original APIs and global scope.
            // Initial about: frames can inherit the source page as their
            // referrer before the verification frame navigates to Cloudflare.
            if (location.hostname.toLowerCase() === 'challenges.cloudflare.com' ||
                (location.protocol === 'about:' && /^https:\\/\\/(?:challenges\\.cloudflare\\.com|(?:www\\.)?(?:aniworld\\.(?:to|cc)|serienstream\\.(?:to|cx)|s\\.to))(?:\\/|$)/i.test(document.referrer))) return;
            const sourceHosts = ['aniworld.to','aniworld.cc','serienstream.to','serienstream.cx','s.to'];
            const sourceDocument = sourceHosts.includes(location.hostname.toLowerCase().replace(/^www\\./,''));
            const passiveDocument = sourceDocument || location.hostname.toLowerCase() === 'challenges.cloudflare.com';
            if (passiveDocument) {
                try {
                    new PerformanceObserver(function(list) {
                        list.getEntries().forEach(function(entry) {
                            window.webkit.messageHandlers.networkLogger.postMessage({type:'resource',url:entry.name});
                        });
                    }).observe({type:'resource',buffered:true});
                } catch(e) {}
                document.addEventListener('play', function(event) {
                    if (event.target instanceof HTMLMediaElement) {
                        event.target.muted = true;
                        const url = event.target.currentSrc || event.target.src;
                        if (url) window.webkit.messageHandlers.networkLogger.postMessage({type:'media',url:url});
                    }
                }, true);
                if (sourceDocument) window.addEventListener('message', function(event) {
                const data = event.data;
                if (event.origin !== 'https://challenges.cloudflare.com' || !data ||
                    data.source !== 'cloudflare-challenge' || data.event !== 'fail') return;
                const code = Number(data.code);
                if (Number.isInteger(code) && code > 0 && code < 10000000)
                    window.webkit.messageHandlers.networkLogger.postMessage({type:'verification-error',code:code});
            });
            const ensureSourceProof = async function(form, root) {
                // The combined tier creates its own widget after frameBridge.
                // A second field with the same name can replace its valid payload.
                if (root.dataset.redirectGateTier !== 'turnstile') return;
                // AniWorld's current Turnstile tier rejects an injected ALTCHA
                // alternative. Leave its own selected verification untouched.
                if (['aniworld.to','www.aniworld.to','aniworld.cc','www.aniworld.cc']
                    .includes(new URL(location.href).hostname.toLowerCase())) return;

                if (form.querySelector('altcha-widget') || form.__shiroxProofLoading) return;
                const action = new URL(form.action, location.href);
                const challenge = new URL(root.dataset.altchaChallengeUrl || '', location.href);
                if (action.origin !== location.origin || action.pathname !== '/r' || form.target !== 'player-iframe' ||
                    challenge.origin !== location.origin || challenge.pathname !== '/api/inline/verify-init') return;
                form.__shiroxProofLoading = true;
                // Use the source's published widget and genuine challenge. The
                // source accepts this proof as an alternative to Turnstile.
                if (!customElements.get('altcha-widget')) {
                    const gate = Array.from(document.scripts).map(function(script) {
                        try { return new URL(script.src, location.href); } catch(e) { return null; }
                    }).find(function(url) {
                        return url && url.origin === location.origin && /^\\/build\\/assets\\/episode-redirect-gate-[a-z0-9_-]+\\.js$/i.test(url.pathname);
                    });
                    if (!gate) return;
                    const controller = new AbortController();
                    const timer = setTimeout(function() { controller.abort(); }, 4000);
                    let code;
                    try {
                        const response = await fetch(gate.href, {credentials:'same-origin',signal:controller.signal});
                        if (!response.ok || new URL(response.url).origin !== location.origin) return;
                        code = await response.text();
                    } finally { clearTimeout(timer); }
                    if (code.length > 262144) return;
                    const asset = code.match(/assets\\/(altcha-[a-z0-9_-]+\\.js)/i);
                    if (!asset) return;
                    await import(new URL(asset[1], gate.href).href);
                }
                if (!customElements.get('altcha-widget') || !form.isConnected || form.querySelector('altcha-widget')) return;
                const proof = document.createElement('altcha-widget');
                proof.setAttribute('challengeurl', challenge.href);
                proof.setAttribute('name', 'altcha');
                form.appendChild(proof);
            };
            if (sourceDocument) setInterval(function() {
                    const form = document.getElementById('player-prepare-form');
                    const response = form && Array.from(form.querySelectorAll('input[name="cf-turnstile-response"]')).find(function(input) { return !!input.value; });
                    const responsePresent = !!response;
                    const root = document.getElementById('episode-redirect-gate-root');
                    const animeSource = ['aniworld.to','www.aniworld.to','aniworld.cc','www.aniworld.cc']
                        .includes(new URL(location.href).hostname.toLowerCase());
                    const verificationTier = root && root.dataset.redirectGateTier || '';
                    if (form && root) ensureSourceProof(form, root).catch(function() {});
                    const proof = form && form.querySelector('altcha-widget');
                    // Run the website's own proof-of-work implementation. Never
                    // manufacture a payload or mark an unverified challenge as solved.
                    const sourceRequestsProof = !animeSource || verificationTier === 'altcha' || verificationTier === 'turnstile_altcha';
                    if (sourceRequestsProof && proof && !proof.__shiroxProofStarted && typeof proof.verify === 'function') {
                        try {
                            const challenge = new URL(proof.getAttribute('challengeurl'), location.href);
                            const action = new URL(form.action, location.href);
                            if (challenge.origin === location.origin && action.origin === location.origin &&
                                action.pathname === '/r' && form.target === 'player-iframe') {
                                proof.__shiroxProofStarted = true;
                                Promise.resolve(proof.verify()).catch(function() {});
                            }
                        } catch(e) {}
                    }
                    const proofVerified = !!proof && typeof proof.getState === 'function' && proof.getState() === 'verified';
                    const freshResponse = responsePresent && form.__shiroxSubmittedResponse !== response.value;
                    const freshProof = proofVerified && !proof.__shiroxProofSubmitted;
                    // A standalone Turnstile token and a combined challenge
                    // have different requirements. Never submit an incomplete
                    // combination or consume the same token again.
                    const verificationReady = animeSource
                        ? (verificationTier === 'turnstile' ? freshResponse
                           : verificationTier === 'turnstile_altcha' ? freshResponse && freshProof
                           : verificationTier === 'altcha' ? freshProof : false)
                        : freshResponse || freshProof;
                    const context = form && form.querySelector('input[name="t"]');
                    let continued = false;
                    // Keep the real site-issued response in its own form/session.
                    // requestSubmit preserves validation/submit handlers without
                    // sending the click through third-party advertising handlers.
                    if (verificationReady && context && context.value &&
                        (!window.__shiroxProviderToken || context.value === window.__shiroxProviderToken) &&
                        window.__shiroxProviderActivated && form.target === 'player-iframe') {
                        const action = new URL(form.action, location.href);
                        const button = form.querySelector('button[type="submit"]');
                        if (action.origin === location.origin && action.pathname === '/r' && button &&
                            !button.disabled && button.offsetParent !== null &&
                            typeof form.requestSubmit === 'function') {
                            if (responsePresent) form.__shiroxSubmittedResponse = response.value;
                            if (proofVerified) proof.__shiroxProofSubmitted = true;
                            form.requestSubmit(button);
                            continued = true;
                        }
                    }
                    window.webkit.messageHandlers.networkLogger.postMessage({type:'verification-state',responsePresent:responsePresent,continued:continued,providerActivated:!!window.__shiroxProviderActivated,contextMatches:!!(context && context.value && (!window.__shiroxProviderToken || context.value === window.__shiroxProviderToken)),proofState:proof && typeof proof.getState === 'function' ? proof.getState() : null});
                },500);
            }
            if (!passiveDocument) {

            // A resolver observes media requests silently. Muted playback also
            // lets normal HTML players initialise without an extra user tap.
            const originalMediaPlay = HTMLMediaElement.prototype.play;
            HTMLMediaElement.prototype.play = function() {
                this.muted = true;
                return originalMediaPlay.apply(this, arguments);
            };
            const originalFetch = window.fetch;
            const originalXHROpen = XMLHttpRequest.prototype.open;
            const originalXHRSend = XMLHttpRequest.prototype.send;

            window.fetch = function() {
                const url = arguments[0];
                const options = arguments[1] || {};
                try {
                    const fullUrl = new URL(url, window.location.href).href;
                    window.webkit.messageHandlers.networkLogger.postMessage({ type: 'fetch', url: fullUrl });
                } catch(e) {
                    window.webkit.messageHandlers.networkLogger.postMessage({ type: 'fetch', url: url.toString() });
                }
                return originalFetch.apply(this, arguments);
            };

            XMLHttpRequest.prototype.open = function() {
                const method = arguments[0];
                const url = arguments[1];
                try {
                    this._url = new URL(url, window.location.href).href;
                } catch(e) {
                    this._url = url;
                }
                window.webkit.messageHandlers.networkLogger.postMessage({ type: 'xhr-open', url: this._url });
                const self = this;
                const originalOnReadyStateChange = this.onreadystatechange;
                this.onreadystatechange = function() {
                    if (this.readyState === 4) {
                        if (this.responseURL) {
                            window.webkit.messageHandlers.networkLogger.postMessage({ type: 'xhr-response', url: this.responseURL });
                        }
                        try {
                            const responseText = this.responseText;
                            if (responseText) {
                                const urlRegex = /(https?:\\/\\/[^\\s"'<>]+\\.(m3u8|ts|mp4|webm|mkv))/gi;
                                const matches = responseText.match(urlRegex);
                                if (matches) {
                                    matches.forEach(function(match) {
                                        window.webkit.messageHandlers.networkLogger.postMessage({ type: 'response-content', url: match });
                                    });
                                }
                            }
                        } catch(e) {}
                    }
                    if (originalOnReadyStateChange) { originalOnReadyStateChange.apply(this, arguments); }
                };
                return originalXHROpen.apply(this, arguments);
            };

            XMLHttpRequest.prototype.send = function() {
                if (this._url) {
                    window.webkit.messageHandlers.networkLogger.postMessage({ type: 'xhr-send', url: this._url });
                }
                return originalXHRSend.apply(this, arguments);
            };

            const originalWebSocket = window.WebSocket;
            window.WebSocket = function(url, protocols) {
                window.webkit.messageHandlers.networkLogger.postMessage({ type: 'websocket', url: url });
                return new originalWebSocket(url, protocols);
            };

            const hookUrlProperties = function(obj, properties) {
                properties.forEach(function(prop) {
                    if (obj && obj.prototype) {
                        const descriptor = Object.getOwnPropertyDescriptor(obj.prototype, prop) || {};
                        const originalSetter = descriptor.set;
                        if (originalSetter) {
                            Object.defineProperty(obj.prototype, prop, {
                                set: function(value) {
                                    if (typeof value === 'string' && (value.includes('http') || value.includes('.m3u8') || value.includes('.ts'))) {
                                        window.webkit.messageHandlers.networkLogger.postMessage({ type: 'property-set', url: value });
                                    }
                                    return originalSetter.call(this, value);
                                },
                                get: descriptor.get,
                                configurable: true
                            });
                        }
                    }
                });
            };

            hookUrlProperties(HTMLVideoElement, ['src']);
            hookUrlProperties(HTMLSourceElement, ['src']);
            hookUrlProperties(HTMLScriptElement, ['src']);
            hookUrlProperties(HTMLImageElement, ['src']);

            let jwHookAttempts = 0;
            const aggressiveJWHook = function() {
                jwHookAttempts++;
                if (window.jwplayer) {
                    const originalJWPlayer = window.jwplayer;
                    window.jwplayer = function(id) {
                        const player = originalJWPlayer.apply(this, arguments);
                        if (player && player.setup) {
                            const originalSetup = player.setup;
                            player.setup = function(config) {
                                const extractUrls = function(obj, path = '') {
                                    if (!obj) return;
                                    if (typeof obj === 'string' && (obj.includes('http') || obj.includes('.m3u8') || obj.includes('.ts'))) {
                                        window.webkit.messageHandlers.networkLogger.postMessage({ type: 'jwplayer-config', url: obj });
                                    } else if (typeof obj === 'object' && obj !== null) {
                                        Object.keys(obj).forEach(function(key) { extractUrls(obj[key], path + '.' + key); });
                                    }
                                };
                                extractUrls(config);
                                return originalSetup.call(this, config);
                            };
                        }
                        return player;
                    };
                    Object.keys(originalJWPlayer).forEach(function(key) { window.jwplayer[key] = originalJWPlayer[key]; });
                }
                if (jwHookAttempts < 20) { setTimeout(aggressiveJWHook, 200); }
            };
            aggressiveJWHook();

            }

            window.waitForElementAndClick = function(waitSelectors, clickSelectors, maxWaitTime, captureTimeout) {
                return new Promise(function(resolve) {
                    const results = { waitResults: {}, clickResults: [] };
                    waitSelectors.forEach(function(selector) { results.waitResults[selector] = false; });
                    const startTime = Date.now();
                    const sourceReadyTimeout = Math.max(maxWaitTime, Number(captureTimeout) || maxWaitTime);
                    const checkInterval = 100;

                    const checkAndClick = function() {
                        const elapsed = (Date.now() - startTime) / 1000;
                        // Provider buttons exist before the site's deferred
                        // handlers are installed. An early click is then lost,
                        // and the site silently selects its default VOE mirror.
                        const sourceGate = document.getElementById('episode-redirect-gate-root');
                        if (sourceGate && sourceGate.dataset.episodeRedirectGateInit !== '1') {
                            if (elapsed < sourceReadyTimeout) setTimeout(checkAndClick, checkInterval);
                            else {
                                window.webkit.messageHandlers.networkLogger.postMessage({ type: 'click-results', results: results });
                                resolve(results);
                            }
                            return;
                        }
                        let allFound = waitSelectors.length === 0;
                        waitSelectors.forEach(function(selector) {
                            const element = document.querySelector(selector);
                            if (element && element.offsetParent !== null) {
                                results.waitResults[selector] = true;
                            }
                        });
                        allFound = waitSelectors.every(function(selector) { return results.waitResults[selector]; });
                        // A play button can create the video element. Do not wait for
                        // that video (or an inherently invisible <source>) first.
                        const playReady = clickSelectors.some(function(selector) {
                            return Array.from(document.querySelectorAll(selector)).some(function(element) {
                                return element.offsetParent !== null && !element.disabled && !element.__shiroxCaptureClicked;
                            });
                        });
                        if (allFound || playReady || elapsed >= maxWaitTime) {
                            clickSelectors.forEach(function(selector) {
                                try {
                                    const elements = document.querySelectorAll(selector);
                                    let clicked = false;
                                    elements.forEach(function(element) {
                                        if (element && element.offsetParent !== null && !element.disabled && !element.__shiroxCaptureClicked && !(element.matches('[data-play-url]') && element.__shiroxProviderActivated)) {
                                            element.__shiroxCaptureClicked = true;
                                            if (element.matches('[data-play-url]')) {
                                                element.__shiroxProviderActivated = true;
                                                window.__shiroxProviderActivated = true;
                                                try {
                                                    const target = new URL(element.getAttribute('data-play-url'), location.href);
                                                    if (target.origin === location.origin && target.pathname === '/r')
                                                        window.__shiroxProviderToken = target.searchParams.get('t');
                                                } catch(e) {}
                                            }
                                            try {
                                                element.click();
                                                clicked = true;
                                            } catch(e1) {
                                                try {
                                                    const event = new MouseEvent('click', { view: window, bubbles: true, cancelable: true });
                                                    element.dispatchEvent(event);
                                                    clicked = true;
                                                } catch(e2) {}
                                            }
                                        }
                                    });
                                    results.clickResults.push({ selector: selector, success: clicked, elementsFound: elements.length });
                                } catch(e) {
                                    results.clickResults.push({ selector: selector, success: false, error: e.message });
                                }
                            });
                            window.webkit.messageHandlers.networkLogger.postMessage({ type: 'click-results', results: results });
                            resolve(results);
                        } else if (elapsed < maxWaitTime) {
                            setTimeout(checkAndClick, checkInterval);
                        }
                    };
                    checkAndClick();
                });
            };

            const reportPlayerPayload = function() {
                if (passiveDocument || !/^\\/e\\/[a-z0-9]+\\/?$/i.test(location.pathname) ||
                    !/VOE.*(?:Content Delivery Network|Video Cloud)/i.test(document.title) ||
                    !document.querySelector('script[type="application/json"]') || window.__shiroxPlayerReported) return;
                window.__shiroxPlayerReported = true;
                const html = document.documentElement.outerHTML;
                if (html.length <= 1000000) window.webkit.messageHandlers.networkLogger.postMessage({type:'player-page',url:location.href,html:html});
            };
            document.addEventListener('DOMContentLoaded', reportPlayerPayload, {once:true});
            if (document.readyState !== 'loading') reportPlayerPayload();

            document.addEventListener('DOMContentLoaded', function() {
                window.waitForElementAndClick([\(autoWaitSelectors)], [\(autoClickSelectors)], \(autoMaxWait), \(autoCaptureTimeout));
            }, { once: true });

            const nuclearScan = function() {
                Object.keys(window).forEach(function(key) {
                    try {
                        const value = window[key];
                        if (typeof value === 'string' && (value.includes('.m3u8') || value.includes('.ts') || (value.includes('http') && value.includes('.')))) {
                            window.webkit.messageHandlers.networkLogger.postMessage({ type: 'global-variable', url: value });
                        }
                    } catch(e) {}
                });
                document.querySelectorAll('script').forEach(function(script) {
                    if (script.textContent) {
                        const urlRegex = /(https?:\\/\\/[^\\s"'<>]+\\.(m3u8|ts|mp4))/gi;
                        const matches = script.textContent.match(urlRegex);
                        if (matches) {
                            matches.forEach(function(match) {
                                window.webkit.messageHandlers.networkLogger.postMessage({ type: 'script-content', url: match });
                            });
                        }
                    }
                });
            };
            if (!passiveDocument) {
                setTimeout(nuclearScan, 500);
                setTimeout(nuclearScan, 1500);
                setTimeout(nuclearScan, 3000);
            }

            window.captureCookies = function() {
                const cookies = {};
                document.cookie.split(';').forEach(function(cookie) {
                    const parts = cookie.trim().split('=');
                    if (parts.length === 2) {
                        cookies[parts[0]] = decodeURIComponent(parts[1]);
                    }
                });
                if (Object.keys(cookies).length > 0) {
                    window.webkit.messageHandlers.networkLogger.postMessage({ type: 'cookies', cookies: cookies });
                }
                return cookies;
            };
            setTimeout(window.captureCookies, 1000);
            setTimeout(window.captureCookies, 3000);
            setTimeout(window.captureCookies, 5000);
        })();
        """

        let userScript = WKUserScript(source: jsCode, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        config.userContentController.addUserScript(userScript)
        #if !os(tvOS)
        config.userContentController.add(self, name: "networkLogger")
        #endif

        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080), configuration: config)
        #if os(iOS)
        if let webView {
            let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }
            if let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first(where: { !$0.isHidden }) {
                webView.frame = window.bounds
                webView.isUserInteractionEnabled = showsBrowser
                webView.accessibilityElementsHidden = true
                // WebKit media initialisation depends on belonging to a window.
                // Keep capture beneath the app without changing its layout.
                if showsBrowser { window.addSubview(webView) }
                else { window.insertSubview(webView, at: 0) }
            }
        }
        #endif
        #if !os(tvOS)
        webView?.navigationDelegate = self
        webView?.uiDelegate = self
        #endif
    }

    private func loadHTMLContent(_ html: String) {
        guard let webView = webView else { return }
        addRequest("data:text/html;charset=utf-8,<html_content>")
        webView.loadHTMLString(html, baseURL: nil)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            self?.performCustomInteractions()
            if self?.options?.returnCookies == true {
                self?.captureCookies {}
            }
        }
    }

    private func loadURL(url: URL, headers: [String: String]) {
        guard let webView = webView, options != nil else { return }
        var headers = headers
        if let host = url.host {
            let manager = CloudflareBypassManager.shared
            if let cookie = manager.fullCookieHeader(for: host) {
                headers = headers.filter { $0.key.lowercased() != "cookie" && $0.key.lowercased() != "user-agent" }
                headers["Cookie"] = cookie
                if let ua = manager.bypassUserAgent(for: host) { headers["User-Agent"] = ua }
            }
        }
        webView.customUserAgent = headers.first { $0.key.lowercased() == "user-agent" }?.value
        addRequest(url.absoluteString)
        var request = URLRequest(url: url)
        // WebKit supplies navigation, compression and fetch-metadata headers.
        // Keep its real browser context instead of contradictory synthetic values.

        // WKWebView ignores Cookie headers set on URLRequest — inject via WKHTTPCookieStore instead
        var cookiesToInject: [HTTPCookie] = []
        for (key, value) in headers {
            if key.lowercased() == "cookie", let host = url.host {
                for part in value.split(separator: ";") {
                    let s = String(part).trimmingCharacters(in: .whitespaces)
                    let kv = s.split(separator: "=", maxSplits: 1).map(String.init)
                    if kv.count == 2,
                       let cookie = HTTPCookie(properties: [
                           .name: kv[0].trimmingCharacters(in: .whitespaces),
                           .value: kv[1].trimmingCharacters(in: .whitespaces),
                           .domain: host,
                           .path: "/",
                           .secure: "TRUE"
                       ]) {
                        cookiesToInject.append(cookie)
                    }
                }
            } else {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }


        func doLoad() {
            webView.load(request)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                self?.performCustomInteractions()
                if self?.options?.returnCookies == true {
                    self?.captureCookies {}
                }
            }
        }

        if cookiesToInject.isEmpty {
            doLoad()
            return
        }

        #if !os(tvOS)
        let cookieStore = webView.configuration.websiteDataStore.httpCookieStore
        Task {
            for cookie in cookiesToInject {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    cookieStore.setCookie(cookie) { continuation.resume() }
                }
            }
            doLoad()
        }
        #else
        doLoad()
        #endif
    }

    private func performCustomInteractions() {
        guard let webView = webView, let options = options else { return }
        if !options.waitForSelectors.isEmpty || !options.clickSelectors.isEmpty {
            let waitSels = options.waitForSelectors.map { JSEngine.jsStringLiteral($0) }.joined(separator: ", ")
            let clickSels = options.clickSelectors.map { JSEngine.jsStringLiteral($0) }.joined(separator: ", ")
            let js = "if (typeof window.waitForElementAndClick === 'function') { window.waitForElementAndClick([\(waitSels)], [\(clickSels)], \(options.maxWaitTime), \(options.timeoutSeconds)); }"
            webView.evaluateJavaScript(js, completionHandler: nil)
        } else {
            simulateUserInteraction()
        }
    }

    private func simulateUserInteraction() {
        guard let webView = webView else { return }
        let jsInteraction = """
        setTimeout(function() {
            const playButtons = document.querySelectorAll('button, div, span, a');
            const filteredButtons = Array.from(playButtons).filter(function(el) {
                const text = el.textContent || el.innerText || '';
                const classes = el.className || '';
                const id = el.id || '';
                return text.toLowerCase().includes('play') ||
                       classes.toLowerCase().includes('play') ||
                       id.toLowerCase().includes('play') ||
                       el.getAttribute('aria-label')?.toLowerCase().includes('play');
            });
            filteredButtons.forEach(function(btn, index) {
                setTimeout(function() {
                    try { btn.click(); } catch(e) {}
                }, index * 200);
            });
            window.scrollTo(0, document.body.scrollHeight / 2);
            setTimeout(function() { window.scrollTo(0, 0); }, 500);
            document.querySelectorAll('video').forEach(function(video) {
                if (video.play && typeof video.play === 'function') {
                    video.play().catch(function(e) {});
                }
            });
            if (window.jwplayer) {
                try {
                    const players = window.jwplayer().getInstances?.() || [];
                    players.forEach(function(player) { if (player.play) { player.play(); } });
                } catch(e) {}
            }
            if (window.videojs) {
                try {
                    window.videojs.getAllPlayers?.().forEach(function(player) { if (player.play) { player.play(); } });
                } catch(e) {}
            }
        }, 1000);
        """
        webView.evaluateJavaScript(jsInteraction, completionHandler: nil)
    }

    private func extractCFClearanceCookie() {
        #if !os(tvOS)
        guard let webView = webView, let host = webView.url?.host else { return }
        // cf_clearance is UA-bound — capture the UA this webView solved under so reuse replays it.
        let cookieStore = webView.configuration.websiteDataStore.httpCookieStore
        cookieStore.getAllCookies { cookies in
            guard let cf = cookies.first(where: {
                guard $0.name == "cf_clearance" else { return false }
                let domain = $0.domain.hasPrefix(".") ? String($0.domain.dropFirst()) : $0.domain
                return host == domain || host.hasSuffix("." + domain)
            }) else { return }
            let hostCookies = cookies.filter {
                let domain = $0.domain.hasPrefix(".") ? String($0.domain.dropFirst()) : $0.domain
                return host == domain || host.hasSuffix("." + domain)
            }
            let fullHeader = hostCookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            Task { @MainActor in
                guard let solvedUA = try? await webView.evaluateJavaScript("navigator.userAgent") as? String,
                      !solvedUA.isEmpty,
                      let page = try? await webView.evaluateJavaScript("document.documentElement.outerHTML") as? String,
                      !JSEngine.isTurnstileResponse(status: 200, body: page) else { return }
                CloudflareBypassManager.shared.store(cookie: cf.value, cookieHeader: fullHeader, userAgent: solvedUA, for: host)
            }
        }
        #endif
    }

    private func stopMonitoring(reason: String) {
        timer?.invalidate()
        timer = nil

        webView?.stopLoading()
        #if os(iOS)
        webView?.removeFromSuperview()
        #endif
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "networkLogger")

        let originalUrl = options?.htmlContent != nil
            ? "data:text/html;charset=utf-8,<html_content>"
            : (webView?.url?.absoluteString ?? originalUrlString)

        let result: [String: Any] = [
            "originalUrl": originalUrl,
            "mediaPageURL": mediaPageURL as Any? ?? NSNull(),
            "playerPageURL": playerPageURL as Any? ?? NSNull(),
            "playerHTML": playerHTML as Any? ?? NSNull(),
            "verificationErrorCode": verificationErrorCode as Any? ?? NSNull(),
            "verificationResponsePresent": verificationResponsePresent,
            "verifiedContinuationClicked": verifiedContinuationClicked,
            "verificationProviderActivated": verificationProviderActivated,
            "verificationContextMatches": verificationContextMatches,
            "verificationProofState": verificationProofState as Any? ?? NSNull(),
            "requests": networkRequests,
            "html": htmlContent as Any? ?? NSNull(),
            "cookies": cookies.isEmpty ? NSNull() as Any : cookies as Any,
            "success": true,
            "cutoffTriggered": cutoffTriggered,
            "cutoffUrl": cutoffUrl as Any? ?? NSNull(),
            "htmlCaptured": htmlCaptured,
            "cookiesCaptured": cookiesCaptured,
            "elementsClicked": elementsClicked,
            "waitResults": waitResults
        ]

        webView = nil

        completionHandler?(result)
        completionHandler = nil
    }

    private func addRequest(_ urlString: String) {
        if !networkRequests.contains(urlString) {
            networkRequests.append(urlString)
            if let cutoff = options?.cutoff, !cutoff.isEmpty,
               urlString.lowercased().contains(cutoff.lowercased()),
               !cutoffTriggered {
                cutoffTriggered = true
                cutoffUrl = urlString
                if options?.returnHTML == true { captureDataThenComplete() }
                else { stopMonitoring(reason: "cutoff") }
            }
        }
    }
}

#if !os(tvOS)
extension NetworkFetchMonitor: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { performCustomInteractions() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {}
    @available(iOS 15.0, macOS 13.0, *)
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        if let url = navigationAction.request.url {
            if HostBlocklist.shared.isBlocked(url) { return .cancel }
            addRequest(url.absoluteString)
        }
        return .allow
    }
}

extension NetworkFetchMonitor: WKUIDelegate {
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard navigationAction.targetFrame == nil, let target = navigationAction.request.url else { return nil }
        addRequest(target.absoluteString)
        // Provider launch links may use window.open. Reuse the capture view;
        // never follow advertising popups opened by a third-party hoster.
        if SourceCatalogRouting.canFollowPlayerWindow(from: navigationAction.sourceFrame.request.url ?? webView.url ?? URL(string: originalUrlString), to: target),
           !HostBlocklist.shared.isBlocked(target) {
            webView.load(navigationAction.request)
        }
        return nil
    }
}
#endif

#if !os(tvOS)
extension NetworkFetchMonitor: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "networkLogger",
              let body = message.body as? [String: Any] else { return }

        if let url = body["url"] as? String {
            if let media = URL(string: url), ["m3u8", "mp4"].contains(media.pathExtension.lowercased()),
               let page = message.frameInfo.request.url, StreamPreflight.validRemoteURL(page) {
                mediaPageURL = page.absoluteString
            }
            addRequest(url)
        }

        if body["type"] as? String == "player-page", playerHTML == nil,
           let html = body["html"] as? String, html.utf8.count <= 1_000_000,
           let href = body["url"] as? String, let page = URL(string: href),
           StreamPreflight.validRemoteURL(page), message.frameInfo.request.url == page,
           page.path.range(of: #"^/e/[a-zA-Z0-9]+/?$"#, options: .regularExpression) != nil {
            playerPageURL = href
            playerHTML = html
            if options?.returnHTML == true { captureDataThenComplete() }
            return
        }
        if let type = body["type"] as? String {
            if type == "click-results", let results = body["results"] as? [String: Any] {
                if let waitRes = results["waitResults"] as? [String: Bool] {
                    waitResults.merge(waitRes) { _, new in new }
                }
                if let clickRes = results["clickResults"] as? [[String: Any]] {
                    for item in clickRes {
                        if let sel = item["selector"] as? String,
                           let success = item["success"] as? Bool, success {
                            elementsClicked.append(sel)
                        }
                    }
                }
            } else if type == "verification-error", let code = body["code"] as? Int, (1..<10_000_000).contains(code) {
                verificationErrorCode = code
            } else if type == "verification-state" {
                verificationResponsePresent = verificationResponsePresent || (body["responsePresent"] as? Bool == true)
                verifiedContinuationClicked = verifiedContinuationClicked || (body["continued"] as? Bool == true)
                verificationProviderActivated = verificationProviderActivated || (body["providerActivated"] as? Bool == true)
                verificationContextMatches = verificationContextMatches || (body["contextMatches"] as? Bool == true)
                if let state = body["proofState"] as? String, ["unverified","verifying","verified","error","expired"].contains(state) {
                    verificationProofState = state
                }
            } else if type == "cookies", let cookiesData = body["cookies"] as? [String: String] {
                for (key, value) in cookiesData {
                    cookies[key] = value
                }
                cookiesCaptured = !cookies.isEmpty
            }
        }
    }
}
#endif

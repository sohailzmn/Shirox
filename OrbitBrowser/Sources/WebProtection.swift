import Foundation

enum WebProtection {
    // Keep host matching consistent in the native navigation delegate and WebKit.
    // Avoid blocking entire CDNs, video files, consent forms or sign-in dialogs.
    private static let blockedDomains = [
        "doubleclick.net", "googlesyndication.com", "googleadservices.com",
        "googletagservices.com", "adservice.google.com", "adservice.google.de",
        "amazon-adsystem.com", "adform.net", "adroll.com", "adnxs.com",
        "adsrvr.org", "casalemedia.com", "criteo.com", "criteo.net", "demdex.net",
        "indexww.com", "openx.net", "pubmatic.com", "rubiconproject.com", "smartadserver.com",
        "teads.tv", "taboola.com", "outbrain.com", "yieldmo.com", "yieldlab.net",
        "adition.com", "adscale.de", "adtech.de", "adtechus.com", "adsafeprotected.com",
        "advertising.com", "bidswitch.net", "contextweb.com", "exoclick.com",
        "exosrv.com", "media.net", "mgid.com", "serving-sys.com", "trafficjunky.net",
        "adsterra.com", "adsterratools.com", "ad-maven.com",
        "clickadu.com", "everad.com", "hilltopads.net", "juicyads.com", "onclickads.net",
        "onclickperformance.com", "onclkds.com", "popads.net", "popcash.net",
        "popunder.net", "propellerads.com", "pushame.com", "pushground.com",
        "pushwelcome.com", "realsrv.com", "revenuehits.com", "trafficstars.com",
        "vertamedia.com", "zedo.com", "zergnet.com",
        "adnxs-simple.com", "adsterra.org", "adskeeper.com", "adskeeper.co.uk",
        "adskeeper.net", "clickaine.com", "clickadilla.com", "dtscout.com",
        "popads.com", "popcash.com", "popunder.ru", "popmyads.com", "popunderjs.com",
        "propeller-tracking.com", "pushcrew.com", "richads.com",
        "hilltopads.com", "ad-maven.net", "adnium.com", "adspyglass.com",
        "adform.com", "adservice.google.co.uk", "adtrafficquality.google", "adup-tech.com",
        "adzerk.net", "emxdgt.com", "adkernel.com", "ligatus.com", "plista.com",
        "connatix.com", "seedtag.com",
        "google-analytics.com", "analytics.google.com", "bat.bing.com",
        "clarity.ms", "hotjar.com", "hotjar.io", "mouseflow.com", "scorecardresearch.com",
        "quantserve.com", "chartbeat.net", "etracker.de", "ioam.de", "matomo.cloud",
        "pixel.facebook.com", "analytics.tiktok.com", "analytics.twitter.com",
        "snap.licdn.com", "px.ads.linkedin.com", "tr.snapchat.com"
    ]

    static let rules: String = {
        // Anchoring before the host avoids matches in paths or query parameters.
        // Keep to WebKit's content-blocker regex subset.
        let prefix = #"^https?://([a-z0-9._-]+\.)?"#
        var filters = blockedDomains.map {
            prefix + $0.replacingOccurrences(of: ".", with: #"\."#) + #"\.?[:/]"#
        }
        filters += [
            prefix + #"facebook\.com/tr[/?]"#,
            prefix + #"connect\.facebook\.net/[a-z_]+/fbevents\.js"#,
            prefix + #"googletagmanager\.com/gtag/js"#,
            prefix + #"tiktok\.com/i18n/pixel/"#,
            #"/popunder\.js"#, #"/popunder\.min\.js"#, #"/popads\.js"#,
            #"/adserver/serve/"#, #"/adsbygoogle\.js"#, #"/prebid\.js"#,
            #"/prebid\.min\.js"#, #"/ads/banner/"#, #"/adserver/asyncjs\.php"#
        ]
        var list: [[String: [String: String]]] = filters.map {
            ["trigger": ["url-filter": $0], "action": ["type": "block"]]
        }
        let selectors = [
            "ins.adsbygoogle", "[id^='div-gpt-ad-']", "iframe[id^='google_ads_iframe_']",
            "[data-ad-client][data-ad-slot]", ".advertisement-banner", ".ad-slot",
            ".ad-banner", ".ad-leaderboard", ".werbebanner", "#werbebanner",
            ".taboola-container", ".OUTBRAIN[data-widget-id]", ".ad-overlay", ".ads-overlay",
            ".ad-container", ".ad-wrapper", ".ad-unit", ".ad-placeholder",
            "#ad-overlay", "#ad-banner", ".ad-popup", ".popup-ad", ".popunder-ad",
            "[data-ad-unit]", "[data-ad-placement]", "[data-advertisement]",
            ".werbung-banner", ".werbung-container", "#werbung", ".werbeplatz",
            "iframe[src*='//ads.']", "a[href*='//ad.doubleclick.net/']"
        ]
        list.append(["trigger": ["url-filter": ".*"],
                     "action": ["type": "css-display-none", "selector": selectors.joined(separator: ",")]])
        guard let data = try? JSONSerialization.data(withJSONObject: list, options: [.sortedKeys]) else {
            return "[]"
        }
        return String(decoding: data, as: UTF8.self)
    }()

    private static func host(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              var host = url.host?.lowercased(), url.user == nil, url.password == nil else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, !host.hasPrefix("."), !host.hasSuffix("."), !host.contains(".."),
              host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
        return host
    }

    // Never infer site identity from the final two labels (e.g. co.uk).
    private static func site(_ host: String) -> String {
        let base = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        switch base {
        case "aniworld.to", "aniworld.cc": return "aniworld.to"
        case "s.to", "serienstream.to", "serienstream.cx": return "serienstream.to"
        default: return base
        }
    }

    /// 'from' refers to the current top-level page. Reserve nil for the initial
    /// navigation. A child frame changing the top page is a main-frame request.
    static func allow(_ destination: URL, from source: URL?, userInitiated: Bool,
                      isMainFrame: Bool, newWindow: Bool, enabled: Bool) -> Bool {
        if enabled && newWindow { return false }
        if !isMainFrame && !newWindow {
            if ["about:blank", "about:srcdoc"].contains(destination.absoluteString) { return true }
            if destination.scheme?.lowercased() == "blob",
               let origin = URL(string: String(destination.absoluteString.dropFirst(5))) {
                return host(origin) != nil
            }
        }
        guard let target = host(destination) else { return false }
        guard enabled else { return true }
        if blockedDomains.contains(where: { target == $0 || target.hasSuffix("." + $0) }) { return false }
        guard isMainFrame, !userInitiated, let source else { return true }
        guard let previous = host(source), site(previous) == site(target) else { return false }
        return source.scheme?.lowercased() != "https" || destination.scheme?.lowercased() == "https"
    }
}

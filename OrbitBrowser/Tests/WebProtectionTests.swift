import Foundation

@main
enum WebProtectionTests {
    static func main() throws {
        let rows = try JSONSerialization.jsonObject(with: Data(WebProtection.rules.utf8)) as! [[String: [String: String]]]
        let patterns = try rows.filter { $0["action"]?["type"] == "block" }.map {
            try NSRegularExpression(pattern: $0["trigger"]!["url-filter"]!, options: .caseInsensitive)
        }
        precondition(patterns.count > 50)
        let css = rows.filter { $0["action"]?["type"] == "css-display-none" }
        precondition(css.count == 1 && css.first?["action"]?["selector"]?.contains("ins.adsbygoogle") == true)
        func blocked(_ url: String) -> Bool {
            patterns.contains { $0.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil }
        }
        func allows(_ url: String, from: String? = "https://aniworld.to/", tap: Bool = false,
                    main: Bool = true, popup: Bool = false, enabled: Bool = true) -> Bool {
            WebProtection.allow(URL(string: url)!, from: from.flatMap { URL(string: $0) }, userInitiated: tap,
                                isMainFrame: main, newWindow: popup, enabled: enabled)
        }

        for ad in ["https://doubleclick.net/banner", "http://secure.eu.doubleclick.net:8080/a",
                   "https://cdn.popads.net./pop", "https://www.google-analytics.com/collect"] {
            precondition(blocked(ad) && !allows(ad, tap: true) && !allows(ad, main: false))
        }
        precondition(blocked("https://connect.facebook.net/de_DE/fbevents.js"))
        precondition(blocked("https://cdn.example.org/public/popunder.min.js?site=test"))
        precondition(blocked("https://example.org/adserver/asyncjs.php"))
        for clean in ["https://notdoubleclick.net/", "https://doubleclick.net.example.org/",
                      "https://example.org/a/doubleclick.net/b?next=https://popads.net/",
                      "https://cdn.example.org/media/ads/episode.m3u8", "https://www.facebook.com/travel"] {
            precondition(!blocked(clean) && allows(clean, main: false))
        }
        for enabled in [true, false] {
            for unsafe in ["javascript:alert(1)", "data:text/html,test", "file:///tmp/test", "itms-apps://app",
                           "https://aniworld.to@evil.test/", "http://user:pass@example.org/"] {
                precondition(!allows(unsafe, tap: true, enabled: enabled))
                precondition(!allows(unsafe, main: false, enabled: enabled))
            }
        }
        precondition(allows("https://example.org/", from: nil))
        precondition(allows("https://www.aniworld.to/p"))
        precondition(allows("https://aniworld.cc/"))
        precondition(allows("https://serienstream.cx/", from: "https://www.s.to/"))
        precondition(!allows("https://aniworld.to.evil.test/"))
        precondition(!allows("https://b.co.uk/", from: "https://a.co.uk/"))
        precondition(!allows("http://aniworld.to/"))
        precondition(!allows("https://example.org/"))
        precondition(allows("https://example.org/", tap: true))
        precondition(allows("https://example.org/", enabled: false))
        precondition(!allows("https://aniworld.to/", tap: true, popup: true))
        precondition(allows("https://cdn.example.org/", main: false))
        for child in ["about:blank", "about:srcdoc", "blob:https://example.org/clip"] {
            precondition(allows(child, main: false) && !allows(child, tap: true))
        }
        precondition(!allows("blob:javascript:alert(1)", main: false))
        print("Orbit navigation tests passed. Checked \(patterns.count) network filters and CSS.")
    }
}

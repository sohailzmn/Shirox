import Foundation

@main
enum AdDomainsTests {
    static func main() throws {
        let invalid = [
            "localhost", "127.0.0.1", "::1", "printer.local", "test.localhost", "example.c",
            ".ads.test", "ads.test.", "ad..test", "-ad.test", "ad-.test", "a_b.test", "例子.test",
            "K.test", "*.test", ".*", "^.*$", "ads.test[:/]", "ads.test:443", "ads.test/p",
            "ads.test?q", "user@ads.test", "ads.test#suffix", "https://ads.test",
            #"bad.test"},"action":{"type":"block"#,
            String(repeating: "a", count: 64) + ".test",
            String(repeating: "long.", count: 51) + "test"
        ]
        let text = """
            # AdAway sample
            127.0.0.1  localhost
            ::1 localhost
            127.0.0.1   AdS.test     # inline comment
            127.0.0.1\tADS.TEST
            0.0.0.0\tpixel-12.ad.test
            ::1 stats.test
            example.com
            1.2.3.4 unsafe.test
            127.0.0.1 junk.test duplicate.test
            """
        let mixed = text + "\n" + invalid.map { "127.0.0.1 \($0)" }.joined(separator: "\n")
        let hosts = AdDomains.parse(mixed.replacingOccurrences(of: "\n", with: "\r\n"))
        precondition(hosts == ["ads.test", "pixel-12.ad.test", "stats.test"])
        precondition(AdDomains.rules([]) == "[]")
        let rules = AdDomains.rules(hosts.union(invalid))
        precondition(rules == AdDomains.rules(hosts))
        let rows = try JSONSerialization.jsonObject(with: Data(rules.utf8)) as! [[String: [String: Any]]]
        precondition(rows.count == hosts.count)
        let patterns = try rows.map { row -> NSRegularExpression in
            precondition(row["action"]?["type"] as? String == "block")
            precondition(row["trigger"]?["url-filter-is-case-sensitive"] as? Bool == true)
            return try NSRegularExpression(pattern: row["trigger"]!["url-filter"] as! String)
        }
        func check(_ url: String, _ expected: Bool) {
            precondition(AdDomains.blocks(URL(string: url)!, hosts: hosts) == expected)
            let range = NSRange(url.startIndex..., in: url)
            precondition(patterns.contains { $0.firstMatch(in: url, range: range) != nil } == expected)
        }
        check("https://ads.test/", true)
        check("http://pixel-12.ad.test:8080/a", true)
        check("https://a.ads.test/", false)
        check("https://ads.test.example/", false)
        check("https://adsxtest/", false)
        check("https://safe.test/https://ads.test/script.js", false)
        check("https://ads.test@safe.test/", false)
        check("ftp://ads.test/", false)
        precondition(AdDomains.blocks(URL(string: "HTTPS://ADS.TEST/")!, hosts: hosts))
        let large = Set((0..<10_500).map { "ads\($0).example.org" })
        let decoded = try JSONSerialization.jsonObject(with: Data(AdDomains.rules(large).utf8)) as! [Any]
        precondition(decoded.count == 10_500)
        let bundled = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("AdAway.txt")
        let path = CommandLine.arguments.dropFirst().first ?? bundled.path
        let actual = AdDomains.parse(try String(contentsOfFile: path, encoding: .utf8))
        precondition(actual.count > 6000 && actual.contains("analytics.163.com"))
        print("Orbit AdAway tests passed. \(actual.count) bundled names, \(decoded.count) test rules.")
    }
}

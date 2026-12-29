import Foundation

/// AdAway is a hosts file. Entries apply to individual hosts, never their children.
enum AdDomains {
    private static let sinks: Set<Substring> = ["127.0.0.1", "0.0.0.0", "::1", "::"]

    private static func validated(_ host: Substring) -> String? {
        guard (4...253).contains(host.utf8.count), host.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let name = host.lowercased()
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, let tld = labels.last, tld.utf8.count >= 2,
              tld.utf8.allSatisfy({ (97...122).contains($0) }),
              tld != "local", tld != "localhost", tld != "internal" else { return nil }
        for label in labels {
            guard (1...63).contains(label.utf8.count), label.first != "-", label.last != "-",
                  label.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 })
            else { return nil }
        }
        return name
    }

    static func parse(_ text: String) -> Set<String> {
        var hosts = Set<String>()
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(maxSplits: 2, whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 2, sinks.contains(fields[0]),
                  fields.count == 2 || fields[2].first == "#",
                  let host = validated(fields[1]) else { continue }
            hosts.insert(host)
        }
        return hosts
    }

    static func blocks(_ url: URL, hosts: Set<String>) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, hosts.contains(host.lowercased()) else { return false }
        return validated(host[...]) != nil
    }

    static func rules(_ hosts: Set<String>) -> String {
        // Validate independently of parse() so a malformed cached entry cannot
        // inject a wildcard or a JSON action. Only [a-z0-9.-] reaches the string.
        let names = Set(hosts.compactMap { validated($0[...]) })
        var result = "["
        result.reserveCapacity(2 + names.count * 140)
        for (index, name) in names.sorted().enumerated() {
            if index != 0 { result += "," }
            // JSON decoding consumes one backslash, leaving a literal regex dot.
            let escaped = name.replacingOccurrences(of: ".", with: #"\\."#)
            result += #"{"trigger":{"url-filter":"^https?://\#(escaped)[:/]","url-filter-is-case-sensitive":true},"action":{"type":"block"}}"#
        }
        return result + "]"
    }
}

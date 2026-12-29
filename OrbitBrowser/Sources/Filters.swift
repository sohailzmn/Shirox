import WebKit
import SwiftUI

@MainActor final class Filters: ObservableObject {
    static let shared = Filters()
    @Published private(set) var ready = false
    @Published private(set) var updating = false
    @Published private(set) var message = "Schutz wird vorbereitet …"
    @Published private(set) var hosts = Set<String>()
    private(set) var lists = [WKContentRuleList]()
    private let store = WKContentRuleListStore.default()!
    private let cache = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Orbit-AdAway.txt")
    private var subscribers: [() -> Void] = []
    private var started = false

    func whenReady(_ block: @escaping () -> Void) {
        if ready { block() } else { subscribers.append(block); start() }
    }

    private func compile(_ id: String, _ rules: String) async throws -> WKContentRuleList {
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<WKContentRuleList, Error>) in
            store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: rules) { list, error in
                if let list { reply.resume(returning: list) }
                else { reply.resume(throwing: error ?? URLError(.cannotDecodeContentData)) }
            }
        }
    }

    private func cached(_ id: String) async -> WKContentRuleList? {
        await withCheckedContinuation { reply in
            store.lookUpContentRuleList(forIdentifier: id) { list, _ in reply.resume(returning: list) }
        }
    }

    func start() {
        guard !started else { return }
        started = true
        Task {
            do {
                let base: WKContentRuleList
                if let existing = await cached("orbit-base-1") { base = existing }
                else { base = try await compile("orbit-base-1", WebProtection.rules) }
                let bundled = Bundle.main.url(forResource: "AdAway", withExtension: "txt")!
                let custom = try? String(contentsOf: cache, encoding: .utf8)
                let data = try String(contentsOf: bundled, encoding: .utf8)
                let parsed = custom.map(AdDomains.parse) ?? []
                let entries = parsed.count >= 3000 ? parsed : AdDomains.parse(data)
                guard entries.count >= 3000 else { throw URLError(.cannotParseResponse) }
                let list: WKContentRuleList
                if parsed.count < 3000, let existing = await cached("orbit-adaway-1") { list = existing }
                else { list = try await compile(parsed.count >= 3000 ? "orbit-update" : "orbit-adaway-1", AdDomains.rules(entries)) }
                hosts = entries
                lists = [base, list]
                ready = true
                message = "Werbefilter aktiv"
                let blocks = subscribers
                subscribers.removeAll()
                blocks.forEach { $0() }
            } catch {
                started = false
                message = "Schutz konnte nicht geladen werden. Seiten bleiben gesperrt."
            }
        }
    }

    func update() async {
        guard ready, !updating else { return }
        updating = true
        defer { updating = false }
        do {
            let url = URL(string: "https://raw.githubusercontent.com/AdAway/adaway.github.io/master/hosts.txt")!
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            let (data, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: 12))
            guard response.url == url, (response as? HTTPURLResponse)?.statusCode == 200,
                  data.count < 1_500_000, let text = String(data: data, encoding: .utf8),
                  text.hasPrefix("# AdAway") else { throw URLError(.badServerResponse) }
            let parsed = AdDomains.parse(text)
            guard (3000...24000).contains(parsed.count),
                  parsed.intersection(hosts).count >= min(parsed.count, hosts.count) / 2 else {
                throw URLError(.cannotParseResponse)
            }
            if parsed != hosts {
                let list = try await compile("orbit-update", AdDomains.rules(parsed))
                try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: cache, options: .atomic)
                lists = [lists[0], list]
                hosts = parsed
                NotificationCenter.default.post(name: .orbitFiltersChanged, object: nil)
            }
            message = "Werbefilter sind aktuell"
        } catch { message = "Update fehlgeschlagen. Die vorige Liste bleibt aktiv." }
    }
}

extension Notification.Name {
    static let orbitFiltersChanged = Notification.Name("OrbitFiltersChanged")
}

struct Visit: Codable, Identifiable {
    var url: URL
    var series: String
    var label: String
    var current: Double
    var duration: Double
    var next: URL?
    var id: String { Episode.parse(url)?.key ?? url.absoluteString }
    var finished: Bool { current / max(1, duration) >= 0.96 }
    var target: URL { finished ? next ?? url : url }
}

@MainActor final class Library: ObservableObject {
    @Published var visits: [Visit] {
        didSet {
            if let data = try? JSONEncoder().encode(visits) { UserDefaults.standard.set(data, forKey: "orbit.history") }
        }
    }
    @Published var bookmarks: [URL] {
        didSet { UserDefaults.standard.set(bookmarks.map(\.absoluteString), forKey: "orbit.bookmarks") }
    }
    init() {
        let saved = UserDefaults.standard.data(forKey: "orbit.history") ?? Data()
        visits = (try? JSONDecoder().decode([Visit].self, from: saved)) ?? []
        bookmarks = (UserDefaults.standard.stringArray(forKey: "orbit.bookmarks") ?? []).compactMap { URL(string: $0) }
    }
    func save(_ episode: Episode, current: Double, duration: Double, next: URL?) {
        guard current > 2, current <= duration, duration >= 180 else { return }
        let entry = Visit(url: episode.url, series: episode.series, label: episode.label, current: current, duration: duration, next: next)
        visits = [entry] + visits.filter { $0.id != entry.id }.prefix(79)
    }
    func toggle(_ url: URL) {
        if bookmarks.contains(url) { bookmarks.removeAll { $0 == url } }
        else { bookmarks.insert(url, at: 0) }
    }
}

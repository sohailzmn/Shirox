import Foundation

enum DownloadState: String, Codable {
    case pending
    case downloading
    /// Stopped by the user, keeping whatever has already been fetched. Distinct from `failed`:
    /// nothing went wrong and `processQueue` must leave it alone until it is resumed.
    case paused
    case completed
    case failed
}

struct DownloadItem: Identifiable, Codable {
    let id: UUID
    
    // Media Identity
    let mediaTitle: String
    let episodeNumber: Int
    let episodeTitle: String?
    let imageUrl: String
    let aniListID: Int?
    
    // Module Integration
    let moduleId: String?
    let detailHref: String?
    let episodeHref: String
    let streamTitle: String?
    /// nil while the batch-download pipeline is still extracting the stream URL for this
    /// item. processQueue() ignores items where this is nil; a separate task is responsible
    /// for filling it in and then re-triggering the queue.
    var streamURL: URL?
    var headers: [String: String]

    // Subtitles
    var subtitleURL: URL?
    var subtitleHeaders: [String: String]?

    // Status
    var state: DownloadState
    var progress: Double
    var error: String?

    // File Info
    var fileName: String? // Points to the .mp4 or .m3u8 file
    var relativeSubtitlePath: String?
    
    // Timing
    let createdAt: Date
    var completedAt: Date?
    
    // Task Tracking
    var taskIdentifier: Int?
    var retryCount: Int = 0
    
    // Helper to determine if we should use HLS playback
    var isHLS: Bool {
        fileName?.lowercased().hasSuffix(".m3u8") ?? false
    }
}

/// A show can have several downloaded "episode 1" files. Resolve a real
/// episode link ahead of legacy number-only matches, regardless of queue order.
enum DownloadEpisodeMatch {
    static func find(in items: [DownloadItem], mediaTitle: String, episodeNumber: Int,
                     aniListID: Int?, moduleId: String?, streamTitle: String? = nil,
                     episodeHref: String?, following currentHref: String? = nil) -> DownloadItem? {
        func preferred(_ choices: [DownloadItem]) -> DownloadItem? {
            if let streamTitle, let same = choices.first(where: { $0.streamTitle == streamTitle }) { return same }
            return choices.first
        }
        if let currentHref, let season = ModuleSeasonRouting.seasonNumber(for: currentHref),
           let episode = ModuleSeasonRouting.episodeNumber(for: currentHref) {
            // Without a catalogue we can prove adjacency within this season only.
            guard episode < Int.max else { return nil }
            return preferred(items.filter {
                ModuleSeasonRouting.seasonNumber(for: $0.episodeHref) == season &&
                ModuleSeasonRouting.episodeNumber(for: $0.episodeHref) == episode + 1 &&
                PlaybackHistoryIdentity.show($0.episodeHref) == PlaybackHistoryIdentity.show(currentHref)
            })
        }
        if let href = episodeHref, !href.isEmpty {
            let exact = items.filter {
                $0.episodeHref == href && ($0.detailHref != href || $0.episodeNumber == episodeNumber)
            }
            if !exact.isEmpty { return preferred(exact) }
            if SourceCatalogRouting.kind(for: href) != nil, ModuleSeasonRouting.episodeNumber(for: href) != nil {
                let key = PlaybackHistoryIdentity.canonical(href)
                return preferred(items.filter { PlaybackHistoryIdentity.canonical($0.episodeHref) == key })
            }
        }
        let legacy = items.filter { item in
            guard item.episodeNumber == episodeNumber else { return false }
            if let aniListID, let savedID = item.aniListID { return savedID == aniListID }
            return item.mediaTitle == mediaTitle && item.moduleId == moduleId
        }
        guard Set(legacy.map(\.episodeHref)).count <= 1 else { return nil }
        return preferred(legacy)
    }
}

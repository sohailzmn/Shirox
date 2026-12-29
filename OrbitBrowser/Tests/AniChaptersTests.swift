import Foundation

// Offline fixtures. No network access or player needed.
@main
enum AniChaptersTests {
    static func main() async {
        let anime = Episode.parse(URL(string: "https://aniworld.to/anime/stream/tokyo-revengers/staffel-1/episode-22?lang=de")!)!
        let later = Episode.parse(URL(string: "https://aniworld.cc/anime/tokyo-revengers/staffel-2/episode-3")!)!
        let tv = Episode.parse(URL(string: "https://s.to/serie/tokyo-revengers/staffel-1/episode-22")!)!
        let first = #"{"mal_id":42249,"type":"TV","title":"Tokyo Revengers","episodes":24}"#
        let other = #"{"mal_id":12,"type":"TV","title":"Tokyo Revengers 2"}"#
        let film = #"{"mal_id":16,"type":"Movie","title":"Tokyo Revengers"}"#
        let another = #"{"mal_id":31,"type":"TV","titles":[{"title":"Tokyo: Revengers"}]}"#
        let response = Data("""
            {"found":true,"results":[
              {"skipType":"op","episodeLength":1405,"interval":{"startTime":0,"endTime":80}},
              {"skipType":"mixed-op","episodeLength":1400,"interval":{"startTime":50.5,"endTime":140.5}},
              {"skipType":"ed","episodeLength":1400,"interval":{"startTime":680,"endTime":770}},
              {"skipType":"ed","episodeLength":1400,"interval":{"startTime":1311,"endTime":1401}},
              {"skipType":"recap","episodeLength":1490,"interval":{"startTime":0,"endTime":29}},
              {"skipType":"recap","interval":{"startTime":0,"endTime":48}},
              {"skipType":"recap","episodeLength":1401,"interval":{"startTime":0,"endTime":42}},
              {"skipType":"mixed-ed","episodeLength":1400,"interval":{"startTime":1300,"endTime":1390}}
            ]}
            """.utf8)
        var requests: [URL] = []
        func check(_ episode: Episode, id: Int? = nil, duration: Double = 1400,
                   search: String = "") async -> [SkipRange] {
            requests = []
            return await AniChapters.resolve(episode: episode, duration: duration, malID: id) { url in
                requests.append(url)
                precondition(url.scheme == "https" && !url.absoluteString.contains("aniworld") && !url.absoluteString.contains("lang="))
                if url.host == "api.jikan.moe" {
                    precondition(url.path == "/v4/anime")
                    return Data("{\"data\":[\(search)]}".utf8)
                }
                precondition(url.host == "api.aniskip.com")
                return response
            }
        }
        let actual = await check(anime, search: [other, first, film].joined(separator: ","))
        precondition(actual == [SkipRange(kind: "recap", start: 0, end: 42),
                                SkipRange(kind: "intro", start: 50.5, end: 140.5),
                                SkipRange(kind: "outro", start: 1300, end: 1390)])
        precondition(requests.count == 2 && requests.last?.path == "/v2/skip-times/42249/22")
        for entries in [[first, another], [film, other], [first.replacingOccurrences(of: ":24", with: ":21")]] {
            let rejected = await check(anime, search: entries.joined(separator: ","))
            precondition(rejected.isEmpty && requests.count == 1)
        }
        for episode in [later, tv] {
            let skipped = await check(episode)
            precondition(skipped.isEmpty && requests.isEmpty)
        }
        let known = await check(later, id: 33)
        precondition(known == actual && requests.count == 1 && requests.first?.path == "/v2/skip-times/33/3")
        let wrongDuration = await check(anime, id: 33, duration: 1200)
        precondition(wrongDuration.isEmpty)
        let invalid = await check(anime, id: 33, duration: .nan)
        precondition(invalid.isEmpty && requests.isEmpty)
        let series = await check(tv, id: 33)
        precondition(series.isEmpty && requests.isEmpty)
        print("Orbit offline AniChapters metadata checks passed")
    }
}

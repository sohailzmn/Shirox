import Foundation

// swiftc Sources/Episode.swift Tests/EpisodeTests.swift -o /tmp/orbit-episodes && /tmp/orbit-episodes
@main
enum EpisodeTests {
    static func main() {
        let anime = "https://aniworld.to/anime/stream/tokyo-revengers/staffel-1/episode-"
        let show = "https://serienstream.to/serie/dexter-wiedererwachen/staffel-1/episode-"
        func url(_ text: String) -> URL { URL(string: text)! }
        func episode(_ text: String) -> Episode { Episode.parse(url(text))! }
        let anime22 = episode(anime + "22?lang=de#video")
        let dexter = episode(show + "10")
        let premiere = url("https://s.to/serie/stream/dexter-wiedererwachen/staffel-2/episode-1")
        precondition(anime22.series == "Tokyo Revengers" && anime22.label == "S1 · F22")
        precondition(anime22.isAnime && !dexter.isAnime)
        precondition(anime22.url == url(anime + "22?lang=de"))
        precondition(episode(anime + "22?token=test").url == url(anime + "22"))
        precondition(episode("https://www.aniworld.cc/anime/tokyo-revengers/staffel-01/episode-022/").key == anime22.key)
        precondition(episode("https://serienstream.cx/serie/dexter-wiedererwachen/staffel-2/episode-1").key == Episode.parse(premiere)?.key)
        precondition(episode(show + "1").key != Episode.parse(premiere)?.key)
        precondition(Episode.supports(url("https://www.s.to/")))
        for invalid in ["https://aniworld.to.bad.test", "https://evil.aniworld.cc", "https://aniworld.to@evil.test",
                        "https://user@serienstream.cx", "https://s.to:1234", "http://s.to", "file:///tmp"] {
            precondition(!Episode.supports(url(invalid)))
        }
        for invalid in [anime + "0", anime + "1/extra", anime + "9999999999999999999999", anime + "-1",
                        anime + "11%2F12", "https://s.to/anime/test/staffel-1/episode-1",
                        "https://s.to/serie/%2E%2E/staffel-1/episode-1", "https://s.to/serie/foo/staffel-1"] {
            precondition(Episode.parse(url(invalid)) == nil)
        }
        precondition(dexter.next(in: [premiere, url(show + "11")]) == url(show + "11"))
        precondition(dexter.next(in: [premiere, url(show + "9")]) == premiere)
        precondition(dexter.next(in: [premiere, url(show + "12")]) == nil)
        precondition(dexter.next(in: [url(anime + "11"), url("https://s.to/serie/dexter/staffel-1/episode-11")]) == nil)
        precondition(anime22.next(in: [url(anime + "24"), url(anime + "23")]) == url(anime + "23"))
        precondition(anime22.next(in: [url(anime + "22"), url(anime + "24")]) == nil)

        let intro = SkipRange(kind: "intro", start: 79.5, end: 166)
        let recap = SkipRange(kind: "recap", start: 0, end: 65)
        let outro = SkipRange(kind: "outro", start: 1290, end: 1381)
        let cues = [outro, intro, recap, intro]
        let ranges = EpisodeSkips.ranges(duration: 1420, episode: anime22, cues: cues)
        precondition(ranges == [recap, intro, outro])
        precondition(!EpisodeSkips.isEstimate(intro, cues: cues))
        let partial = EpisodeSkips.ranges(duration: 1420, episode: anime22, cues: [recap])
        precondition(partial[0] == recap && partial[1].start == recap.end && partial[2].start == 1330)
        precondition(EpisodeSkips.isEstimate(partial[1], cues: [recap]))
        let bad = [SkipRange(kind: "recap", start: .nan, end: 12), SkipRange(kind: "intro", start: -10, end: 40),
                   SkipRange(kind: "outro", start: 27, end: 123), SkipRange(kind: "intro", start: 2, end: 6000)]
        let guessed = EpisodeSkips.ranges(duration: 2900, episode: dexter, cues: bad)
        precondition(guessed.map(\.kind) == ["intro", "outro"] && guessed[0].end == 45)
        precondition(EpisodeSkips.ranges(duration: 240, episode: anime22, cues: []).isEmpty)
        precondition(EpisodeSkips.ranges(duration: .infinity, episode: anime22, cues: cues).isEmpty)
        print("Orbit episode navigation, aliases and chapter checks passed")
    }
}

import Foundation
import Testing
@testable import CodaCore

@Suite("Audio source track matcher tests")
struct AudioSourceTrackMatcherTests {
    private let query = AudioSourceQuery(origin: .qq, title: "Blue Moon (Live)", artists: ["Example Artist"],
                                     album: "Album", durationMS: 180_000)

    @Test func acceptsMatchingTitleArtistAndDuration() {
        #expect(score(title: "Blue Moon - Live", artist: "Example Artist / Guest", durationMS: 183_000) != nil)
    }

    @Test func rejectsWrongArtistVersionOrDuration() {
        #expect(score(title: "Blue Moon (Live)", artist: "Another Artist") == nil)
        #expect(score(title: "Blue Moon (Remix)", artist: "Example Artist") == nil)
        #expect(score(title: "Blue Moon (Live)", artist: "Example Artist", durationMS: 186_000) == nil)
        #expect(score(title: "Blue Moon (Live)", artist: "Example Artist", durationMS: 0) == nil)
    }

    @Test func ignoresBracketedAnnotationsButKeepsVersions() {
        let plain = AudioSourceQuery(origin: .netease, title: "晴天", artists: ["周杰伦"], album: "", durationMS: 269_000)
        #expect(AudioSourceTrackMatcher.score(plain, candidate("晴天 (电影《不能说的秘密》插曲)", "周杰伦", 269_000)) != nil)
        #expect(AudioSourceTrackMatcher.score(plain, candidate("晴天 (Live)", "周杰伦", 269_000)) == nil)
        #expect(AudioSourceTrackMatcher.score(plain, candidate("晴天 (伴奏)", "周杰伦", 269_000)) == nil)
    }

    /// QQ search names every singer in one string; the duet still matches.
    @Test func splitsArtistsNamedInOneString() {
        let duet = AudioSourceQuery(origin: .qq, title: "有点甜", artists: ["汪苏泷 / BY2"], album: "万有引力", durationMS: 235_000)
        #expect(AudioSourceTrackMatcher.score(duet, candidate("有点甜", "汪苏泷 / By2", 235_200)) != nil)
        #expect(AudioSourceTrackMatcher.score(duet, candidate("有点甜", "汪苏泷", 235_200)) != nil)
        #expect(AudioSourceTrackMatcher.score(duet, candidate("有点甜", "By2", 235_200)) == nil)
    }

    /// Playback shares the lyric providers' rules (`RecordingMatcher`).
    @Test func sharesTheRecordingRulesWithLyrics() {
        // Traditional script and the hit's own annotations do not matter.
        let star = AudioSourceQuery(origin: .qq, title: "光年之外", artists: ["G.E.M.邓紫棋"], album: "", durationMS: 235_000)
        #expect(AudioSourceTrackMatcher.score(star, candidate("光年之外 (電影《太空旅客》中國區主題曲)", "G.E.M.鄧紫棋", 235_505)) != nil)
        // A catalog that drops "(Live)" names the live take only at the same length.
        let live = AudioSourceQuery(origin: .qq, title: "烟火里的尘埃 (Live)", artists: ["华晨宇 / 宿涵"],
                                    album: "我想和你唱第二季 第8期", durationMS: 198_000)
        #expect(AudioSourceTrackMatcher.score(live, candidate("烟火里的尘埃", "华晨宇 / 宿涵", 198_659)) != nil)
        #expect(AudioSourceTrackMatcher.score(live, candidate("烟火里的尘埃", "华晨宇", 201_000)) == nil)
        // Other versions never stand in.
        for version in ["光年之外 (伴奏)", "光年之外 (Cover G.E.M.邓紫棋)", "光年之外 (DJ版)", "光年之外 (粤语版)"] {
            #expect(AudioSourceTrackMatcher.score(star, candidate(version, "G.E.M.邓紫棋", 235_000)) == nil, "\(version)")
        }
    }

    @Test func playbackNeedsTheLengthAndTheArtist() {
        let plain = AudioSourceQuery(origin: .qq, title: "River Flows in You", artists: ["Yiruma"], album: "", durationMS: 214_700)
        #expect(AudioSourceTrackMatcher.score(plain, candidate("River Flows in You", "Yiruma", 0)) == nil)
        // Lyrics accept an instrumental under another name; a stream never does.
        #expect(AudioSourceTrackMatcher.score(plain, candidate("River Flows in You", "李闰珉", 214_900)) == nil)
        let band = AudioSourceQuery(origin: .kugou, title: "The Sound of Silence", artists: ["Simon & Garfunkel"],
                                    album: "", durationMS: 185_000)
        let whole = AudioSourceTrackMatcher.score(band, candidate("The Sound of Silence", "Simon & Garfunkel", 185_000))
        let half = AudioSourceTrackMatcher.score(band, candidate("The Sound of Silence", "Simon", 185_000))
        #expect(whole != nil && half != nil && whole! > half!)
    }

    @Test func prefersTheClosestCandidate() {
        let candidates = [
            AudioSourceCandidate(title: "Blue Moon (Live)", artist: "Example Artist", album: "Other", durationMS: 184_000, payload: 1),
            AudioSourceCandidate(title: "Blue Moon (Live)", artist: "Example Artist", album: "Album", durationMS: 180_200, payload: 2),
            AudioSourceCandidate(title: "Blue Moon (Live)", artist: "Someone Else", album: "Album", durationMS: 180_000, payload: 3),
        ]
        #expect(AudioSourceTrackMatcher.best(query, in: candidates) == 2)
    }

    /// The same album outweighs a closer length and an exact title on a hit without one.
    @Test func prefersTheSameAlbum() {
        let candidates = [
            AudioSourceCandidate(title: "Blue Moon (Live)", artist: "Example Artist", album: "", durationMS: 180_000, payload: 1),
            AudioSourceCandidate(title: "Blue Moon (Live) (电影《X》插曲)", artist: "Example Artist", album: "Album",
                                 durationMS: 184_500, payload: 2),
        ]
        #expect(AudioSourceTrackMatcher.best(query, in: candidates) == 2)
    }

    @Test func onlyLooksAtTheTopResults() {
        let misses = (0..<AudioSourceTrackMatcher.candidateLimit).map {
            AudioSourceCandidate(title: "Other \($0)", artist: "Example Artist", album: "", durationMS: 180_000, payload: $0)
        }
        let late = AudioSourceCandidate(title: "Blue Moon (Live)", artist: "Example Artist", album: "", durationMS: 180_000, payload: 99)
        #expect(AudioSourceTrackMatcher.best(query, in: misses + [late]) == nil)
    }

    @MainActor @Test func sourcesMapToPlatforms() {
        TestPlatformRegistry.withDefaults {
            #expect(AudioSourceID.kugou.platform == .kugou)
            #expect(AudioSourceID.custom.platform == nil)
            #expect(AudioSourceID(platform: .bodian) == nil)
        }
    }

    private func score(title: String, artist: String, durationMS: Int = 180_000) -> Double? {
        AudioSourceTrackMatcher.score(query, candidate(title, artist, durationMS))
    }

    private func candidate(_ title: String, _ artist: String, _ durationMS: Int) -> AudioSourceCandidate<Int> {
        AudioSourceCandidate(title: title, artist: artist, album: "", durationMS: durationMS, payload: 0)
    }
}

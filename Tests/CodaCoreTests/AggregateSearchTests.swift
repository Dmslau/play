import Foundation
import Testing
@testable import CodaCore

@Suite("Aggregated search")
@MainActor
struct AggregateSearchTests {
    private struct Offline: Error {}

    private func song(_ id: Int, _ name: String, _ artists: [String] = ["周杰伦"], seconds: Double = 275, fee: Int = 0,
                      album: String = "专辑") throws -> Track {
        try JSONDecoder().decode(Track.self, from: JSONSerialization.data(withJSONObject: [
            "id": id, "name": name, "ar": artists.enumerated().map { ["id": $0.offset + 1, "name": $0.element] },
            "al": ["id": 1, "name": album], "dt": Int(seconds * 1000), "fee": fee,
        ]))
    }

    private func album(_ id: Int, _ name: String, _ artist: String, size: Int = 0) throws -> AlbumSummary {
        try JSONDecoder().decode(AlbumSummary.self, from: JSONSerialization.data(withJSONObject: [
            "id": id, "name": name, "artist": ["name": artist], "size": size, "picUrl": "u",
        ]))
    }

    private func artist(_ id: Int, _ name: String) throws -> ArtistSummary {
        try JSONDecoder().decode(ArtistSummary.self, from: JSONSerialization.data(withJSONObject: ["id": id, "name": name]))
    }

    private func songs(_ tracks: [Track], total: Int? = nil) -> SearchPage {
        .init(songs: tracks, albums: nil, artists: nil, playlists: nil,
              songCount: total, albumCount: nil, artistCount: nil, playlistCount: nil)
    }

    private func same(_ left: Track, _ right: Track) -> Bool {
        guard let left = SearchIdentity.song(left), let right = SearchIdentity.song(right) else { return false }
        return left.matches(right) && right.matches(left)
    }

    // MARK: Identity

    @Test func sameRecordingIsRecognisedAcrossSpellings() throws {
        #expect(same(try song(1, "枫"), try song(2, "楓", ["周杰倫"], seconds: 277)))
        #expect(same(try song(1, "晴天 (电影《X》插曲)"), try song(2, "晴天")))
        #expect(same(try song(1, "Love Story", ["Taylor Swift"]), try song(2, "love story", ["Taylor Swift (泰勒·斯威夫特)"])))
        #expect(same(try song(1, "小酒窝", ["林俊杰", "蔡卓妍"]), try song(2, "小酒窝", ["林俊杰/蔡卓妍"])))
        #expect(same(try song(1, "枫 (完整版)"), try song(2, "枫")))
    }

    @Test func otherRecordingsStaySeparate() throws {
        let original = try song(1, "枫")
        #expect(!same(original, try song(2, "枫 (Live)")))
        #expect(!same(original, try song(2, "枫 (伴奏)")))
        #expect(!same(original, try song(2, "枫 (氛围版)")))
        #expect(!same(original, try song(2, "枫", ["浩宇"])))
        #expect(!same(original, try song(2, "枫", ["浩宇", "周杰伦"])))
        #expect(!same(original, try song(2, "枫", seconds: 240)))
        #expect(!same(original, try song(2, "枫", seconds: 0)))
        #expect(!same(try song(1, "枫 (Live)"), try song(2, "枫 (Live)", seconds: 277)))
        #expect(!same(try song(1, "Interlude (Part 1)"), try song(2, "Interlude (Part 2)")))
    }

    /// Karaoke copies and uploads carry the same title, singer and length but no album.
    @Test func songsNeedTheSameAlbum() throws {
        let original = try song(1, "晴天", seconds: 269, album: "叶惠美")
        #expect(same(original, try song(2, "晴天", seconds: 268, album: "葉惠美")))
        #expect(same(original, try song(2, "晴天", seconds: 269, album: "叶惠美 (Deluxe)")))
        #expect(!same(original, try song(2, "晴天", seconds: 269, album: "")))
        #expect(!same(original, try song(2, "晴天", seconds: 269, album: "周杰伦的歌")))
        #expect(SearchIdentity.song(try song(3, "晴天", album: "")) == nil)
    }

    @Test func albumsNeedTheirArtistEditionAndSize() throws {
        func same(_ left: AlbumSummary, _ right: AlbumSummary) throws -> Bool {
            try #require(SearchIdentity.album(left)).matches(try #require(SearchIdentity.album(right)))
        }
        #expect(try same(try album(1, "十一月的萧邦", "周杰伦", size: 12), try album(2, "十一月的蕭邦", "周杰倫", size: 11)))
        #expect(try same(try album(1, "范特西", "周杰伦"), try album(2, "范特西", "周杰伦", size: 10)))
        #expect(try !same(try album(1, "枫", "周杰伦", size: 1), try album(2, "枫", "周杰伦", size: 12)))
        #expect(try !same(try album(1, "枫", "周杰伦", size: 1), try album(2, "枫", "周杰伦", size: 2)))
        #expect(try !same(try album(1, "1989", "Taylor Swift", size: 13), try album(2, "1989 (Deluxe Edition)", "Taylor Swift", size: 13)))
        #expect(try !same(try album(1, "枫", "周杰伦"), try album(2, "枫", "浩宇")))
        #expect(SearchIdentity.album(try album(1, "枫", "")) == nil)
    }

    @Test func lookAlikesOfASingerAreNotTheSinger() throws {
        #expect(SearchIdentity.artist(try artist(1, "周杰伦.")) == nil)
        #expect(SearchIdentity.artist(try artist(1, "周杰伦♚")) == nil)
        #expect(!same(try song(1, "枫"), try song(2, "枫", ["周杰伦."])))
        let gem = try #require(SearchIdentity.artist(try artist(1, "G.E.M. 邓紫棋")))
        #expect(gem.matches(try #require(SearchIdentity.artist(try artist(2, "G.E.M.邓紫棋")))))
        #expect(SearchIdentity.artist(try artist(1, "R.E.M.")) != nil)
    }

    // MARK: Merging

    @Test func sharedSongsMergeAndRiseWhileEachPlatformKeepsItsOwn() async throws {
        try await TestPlatformRegistry.withDefaults {
            let results: [MusicProvider: [Track]] = [
                .netease: [try song(1, "枫", ["翻唱"]), try song(2, "枫")],
                .qq: [try song(-1, "枫", seconds: 276), try song(-2, "枫桥夜泊", ["乙"]), try song(-3, "枫", seconds: 275)],
            ]
            let search = AggregateSearch(providers: { [.netease, .qq] }, canPlay: { _ in true }) { provider, _, _, _, _ in
                songs(results[provider] ?? [])
            }
            let page = try await search.search("枫", .songs, 28, 0)
            // The merged song shows the first platform in the user's order.
            #expect(page.songs?.map(\.id) == [2, 1, -2])
            #expect(page.songCount == 3)
            #expect(search.versions.songs[2]?.map(\.provider) == [.netease, .qq])
            #expect(search.versions.songs[1]?.map(\.provider) == [.netease])
        }
    }

    @Test func aPlayableVersionRepresentsTheSong() async throws {
        try await TestPlatformRegistry.withDefaults {
            let results: [MusicProvider: [Track]] = [.netease: [try song(1, "枫", fee: 1)], .qq: [try song(-1, "枫")]]
            let search = AggregateSearch(providers: { [.netease, .qq] }, canPlay: { $0.fee == 0 }) { provider, _, _, _, _ in
                songs(results[provider] ?? [])
            }
            #expect(try await search.search("枫", .songs, 28, 0).songs?.map(\.id) == [-1])
            #expect(search.versions.songs[-1]?.map(\.item.id) == [-1, 1])
        }
    }

    @Test func platformOrderPicksAmongVersionsThatCannotPlay() async throws {
        try await TestPlatformRegistry.withDefaults {
            let results: [MusicProvider: [Track]] = [
                .netease: [try song(1, "夜曲", fee: 1)],
                .bodian: [try song(-2, "夜曲", fee: 1)],
                .qq: [try song(-3, "其他"), try song(-1, "夜曲", fee: 1)],
            ]
            let search = AggregateSearch(providers: { [.qq, .bodian, .netease] }, canPlay: { $0.fee == 0 }) { provider, _, _, _, _ in
                songs(results[provider] ?? [])
            }
            let page = try await search.search("夜曲", .songs, 28, 0)
            #expect(page.songs?.map(\.id).contains(-1) == true)
            #expect(search.versions.songs[-1]?.map(\.provider) == [.qq, .bodian, .netease])
        }
    }

    @Test func namesakesOnOnePlatformNeverMerge() async throws {
        try await TestPlatformRegistry.withDefaults {
            let results: [MusicProvider: [ArtistSummary]] = [
                .netease: [try artist(1, "张杰"), try artist(2, "张杰")], .qq: [try artist(-1, "張杰")],
            ]
            let search = AggregateSearch(providers: { [.netease, .qq] }) { provider, _, _, _, _ in
                .init(songs: nil, albums: nil, artists: results[provider], playlists: nil,
                      songCount: nil, albumCount: nil, artistCount: nil, playlistCount: nil)
            }
            #expect(try await search.search("张杰", .artists, 10, 0).artists?.map(\.id) == [1, 2])
            #expect(search.versions.artists[1]?.map(\.item.id) == [1, -1])
        }
    }

    @Test func pagingContinuesEveryPlatformWithoutMovingShownResults() async throws {
        try await TestPlatformRegistry.withDefaults {
            let search = AggregateSearch(providers: { [.netease, .qq] }, canPlay: { _ in true }) { provider, _, _, limit, offset in
                let sign = provider == .netease ? 1 : -1
                let total = provider == .netease ? 40 : 30
                let range = (offset + 1)..<(min(offset + limit, total) + 1)
                return songs(try range.map { try song(sign * $0, "歌\(provider.rawValue)\($0)") }, total: total)
            }
            let model = SearchViewModel(query: "歌", supports: { _ in true }) { try await search.search($0, $1, $2, $3) }
            await model.load(tab: .all)
            let first = model.songs.map(\.id)
            #expect(first.count == 28)
            while model.hasMoreSongs { await model.loadMoreSongs() }
            #expect(Array(model.songs.map(\.id).prefix(28)) == first)
            #expect(Set(model.songs.map(\.id)).count == 70)
        }
    }

    @Test func oneFailingPlatformLeavesTheOthersAndCanBeRetried() async throws {
        try await TestPlatformRegistry.withDefaults {
            var qqFails = true
            let search = AggregateSearch(providers: { [.netease, .qq] }, canPlay: { _ in true }) { provider, _, _, _, _ in
                if provider == .qq, qqFails { throw Offline() }
                return songs([try song(provider == .qq ? -1 : 1, "歌\(provider.rawValue)")])
            }
            let firstPage = try await search.search("歌", .songs, 28, 0)
            #expect(firstPage.songs?.map(\.id) == [1])
            #expect(search.failedProviders == [.qq])
            qqFails = false
            search.reset()
            let secondPage = try await search.search("歌", .songs, 28, 0)
            #expect(secondPage.songs?.map(\.id) == [1, -1])
            #expect(search.failedProviders.isEmpty)
        }
    }

    @Test func everyPlatformFailingIsAnErrorThatRetries() async throws {
        try await TestPlatformRegistry.withDefaults {
            var fails = true
            let search = AggregateSearch(providers: { [.netease, .qq] }, canPlay: { _ in true }) { _, _, _, _, _ in
                if fails { throw Offline() }
                return songs([try song(1, "歌")])
            }
            await #expect(throws: Offline.self) { try await search.search("歌", .songs, 28, 0) }
            fails = false
            let recovered = try await search.search("歌", .songs, 28, 0)
            #expect(recovered.songs?.map(\.id) == [1])
        }
    }

    @Test func aSlowPlatformJoinsLaterWithoutReordering() async throws {
        try await TestPlatformRegistry.withDefaults {
            var slow: CheckedContinuation<Void, Never>?
            let search = AggregateSearch(providers: { [.netease, .qq] }, grace: .milliseconds(30), canPlay: { _ in true }) { provider, _, _, _, _ in
                if provider == .qq {
                    await withCheckedContinuation { slow = $0 }
                    return songs([try song(-1, "歌1"), try song(-2, "别的")], total: 2)
                }
                return songs(try (1...28).map { try song($0, "歌\($0)") }, total: 28)
            }
            let first = try await search.search("歌", .songs, 28, 0)
            #expect(first.songs?.map(\.id) == Array(1...28))
            #expect(first.songCount == nil)
            slow?.resume()
            let next = try await search.search("歌", .songs, 28, 28)
            #expect(next.songs?.map(\.id) == [-2])
            #expect(next.songCount == 29)
            #expect(search.versions.songs[1]?.map(\.provider) == [.netease, .qq])
        }
    }

    @Test func resultsAreKeptPerKeyword() async throws {
        try await TestPlatformRegistry.withDefaults {
            var asked: [String] = []
            let search = AggregateSearch(providers: { [.netease] }, canPlay: { _ in true }) { _, keyword, _, _, _ in
                asked.append(keyword)
                return songs([try song(keyword == "a" ? 1 : 2, keyword)])
            }
            _ = try await search.search("a", .songs, 28, 0)
            _ = try await search.search("a", .songs, 100, 0)
            let second = try await search.search("b", .songs, 28, 0)
            #expect(asked == ["a", "b"])
            #expect(second.songs?.map(\.id) == [2])
            #expect(search.versions.songs.keys.sorted() == [2])
        }
    }
}

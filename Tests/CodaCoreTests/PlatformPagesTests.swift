import Foundation
import Testing
@testable import CodaCore

@MainActor
@Suite struct PlatformPagesTests {
    private struct Offline: Error {}

    private func decode<T: Decodable>(_ type: T.Type, _ object: [String: Any]) throws -> T {
        try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: object))
    }

    private func albums(_ items: [(Int, String, String, Int)]) throws -> SearchPage {
        let albums = try items.map {
            try decode(AlbumSummary.self, ["id": $0.0, "name": $0.1, "artist": ["name": $0.2], "size": $0.3, "picUrl": "https://a/c.jpg"])
        }
        return .init(songs: nil, albums: albums, artists: nil, playlists: nil,
                     songCount: nil, albumCount: nil, artistCount: nil, playlistCount: nil)
    }

    private func artists(_ items: [(Int, String)]) throws -> SearchPage {
        let artists = try items.map { try decode(ArtistSummary.self, ["id": $0.0, "name": $0.1, "picUrl": "https://a/c.jpg"]) }
        return .init(songs: nil, albums: nil, artists: artists, playlists: nil,
                     songCount: nil, albumCount: nil, artistCount: nil, playlistCount: nil)
    }

    private func album(_ id: Int, on provider: MusicProvider = .netease) throws -> PlatformPage {
        let detail = try decode(AlbumDetail.self, ["id": id, "name": "叶惠美", "size": 11, "artist": ["id": 1, "name": "周杰伦"]])
        return .album(detail, id: id, tracks: [], provider: provider)
    }

    @Test func albumsMatchStrictlyAndComeBack() async throws {
        var asked: [String] = []
        let pages = PlatformPages { provider, keyword, _, _, _ in
            asked.append("\(provider.rawValue):\(keyword)")
            return try self.albums([(2, "叶惠美", "翻唱歌手", 11), (3, "叶惠美", "周杰伦", 1), (4, "叶惠美", "周杰伦", 11)])
        }
        #expect(try await pages.version(of: album(1), on: .netease) == 1)
        #expect(try await pages.version(of: album(1), on: .qq) == 4)
        #expect(try await pages.version(of: album(4, on: .qq), on: .netease) == 1)
        #expect(asked == ["qq:叶惠美 周杰伦"])
    }

    @Test func aSecondKeywordIsTriedBeforeGivingUp() async throws {
        var asked: [String] = []
        let pages = PlatformPages { _, keyword, _, _, _ in
            asked.append(keyword)
            return try self.artists(keyword == "Taylor Swift" ? [(2, "Taylor"), (3, "Taylor Swift")] : [])
        }
        let page = PlatformPage.artist(try decode(ArtistSummary.self, ["id": 1, "name": "Taylor Swift (泰勒·斯威夫特)"]),
                                       id: 1, provider: .netease)
        #expect(try await pages.version(of: page, on: .qq) == 3)
        #expect(asked == ["Taylor Swift (泰勒·斯威夫特)", "Taylor Swift"])
    }

    @Test func missingPagesAreRememberedButFailuresRetried() async throws {
        var fails = true
        let pages = PlatformPages { _, _, _, _, _ in
            if fails { throw Offline() }
            return try self.albums([(2, "范特西", "周杰伦", 10)])
        }
        let page = try album(1)
        await #expect(throws: Offline.self) { try await pages.version(of: page, on: .qq) }
        #expect(!pages.isMissing(page, on: .qq))
        fails = false
        await #expect(throws: PlatformPages.Failure.self) { try await pages.version(of: page, on: .qq) }
        #expect(pages.isMissing(page, on: .qq))
    }
}

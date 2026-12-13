import Foundation
import Testing
@testable import CodaCore

/// Freezes everything the platform refactor must not change: stable IDs,
/// the JSON that playback checkpoints sync to older app versions, and the
/// saved-account and catalog formats. Run with `CODA_WRITE_GOLDEN=1` only
/// when a format change is intended, and review the fixture diff.
@Suite("Platform golden formats")
@MainActor
struct PlatformGoldenTests {
    private static let fixtureName = "platform-golden"

    // MARK: Samples

    static let artistQQ = ProviderArtist(id: "0025NhlN2yWrP4", name: "周杰伦", coverURL: nil, source: .qq)
    static let artistQishui = ProviderArtist(id: "6812345", name: "汽水歌手", coverURL: URL(string: "https://example.com/a.jpg"), source: .qishui)
    static let artistBodian = ProviderArtist(id: "336", name: "波点歌手", coverURL: nil, source: .bodian)

    static var songs: [String: ProviderSong] {
        [
            "netease": ProviderSong(id: 186016, name: "晴天", artists: "周杰伦", album: "叶惠美",
                                    coverURL: URL(string: "https://p1.music.126.net/x.jpg"), duration: 269.6, fee: 1),
            "qq": ProviderSong(id: 97773, name: "晴天", artists: "周杰伦", album: "叶惠美",
                               coverURL: URL(string: "https://y.gtimg.cn/x.jpg"), duration: 269, source: .qq,
                               qqMid: "0039MnYb0qxYhV", qqMediaMid: "002Wrf0E3ynzO3", qqAlbumMID: "0024bjiL2aocxT",
                               qqArtistReferences: [artistQQ], fee: 8),
            "kugou": ProviderSong(id: 32042828, name: "晴天", artists: "周杰伦", album: "叶惠美",
                                  coverURL: nil, duration: 270, source: .kugou,
                                  kugouHash: "0E5AA4B5C0F6D1A3B4C5D6E7F8091A2B", kugouAlbumAudioId: "32042828",
                                  kugouMixSongID: "32042828", kugouAlbumId: "960399",
                                  kugouQualityHashes: ["flac": "1F2E3D4C5B6A79881F2E3D4C5B6A7988"]),
            "kugouCloud": ProviderSong(id: 1, name: "云盘歌曲", artists: "某人", album: "", coverURL: nil, duration: 200,
                                       source: .kugou, kugouHash: "AABBCCDDEEFF00112233445566778899",
                                       kugouCloud: KugouCloudReference(ownerID: "1001", fileID: "f-1", audioID: "a-1",
                                                                       name: "云盘歌曲.mp3", byteCount: 4_000_000)),
            "qishui": ProviderSong(id: 2, name: "汽水歌曲", artists: "汽水歌手", album: "汽水专辑", coverURL: nil,
                                   duration: 180.5, source: .qishui,
                                   qishui: QishuiTrackReference(trackID: "7300000000000000001", albumID: "7300000000000000002",
                                                                artists: [artistQishui])),
            "bodian": ProviderSong(id: 3, name: "波点歌曲", artists: "波点歌手", album: "波点专辑", coverURL: nil,
                                   duration: 210, source: .bodian,
                                   bodian: BodianTrackReference(musicID: "228908", freeSign: "sign", albumID: "12345",
                                                                artists: [artistBodian]), fee: 1),
        ]
    }

    static var playlists: [String: ProviderPlaylist] {
        var qq = ProviderPlaylist(id: 8_000_001, name: "QQ 歌单", coverURL: URL(string: "https://y.gtimg.cn/p.jpg"),
                                  trackCount: 12, source: .qq)
        qq.qq?.directoryID = 201
        qq.qq?.isRadio = false
        qq.ownerID = "10001"
        qq.isOwned = true
        var kugou = ProviderPlaylist(id: 3, name: "酷狗歌单", coverURL: nil, trackCount: 5, source: .kugou)
        kugou.kugou?.globalCollectionID = "collection_3_1001_3_0"
        kugou.kugou?.createUserID = "1001"
        kugou.kugou?.createListID = "3"
        kugou.kugou?.createGID = "gid"
        kugou.kugou?.intro = "简介"
        kugou.kugou?.tags = "标签"
        kugou.kugou?.sort = 2
        kugou.isSubscribed = false
        var qishui = ProviderPlaylist(id: 4, name: "汽水电台", coverURL: nil, trackCount: 0, source: .qishui)
        qishui.qishui = QishuiPlaylistReference(playlistID: "7300", type: 3,
                                                radio: QishuiRadioReference(flowType: 2, triggerInfo: "trigger"))
        var bodian = ProviderPlaylist(id: 5, name: "波点 AI", coverURL: nil, trackCount: 30, source: .bodian)
        bodian.bodian = .ai(index: 0, passRecName: "潮趣日推")
        var bodianChart = ProviderPlaylist(id: 6, name: "波波榜", coverURL: nil, trackCount: 100, source: .bodian)
        bodianChart.bodian = BodianPlaylistReference(playlistID: "93", source: 4, isChart: true)
        return [
            "netease": ProviderPlaylist(id: 24381616, name: "网易云歌单", coverURL: nil, trackCount: 10),
            "qq": qq, "kugou": kugou, "qishui": qishui, "bodian": bodian, "bodianChart": bodianChart,
        ]
    }

    static let identifierInputs: [(MusicProvider, String, String)] = [
        (.qq, "song", "0039MnYb0qxYhV"), (.qq, "album", "0024bjiL2aocxT"), (.qq, "artist", "0025NhlN2yWrP4"),
        (.qq, "playlist", "8000001"), (.kugou, "song", "0e5aa4b5c0f6d1a3b4c5d6e7f8091a2b"),
        (.kugou, "cloud", "1001:f-1:aabbccddeeff00112233445566778899"), (.kugou, "playlist", "3"),
        (.qishui, "song", "7300000000000000001"), (.qishui, "album", "7300000000000000002"),
        (.qishui, "playlist", "7300"), (.bodian, "song", "228908"), (.bodian, "artist", "336"),
        (.bodian, "playlist", "ai:0:潮趣日推"), (.netease, "song", "186016"),
    ]

    static let account = MusicAccount(id: "qq:10001", provider: .qq, userID: "10001", nickname: "测试账号",
                                      credentials: ["uin": "10001", "qm_keyst": "key"], avatarURL: "https://example.com/a.png")

    // MARK: Snapshot

    static func object<T: Encodable>(_ value: T) throws -> Any {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try JSONSerialization.jsonObject(with: encoder.encode(value), options: [.fragmentsAllowed])
    }

    static func snapshot() throws -> [String: Any] {
        let api = PlatformCatalogStore.shared
        var songs: [String: Any] = [:], songIDs: [String: Any] = [:], identityKeys: [String: Any] = [:]
        var tracks: [String: Any] = [:]
        for (name, song) in Self.songs {
            songs[name] = try object(song)
            identityKeys[name] = song.identityKey
            let track = try api.register(song)
            songIDs[name] = track.id
            tracks[name] = try object(track)
        }
        var playlists: [String: Any] = [:], playlistIDs: [String: Any] = [:]
        for (name, item) in Self.playlists {
            playlists[name] = try object(item)
            if item.source != .netease { playlistIDs[name] = try api.playlist(item).id }
        }
        var identifiers: [String: Any] = [:]
        for (provider, kind, value) in identifierInputs {
            identifiers["\(provider.rawValue):\(kind):\(value)"] = PlatformCatalogStore.identifier(provider: provider, kind: kind, value: value)
        }
        var catalog = PlatformCatalogStore.Catalog()
        catalog.songs[-1] = Self.songs["qq"]
        catalog.playlists[-2] = Self.playlists["kugou"]
        catalog.artists[-3] = artistQQ
        catalog.albums[-4] = ProviderAlbum(id: "0024bjiL2aocxT", name: "叶惠美", artistName: "周杰伦", coverURL: nil,
                                           source: .qq, trackCount: 11, releaseType: "专辑", releaseDateMS: 1_059_667_200_000)
        catalog.charts = [-5]
        catalog.pendingDeleted = ["qq:10001": [-6]]
        catalog.likedCovers = [-7: "https://example.com/c.jpg"]
        return [
            "songs": songs, "songIDs": songIDs, "identityKeys": identityKeys, "tracks": tracks,
            "playlists": playlists, "playlistIDs": playlistIDs, "identifiers": identifiers,
            "catalog": try object(catalog), "account": try object(account),
            "providers": MusicProvider.legacy.map(\.rawValue),
        ]
    }

    static var fixtureSourceURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/\(fixtureName).json")
    }

    static func fixture() throws -> [String: Any] {
        let url = try #require(Bundle.module.url(forResource: fixtureName, withExtension: "json", subdirectory: "Fixtures"))
        return try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    // MARK: Tests

    @Test func currentFormatsMatchTheGoldenFixture() throws {
        let current = try Self.snapshot()
        if ProcessInfo.processInfo.environment["CODA_WRITE_GOLDEN"] == "1" {
            let data = try JSONSerialization.data(withJSONObject: current, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: Self.fixtureSourceURL)
            Issue.record("Golden fixture rewritten; review the diff and run again without CODA_WRITE_GOLDEN")
            return
        }
        let golden = try Self.fixture()
        for key in golden.keys.sorted() {
            #expect((current[key] as AnyObject).isEqual(golden[key]), "\(key) differs from the golden fixture")
        }
        #expect(Set(current.keys) == Set(golden.keys))
    }

    /// What an older version wrote must decode and encode back to the same JSON.
    @Test func goldenJSONRoundTrips() throws {
        let golden = try Self.fixture()
        func roundTrip<T: Codable>(_ type: T.Type, _ value: Any, _ label: String) throws {
            let data = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
            let decoded = try JSONDecoder().decode(T.self, from: data)
            #expect((try Self.object(decoded) as AnyObject).isEqual(value), "\(label) does not round-trip")
        }
        for (name, value) in try #require(golden["songs"] as? [String: Any]) { try roundTrip(ProviderSong.self, value, "song \(name)") }
        for (name, value) in try #require(golden["tracks"] as? [String: Any]) { try roundTrip(Track.self, value, "track \(name)") }
        for (name, value) in try #require(golden["playlists"] as? [String: Any]) { try roundTrip(ProviderPlaylist.self, value, "playlist \(name)") }
        try roundTrip(PlatformCatalogStore.Catalog.self, try #require(golden["catalog"]), "catalog")
        try roundTrip(MusicAccount.self, try #require(golden["account"]), "account")
    }
}

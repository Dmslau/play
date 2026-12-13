import Foundation
import Testing
@testable import CodaCore

@Suite("Plugin platform identity")
struct PluginPlatformIdentityTests {
    @Test func providerIdsEncodeAsBeforeAndRejectInvalidOnes() throws {
        #expect(try JSONEncoder().encode(MusicProvider.qq) == Data("\"qq\"".utf8))
        #expect(try JSONDecoder().decode(MusicProvider.self, from: Data("\"kugou\"".utf8)) == .kugou)
        #expect(MusicProvider(rawValue: "my-source.main") != nil)
        #expect(MusicProvider(rawValue: "") == nil)
        #expect(MusicProvider(rawValue: "Bad Id") == nil)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(MusicProvider.self, from: Data("\"A B\"".utf8)) }
    }

    @Test func pluginSongsKeepTheirDataThroughStorage() throws {
        let source = try #require(MusicProvider(rawValue: "demo"))
        let song = ProviderSong(id: -42, name: "Song", artists: "A", album: "B", coverURL: nil, duration: 10,
                                reference: .plugin(source, [PluginData.handleKey: .string("x1"), "mid": .number(7)]))
        let data = try JSONEncoder().encode(song)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["source"] as? String == "demo")
        #expect((object["pluginData"] as? [String: Any])?["_id"] as? String == "x1")
        let decoded = try JSONDecoder().decode(ProviderSong.self, from: data)
        #expect(decoded == song)
        #expect(decoded.platformHandle == "x1")
        #expect(decoded.identityKey == "demo-x1")
    }

    @Test func legacySongsEncodeExactlyAsBefore() throws {
        let song = ProviderSong(id: -1, name: "S", artists: "A", album: "B", coverURL: nil, duration: 1, source: .qq, qqMid: "mid1")
        let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(song)) as? [String: Any])
        #expect(object["qqMid"] as? String == "mid1")
        #expect(object["pluginData"] == nil)
    }

    @Test func pluginPlaylistsKeepTheirData() throws {
        let source = try #require(MusicProvider(rawValue: "demo"))
        var playlist = ProviderPlaylist(id: -9, name: "L", coverURL: nil, source: source)
        playlist.reference = .plugin(source, ["list": .string("p9")])
        let decoded = try JSONDecoder().decode(ProviderPlaylist.self, from: JSONEncoder().encode(playlist))
        #expect(decoded.reference == playlist.reference)
    }

    @Test func unservedPlatformsAnswerWithAPlaceholder() throws {
        let source = try #require(MusicProvider(rawValue: "not-installed"))
        #expect(!source.isAvailable)
        #expect(source.descriptor.endpoints.isEmpty)
        #expect(source.name == "not-installed")
        #expect(!MusicProvider.allCases.contains(source))
    }

    @Test func neteaseKeepsItsPositiveIDsAndKnowsSavedItemsByID() async throws {
        #expect(PlatformCatalogStore.identifier(provider: .netease, kind: "song", value: "347230") == 347230)
        #expect(PlatformCatalogStore.identifier(provider: .netease, kind: "playlist", value: "3778678") == 3778678)
        #expect(PlatformCatalogStore.identifier(provider: .netease, kind: "song", value: "abc") < 0)
        #expect(PlatformCatalogStore.identifier(provider: .qq, kind: "song", value: "347230") < 0)

        // A track the Swift adapter saved carries no song: it is known by its ID.
        let saved = try JSONDecoder().decode(Track.self, from: Data("""
            {"id":347230,"name":"海阔天空","ar":[{"id":11127,"name":"Beyond"}],"al":{"id":34209,"name":"乐与怒","picUrl":""},"dt":326000,"fee":8}
            """.utf8))
        #expect(saved.platformSong == nil && saved.provider == .netease)
        try await MainActor.run {
            let store = PlatformCatalogStore.shared
            let song = try #require(store.song(of: saved))
            #expect(song.platformHandle == "347230" && song.name == "海阔天空" && song.artists == "Beyond")
            #expect(PluginModels.json(song)["id"]?.string == "347230")
            let missing = 19_999_999_997
            try MusicProviderContext.$scoped.withValue(.netease) { () throws in
                #expect(try store.song(missing).platformHandle == String(missing))
                #expect(try store.catalogPlaylist(missing).id == missing)
                #expect(try store.catalogAlbum(missing, on: .netease).id == String(missing))
                #expect(try store.catalogArtist(missing, on: .netease).id == String(missing))
            }
            try MusicProviderContext.$scoped.withValue(.qq) { () throws in
                #expect(throws: (any Error).self) { try store.song(missing) }
            }
        }
    }

    @Test func accountsWithoutAUserIDCredentialGetTheirOwn() {
        let legacy = MusicAccount(id: "netease:42", provider: .netease, userID: "42",
                                  nickname: "Fixture", credentials: ["MUSIC_U": "synthetic"])
        #expect(ScriptPlatform.credentials(of: legacy)["userid"] == "42")
        let other = MusicAccount(id: "netease:42", provider: .netease, userID: "42",
                                 nickname: "Fixture", credentials: ["MUSIC_U": "synthetic", "userid": "7"])
        #expect(ScriptPlatform.credentials(of: other)["userid"] == "7")
    }

    @Test func rsaTakesABareHexModulus() throws {
        // NetEase weapi: the reversed secret key under the public modulus gives the published encSecKey.
        let modulus = "00e0b509f6259df8642dbc35662901477df22677ec152b5ff68ace615bb7b725152b3ab17a876aea8a5aa76d2e417629ec4ee341f56135fccf695280104e0312ecbda92557c93870114af6c9d05c4f7f0c3685b7a46bee255932575cce10b424d813cfe4875d3e82047b97ddef52741d546b8e289dc6935b3ece0462db0a22b8e7"
        let output = try PluginCrypto.rsa(Data("FEDcba6202enomuk".utf8), publicKey: modulus, padding: "none")
        #expect(output.map { String(format: "%02x", $0) }.joined() ==
            "38cef2efdbcc1cfd6a44d81620dae5d23091f50ef27e01a1b1bb7e998e0fde2d7ab6002a9e79a3c195f661cbde80e21e6245997b11b54d28407115822f95d4477cc06b5a77de46fab6568410abf1229abef81b4c8588f386149010d190bb0b04f064be330bd877a4d4b99514febbdb4335b10744b13d9f7ee24d314d6e62cdc9")
    }
}

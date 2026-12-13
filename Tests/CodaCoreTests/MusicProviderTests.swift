import Foundation
import Testing
@testable import CodaCore

@Suite("Music provider isolation")
struct MusicProviderTests {
    @Test func accountSwitchInvalidatesInFlightResponsesEvenWhenReturningToSameProvider() throws {
        let name = "MusicProviderTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let context = MusicProviderContext(provider: .netease, defaults: defaults)
        let initial = context.ticket
        context.activate(.qq)
        #expect(throws: CancellationError.self) { try context.check(initial) }
        #expect(throws: MusicProviderError.self) { try context.requireNetease() }
        let qq = context.ticket
        context.activate(.netease)
        #expect(throws: CancellationError.self) { try context.check(qq) }
        #expect(throws: CancellationError.self) { try context.check(initial) }
        try context.requireNetease()
        #expect(defaults.string(forKey: "music.provider") == "netease")
    }

    @MainActor @Test func platformIdentifiersSeparateServicesAndEntityKinds() {
        let qq = PlatformCatalogStore.identifier(provider: .qq, kind: "song", value: "123")
        let kugou = PlatformCatalogStore.identifier(provider: .kugou, kind: "song", value: "123")
        let playlist = PlatformCatalogStore.identifier(provider: .qq, kind: "playlist", value: "123")
        #expect(qq < 0 && kugou < 0 && playlist < 0)
        #expect(Set([qq, kugou, playlist, 123]).count == 4)
        #expect(qq == PlatformCatalogStore.identifier(provider: .qq, kind: "song", value: "123"))
    }

    @MainActor @Test func cachedTracksPreservePlatformHandlesAndShareLinks() throws {
        let song = ProviderSong(id: 123, name: "Fixture", artists: "Artist", album: "Album", coverURL: nil,
                             duration: 123, source: .qq, qqMid: "fixture-mid", qqMediaMid: "fixture-media", fee: 1)
        let bytes = try JSONEncoder().encode(song)
        let object: [String: Any] = ["id": -123, "name": "Fixture", "dt": 123000,
                                   "platformSong": try JSONSerialization.jsonObject(with: bytes)]
        let track = try PlatformCatalogStore.decode(Track.self, object)
        let restored = try JSONDecoder().decode(Track.self, from: JSONEncoder().encode(track))
        #expect(restored.platformSong == song)
        #expect(restored.id == -123)
        #expect(restored.musicShareURL?.absoluteString == "https://y.qq.com/n/ryqq/songDetail/fixture-mid")
        #expect(restored.playability(privilege: nil, isLoggedIn: true, vipType: 0) == .playable)
    }

    @MainActor @Test func legacyNetEaseTrackRemainsCompatible() throws {
        let track = try PlatformCatalogStore.decode(Track.self, ["id": 123, "name": "Legacy", "fee": 1])
        #expect(track.platformSong == nil)
        #expect(track.musicShareURL?.absoluteString == "https://music.163.com/#/song?id=123")
        #expect(track.playability(privilege: nil, isLoggedIn: false, vipType: 0) == .vipOnly)
    }
}

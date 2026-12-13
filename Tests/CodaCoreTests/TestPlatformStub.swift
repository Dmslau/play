import Foundation
@testable import CodaCore

/// Lightweight fake `MusicPlatform` for unit tests of host coordination
/// (search aggregation, playback resolution, comments, home view models)
/// when no native platforms are built into the host.
@MainActor
final class StubMusicPlatform: MusicPlatform {
    nonisolated let descriptor: PlatformDescriptor
    private let qrLogin: () -> PlatformQRLogin?

    init(descriptor: PlatformDescriptor, qrLogin: @escaping () -> PlatformQRLogin? = { nil }) {
        self.descriptor = descriptor
        self.qrLogin = qrLogin
    }

    func makeQRLogin() -> PlatformQRLogin? { qrLogin() }

    var hasSession: Bool { false }
    func sessionUserID(among saved: [MusicAccount]) -> String { "" }
    var activeUserID: String { "" }
    var sessionCredentials: [String: String] { [:] }
    var sessionProfile: PlatformProfile? { nil }
    func restoreSession(_ account: MusicAccount) throws {}
    func clearSession() throws {}
    func identify(credentials: [String: String], nickname: String, readsProfile: Bool) async throws -> PlatformProfile {
        throw MusicProviderError.unsupported
    }
    func acceptsImported(_ account: MusicAccount) -> Bool { false }
    func validity(of account: MusicAccount) async throws -> MusicAccountValidity { throw MusicProviderError.unsupported }
    func membership(of account: MusicAccount) async throws -> (MusicMembership, PlatformProfile?) {
        throw MusicProviderError.unsupported
    }
}

private struct StubAudioSource: AudioSource {
    let id: AudioSourceID
    func isAvailable() async -> Bool { true }
    func isSignedIn() async -> Bool { false }
    func resolve(_ query: AudioSourceQuery, quality: AudioQuality) async throws -> AudioSourceStream? { nil }
    func qualityOptions(_ query: AudioSourceQuery) async throws -> [AudioQualityOption] { [] }
}

@MainActor
enum TestPlatformRegistry {
    private static var activeLeases = 0
    private static var leasedProviders: [MusicProvider] = []

    private static func acquireDefaults() {
        activeLeases += 1
        guard activeLeases == 1 else { return }
        let specs: [PlatformDescriptor] = [
            PlatformDescriptor(
                provider: .netease, name: "网易云音乐", shortName: "网易云", palette: [0xD43C33],
                endpoints: [
                    .searchSongs: .init("stub"), .searchArtists: .init("stub"), .searchAlbums: .init("stub"),
                    .searchPlaylists: .init("stub"), .dailySongs: .init("stub"), .radarPlaylists: .init("stub"),
                    .recommendedPlaylists: .init("stub"), .regionalSongs: .init("stub"), .comments: .init("stub"), .commentChanges: .init("stub"),
                    .playback: .init("stub"), .toplists: .init("stub"),
                ],
                homeModules: [.similar, .discovery(.trending), .discovery(.regional), .discovery(.playlists), .albums, .artists],
                homeFeed: [
                    .init(slot: .playlists, title: "推荐歌单", layout: .playlists),
                    .init(slot: .trending, title: "近期热播", layout: .songs),
                    .init(slot: .regional, title: "分地区热门", layout: .songs),
                ],
                audioSource: StubAudioSource(id: .netease)
            ),
            PlatformDescriptor(
                provider: .qq, name: "QQ 音乐", shortName: "QQ音乐", palette: [0x12B86E],
                endpoints: [
                    .searchSongs: .init("stub"), .searchArtists: .init("stub"), .searchAlbums: .init("stub"),
                    .searchPlaylists: .init("stub"), .comments: .init("stub"), .playback: .init("stub"), .toplists: .init("stub"),
                ],
                audioSource: StubAudioSource(id: .qq)
            ),
            PlatformDescriptor(
                provider: .kugou, name: "酷狗音乐", shortName: "酷狗", palette: [0x0C8DF7],
                endpoints: [
                    .searchSongs: .init("stub"), .searchArtists: .init("stub"), .searchAlbums: .init("stub"),
                    .searchPlaylists: .init("stub"), .comments: .init("stub"), .playback: .init("stub"), .toplists: .init("stub"),
                ],
                audioSource: StubAudioSource(id: .kugou)
            ),
            PlatformDescriptor(
                provider: .qishui, name: "汽水音乐", shortName: "汽水", palette: [0x1EE59C],
                endpoints: [
                    .searchSongs: .init("stub"), .searchPlaylists: .init("stub"), .playback: .init("stub"),
                ],
                homeModules: [.scenes],
                audioSource: StubAudioSource(id: .qishui),
                audioSourceFetchesWholeFile: true
            ),
            PlatformDescriptor(
                provider: .bodian, name: "波点音乐", shortName: "波点", palette: [0x1ED760],
                endpoints: [
                    .searchSongs: .init("stub"), .searchArtists: .init("stub"), .searchAlbums: .init("stub"),
                    .searchPlaylists: .init("stub"), .playback: .init("stub"),
                ]
            ),
        ]
        leasedProviders = []
        for spec in specs where !PlatformRegistry.isServed(spec.provider) {
            PlatformRegistry.register(StubMusicPlatform(descriptor: spec))
            leasedProviders.append(spec.provider)
        }
    }

    private static func releaseDefaults() {
        activeLeases = max(0, activeLeases - 1)
        guard activeLeases == 0 else { return }
        for provider in leasedProviders { PlatformRegistry.unregister(provider) }
        leasedProviders = []
    }

    static func withDefaults<T>(_ body: () throws -> T) rethrows -> T {
        acquireDefaults()
        defer { releaseDefaults() }
        return try body()
    }

    static func withDefaults<T>(_ body: () async throws -> T) async rethrows -> T {
        acquireDefaults()
        defer { releaseDefaults() }
        return try await body()
    }
}

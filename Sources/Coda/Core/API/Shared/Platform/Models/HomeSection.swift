import Foundation

// Coda's home page is drawn from what each platform declares: the order of
// its modules (`PlatformDescriptor.homeModules`) and the blocks of its home
// feed (`PlatformDescriptor.homeFeed`), each with its title and layout. The
// interface renders them by layout and never asks which platform it is.

/// One block of a platform's home feed. Platforms name their own blocks
/// (`HomeDiscoverySlot.forYou` lives with KuGou); the ones here are shared.
struct HomeDiscoverySlot: RawRepresentable, Hashable, Sendable {
    let rawValue: String
    init(rawValue: String) { self.rawValue = rawValue }
    init(_ rawValue: String) { self.rawValue = rawValue }

    static let playlists = Self("playlists")
    static let trending = Self("trending")
    static let newSongs = Self("newSongs")
    static let radios = Self("radios")
    static let regional = Self("regional")
}

/// Homepage resource contracts cross-checked against MeloX's Home API/models.
/// Keep the resource type: editorial shelves may contain playlists or songs.
enum HomeDiscoveryContent {
    case playlists([PlaylistSummary])
    case songs([Track])

    var isEmpty: Bool {
        switch self {
        case .playlists(let values): return values.isEmpty
        case .songs(let values): return values.isEmpty
        }
    }
}

/// How a platform presents one block of its home feed.
struct HomeFeedBlock: Hashable, Sendable {
    enum Layout: Hashable, Sendable { case songs, playlists }

    let slot: HomeDiscoverySlot
    let title: String
    let layout: Layout
    /// Filled only for signed-in accounts.
    var requiresLogin = false
    /// The platform lists its blocks per account: a block it leaves out is
    /// empty, not a failure to retry.
    var isOptional = false
}

/// A module one platform puts on the home page.
enum HomeModule: Hashable {
    /// Songs similar to the liked ones.
    case similar
    case discovery(HomeDiscoverySlot)
    case scenes, albums, artists

    var id: String {
        switch self {
        case .similar: return "similar"
        case .discovery(let slot): return "discovery:\(slot.rawValue)"
        case .scenes: return "scenes"
        case .albums: return "albums"
        case .artists: return "artists"
        }
    }
}

/// The platform's home feed, keyed by the blocks its descriptor declares.
@MainActor
protocol PlatformHomeFeed: MusicPlatform {
    func homeFeed() async throws -> [HomeDiscoverySlot: HomeDiscoveryContent]
    /// `refresh` asks for a new arrangement where the platform offers one.
    func homeFeed(refresh: Bool) async throws -> [HomeDiscoverySlot: HomeDiscoveryContent]
    /// New songs by region (0 all, 7 Chinese, 96 Western, 8 Japanese, 16 Korean);
    /// by default the recommended songs, for all regions only.
    func homeSongs(areaID: Int) async throws -> [Track]
    /// A playlist the daily songs card already plays, left out of the playlist shelves.
    func isDailyPlaylist(_ id: Int) -> Bool
}

extension PlatformHomeFeed {
    func homeFeed(refresh: Bool) async throws -> [HomeDiscoverySlot: HomeDiscoveryContent] { try await homeFeed() }
    func homeSongs(areaID: Int) async throws -> [Track] {
        guard areaID == 0, let songs = self as? any PlatformRecommendedSongs else { throw MusicProviderError.unsupported }
        return try await songs.recommendedSongs()
    }
    func isDailyPlaylist(_ id: Int) -> Bool { false }
}

extension MusicLibrary {
    static func homeDiscovery(refresh: Bool = false) async throws -> [HomeDiscoverySlot: HomeDiscoveryContent] {
        try await capability((any PlatformHomeFeed).self).homeFeed(refresh: refresh)
    }

    static func homeTopSongs(areaID: Int) async throws -> [Track] {
        try await capability((any PlatformHomeFeed).self).homeSongs(areaID: areaID)
    }
}

/// A continuous recommendation on the home page: one song after another.
enum HomeContinuousMix: Sendable, Equatable {
    /// The platform's personal FM (NetEase 「私人漫游」).
    case personalFM
    /// QQ Music's 「猜你喜欢」.
    case guessYouLike
    /// Qishui's listening scenes.
    case scenes
}

extension MusicProvider {
    var homeContinuousMix: HomeContinuousMix? {
        descriptor.homeContinuousMix ?? (supports(.personalFM) ? .personalFM : nil)
    }
}

extension MusicProvider {
    /// What the platform puts on the home page, in order. A module without
    /// content is left out, and so are all modules of a disabled platform.
    var homeModules: [HomeModule] { descriptor.homeModules }
    /// The home feed blocks the platform fills, in loading order.
    var homeDiscoverySlots: [HomeDiscoverySlot] { descriptor.homeFeed.map(\.slot) }

    func homeFeedBlock(_ slot: HomeDiscoverySlot) -> HomeFeedBlock? {
        descriptor.homeFeed.first { $0.slot == slot }
    }

    func homeTitle(for slot: HomeDiscoverySlot) -> String { homeFeedBlock(slot)?.title ?? slot.rawValue }
    func showsSongRows(_ slot: HomeDiscoverySlot) -> Bool { homeFeedBlock(slot)?.layout == .songs }
    func homeRequiresLogin(_ slot: HomeDiscoverySlot) -> Bool { homeFeedBlock(slot)?.requiresLogin == true }

    /// The title of the daily songs card on the home page.
    var homeDailyTitle: String { descriptor.homeDailyTitle ?? descriptor.dailySongsTitle }
}

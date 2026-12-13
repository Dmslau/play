import Foundation

/// One kind of playlist on one platform. The ID is the platform's own: only
/// the platform reads it.
struct ExploreFeed: Hashable, Sendable {
    let id: String
    init(_ id: String) { self.id = id }

    static let recommended = ExploreFeed("recommended")

    /// A category the platform knows by a value of its own, e.g. `category:88`.
    static func category(_ value: some CustomStringConvertible) -> ExploreFeed { .init("category:\(value)") }
    /// The value of `category(_:)`, when this feed is one.
    var category: String? { id.hasPrefix("category:") ? String(id.dropFirst("category:".count)) : nil }
}

/// Where the explore page puts a shelf among the others.
enum ExploreTier: Int, Comparable, Sendable {
    case recommended, popular, curated, styles
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// A shelf a platform offers on the explore page. Shelves of several
/// platforms with one title become one shelf.
struct ExploreShelf: Sendable {
    let title: String
    let feed: ExploreFeed
    let tier: ExploreTier

    static let recommended = ExploreShelf(title: String(localized: "推荐歌单"), feed: .recommended, tier: .recommended)
}

/// Where a platform's next page starts.
struct ExploreCursor: Equatable {
    var offset = 0
    var before = 0
    var exposureIDs: [UInt64] = []
}

struct ExplorePage {
    var playlists: [PlaylistSummary]
    /// Nil after the last page.
    var next: ExploreCursor?
}

/// The platform's playlist categories on Coda's explore page.
@MainActor
protocol PlatformExplore: MusicPlatform {
    var exploreShelves: [ExploreShelf] { get }
    /// Asks the server for categories it lists on request: whether they
    /// changed, nil when the request failed.
    func refreshExploreShelves() async -> Bool?
    func explorePage(_ feed: ExploreFeed, cursor: ExploreCursor) async throws -> ExplorePage
}

extension PlatformExplore {
    func refreshExploreShelves() async -> Bool? { false }
}

extension PlatformExplore where Self: PlatformRecommendedPlaylists {
    /// The platform's recommended playlists, one page.
    func recommendedExplorePage() async throws -> ExplorePage {
        .init(playlists: try await PlatformCatalogStore.shared.recommendedPlaylists(limit: 100), next: nil)
    }
}

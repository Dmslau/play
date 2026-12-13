import Combine
import Foundation

/// An album or artist page, and what identifies it on another platform.
struct PlatformPage {
    enum Kind { case album, artist }

    let kind: Kind
    let id: Int
    let provider: MusicProvider
    let identity: SearchIdentity?
    /// Tried in order until one finds the page.
    let keywords: [String]

    var type: SearchKind { kind == .album ? .albums : .artists }

    static func album(_ album: AlbumDetail, id: Int, tracks: [Track], provider: MusicProvider) -> PlatformPage {
        // Some platforms leave the artist out of the album's own details.
        let artist = album.artist.map(\.name).flatMap { $0.isEmpty ? nil : $0 } ?? mainArtist(of: tracks)
        return PlatformPage(kind: .album, id: id, provider: provider,
                            identity: .album(named: album.name, artist: artist, trackCount: max(album.size, tracks.count)),
                            keywords: ["\(album.name) \(artist)", album.name])
    }

    static func artist(_ artist: ArtistSummary, id: Int, provider: MusicProvider) -> PlatformPage {
        let plain = artist.name.replacingOccurrences(of: #"\s*[(（\[【].*$"#, with: "", options: .regularExpression)
        return PlatformPage(kind: .artist, id: id, provider: provider, identity: .artist(artist),
                            keywords: plain.isEmpty || plain == artist.name ? [artist.name] : [artist.name, plain])
    }

    private static func mainArtist(of tracks: [Track]) -> String {
        let names = tracks.compactMap(\.artists.first?.name)
        let counts = Dictionary(names.map { ($0, 1) }, uniquingKeysWith: +)
        let most = counts.values.max()
        return names.first { counts[$0] == most } ?? ""
    }
}

/// The same album or artist on every aggregated platform, so its page can move between them.
@MainActor
final class PlatformPages: ObservableObject {
    static let shared = PlatformPages()

    enum Failure: Error { case notFound }
    private struct Key: Hashable { let provider: MusicProvider, kind: PlatformPage.Kind, id: Int }

    /// Pages known not to exist on a platform.
    @Published private var missing: Set<Key> = []
    @Published private(set) var switchingTo: MusicProvider?
    private var matches: [Key: Int] = [:]
    private var lookups: [Key: Task<Int, Error>] = [:]
    private let fetch: AggregateSearch.Fetch

    init(fetch: @escaping AggregateSearch.Fetch = AggregateSearch.request) {
        self.fetch = fetch
    }

    /// Platforms the page may be opened on, its own included. Finding the page
    /// is a search, which needs no account, so these are the search platforms.
    func providers(for page: PlatformPage) -> [MusicProvider] {
        let features: [MusicServiceFeature] = page.kind == .album ? [.searchAlbums, .albumDetail] : [.searchArtists, .artistDetail]
        return AggregateMode.shared.searchProviders.filter { provider in
            provider == page.provider || features.allSatisfy(provider.supports)
        }
    }

    func isMissing(_ page: PlatformPage, on provider: MusicProvider) -> Bool {
        missing.contains(Key(provider: provider, kind: page.kind, id: page.id))
    }

    /// Looks the page up ahead of time, so the menu can tell which platforms have it.
    func prepare(_ page: PlatformPage) async {
        await withTaskGroup(of: Void.self) { group in
            for provider in providers(for: page) {
                group.addTask { _ = try? await self.version(of: page, on: provider) }
            }
        }
    }

    /// Throws `notFound` when the platform answered without this page.
    func version(of page: PlatformPage, on provider: MusicProvider) async throws -> Int {
        if provider == page.provider { return page.id }
        let key = Key(provider: provider, kind: page.kind, id: page.id)
        if let match = matches[key] { return match }
        if missing.contains(key) { throw Failure.notFound }
        if let lookup = lookups[key] { return try await lookup.value }
        let lookup = Task { try await search(page, on: provider) }
        lookups[key] = lookup
        defer { lookups[key] = nil }
        do {
            let match = try await lookup.value
            matches[key] = match
            // Coming back returns to the very page that was left.
            let back = Key(provider: page.provider, kind: page.kind, id: match)
            matches[back] = page.id
            missing.remove(back)
            return match
        } catch Failure.notFound {
            missing.insert(key)
            throw Failure.notFound
        }
    }

    /// Matched exactly as search results are merged: another album or a namesake is worse than none.
    private func search(_ page: PlatformPage, on provider: MusicProvider) async throws -> Int {
        guard let identity = page.identity else { throw Failure.notFound }
        for keyword in page.keywords {
            let found = try await fetch(provider, keyword, page.type, 20, 0)
            let candidates: [(id: Int, identity: SearchIdentity?, hasCover: Bool)] = page.kind == .album
                ? (found.albums ?? []).map { ($0.id, .album($0), $0.picUrl?.isEmpty == false) }
                : (found.artists ?? []).map { ($0.id, .artist($0), $0.picUrl?.isEmpty == false) }
            let same = candidates.filter { $0.identity.map(identity.matches) == true }
            if let match = same.first(where: \.hasCover) ?? same.first { return match.id }
        }
        throw Failure.notFound
    }

    /// The page's ID on another platform, or nil after telling why there is none.
    func switchPage(_ page: PlatformPage, to provider: MusicProvider) async -> Int? {
        guard provider != page.provider, switchingTo == nil else { return nil }
        switchingTo = provider
        defer { switchingTo = nil }
        do {
            return try await version(of: page, on: provider)
        } catch is CancellationError {
        } catch Failure.notFound {
            ToastCenter.shared.show(page.kind == .album
                ? String(localized: "\(provider.name)没有找到这张专辑")
                : String(localized: "\(provider.name)没有找到这位歌手"))
        } catch {
            ToastCenter.shared.show(error.localizedDescription)
        }
        return nil
    }
}

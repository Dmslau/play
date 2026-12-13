import Combine
import Foundation

/// The same song on every platform with comments, so its comments can be read
/// wherever they are. Finding it is a search, which needs no account.
@MainActor
final class SongCommentSources: ObservableObject {
    static let shared = SongCommentSources()

    enum Failure: LocalizedError {
        case notFound(MusicProvider)
        var errorDescription: String? {
            switch self {
            case .notFound(let provider): return String(localized: "\(provider.name)没有找到这首歌")
            }
        }
    }

    private struct Key: Hashable { let provider: MusicProvider, trackID: Int }

    /// Songs known not to exist on a platform.
    @Published private var missing: Set<Key> = []
    private var matches: [Key: Int] = [:]
    private var lookups: [Key: Task<Int, Error>] = [:]
    private let fetch: AggregateSearch.Fetch

    init(fetch: @escaping AggregateSearch.Fetch = AggregateSearch.request) {
        self.fetch = fetch
    }

    /// In the user's order, so each platform keeps its place from song to
    /// song. The track's own platform is always there.
    func providers(for track: Track) -> [MusicProvider] {
        let own = track.provider
        return AggregateMode.shared.searchProviders.filter { provider in
            provider == own || (AggregateMode.shared.isEnabled(provider)
                && provider.supports(.comments) && provider.supports(.searchSongs))
        }
    }

    func isMissing(_ track: Track, on provider: MusicProvider) -> Bool {
        missing.contains(Key(provider: provider, trackID: track.id))
    }

    /// The track's ID on `provider`. Throws `notFound` when that platform
    /// answered without this song.
    func version(of track: Track, on provider: MusicProvider) async throws -> Int {
        if provider == track.provider { return track.id }
        let key = Key(provider: provider, trackID: track.id)
        if let match = matches[key] { return match }
        if missing.contains(key) { throw Failure.notFound(provider) }
        if let lookup = lookups[key] { return try await lookup.value }
        let lookup = Task { try await search(track, on: provider) }
        lookups[key] = lookup
        defer { lookups[key] = nil }
        do {
            let match = try await lookup.value
            matches[key] = match
            return match
        } catch Failure.notFound {
            missing.insert(key)
            throw Failure.notFound(provider)
        }
    }

    /// Comments belong to a song rather than one release of it, so another
    /// album may stand in. Another singer, a Live take or a karaoke track
    /// may not: hits are judged as lyrics candidates are.
    private func search(_ track: Track, on provider: MusicProvider) async throws -> Int {
        let artist = track.artists.first?.name ?? ""
        let keyword = artist.isEmpty ? track.name : "\(track.name) \(artist)"
        let songs = try await fetch(provider, keyword, .songs, 20, 0).songs ?? []
        if let identity = SearchIdentity.song(track),
           let same = songs.first(where: { SearchIdentity.song($0).map(identity.matches) == true }) {
            return same.id
        }
        let ranked = await AlternativeLyricsAPI.rankedHits(songs, track: track) {
            ($0.name, $0.artists.map(\.name), $0.album.name, $0.duration > 0 ? $0.duration : nil)
        }
        guard let best = ranked.first else { throw Failure.notFound(provider) }
        return best.id
    }
}

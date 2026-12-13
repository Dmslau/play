import Foundation

/// One search over every aggregated platform. The same song, album or artist
/// found on several platforms becomes one result that remembers all of them.
@MainActor
final class AggregateSearch: ObservableObject {
    typealias Fetch = @MainActor (MusicProvider, String, SearchKind, Int, Int) async throws -> SearchPage

    struct Hit<Item> {
        let provider: MusicProvider
        let item: Item
    }

    /// Every platform of a shown result, the shown one first, by its ID.
    struct Versions {
        var songs: [Int: [Hit<Track>]] = [:]
        var albums: [Int: [Hit<AlbumSummary>]] = [:]
        var artists: [Int: [Hit<ArtistSummary>]] = [:]
    }

    @Published private(set) var versions = Versions()
    /// Platforms whose results are missing from what is shown.
    @Published private(set) var failedProviders: Set<MusicProvider> = []

    private let providers: @MainActor () -> [MusicProvider]
    private let fetch: Fetch
    private let grace: Duration
    private let canPlay: @MainActor (Track) -> Bool
    private var session: Session?

    init(providers: @escaping @MainActor () -> [MusicProvider] = { AggregateMode.shared.searchProviders },
         grace: Duration = .milliseconds(2_500),
         canPlay: @escaping @MainActor (Track) -> Bool = AggregateSearch.isPlayable,
         fetch: @escaping Fetch = AggregateSearch.request) {
        self.providers = providers
        self.grace = grace
        self.canPlay = canPlay
        self.fetch = fetch
    }

    static func request(_ provider: MusicProvider, _ keyword: String, _ type: SearchKind,
                        _ limit: Int, _ offset: Int) async throws -> SearchPage {
        try await MusicProviderContext.scope(provider) {
            try await MusicLibrary.search(keyword, type: type, limit: limit, offset: offset)
        }
    }

    /// Free, or covered by the membership of that platform's account.
    static func isPlayable(_ track: Track) -> Bool {
        let provider = track.provider
        let member = AggregateMode.shared.account(of: provider)?.membership?.membership.isMember ?? false
        guard provider == .netease else { return track.fee == 0 || member }
        return track.playability(privilege: nil, isLoggedIn: true, vipType: member ? 11 : 0) == .playable
    }

    /// A page of merged results. `offset` counts merged results, not any platform's.
    func search(_ keyword: String, _ type: SearchKind, _ limit: Int, _ offset: Int) async throws -> SearchPage {
        let session = session(for: keyword)
        func page<Item>(_ feed: AggregateFeed<Item>) async throws -> (items: [Item], total: Int?) {
            try await feed.page(limit: limit, offset: offset)
        }
        switch type {
        case .songs:
            let page = try await page(session.songs)
            return .init(songs: page.items, albums: nil, artists: nil, playlists: nil,
                         songCount: page.total, albumCount: nil, artistCount: nil, playlistCount: nil)
        case .albums:
            let page = try await page(session.albums)
            return .init(songs: nil, albums: page.items, artists: nil, playlists: nil,
                         songCount: nil, albumCount: page.total, artistCount: nil, playlistCount: nil)
        case .artists:
            let page = try await page(session.artists)
            return .init(songs: nil, albums: nil, artists: page.items, playlists: nil,
                         songCount: nil, albumCount: nil, artistCount: page.total, playlistCount: nil)
        case .playlists:
            let page = try await page(session.playlists)
            return .init(songs: nil, albums: nil, artists: nil, playlists: page.items,
                         songCount: nil, albumCount: nil, artistCount: nil, playlistCount: page.total)
        }
    }

    /// Forgets the results, so the next load asks every platform again.
    func reset() {
        session?.cancel()
        session = nil
        versions = Versions()
        failedProviders = []
    }

    private func session(for keyword: String) -> Session {
        let providers = providers()
        if let session, session.keyword == keyword, session.providers == providers { return session }
        reset()
        let new = makeSession(keyword, providers)
        session = new
        return new
    }

    private func makeSession(_ keyword: String, _ providers: [MusicProvider]) -> Session {
        let fetch = fetch, canPlay = canPlay
        func supporting(_ feature: MusicServiceFeature) -> [MusicProvider] { providers.filter { $0.supports(feature) } }
        // The same song listed twice on one platform's album is still one song to play.
        let songs = AggregateFeed<Track>(
            providers: supporting(.searchSongs), pageSize: 30, grace: grace, mergesWithinProvider: true,
            identity: SearchIdentity.song, prefers: canPlay) { provider, limit, offset in
                let result = try await fetch(provider, keyword, .songs, limit, offset)
                return (result.songs ?? [], result.songCount)
            }
        let albums = AggregateFeed<AlbumSummary>(
            providers: supporting(.searchAlbums), pageSize: 20, grace: grace,
            identity: SearchIdentity.album, prefers: { $0.picUrl?.isEmpty == false }) { provider, limit, offset in
                let result = try await fetch(provider, keyword, .albums, limit, offset)
                return (result.albums ?? [], result.albumCount)
            }
        let artists = AggregateFeed<ArtistSummary>(
            providers: supporting(.searchArtists), pageSize: 20, grace: grace,
            identity: SearchIdentity.artist, prefers: { $0.picUrl?.isEmpty == false }) { provider, limit, offset in
                let result = try await fetch(provider, keyword, .artists, limit, offset)
                return (result.artists ?? [], result.artistCount)
            }
        // Playlists belong to the users of one platform; equal names mean nothing.
        let playlists = AggregateFeed<PlaylistSummary>(
            providers: supporting(.searchPlaylists), pageSize: 20, grace: grace,
            identity: { _ in nil }, prefers: { _ in true }) { provider, limit, offset in
                let result = try await fetch(provider, keyword, .playlists, limit, offset)
                return (result.playlists ?? [], result.playlistCount)
            }
        let session = Session(keyword: keyword, providers: providers,
                              songs: songs, albums: albums, artists: artists, playlists: playlists)
        songs.onChange = { [weak self, weak session] in self?.publish(session, \.songs, session?.songs.versions) }
        albums.onChange = { [weak self, weak session] in self?.publish(session, \.albums, session?.albums.versions) }
        artists.onChange = { [weak self, weak session] in self?.publish(session, \.artists, session?.artists.versions) }
        playlists.onChange = { [weak self, weak session] in self?.publishFailures(session) }
        return session
    }

    private func publish<Value>(_ session: Session?, _ key: WritableKeyPath<Versions, Value>, _ value: Value?) {
        guard let value, let session, session === self.session else { return }
        versions[keyPath: key] = value
        publishFailures(session)
    }

    private func publishFailures(_ session: Session?) {
        guard let session, session === self.session else { return }
        if failedProviders != session.failed { failedProviders = session.failed }
    }

    @MainActor
    private final class Session {
        let keyword: String
        let providers: [MusicProvider]
        let songs: AggregateFeed<Track>
        let albums: AggregateFeed<AlbumSummary>
        let artists: AggregateFeed<ArtistSummary>
        let playlists: AggregateFeed<PlaylistSummary>

        init(keyword: String, providers: [MusicProvider], songs: AggregateFeed<Track>, albums: AggregateFeed<AlbumSummary>,
             artists: AggregateFeed<ArtistSummary>, playlists: AggregateFeed<PlaylistSummary>) {
            self.keyword = keyword
            self.providers = providers
            self.songs = songs
            self.albums = albums
            self.artists = artists
            self.playlists = playlists
        }

        var failed: Set<MusicProvider> { songs.failed.union(albums.failed).union(artists.failed).union(playlists.failed) }

        func cancel() {
            songs.cancel(); albums.cancel(); artists.cancel(); playlists.cancel()
        }
    }
}

/// Merges one kind of result from several platforms into a growing list.
/// Results already handed out never move: later pages and slow platforms only
/// add to the end, or add their platform to a result that is already listed.
@MainActor
final class AggregateFeed<Item: Identifiable> where Item.ID == Int {
    typealias Fetch = @MainActor (MusicProvider, Int, Int) async throws -> (items: [Item], total: Int?)
    typealias Hit = AggregateSearch.Hit<Item>

    private struct Candidate {
        let hit: Hit
        let rank: Int
        let identity: SearchIdentity?
    }

    private struct Group {
        var candidates: [Candidate]
        /// Fixed once listed.
        var shown: Int
    }

    private struct Source {
        var offset = 0
        var hasMore = true
        var seen: Set<Int> = []
    }

    var onChange: (() -> Void)?
    private(set) var failed: Set<MusicProvider> = []
    private let providers: [MusicProvider]
    private let pageSize: Int
    private let grace: Duration
    private let mergesWithinProvider: Bool
    private let identity: (Item) -> SearchIdentity?
    private let prefers: @MainActor (Item) -> Bool
    private let fetch: Fetch
    private var sources: [MusicProvider: Source] = [:]
    private var groups: [Group] = []
    private var buckets: [String: [Int]] = [:]
    private var arrived: [Candidate] = []
    private var inflight: [MusicProvider: Task<Void, Never>] = [:]
    private var round: Task<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    private var graceElapsed = false
    private var hasResponse = false
    private var lastError: Error?
    private var isCancelled = false

    init(providers: [MusicProvider], pageSize: Int, grace: Duration, mergesWithinProvider: Bool = false,
         identity: @escaping (Item) -> SearchIdentity?, prefers: @escaping @MainActor (Item) -> Bool, fetch: @escaping Fetch) {
        self.providers = providers
        self.pageSize = pageSize
        self.grace = grace
        self.mergesWithinProvider = mergesWithinProvider
        self.identity = identity
        self.prefers = prefers
        self.fetch = fetch
        for provider in providers { sources[provider] = Source() }
    }

    var versions: [Int: [Hit]] {
        Dictionary(groups.map { group in
            let shown = group.candidates[group.shown].hit
            var seen: Set<MusicProvider> = [shown.provider]
            let others = group.candidates.map(\.hit).filter { seen.insert($0.provider).inserted }
            return (shown.item.id, [shown] + others.sorted { order($0.provider) < order($1.provider) })
        }, uniquingKeysWith: { first, _ in first })
    }

    /// The total is known only once every platform has run out of results.
    func page(limit: Int, offset: Int) async throws -> (items: [Item], total: Int?) {
        while groups.count < offset + limit, canContinue, !isCancelled {
            if round == nil { round = Task { await self.runRound() } }
            await round?.value
        }
        if isCancelled { throw CancellationError() }
        if groups.isEmpty, failed.count == providers.count, let lastError {
            // Nothing to show: let the next attempt ask again.
            failed = []
            for provider in providers { sources[provider]?.hasMore = true }
            throw lastError
        }
        let items = groups.dropFirst(offset).prefix(limit).map { $0.candidates[$0.shown].hit.item }
        return (Array(items), canContinue ? nil : groups.count)
    }

    func cancel() {
        isCancelled = true
        inflight.values.forEach { $0.cancel() }
        resumeWaiter()
    }

    private var canContinue: Bool { !inflight.isEmpty || sources.values.contains { $0.hasMore } }
    private func order(_ provider: MusicProvider) -> Int { providers.firstIndex(of: provider) ?? providers.count }

    private func runRound() async {
        graceElapsed = false
        hasResponse = false
        for provider in providers where inflight[provider] == nil && sources[provider]?.hasMore == true { start(provider) }
        let timer = Task { [grace] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled else { return }
            graceElapsed = true
            signal()
        }
        if !isReady { await withCheckedContinuation { waiter = $0 } }
        timer.cancel()
        round = nil
        flush()
    }

    /// A slow platform may hold back the first results only for so long.
    private var isReady: Bool { isCancelled || inflight.isEmpty || (graceElapsed && hasResponse) }
    private func signal() { if isReady { resumeWaiter() } }
    private func resumeWaiter() {
        waiter?.resume()
        waiter = nil
    }

    private func start(_ provider: MusicProvider) {
        let offset = sources[provider]?.offset ?? 0
        inflight[provider] = Task {
            do {
                let page = try await fetch(provider, pageSize, offset)
                receive(page.items, total: page.total, from: provider, offset: offset)
            } catch {
                sources[provider]?.hasMore = false
                if !(error is CancellationError) {
                    failed.insert(provider)
                    lastError = error
                }
            }
            inflight[provider] = nil
            guard !isCancelled else { return signal() }
            if round == nil { flush() } else { signal() }
        }
    }

    private func receive(_ items: [Item], total: Int?, from provider: MusicProvider, offset: Int) {
        var source = sources[provider] ?? Source()
        var added = 0
        for (index, item) in items.enumerated() where source.seen.insert(item.id).inserted {
            arrived.append(Candidate(hit: Hit(provider: provider, item: item), rank: offset + index, identity: identity(item)))
            added += 1
        }
        source.offset = offset + pageSize
        source.hasMore = added > 0 && (total.map { source.offset < $0 } ?? (items.count >= pageSize))
        sources[provider] = source
        hasResponse = true
    }

    /// Merges what has arrived, then lists the new results by their combined rank.
    private func flush() {
        let batch = arrived.sorted { ($0.rank, order($0.hit.provider)) < ($1.rank, order($1.hit.provider)) }
        arrived = []
        var fresh: [Group] = []
        var freshBuckets: [String: [Int]] = [:]
        for candidate in batch {
            let keys = candidate.identity?.buckets ?? []
            if let index = firstMatch(for: candidate, keys: keys, in: groups, buckets) {
                groups[index].candidates.append(candidate)
            } else if let index = firstMatch(for: candidate, keys: keys, in: fresh, freshBuckets) {
                fresh[index].candidates.append(candidate)
            } else {
                for key in keys { freshBuckets[key, default: []].append(fresh.count) }
                fresh.append(Group(candidates: [candidate], shown: 0))
            }
        }
        for var group in fresh.enumerated().sorted(by: {
            let (left, right) = (score($0.element), score($1.element))
            return left == right ? $0.offset < $1.offset : left > right
        }).map(\.element) {
            // The user's platform order picks the version, not each platform's relevance rank.
            let byPlatform = group.candidates.indices.sorted {
                (order(group.candidates[$0].hit.provider), group.candidates[$0].rank)
                    < (order(group.candidates[$1].hit.provider), group.candidates[$1].rank)
            }
            group.shown = byPlatform.first { prefers(group.candidates[$0].hit.item) } ?? byPlatform[0]
            for key in group.candidates[0].identity?.buckets ?? [] { buckets[key, default: []].append(groups.count) }
            groups.append(group)
        }
        onChange?()
    }

    /// Compared with the first hit only, so small differences cannot chain.
    private func firstMatch(for candidate: Candidate, keys: Set<String>, in groups: [Group], _ buckets: [String: [Int]]) -> Int? {
        guard let identity = candidate.identity else { return nil }
        let match = Set(keys.flatMap { buckets[$0] ?? [] }).sorted().first { groups[$0].candidates[0].identity?.matches(identity) == true }
        // A platform's second namesake is someone else, whom no other platform can confirm.
        guard let match, mergesWithinProvider || !groups[match].candidates.contains(where: { $0.hit.provider == candidate.hit.provider })
        else { return nil }
        return match
    }

    /// Reciprocal rank fusion: each platform's own relevance order decides, and
    /// a result several platforms agree on moves up.
    private func score(_ group: Group) -> Double {
        var best: [MusicProvider: Int] = [:]
        for candidate in group.candidates {
            best[candidate.hit.provider] = min(best[candidate.hit.provider] ?? .max, candidate.rank)
        }
        return best.values.reduce(0) { $0 + 1 / Double(10 + $1) }
    }
}

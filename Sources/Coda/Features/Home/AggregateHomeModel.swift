import Combine
import Foundation

/// One enabled platform's recommendations on the aggregated home page.
@MainActor
final class AggregateProviderHome: ObservableObject, Identifiable {
    /// The user ID of a platform browsed without an account.
    nonisolated static let guestID = "guest"
    let provider: MusicProvider
    let userID: String
    /// Personal modules (daily songs, radars) need an account.
    var isSignedIn: Bool { userID != Self.guestID }
    nonisolated let id: String
    let discovery = HomeDiscoveryModel()
    let suggestions = HomeSongSuggestionsModel()
    @Published private(set) var daily: [Track] = []
    @Published private(set) var radars: [RadarPlaylist] = []
    @Published private(set) var isLoadingDaily = false
    /// Parts of the featured row that have answered once, successfully or not.
    @Published private(set) var settledParts: Set<FeaturedPart> = []
    enum FeaturedPart { case daily, radars }
    @Published private(set) var dailyError: String?
    private let dailyGate = PanelRefreshGate()
    private let radarGate = PanelRefreshGate()
    @Published private(set) var albums: [AlbumSummary] = []
    @Published private(set) var artists: [ArtistSummary] = []
    private let catalogGate = PanelRefreshGate()
    @Published private(set) var scenes: [QishuiListeningScene] = []
    /// Until the first answer, successful or not. The last known modes show meanwhile.
    @Published private(set) var isLoadingScenes: Bool
    private let scenesGate = PanelRefreshGate()

    init(provider: MusicProvider, userID: String) {
        self.provider = provider
        self.userID = userID
        id = "\(provider.rawValue):\(userID)"
        let saved = provider.homeModules.contains(.scenes) ? QishuiSceneCache.load(userID: userID) : []
        scenes = saved
        isLoadingScenes = saved.isEmpty
    }

    var dailyTitle: String { Self.dailyTitle(of: provider) }

    /// Bodian calls its daily songs 「潮趣日推」.
    nonisolated static func dailyTitle(of provider: MusicProvider) -> String {
        provider.homeDailyTitle
    }

    /// A module's playlists, without the one the daily card already plays.
    func playlists(in slot: HomeDiscoverySlot) -> [PlaylistSummary] {
        guard case .playlists(let items) = discovery.contents[slot] else { return [] }
        let feed = provider.platform as? any PlatformHomeFeed
        return items.filter { feed?.isDailyPlaylist($0.id) != true }
    }

    /// The platform's playlist shelves, personal ones first.
    var featuredPlaylists: [PlaylistSummary] { featuredSlots.flatMap(playlists) }

    private var featuredSlots: [HomeDiscoverySlot] {
        provider.homeDiscoverySlots.filter { !provider.showsSongRows($0) && $0 != .radios }
    }

    /// Not cancelled by the page that asked for it: a page that restarts its load
    /// while the accounts settle would otherwise drop requests already under way,
    /// and the gates would turn the second attempt away.
    func load(force: Bool) async {
        // Every request below reads this platform as the current one.
        await MusicProviderContext.scope(provider) {
            await Task {
                async let songs: Void = loadDaily(force: force)
                async let shelves: Void = discovery.load(loggedIn: isSignedIn, force: force)
                async let similar: Void = loadSuggestions(force: force)
                async let radar: Void = loadRadars(force: force)
                async let catalog: Void = loadCatalog(force: force)
                async let modes: Void = loadScenes(force: force)
                _ = await (songs, shelves, similar, radar, catalog, modes)
            }.value
        }
    }

    var awaitsDaily: Bool {
        isSignedIn && provider.supports(.dailySongs) && daily.isEmpty && !settledParts.contains(.daily)
    }
    var awaitsRadars: Bool {
        isSignedIn && provider.supports(.radarPlaylists) && radars.isEmpty && !settledParts.contains(.radars)
    }
    /// Whether playlists for the featured row may still arrive.
    var awaitsFeaturedPlaylists: Bool {
        featuredSlots.contains { discovery.contents[$0] == nil && discovery.loadingSlots.contains($0) }
    }

    private func loadDaily(force: Bool) async {
        guard isSignedIn, provider.supports(.dailySongs) else { return }
        let key = "\(MusicProviderContext.shared.authenticationKey ?? ""):\(SidebarResources.dailyPeriod())"
        guard let ticket = dailyGate.begin(key: key, lifetime: 1800, force: force) else { return }
        isLoadingDaily = true
        var success = false
        defer {
            if dailyGate.isCurrent(ticket) { isLoadingDaily = false; settledParts.insert(.daily) }
            dailyGate.finish(ticket, success: success)
        }
        do {
            let tracks = try await MusicLibrary.dailyRecommendSongs()
            guard dailyGate.accepts(ticket) else { return }
            daily = tracks
            dailyError = nil
            success = true
        } catch {
            guard dailyGate.accepts(ticket) else { return }
            dailyError = error.localizedDescription
        }
    }

    private func loadCatalog(force: Bool) async {
        guard provider.supports(.newAlbums) || provider.supports(.topArtists),
              let ticket = catalogGate.begin(key: MusicProviderContext.shared.authenticationKey ?? "", lifetime: 1800, force: force) else { return }
        var success = false
        defer { catalogGate.finish(ticket, success: success) }
        let provider = provider
        async let newAlbums = provider.supports(.newAlbums) ? try? await MusicLibrary.newAlbums(limit: 30) : []
        async let topArtists = provider.supports(.topArtists) ? try? await MusicLibrary.topArtists(limit: 60) : []
        let (freshAlbums, freshArtists) = await (newAlbums, topArtists)
        guard catalogGate.accepts(ticket) else { return }
        // A failed half keeps its previous content and is asked again next time.
        if let freshAlbums { albums = freshAlbums }
        if let freshArtists { artists = freshArtists }
        success = freshAlbums != nil && freshArtists != nil
    }

    private func loadScenes(force: Bool) async {
        guard provider.homeModules.contains(.scenes),
              let feed = provider.platform as? any PlatformQishuiFeed,
              let ticket = scenesGate.begin(key: MusicProviderContext.shared.authenticationKey ?? "", lifetime: 900, force: force) else {
            if provider.homeModules.contains(.scenes) { isLoadingScenes = false }
            return
        }
        isLoadingScenes = scenes.isEmpty
        var success = false
        defer {
            if scenesGate.isCurrent(ticket) { isLoadingScenes = false }
            scenesGate.finish(ticket, success: success)
        }
        guard let fresh = try? await feed.listeningScenes(), scenesGate.accepts(ticket) else { return }
        if !fresh.isEmpty && fresh != scenes {
            scenes = fresh
            QishuiSceneCache.save(fresh, userID: userID)
        }
        success = !fresh.isEmpty
    }

    func replaceDaily(_ rejected: Track, with replacement: Track) {
        daily.replaceRecommendation(rejected, with: replacement)
    }

    /// Song modules the featured row does not already cover.
    var songSlots: [HomeDiscoverySlot] {
        var shown = [Set(daily.map(\.id))]
        return provider.homeDiscoverySlots.filter { slot in
            // A block that is not a home module of its own (QQ's trending feed is its 「猜你喜欢」 card).
            guard provider.showsSongRows(slot), provider.homeModules.contains(.discovery(slot)) else { return false }
            guard case .songs(let tracks) = discovery.contents[slot] else { return true }
            let ids = Set(tracks.map(\.id))
            guard !Self.repeats(ids, of: shown) else { return false }
            shown.append(ids)
            return true
        }
    }

    /// Whether at least half of a module was already offered by one before it.
    nonisolated static func repeats(_ ids: Set<Int>, of shown: [Set<Int>]) -> Bool {
        !ids.isEmpty && shown.contains { $0.intersection(ids).count * 2 >= ids.count }
    }

    /// Playlist shelves without the cards in the featured row or an earlier shelf.
    func playlistShelves(excluding featured: Set<Int>) -> [(slot: HomeDiscoverySlot, playlists: [PlaylistSummary])] {
        var seen = featured
        return provider.homeDiscoverySlots.compactMap { slot in
            guard !provider.showsSongRows(slot) else { return nil }
            let fresh = playlists(in: slot).filter { seen.insert($0.id).inserted }
            return fresh.isEmpty ? nil : (slot, fresh)
        }
    }

    private func loadRadars(force: Bool) async {
        guard isSignedIn, provider.supports(.radarPlaylists),
              let ticket = radarGate.begin(key: MusicProviderContext.shared.authenticationKey ?? "", lifetime: 900, force: force) else { return }
        var success = false
        defer {
            if radarGate.isCurrent(ticket) { settledParts.insert(.radars) }
            radarGate.finish(ticket, success: success)
        }
        guard let fresh = try? await MusicLibrary.radarPlaylists(), radarGate.accepts(ticket) else { return }
        radars = fresh
        success = true
    }

    func loadSuggestions(force: Bool) async {
        guard isSignedIn, provider.supports(.personalizedSuggestions) else { return }
        let liked = AggregateMode.shared.likedIDs(of: provider)
        guard !liked.isEmpty else { return }
        let context = HomeSongSuggestionsModel.Context(accountKey: id, uid: Int(userID), likedIDs: liked.sorted())
        let current = PlayerService.shared.currentTrack.flatMap { $0.provider == provider ? $0 : nil }
        await MusicProviderContext.scope(provider) {
            if force { await suggestions.load(context: context, currentTrack: current) }
            else { await suggestions.loadIfNeeded(context: context, currentTrack: current) }
        }
    }
}

/// What a featured card opens.
enum AggregateFeatureAction: Hashable {
    case open(Destination)
    case fm(MusicProvider)
    case qqScene
    case qishuiScene
}

struct AggregateFeature: Identifiable, Equatable {
    let id: String
    let provider: MusicProvider
    let coverURL: URL?
    let headline: String
    let caption: String
    let detail: String
    let action: AggregateFeatureAction
    /// Songs behind the card, when they are already loaded.
    var tracks: [Track] = []

    var playlistID: Int? {
        switch action {
        case .open(.playlist(let id)), .open(.radarPlaylist(let id)): return id
        default: return nil
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.provider == rhs.provider && lhs.coverURL == rhs.coverURL
            && lhs.headline == rhs.headline && lhs.caption == rhs.caption && lhs.detail == rhs.detail
            && lhs.action == rhs.action && lhs.tracks.map(\.id) == rhs.tracks.map(\.id)
    }
}

/// A place in the featured row: its card, or where one is about to arrive.
enum AggregateFeatureSlot: Identifiable, Equatable {
    case card(AggregateFeature)
    case placeholder(id: String)

    var id: String {
        switch self {
        case .card(let feature): return feature.id
        case .placeholder(let id): return "placeholder:" + id
        }
    }

    var feature: AggregateFeature? { if case .card(let feature) = self { return feature } else { return nil } }
}

@MainActor
final class AggregateHomeModel: ObservableObject {
    static let shared = AggregateHomeModel()
    @Published private(set) var homes: [AggregateProviderHome] = []
    private var observations: [String: AnyCancellable] = [:]
    private var cachedFeatureSlots: [AggregateFeatureSlot]?
    private var libraryObservation: AnyCancellable?

    private init() {
        // A card may borrow its cover from the account's playlists, which arrive after the page.
        libraryObservation = AggregateMode.shared.$libraries.dropFirst()
            .map { $0.mapValues { $0.playlists.lazy.compactMap(\.coverURL).first } }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.cachedFeatureSlots = nil
                self?.objectWillChange.send()
            }
    }

    /// Keeps each platform's loaded page; a changed account starts over.
    func sync() {
        let mode = AggregateMode.shared
        let next = mode.browsingProviders.map { provider -> AggregateProviderHome in
            let userID = mode.userID(of: provider) ?? AggregateProviderHome.guestID
            return homes.first { $0.provider == provider && $0.userID == userID }
                ?? AggregateProviderHome(provider: provider, userID: userID)
        }
        guard next.map(\.id) != homes.map(\.id) else { return }
        cachedFeatureSlots = nil
        homes = next
        let ids = Set(next.map(\.id))
        observations = observations.filter { ids.contains($0.key) }
        for home in next where observations[home.id] == nil {
            // Several slots finish together; redraw the page once for each burst.
            observations[home.id] = Publishers.Merge3(home.objectWillChange, home.discovery.objectWillChange,
                                                      home.suggestions.objectWillChange)
                .throttle(for: .milliseconds(120), scheduler: DispatchQueue.main, latest: true)
                .sink { [weak self] _ in
                    self?.cachedFeatureSlots = nil
                    self?.objectWillChange.send()
                }
        }
    }

    func home(of provider: MusicProvider) -> AggregateProviderHome? { homes.first { $0.provider == provider } }

    func load(force: Bool) async {
        sync()
        await withTaskGroup(of: Void.self) { group in
            for home in homes { group.addTask { await home.load(force: force) } }
        }
    }

    /// Cards take turns by platform, so every platform appears near the start of the row.
    /// Cards still loading keep their place, so nothing moves as they arrive.
    var featureSlots: [AggregateFeatureSlot] {
        if let cachedFeatureSlots { return cachedFeatureSlots }
        let groups = homes.map(featureSlots)
        let slots = (0..<(groups.map(\.count).max() ?? 0)).flatMap { index in
            groups.compactMap { $0.indices.contains(index) ? $0[index] : nil }
        }
        cachedFeatureSlots = slots
        return slots
    }

    private func featureSlots(of home: AggregateProviderHome) -> [AggregateFeatureSlot] {
        let provider = home.provider
        var mixes: [AggregateFeature] = []
        // Neither card has artwork of its own: the daily songs lend theirs, and the
        // continuous mix takes another album's, so the two never look alike.
        var seenCovers = Set<String>()
        let dailyCovers = home.daily.compactMap(\.album.picUrl).filter { !$0.isEmpty && seenCovers.insert($0).inserted }
        let dailyCover = dailyCovers.first?.resizedImageURL(512)
        // Playlists past the fourth have no card of their own in this row.
        let continuousCover = (dailyCovers.dropFirst().first ?? home.featuredPlaylists.dropFirst(4).first?.coverURL
            ?? dailyCovers.first ?? home.featuredPlaylists.first?.coverURL
            // Qishui recommends neither songs nor playlists here; use the account's own.
            ?? AggregateMode.shared.playlists(of: provider).lazy.compactMap(\.coverURL).first)?.resizedImageURL(512)
        if !home.daily.isEmpty {
            mixes.append(.init(id: "daily:\(home.id)", provider: provider, coverURL: dailyCover,
                               headline: home.dailyTitle, caption: String(localized: "专属推荐"),
                               detail: Self.artists(in: home.daily),
                               action: .open(.aggregate(.daily(provider))), tracks: home.daily))
        }
        // Continuous recommendations follow the account's taste.
        switch home.isSignedIn ? provider.homeContinuousMix : nil {
        case .scenes:
            mixes.append(.init(id: "scene:\(home.id)", provider: provider, coverURL: continuousCover,
                               headline: String(localized: "汽水推荐"), caption: String(localized: "连续推荐"),
                               detail: String(localized: "根据你的口味，一首接一首"), action: .qishuiScene))
        case .guessYouLike:
            mixes.append(.init(id: "fm:\(home.id)", provider: provider, coverURL: continuousCover,
                               headline: String(localized: "猜你喜欢"), caption: String(localized: "连续推荐"),
                               detail: String(localized: "根据你的口味，一首接一首"), action: .qqScene))
        case .personalFM:
            mixes.append(.init(id: "fm:\(home.id)", provider: provider, coverURL: continuousCover,
                               headline: String(localized: "私人漫游"), caption: String(localized: "连续推荐"),
                               detail: String(localized: "根据你的口味，一首接一首"), action: .fm(provider)))
        case nil: break
        }
        var covers = home.radars.prefix(3).map { radar in
            AggregateFeature(id: "radar:\(radar.id)", provider: provider,
                             coverURL: radar.coverURL?.resizedImageURL(512), headline: radar.title,
                             caption: String(localized: "专属雷达"),
                             detail: radar.subtitle ?? String(localized: "为你推荐的专属雷达"),
                             action: .open(.radarPlaylist(radar.id)))
        }
        let known = Set(home.radars.map(\.id))
        covers += home.featuredPlaylists.filter { !known.contains($0.id) }.prefix(max(0, 4 - covers.count)).map { playlist in
            AggregateFeature(id: "playlist:\(playlist.id)", provider: provider,
                             coverURL: playlist.coverURL?.resizedImageURL(512), headline: playlist.name,
                             caption: String(localized: "推荐歌单"),
                             detail: playlist.copywriter ?? playlist.creator?.nickname ?? provider.name,
                             action: .open(.playlist(playlist.id)))
        }
        var mixSlots = mixes.map(AggregateFeatureSlot.card)
        if home.awaitsDaily { mixSlots.insert(.placeholder(id: "daily:\(home.id)"), at: 0) }
        // Radars come before playlists: until they answer, no cover has a settled place.
        var coverSlots = home.awaitsRadars ? [] : covers.map(AggregateFeatureSlot.card)
        if home.awaitsRadars || home.awaitsFeaturedPlaylists {
            for index in coverSlots.count..<max(coverSlots.count, 4) {
                coverSlots.append(.placeholder(id: "cover\(index):\(home.id)"))
            }
        }
        // Recommended songs, playlist, recommended songs, playlist…
        var result: [AggregateFeatureSlot] = []
        for index in 0..<max(mixSlots.count, coverSlots.count) {
            if mixSlots.indices.contains(index) { result.append(mixSlots[index]) }
            if coverSlots.indices.contains(index) { result.append(coverSlots[index]) }
        }
        return result
    }

    static func artists(in tracks: [Track], limit: Int = 6) -> String {
        var seen = Set<String>()
        let names = tracks.flatMap { $0.artists.map(\.name) }
            .flatMap { $0.components(separatedBy: " / ") }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        guard names.count > limit else { return names.joined(separator: "、") }
        return String(localized: "\(names.prefix(limit).joined(separator: "、"))以及其他")
    }
}

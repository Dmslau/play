import CryptoKit
import Foundation

/// Converts vendor models at the API boundary. Stable negative IDs keep all
/// existing queues, caches and offline files separate from NetEase's IDs.
@MainActor
final class PlatformCatalogStore {
    static let shared = PlatformCatalogStore()
    struct Catalog: Codable, Sendable {
        var songs: [Int: ProviderSong] = [:]
        var playlists: [Int: ProviderPlaylist] = [:]
        var artists: [Int: ProviderArtist] = [:]
        var albums: [Int: ProviderAlbum] = [:]
        var charts: Set<Int> = []
        var pendingCreated: [Int: ProviderPlaylist]? = nil
        var pendingDeleted: [String: Set<Int>]? = nil
        /// First-song cover of each platform's 「我喜欢」, keyed by playlist ID.
        var likedCovers: [Int: String]? = nil
    }
    private let url = CodaPaths.applicationSupport.appendingPathComponent("platform-catalog.json")
    private var loadedCatalog: Catalog?
    private var catalogLoad: Task<Catalog, Never>?
    private let catalogWriter = DispatchQueue(label: "wow.caicai.coda.platform-catalog", qos: .utility)
    private var saveTask: Task<Void, Never>?
    private var saveAfter: ContinuousClock.Instant = .now
    private var isWriting = false
    private var needsWriteAgain = false
    private init() {}

    private nonisolated static func readCatalog(at url: URL) -> Catalog {
        guard let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode(Catalog.self, from: data) else { return Catalog() }
        return saved
    }

    func prepareCatalog() async {
        guard loadedCatalog == nil else { return }
        // Plugin results wait for this before registering, so it gates the
        // first page's content: load at the priority of the UI waiting on it.
        let load = catalogLoad ?? Task.detached(priority: .userInitiated) { [url] in Self.readCatalog(at: url) }
        catalogLoad = load
        let saved = await load.value
        // Synchronous playback restoration may already have loaded and updated it.
        if loadedCatalog == nil { loadedCatalog = saved }
        catalogLoad = nil
    }

    /// The platform adapters read and update it directly.
    var catalog: Catalog {
        get {
            if loadedCatalog == nil { loadedCatalog = Self.readCatalog(at: url) }
            return loadedCatalog!
        }
        _modify {
            if loadedCatalog == nil { loadedCatalog = Self.readCatalog(at: url) }
            yield &loadedCatalog!
        }
    }
    nonisolated static func identifier(provider: MusicProvider, kind: String, value: String) -> Int {
        // NetEase items kept their own positive numeric IDs before plugins, and
        // saved data (likes, history, downloads, pins) still refers to them.
        if provider == .netease, let number = Int(value), number > 0 { return number }
        let digest = SHA256.hash(data: Data("\(provider.rawValue):\(kind):\(value)".utf8))
        let number = digest.prefix(7).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return -Int(number + 1)
    }
    var provider: MusicProvider { MusicProviderContext.shared.current }
    private func source(_ source: ProviderSongSource) -> MusicProvider { MusicProvider(rawValue: source.rawValue) ?? .netease }
    /// The platform that issued an ID. NetEase IDs are positive; the others are hashed
    /// to negative IDs and recorded in the catalog.
    func provider(ofID id: Int) -> MusicProvider? {
        if id > 0 { return .netease }
        guard id < 0 else { return nil }
        let origin = catalog.songs[id]?.source ?? catalog.playlists[id]?.source
            ?? catalog.albums[id]?.source ?? catalog.artists[id]?.source
        return origin.map(source)
    }
    /// Stores `value` under `id`; true when that changed the catalog. The
    /// catalog is written whole (tens of MB on a phone), so registering
    /// what it already holds must not rewrite it.
    @discardableResult
    private func put<Value: Equatable>(_ value: Value, _ keyPath: WritableKeyPath<Catalog, [Int: Value]>,
                                       _ id: Int) -> Bool {
        guard catalog[keyPath: keyPath][id] != value else { return false }
        catalog[keyPath: keyPath][id] = value
        return true
    }

    func persist() {
        // Coalesce bursts of catalog registrations (e.g. library/home refreshes) so
        // capturing a snapshot of a multi-MB catalog doesn't trigger main-thread CoW
        // clones while a previous write is still encoding JSON in the background.
        saveAfter = .now + .seconds(4)
        if isWriting {
            needsWriteAgain = true
            return
        }
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            guard let self else { return }
            repeat {
                do { try await Task.sleep(until: self.saveAfter, clock: .continuous) }
                catch { self.saveTask = nil; return }
            } while ContinuousClock.now < self.saveAfter
            self.saveTask = nil
            self.flushWrite()
        }
    }

    private func flushWrite() {
        guard !isWriting else {
            needsWriteAgain = true
            return
        }
        isWriting = true
        needsWriteAgain = false
        let url = self.url
        let snapshot = self.catalog
        catalogWriter.async { [weak self] in
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
            } catch { /* Metadata can be rehydrated from a Track or the next service response. */ }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isWriting = false
                if self.needsWriteAgain {
                    self.needsWriteAgain = false
                    self.persist()
                }
            }
        }
    }
    static func decode<T: Decodable>(_ type: T.Type = T.self, _ object: [String: Any]) throws -> T {
        try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: object))
    }

    func register(_ song: ProviderSong) throws -> Track {
        let provider = source(song.source)
        let value = song.platformHandle
        let cloud = song.kugou?.cloud
        let isCloud = cloud != nil || song.reference.pluginData?[PluginModels.kindKey]?.string == "cloud"
        let id = Self.identifier(provider: provider, kind: isCloud ? "cloud" : "song", value: cloud.map { "\($0.ownerID):\($0.fileID):\(value)" } ?? value)
        let mapping = provider.platform as? any PlatformSongCatalog
        mapping?.registerReferences(of: song)
        let changed = put(Self.preferredPlaybackMetadata(cached: catalog.songs[id], incoming: song), \.songs, id)
        let names = (artists: [ArtistRef(id: 0, name: song.artists)],
                     album: AlbumRef(id: 0, name: song.album, picUrl: song.coverURL?.absoluteString ?? ""))
        let credits = mapping?.credits(of: song, names: names) ?? Self.defaultCredits(of: song, names: names)
        if changed { persist() }
        return Track(id: id, song: song, artists: credits.artists, album: credits.album)
    }

    private static func defaultCredits(of song: ProviderSong, names: (artists: [ArtistRef], album: AlbumRef)) -> (artists: [ArtistRef], album: AlbumRef) {
        let provider = song.source
        switch song.reference {
        case .kugou:
            return Track.legacyKugouCredits(of: song)
        case .qq(let ref):
            let artists = (ref.artists ?? []).isEmpty ? names.artists : (ref.artists ?? []).map {
                ArtistRef(id: $0.id.isEmpty ? 0 : Self.identifier(provider: provider, kind: "artist", value: $0.id), name: $0.name)
            }
            let album = ref.albumMID.flatMap { $0.isEmpty ? nil : $0 }.map {
                AlbumRef(id: Self.identifier(provider: provider, kind: "album", value: $0), name: song.album, picUrl: names.album.picUrl)
            } ?? names.album
            return (artists, album)
        case .qishui(let ref):
            let artists = (ref?.artists ?? []).isEmpty ? names.artists : (ref?.artists ?? []).map {
                ArtistRef(id: $0.id.isEmpty ? 0 : Self.identifier(provider: provider, kind: "artist", value: $0.id), name: $0.name)
            }
            let album = ref?.albumID.flatMap { $0.isEmpty ? nil : $0 }.map {
                AlbumRef(id: Self.identifier(provider: provider, kind: "album", value: $0), name: song.album, picUrl: names.album.picUrl)
            } ?? names.album
            return (artists, album)
        case .bodian(let ref):
            let artists = (ref?.artists ?? []).isEmpty ? names.artists : (ref?.artists ?? []).map {
                ArtistRef(id: $0.id.isEmpty ? 0 : Self.identifier(provider: provider, kind: "artist", value: $0.id), name: $0.name)
            }
            let album = ref?.albumID.flatMap { $0.isEmpty ? nil : $0 }.map {
                AlbumRef(id: Self.identifier(provider: provider, kind: "album", value: $0), name: song.album, picUrl: names.album.picUrl)
            } ?? names.album
            return (artists, album)
        case .netease, .plugin:
            var (artists, album) = names
            let data = PluginModels.data(of: song)
            let credited = (data[PluginModels.artistsKey]?.array ?? []).compactMap { artist -> ArtistRef? in
                guard let name = artist["name"]?.string else { return nil }
                let id = artist["id"]?.string.map { Self.identifier(provider: provider, kind: "artist", value: $0) } ?? 0
                return ArtistRef(id: id, name: name)
            }
            if !credited.isEmpty { artists = credited }
            if let id = data[PluginModels.albumKey]?["id"]?.string {
                album = AlbumRef(id: Self.identifier(provider: provider, kind: "album", value: id), name: song.album, picUrl: album.picUrl)
            }
            return (artists, album)
        }
    }

    /// Puts a saved track's song back in the catalog.
    func restore(_ track: Track) {
        guard let song = track.platformSong else { return }
        (source(song.source).platform as? any PlatformSongCatalog)?.registerReferences(of: song)
        catalog.songs[track.id] = Self.preferredPlaybackMetadata(cached: catalog.songs[track.id], incoming: song)
    }

    static func preferredPlaybackMetadata(cached: ProviderSong?, incoming: ProviderSong) -> ProviderSong {
        guard let cached, incoming.source == .kugou, cached.source == incoming.source,
              cached.kugou?.cloud == incoming.kugou?.cloud,
              cached.kugou?.hash?.lowercased() == incoming.kugou?.hash?.lowercased(),
              cached.kugou?.hash?.isEmpty == false,
              cached.name == incoming.name, cached.artists == incoming.artists,
              cached.kugou?.albumID == incoming.kugou?.albumID else { return incoming }
        let cachedCount = kugouMetadataQualityCount(cached)
        let incomingCount = kugouMetadataQualityCount(incoming)
        return cachedCount > incomingCount ? cached : incoming
    }

    private static func kugouMetadataQualityCount(_ song: ProviderSong) -> Int {
        let hashes = song.kugou?.qualityHashes ?? [:]
        var seen = Set<String>()
        for quality in [ProviderAudioQuality.standard, .exhigh, .lossless, .hires] {
            let hash = (hashes[quality.rawValue] ?? (quality == .standard ? song.kugou?.hash : nil) ?? "").uppercased()
            if !hash.isEmpty { seen.insert(hash) }
        }
        return seen.count
    }

    func song(_ id: Int) throws -> ProviderSong {
        if let song = catalog.songs[id], source(song.source) == provider { return song }
        // A NetEase song saved before plugins is known by its ID alone.
        guard id > 0, provider == .netease else { throw MusicProviderError.missingTrack }
        return ProviderSong(id: id, name: "", artists: "", album: "", coverURL: nil, duration: 0, reference: .netease)
    }
    /// The song a track stands for. NetEase tracks saved before plugins carry
    /// none: the catalog's, else one known by its ID alone.
    func song(of track: Track) -> ProviderSong? {
        if let song = track.platformSong { return song }
        guard track.provider == .netease, track.id > 0 else { return nil }
        if let song = catalog.songs[track.id], song.source == .netease { return song }
        return ProviderSong(id: track.id, name: track.name, artists: track.artistNames, album: track.album.name ?? "",
                            coverURL: track.album.picUrl.flatMap { URL(string: $0) }, duration: track.duration, reference: .netease, fee: track.fee)
    }
    func tracks(_ songs: [ProviderSong]) throws -> [Track] { try songs.map(register) }
    func playlist(_ item: ProviderPlaylist, owned: Bool = false, liked: Bool = false, chart: Bool = false) throws -> PlaylistSummary {
        let pluginKind = item.reference.pluginData?[PluginModels.kindKey]?.string
        let kind = item.qishui?.radio != nil || item.qq?.isRadio == true || pluginKind == "radio" ? "radio"
            : (chart || pluginKind == "chart" ? "chart" : "playlist")
        let value = item.bodian?.playlistID ?? item.qishui?.playlistID
            ?? item.reference.pluginData?[PluginData.handleKey]?.string ?? String(item.id)
        let id = Self.identifier(provider: source(item.source), kind: kind, value: value)
        var metadata = item
        // The catalog is shared across accounts. Subscription state belongs to
        // the active library and must never be restored from this metadata.
        if item.source == .qishui || item.source == .bodian { metadata.isSubscribed = nil }
        var changed = put(metadata, \.playlists, id)
        if chart { changed = catalog.charts.insert(id).inserted || changed }
        if changed { persist() }
        let pluginData = item.reference.pluginData
        let playCount = pluginData?[PluginModels.playCountKey]?.int.flatMap { $0 > 0 ? $0 : nil } ?? 0
        let copywriter = pluginData?[PluginModels.copywriterKey]?.string.flatMap { $0.isEmpty ? nil : $0 }
        let creatorName = pluginData?[PluginModels.creatorNameKey]?.string ?? item.creatorName
        let creatorAvatar = pluginData?[PluginModels.creatorAvatarKey]?.string
        let creator: PlaylistCreator?
        if item.isOwned ?? owned, let profile = Self.account(on: source(item.source)) {
            creator = PlaylistCreator(userId: profile.userId, nickname: profile.nickname,
                                      avatarUrl: profile.avatarUrl.flatMap { $0.isEmpty ? nil : $0 } ?? creatorAvatar)
        } else if !creatorName.isEmpty {
            creator = PlaylistCreator(userId: item.ownerID.flatMap(Int.init) ?? 0, nickname: creatorName, avatarUrl: creatorAvatar)
        } else {
            creator = nil
        }
        return PlaylistSummary(
            id: id,
            name: item.name,
            coverURL: likedCover(for: id) ?? item.coverURL?.absoluteString,
            playCount: playCount,
            trackCount: item.trackCount,
            copywriter: copywriter,
            creator: creator,
            specialType: liked ? 5 : 0,
            subscribed: item.isSubscribed ?? false
        )
    }

    /// The account in use on `provider`. `AccountStore` holds only the base
    /// platform's, and other platforms' lists are read beside it.
    static func account(on provider: MusicProvider) -> UserProfile? {
        if provider == AccountStore.shared.provider, let profile = AccountStore.shared.profile { return profile }
        return provider.platform.cachedAccount()
    }

    // Catalog reads: each platform's adapter fetches; the catalog maps and registers.

    func recommendedPlaylists(limit: Int = 30) async throws -> [PlaylistSummary] {
        let ticket = MusicProviderContext.shared.ticket
        let items = try await MusicLibrary.capability((any PlatformRecommendedPlaylists).self).recommendedPlaylists(limit: limit)
        try MusicProviderContext.shared.check(ticket)
        return try items.map { try playlist($0) }
    }

    func topLists() async throws -> [ToplistItem] {
        guard provider.supports(.toplists) else { throw MusicProviderError.unsupported }
        let ticket = MusicProviderContext.shared.ticket
        let items = try await MusicLibrary.capability((any PlatformToplists).self).toplists()
        await prepareCatalog()
        try MusicProviderContext.shared.check(ticket)
        return try items.map { item in
            let mapped = try playlist(item, chart: true)
            return ToplistItem(id: mapped.id, name: mapped.name, coverImgUrl: mapped.coverURL ?? "")
        }
    }

    func toplistPreviewTracks(id: Int) async throws -> ToplistPreview {
        if let preview = try await (MusicLibrary.current as? any PlatformToplists)?.toplistPreview(id: id) { return preview }
        return (Array(try await playlistDetail(id: id).playlist.tracks.prefix(10)), [:], [:])
    }

    func playlistDetail(id: Int) async throws -> PlaylistDetailPage {
        let ticket = MusicProviderContext.shared.ticket
        await prepareCatalog()
        try MusicProviderContext.shared.check(ticket)
        let item = try catalogPlaylist(id)
        let content = try await MusicLibrary.capability((any PlatformPlaylistReading).self).loadPlaylist(item, id: id)
        try MusicProviderContext.shared.check(ticket)
        let mapped = try tracks(content.songs)
        if isFavoritesPlaylist(content.playlist), !content.isChart { rememberLikedCover(id: id, firstTrack: mapped.first) }
        var detail = PlaylistDetail(summary: try playlist(content.playlist, owned: content.isOwned, liked: content.isLiked, chart: content.isChart))
        detail.qishuiFeed = content.qishuiFeed
        if let description = content.description, !description.isEmpty { detail.description = description }
        detail.tracks = mapped
        detail.trackIds = mapped.map { TrackIDRef(id: $0.id) }
        detail.trackCount = mapped.count
        return .init(playlist: detail, privileges: nil)
    }

    func recommendations(fm: Bool = false) async throws -> [Track] {
        guard provider.supports(fm ? .personalFM : .recommendedSongs) else { throw MusicProviderError.unsupported }
        if fm { return try await MusicLibrary.capability((any PlatformPersonalFM).self).personalFM() }
        return try await MusicLibrary.capability((any PlatformRecommendedSongs).self).recommendedSongs()
    }

    func artistAlbums(id: Int, limit: Int, offset: Int) async throws -> ArtistAlbumsPage {
        guard provider.supports(.artistAlbums) else { throw MusicProviderError.unsupported }
        let artist = try catalogArtist(id, on: provider)
        let ticket = MusicProviderContext.shared.ticket
        let page = try await MusicLibrary.capability((any PlatformArtistAlbums).self).artistAlbums(artist, limit: limit, offset: offset)
        try MusicProviderContext.shared.check(ticket)
        var changed = false
        let albums = page.albums.map { item in
            let key = Self.identifier(provider: provider, kind: "album", value: item.id)
            if put(item, \.albums, key) { changed = true }
            return AlbumSummary(
                id: key,
                name: item.name,
                picUrl: item.coverURL?.absoluteString ?? "",
                artistName: item.artistName,
                publishTime: item.releaseDateMS ?? 0,
                size: item.trackCount ?? 0,
                subType: item.releaseType ?? ""
            )
        }
        if changed { persist() }
        return .init(hotAlbums: albums, more: page.hasMore)
    }

    func lyric(id: Int) async throws -> LyricResponse {
        let ticket = MusicProviderContext.shared.ticket
        let item = try song(id)
        let response = try await MusicLibrary.capability((any PlatformLyrics).self).lyric(for: item)
        try MusicProviderContext.shared.check(ticket)
        return response
    }

    func comments(id: Int, sort: SongCommentSort, offset: Int, before: Double = 0, limit: Int) async throws -> SongCommentsPage {
        let ticket = MusicProviderContext.shared.ticket
        let item = try song(id)
        let page = try await MusicLibrary.capability((any PlatformComments).self).comments(for: item, sort: sort, offset: offset, before: before, limit: limit)
        try MusicProviderContext.shared.check(ticket)
        return page
    }

    /// The catalog entry behind a Coda album ID on `provider`.
    /// The playlist for `id`; a NetEase one saved before plugins is known by its ID alone.
    func catalogPlaylist(_ id: Int) throws -> ProviderPlaylist {
        if let item = catalog.playlists[id], source(item.source) == provider { return item }
        guard id > 0, provider == .netease else { throw MusicProviderError.missingTrack }
        return ProviderPlaylist(id: id, name: "", coverURL: nil)
    }

    func catalogAlbum(_ id: Int, on provider: MusicProvider) throws -> ProviderAlbum {
        if let item = catalog.albums[id], source(item.source) == provider { return item }
        guard id > 0, provider == .netease else { throw MusicProviderError.missingTrack }
        return ProviderAlbum(id: String(id), name: "", artistName: "", coverURL: nil, source: .netease)
    }

    func catalogArtist(_ id: Int, on provider: MusicProvider) throws -> ProviderArtist {
        if let item = catalog.artists[id], source(item.source) == provider { return item }
        guard id > 0, provider == .netease else { throw MusicProviderError.missingTrack }
        return ProviderArtist(id: String(id), name: "", coverURL: nil, source: .netease)
    }

    static func commentObject(_ comment: ProviderSongComment) -> [String: Any] {
        ["commentId": comment.id, "content": comment.content, "time": comment.time.timeIntervalSince1970 * 1000,
         "likedCount": comment.likedCount, "user": ["userId": 0, "nickname": comment.nickname, "avatarUrl": comment.avatarURL?.absoluteString ?? ""]]
    }

    /// One page of comments; platforms without hot comments repeat the page as hot.
    static func commentsPage(_ comments: [ProviderSongComment], total: Int, offset: Int) throws -> SongCommentsPage {
        let mapped = comments.map(commentObject)
        return try decode(SongCommentsPage.self, ["comments": mapped, "hotComments": mapped, "total": total,
                                                  "more": !mapped.isEmpty && offset + mapped.count < total])
    }

    // Library and search reads: each platform's adapter serves them.

    func userPlaylists() async throws -> [PlaylistSummary] {
        try await MusicLibrary.capability((any PlatformLibrary).self).userPlaylists()
    }

    /// Albums found by keyword; unlike catalog albums they carry the release type.
    func registerSearchAlbums(_ items: [ProviderAlbum], provider: MusicProvider) throws -> [AlbumSummary] {
        var changed = false
        let result = items.map { item in
            let id = Self.identifier(provider: provider, kind: "album", value: item.id)
            if put(item, \.albums, id) { changed = true }
            return AlbumSummary(
                id: id,
                name: item.name,
                picUrl: item.coverURL?.absoluteString ?? "",
                artistName: item.artistName,
                size: item.trackCount ?? 0,
                subType: item.releaseType ?? ""
            )
        }
        if changed { persist() }
        return result
    }

    func registerSearchArtists(_ items: [ProviderArtist], provider: MusicProvider) throws -> [ArtistSummary] {
        try registerProviderArtists(items, provider: provider)
    }

    /// The account's followed artists, marked followed.
    func registerFollowedArtists(_ items: [ProviderArtist], provider: MusicProvider) throws -> [ArtistSummary] {
        var changed = false
        let result = items.map { item in
            let id = Self.identifier(provider: provider, kind: "artist", value: item.id)
            if put(item, \.artists, id) { changed = true }
            return ArtistSummary(id: id, name: item.name, picUrl: item.coverURL?.absoluteString ?? "", followed: true)
        }
        if changed { persist() }
        return result
    }

    func reconcileCreatedPlaylists(remote: [ProviderPlaylist], ownerID: String) -> [ProviderPlaylist] {
        let pending = catalog.pendingCreated ?? [:]
        let merged = Self.mergePendingPlaylists(remote: remote,
            pending: pending.filter { source($0.value.source) == provider }, ownerID: ownerID)
        catalog.pendingCreated = pending.filter { source($0.value.source) != provider }.merging(merged.remaining) { _, new in new }
        return merged.visible
    }

    /// NetEase draws 「我喜欢」 as its first song's cover with a heart; the
    /// other platforms get the same artwork, composed by `ImageCache`.
    private func likedCover(for id: Int) -> String? {
        guard let cover = catalog.likedCovers?[id], let url = URL(string: cover) else { return nil }
        return url.markedAsLikedPlaylistCover.absoluteString
    }

    func rememberLikedCover(id: Int, firstTrack: Track?) {
        let cover = PlaylistCoverSource.firstValid([firstTrack?.album.picUrl])
        guard catalog.likedCovers?[id] != cover else { return }
        var covers = catalog.likedCovers ?? [:]
        covers[id] = cover
        catalog.likedCovers = covers.isEmpty ? nil : covers
        persist()
    }

    /// Library lists are fetched before the liked songs; refresh their cover afterwards.
    func applyingLikedCover(_ playlist: PlaylistSummary) -> PlaylistSummary {
        guard playlist.id < 0, let cover = likedCover(for: playlist.id), cover != playlist.coverURL else { return playlist }
        var updated = playlist
        updated.coverURL = cover
        return updated
    }

    func isFavoritesPlaylist(_ item: ProviderPlaylist) -> Bool {
        if let data = item.reference.pluginData { return data[PluginModels.likedKey]?.bool == true }
        if item.source == .qishui { return item.qishui?.type == 1 }
        if item.source == .qq { return item.id == -201 }
        return ["我喜欢", "我的喜欢", "我喜欢的音乐", "喜欢的音乐"].contains(item.name)
    }

    func restoredPlaySource(_ source: PlaySource) -> PlaySource {
        source
    }

    func isQishuiChart(_ id: Int) -> Bool {
        catalog.charts.contains(id) && catalog.playlists[id]?.source == .qishui
    }

    func registerProviderAlbums(_ items: [ProviderAlbum], provider: MusicProvider) throws -> [AlbumSummary] {
        var changed = false
        let result = items.map { item in
            let id = Self.identifier(provider: provider, kind: "album", value: item.id)
            if put(item, \.albums, id) { changed = true }
            return AlbumSummary(
                id: id,
                name: item.name,
                picUrl: item.coverURL?.absoluteString ?? "",
                artistName: item.artistName,
                publishTime: item.releaseDateMS ?? 0,
                size: item.trackCount ?? 0
            )
        }
        if changed { persist() }
        return result
    }

    func registerProviderArtists(_ items: [ProviderArtist], provider: MusicProvider) throws -> [ArtistSummary] {
        var changed = false
        let result = items.map { item in
            let id = Self.identifier(provider: provider, kind: "artist", value: item.id)
            if put(item, \.artists, id) { changed = true }
            return ArtistSummary(id: id, name: item.name, picUrl: item.coverURL?.absoluteString ?? "")
        }
        if changed { persist() }
        return result
    }

    func like(id: Int, liked: Bool) async throws {
        guard provider.supportsFavoriteChanges else { throw MusicProviderError.unsupported }
        let item = try song(id)
        let ticket = MusicProviderContext.shared.ticket
        try await MusicLibrary.capability((any PlatformFavorites).self).setLiked(item, liked: liked)
        try MusicProviderContext.shared.check(ticket)
    }

    // Playback: each platform resolves its own streams.

    func songAudioQualityOptions(id: Int) async throws -> [AudioQualityOption] {
        let item = try song(id)
        guard let qualities = source(item.source).platform as? any PlatformAudioQualities else { return [] }
        let ticket = MusicProviderContext.shared.ticket
        let options = try await qualities.qualityOptions(for: item, id: id)
        try MusicProviderContext.shared.check(ticket)
        return options
    }

    func songAudioQualities(id: Int) async throws -> [AudioQuality] {
        let item = try song(id)
        guard let qualities = source(item.source).platform as? any PlatformAudioQualities else { return [] }
        return try await qualities.knownQualities(for: item, id: id)
    }

    func songURLs(ids: [Int], level: String) async throws -> [SongURLData] {
        let ticket = MusicProviderContext.shared.ticket
        let playback = try MusicLibrary.capability((any PlatformPlayback).self)
        let quality = ProviderAudioQuality(rawValue: level) ?? .hires
        var result: [SongURLData] = []
        for id in ids {
            let item = try song(id)
            let stream = try await playback.stream(for: item, quality: quality, level: level, single: ids.count == 1)
            try MusicProviderContext.shared.check(ticket)
            var object: [String: Any] = ["id": id, "time": stream.durationMS ?? Int(item.duration * 1000),
                                         "code": stream.url == nil ? 404 : 200]
            object["url"] = stream.url
            object["level"] = stream.level
            object["br"] = stream.bitrate
            object["size"] = stream.size
            object["type"] = stream.format
            result.append(try Self.decode(SongURLData.self, object))
        }
        return result
    }

}

extension PlatformCatalogStore {
    func renamePlaylist(id: Int, name: String) async throws -> String {
        guard provider.descriptor.renamesPlaylists else { throw MusicProviderError.unsupported }
        return try await MusicLibrary.capability((any PlatformPlaylistEditing).self).renamePlaylist(id: id, name: name)
    }
}

extension PlatformCatalogStore {
    static func reconcileDeletedPlaylists(remote: [ProviderPlaylist], pending: Set<Int>)
        -> (visible: [ProviderPlaylist], remaining: Set<Int>) {
        (remote.filter { !pending.contains($0.id) }, pending.intersection(Set(remote.map(\.id))))
    }

    static func mergePendingPlaylists(remote: [ProviderPlaylist], pending: [Int: ProviderPlaylist], ownerID: String)
        -> (visible: [ProviderPlaylist], remaining: [Int: ProviderPlaylist]) {
        let ids = Set(remote.map(\.id))
        var remaining = pending
        for (id, item) in pending where item.ownerID == ownerID && ids.contains(item.id) { remaining[id] = nil }
        return (remote + remaining.values.filter { $0.ownerID == ownerID }.sorted { $0.id < $1.id }, remaining)
    }
}


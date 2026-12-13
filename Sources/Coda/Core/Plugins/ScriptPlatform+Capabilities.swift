import Foundation

// Every Coda capability protocol a plugin platform can serve. Each method
// calls the matching plugin member; one the plugin did not register throws
// `unsupported` (and its feature is absent from the descriptor, so the
// interface does not ask). See PluginSDK/coda.d.ts for the shapes.

// MARK: - Songs and catalog references

extension ScriptPlatform: PlatformSongCatalog {
    func registerReferences(of song: ProviderSong) {
        let data = PluginModels.data(of: song)
        for artist in data[PluginModels.artistsKey]?.array ?? [] {
            guard let id = artist["id"]?.string, !id.isEmpty else { continue }
            let key = PlatformCatalogStore.identifier(provider: provider, kind: "artist", value: id)
            if store.catalog.artists[key] == nil {
                store.catalog.artists[key] = ProviderArtist(id: id, name: artist["name"]?.string ?? "", coverURL: nil, source: provider)
            }
        }
        if let album = data[PluginModels.albumKey], let id = album["id"]?.string, !id.isEmpty {
            let key = PlatformCatalogStore.identifier(provider: provider, kind: "album", value: id)
            if store.catalog.albums[key] == nil {
                store.catalog.albums[key] = ProviderAlbum(id: id, name: album["name"]?.string ?? song.album, artistName: song.artists,
                                                          coverURL: song.coverURL, source: provider, trackCount: nil)
            }
        }
    }

    func credits(of song: ProviderSong, names: (artists: [ArtistRef], album: AlbumRef)) -> (artists: [ArtistRef], album: AlbumRef) {
        var (artists, album) = names
        let data = PluginModels.data(of: song)
        let credited = (data[PluginModels.artistsKey]?.array ?? []).compactMap { artist -> ArtistRef? in
            guard let name = artist["name"]?.string else { return nil }
            let id = artist["id"]?.string.map { PlatformCatalogStore.identifier(provider: provider, kind: "artist", value: $0) } ?? 0
            return ArtistRef(id: id, name: name)
        }
        if !credited.isEmpty { artists = credited }
        if let id = data[PluginModels.albumKey]?["id"]?.string {
            album = AlbumRef(id: PlatformCatalogStore.identifier(provider: provider, kind: "album", value: id), name: song.album, picUrl: album.picUrl)
        }
        return (artists, album)
    }

    func tracks(_ value: JSONValue?) throws -> [Track] { try store.tracks(PluginModels.songs(value, provider: provider)) }

    func summaries(_ value: JSONValue?) throws -> [PlaylistSummary] {
        try PluginModels.playlists(value, provider: provider).map {
            try store.playlist($0, owned: $0.isOwned ?? false, liked: store.isFavoritesPlaylist($0))
        }
    }

    func catalogPlaylist(_ id: Int) throws -> ProviderPlaylist {
        try store.catalogPlaylist(id)
    }

    /// The catalog's songs; those known by their ID alone are read from the
    /// plugin (`songs@1.getSongs`). One it cannot read stays as it is.
    func songDetails(ids: [Int]) async throws -> SongDetailPage {
        var songs = try ids.map { try store.song($0) }
        let unnamed = songs.indices.filter { songs[$0].name.isEmpty }
        if has("songs@1", "getSongs") {
            for start in stride(from: 0, to: unnamed.count, by: 500) {
                let chunk = unnamed[start..<min(start + 500, unnamed.count)]
                do {
                    let value = try await checked("songs@1", "getSongs", .array(chunk.map { PluginModels.json(songs[$0]) }))
                    let found = Dictionary(PluginModels.songs(value, provider: provider).map { ($0.platformHandle, $0) }) { first, _ in first }
                    for index in chunk { if let song = found[songs[index].platformHandle] { songs[index] = song } }
                } catch where error is PluginError || error is MusicProviderError {
                    PluginRuntime.log.notice("plugin=\(self.manifest.id, privacy: .public) getSongs: \(error.localizedDescription, privacy: .public)")
                    break
                }
            }
        }
        return .init(songs: try store.tracks(songs), privileges: nil)
    }
}

// MARK: - Search and library

extension ScriptPlatform: PlatformSearching, PlatformLikedSongs, PlatformRecentPlays, PlatformSearchKeywords {
    func search(_ keyword: String, kind: SearchKind, limit: Int, offset: Int) async throws -> SearchPage {
        let arguments: [JSONValue] = [.string(keyword), .number(Double(limit)), .number(Double(offset))]
        func page(_ member: String) async throws -> (JSONValue, Int?) {
            let ticket = MusicProviderContext.shared.ticket
            guard has("search@1", member) else { throw MusicProviderError.unsupported }
            let value = try await runtime.invoke(source: source.id, capability: "search@1", member: member, arguments)
            await store.prepareCatalog()
            try MusicProviderContext.shared.check(ticket)
            return (value, value["total"]?.int)
        }
        switch kind {
        case .songs:
            let (value, total) = try await page("searchSongs")
            return .init(songs: try tracks(value), albums: nil, artists: nil, playlists: nil,
                         songCount: total, albumCount: nil, artistCount: nil, playlistCount: nil)
        case .albums:
            let (value, total) = try await page("searchAlbums")
            return .init(songs: nil, albums: try store.registerProviderAlbums(PluginModels.albums(value, provider: provider), provider: provider),
                         artists: nil, playlists: nil, songCount: nil, albumCount: total, artistCount: nil, playlistCount: nil)
        case .artists:
            let (value, total) = try await page("searchArtists")
            return .init(songs: nil, albums: nil,
                         artists: try store.registerProviderArtists(PluginModels.artists(value, provider: provider), provider: provider),
                         playlists: nil, songCount: nil, albumCount: nil, artistCount: total, playlistCount: nil)
        case .playlists:
            let (value, total) = try await page("searchPlaylists")
            return .init(songs: nil, albums: nil, artists: nil, playlists: try summaries(value),
                         songCount: nil, albumCount: nil, artistCount: nil, playlistCount: total)
        }
    }

    func searchKeywords(for keyword: String, limit: Int) async throws -> [String] {
        guard has("search@1", "suggestions") else { return [] }
        let value = try await call("search@1", "suggestions", .string(keyword), .number(Double(limit)))
        return SearchKeywords.unique(PluginModels.items(value).compactMap(\.string), excluding: keyword, limit: limit)
    }

    func userPlaylists() async throws -> [PlaylistSummary] {
        try summaries(try await checked("library@1", "getUserPlaylists"))
    }

    func likedSongs() async throws -> [Track] {
        guard has("library@1", "getLikedSongs") else {
            guard let liked = try await userPlaylists().first(where: { $0.specialType == 5 }) else { return [] }
            return try await PlatformCatalogStore.shared.playlistDetail(id: liked.id).playlist.tracks
        }
        return try tracks(try await checked("library@1", "getLikedSongs"))
    }

    func likedSongs(among playlists: [PlaylistSummary]) async throws -> [Track] { try await likedSongs() }

    func recentSongs(limit: Int) async throws -> [RecentSongPlayRecord] {
        let value = try await checked("library@1", "getRecentSongs", .number(Double(limit)))
        let now = Date()
        return try PluginModels.items(value).enumerated().compactMap { index, item in
            let songValue = item["song"] ?? item
            guard let song = PluginModels.song(songValue, provider: provider) else { return nil }
            let playedAt = item["playedAt"]?.double.map { Date(timeIntervalSince1970: $0 / 1000) } ?? now.addingTimeInterval(-Double(index))
            return RecentSongPlayRecord(song: try store.register(song), playedAt: playedAt)
        }
    }
}

extension ScriptPlatform: PlatformAlbumCollection, PlatformArtistFollowing {
    func savedAlbums() async throws -> [AlbumSummary] {
        guard has("library@1", "getUserAlbums") else { return [] }
        let value = try await checked("library@1", "getUserAlbums")
        return try store.registerProviderAlbums(PluginModels.albums(value, provider: provider), provider: provider)
    }

    func setAlbumSaved(id: Int, saved: Bool) async throws {
        let item = try store.catalogAlbum(id, on: provider)
        _ = try await checked("mutations@1", "subscribeAlbum", PluginModels.json(item), .bool(saved))
        SidebarResources.libraryChanged()
    }

    func isAlbumSaved(id: Int) async throws -> Bool? {
        let item = try store.catalogAlbum(id, on: provider)
        guard has("mutations@1", "isAlbumSubscribed") else { return nil }
        return try await checked("mutations@1", "isAlbumSubscribed", PluginModels.json(item)).bool
    }

    func followedArtists() async throws -> [ArtistSummary] {
        guard has("library@1", "getFollowedArtists") else { return [] }
        let value = try await checked("library@1", "getFollowedArtists")
        return try store.registerFollowedArtists(PluginModels.artists(value, provider: provider), provider: provider)
    }

    func setArtistFollowed(id: Int, followed: Bool) async throws {
        let item = try store.catalogArtist(id, on: provider)
        _ = try await checked("mutations@1", "followArtist", PluginModels.json(item), .bool(followed))
        SidebarResources.libraryChanged()
    }
}

// MARK: - Playlists, charts, recommendations

extension ScriptPlatform: PlatformPlaylistReading, PlatformToplists, PlatformRecommendedPlaylists, PlatformRecommendedSongs,
                          PlatformPersonalFM, PlatformDailySongs {
    func loadPlaylist(_ item: ProviderPlaylist, id: Int) async throws -> PlatformPlaylistContent {
        var item = item
        // The catalog outlives an account switch: what another account owned is not this one's.
        if item.isOwned == true, let owner = item.ownerID, !owner.isEmpty, owner != activeUserID {
            item.isOwned = nil
            item.isSubscribed = nil
        }
        let value = try await checked("catalog@1", "getPlaylistDetail", PluginModels.json(item))
        var playlist = item
        if let returned = value["playlist"].flatMap({ PluginModels.playlist($0, provider: provider) }) {
            playlist.name = returned.name.isEmpty ? item.name : returned.name
            playlist.coverURL = returned.coverURL ?? item.coverURL
            playlist.ownerID = returned.ownerID ?? item.ownerID
            switch (item.reference, returned.reference) {
            case (.plugin(let source, var data), .plugin(_, let fresh)):
                data.merge(fresh) { $1 }
                playlist.reference = .plugin(source, data)
            // A NetEase list known by its ID alone takes everything the plugin read.
            case (.netease, .plugin): playlist.reference = returned.reference
            default: break
            }
        }
        let liked = value["isLiked"]?.bool ?? store.isFavoritesPlaylist(playlist)
        // Someone else's 「我喜欢」 is flagged as liked too, so a known owner decides.
        let owner = playlist.ownerID.flatMap { $0.isEmpty ? nil : $0 }
        let owned = value["isOwned"]?.bool ?? (hasSession && (owner.map { $0 == activeUserID } ?? liked))
        playlist.isOwned = owned
        playlist.isSubscribed = value["isSubscribed"]?.bool ?? AccountStore.shared.isSubscribed(playlistID: id)
        let isChart = item.reference.pluginData?[PluginModels.kindKey]?.string == "chart" || store.catalog.charts.contains(id)
        let qishuiFeed = Self.qishuiRadioFeed(from: value["qishuiFeed"])
        return .init(playlist: playlist, songs: PluginModels.songs(value["songs"] ?? value, provider: provider),
                     qishuiFeed: qishuiFeed, isOwned: owned, isLiked: liked, isChart: isChart,
                     description: value["playlist"]?["description"]?.string)
    }

    private static func qishuiRadioFeed(from value: JSONValue?) -> QishuiFeedState? {
        guard let value, let radio = value["radio"],
              let radioID = radio["id"]?.string, !radioID.isEmpty else { return nil }
        let flowType = radio["flowType"]?.int ?? 2
        let triggerInfo = radio["triggerInfo"]?.string ?? ""
        let startedAt = value["startedAt"]?.int.map(Int64.init) ?? Int64(Date().timeIntervalSince1970)
        return QishuiFeedState(
            kind: .radio(id: radioID, QishuiRadioReference(flowType: flowType, triggerInfo: triggerInfo)),
            startedAt: startedAt,
            requestCount: value["requestCount"]?.int ?? 1,
            cursor: value["cursor"]?.string ?? "",
            hasMore: value["hasMore"]?.bool ?? true
        )
    }

    func toplists() async throws -> [ProviderPlaylist] {
        PluginModels.playlists(try await checked("coda.charts@1", "getToplists"), provider: provider).map { playlist in
            var chart = playlist
            if case .plugin(let source, var data) = chart.reference {
                data[PluginModels.kindKey] = "chart"
                chart.reference = .plugin(source, data)
            }
            return chart
        }
    }

    func toplistPreview(id: Int) async throws -> ToplistPreview? {
        guard has("coda.charts@1", "getToplistPreview"), let item = try? store.catalogPlaylist(id) else { return nil }
        let value = try await checked("coda.charts@1", "getToplistPreview", PluginModels.json(item))
        let rows = PluginModels.items(value)
        var songs: [Track] = []
        var previousRanks: [Int: Int] = [:]
        var growthRatios: [Int: Double] = [:]
        for row in rows.prefix(10) {
            guard let song = PluginModels.song(row["song"] ?? row, provider: provider) else { continue }
            let track = try store.register(song)
            songs.append(track)
            if let rank = row["previousRank"]?.int { previousRanks[track.id] = rank }
            if let ratio = row["growthRatio"]?.double { growthRatios[track.id] = ratio }
        }
        return songs.isEmpty ? nil : (songs, previousRanks, growthRatios)
    }

    func recommendedPlaylists(limit: Int) async throws -> [ProviderPlaylist] {
        PluginModels.playlists(try await checked("recommendations@1", "getRecommendedCollections", .number(Double(limit))), provider: provider)
    }

    func recommendedSongs() async throws -> [Track] {
        if has("recommendations@1", "getRecommendedSongs") {
            return try tracks(try await checked("recommendations@1", "getRecommendedSongs"))
        }
        return try tracks(try await checked("recommendations@1", "getDailySongs"))
    }

    func dailySongs() async throws -> [Track] {
        if has("recommendations@1", "getDailySongs") {
            return try tracks(try await checked("recommendations@1", "getDailySongs"))
        }
        return try await recommendedSongs()
    }

    func personalFM() async throws -> [Track] {
        try tracks(try await checked("recommendations@1", "getPersonalFm"))
    }
}

extension ScriptPlatform: PlatformRecommendationFeedback, PlatformSimilarSongs, PlatformSimilarArtists, PlatformIntelligenceMode {
    func dislikeRecommendedSong(id: Int) async throws -> Track {
        let song = try store.song(id)
        let value = try await checked("recommendations@1", "dislikeSong", PluginModels.json(song), "daily")
        guard let replacement = PluginModels.song(value, provider: provider) else { throw MusicProviderError.missingTrack }
        return try store.register(replacement)
    }

    func trashFromFM(id: Int) async throws {
        let song = try store.song(id)
        _ = try await checked("recommendations@1", "dislikeSong", PluginModels.json(song), "fm")
    }

    func similarSongs(id: Int, limit: Int) async throws -> [Track] {
        let song = try store.song(id)
        return try tracks(try await checked("catalog@1", "getSimilarSongs", PluginModels.json(song), .number(Double(limit))))
    }

    func similarArtists(id: Int) async throws -> [ArtistSummary] {
        let artist = try store.catalogArtist(id, on: provider)
        let value = try await checked("catalog@1", "getSimilarArtists", PluginModels.json(artist))
        return try store.registerProviderArtists(PluginModels.artists(value, provider: provider), provider: provider)
    }

    func intelligenceList(songID: Int, playlistID: Int) async throws -> [Track] {
        let song = try store.song(songID)
        let playlist = (try? store.catalogPlaylist(playlistID)).map(PluginModels.json) ?? .null
        return try tracks(try await checked("recommendations@1", "getIntelligenceList", PluginModels.json(song), playlist))
    }
}

// MARK: - Albums, artists, lyrics, comments

extension ScriptPlatform: PlatformAlbumReading, PlatformArtistReading, PlatformArtistAlbums, PlatformLyrics, PlatformComments,
                          PlatformCommentWriting {
    func album(id: Int) async throws -> AlbumDetailResponse {
        let item = try store.catalogAlbum(id, on: provider)
        let value = try await checked("catalog@1", "getAlbumDetail", PluginModels.json(item))
        let info = value["album"] ?? .null
        var metadata = PluginModels.album(info, provider: provider)
        if let read = metadata {
            // An album page that omits its date or cover keeps what its list entry said.
            metadata = ProviderAlbum(id: read.id, name: read.name.isEmpty ? item.name : read.name,
                                     artistName: read.artistName.isEmpty ? item.artistName : read.artistName,
                                     coverURL: read.coverURL ?? item.coverURL, source: read.source,
                                     trackCount: read.trackCount ?? item.trackCount, releaseType: read.releaseType ?? item.releaseType,
                                     releaseDateMS: read.releaseDateMS ?? item.releaseDateMS)
            store.catalog.albums[id] = metadata
        }
        var object: [String: Any] = [
            "id": id, "name": metadata?.name ?? item.name,
            "picUrl": (metadata?.coverURL ?? item.coverURL)?.absoluteString ?? "",
            "description": info["description"]?.string ?? "", "company": info["company"]?.string ?? "",
            "publishTime": metadata?.releaseDateMS ?? 0, "subType": metadata?.releaseType ?? "",
        ]
        let songs = try tracks(value["songs"])
        object["size"] = songs.count
        if let artist = PluginModels.artists(info["artists"] ?? (info["artist"].map { .array([$0]) } ?? nil), provider: provider).first {
            let artistID = PlatformCatalogStore.identifier(provider: provider, kind: "artist", value: artist.id)
            // Songs register their artists without a picture; the album's own credit may carry one.
            let known = store.catalog.artists[artistID]
            if known == nil || (known?.coverURL == nil && artist.coverURL != nil) { store.catalog.artists[artistID] = artist }
            object["artist"] = ["id": artistID, "name": artist.name,
                                "picUrl": (artist.coverURL ?? known?.coverURL)?.absoluteString ?? ""]
        } else {
            object["artist"] = ["id": 0, "name": metadata?.artistName ?? item.artistName]
        }
        store.persist()
        return .init(album: try PlatformCatalogStore.decode(AlbumDetail.self, object), songs: songs)
    }

    func artist(id: Int) async throws -> ArtistPage {
        let item = try store.catalogArtist(id, on: provider)
        let value = try await checked("catalog@1", "getArtistDetail", PluginModels.json(item))
        let info = value["artist"] ?? .null
        if let metadata = PluginModels.artist(info, provider: provider) { store.catalog.artists[id] = metadata; store.persist() }
        let summary = try PlatformCatalogStore.decode(ArtistSummary.self, [
            "id": id, "name": info["name"]?.string ?? item.name,
            "picUrl": PluginModels.url(info["coverUrl"])?.absoluteString ?? item.coverURL?.absoluteString ?? "",
            "briefDesc": info["description"]?.string ?? "",
            "alias": PluginModels.items(info["aliases"]).compactMap(\.string).filter { !$0.isEmpty },
            "musicSize": info["songCount"]?.int ?? 0, "albumSize": info["albumCount"]?.int ?? 0,
        ])
        return .init(artist: summary, hotSongs: try tracks(value["songs"]))
    }

    func artistAlbums(_ artist: ProviderArtist, limit: Int, offset: Int) async throws -> (albums: [ProviderAlbum], hasMore: Bool) {
        let value = try await call("catalog@1", "getArtistAlbums", PluginModels.json(artist), .number(Double(limit)), .number(Double(offset)))
        let albums = PluginModels.albums(value, provider: provider)
        return (albums, value["hasMore"]?.bool ?? (albums.count >= limit))
    }

    func lyric(for song: ProviderSong) async throws -> LyricResponse {
        try PluginModels.lyrics(try await call("lyrics@1", "getLyrics", PluginModels.json(song)))
    }

    func comments(for song: ProviderSong, sort: SongCommentSort, offset: Int, before: Double, limit: Int) async throws -> SongCommentsPage {
        let value = try await call("coda.comments@1", "getComments", PluginModels.json(song), .string(sort.rawValue),
                                   .number(Double(offset)), .number(Double(limit)), .number(before))
        func mapped(_ list: JSONValue?) -> [[String: Any]] {
            PluginModels.items(list).map { comment in
                let id = comment["id"]?.string ?? UUID().uuidString
                var object: [String: Any] = [
                    "commentId": Int(id) ?? PlatformCatalogStore.identifier(provider: provider, kind: "comment", value: id),
                    "content": comment["content"]?.string ?? "", "time": comment["time"]?.double ?? 0,
                    "likedCount": comment["likedCount"]?.int ?? 0, "liked": comment["liked"]?.bool ?? false,
                    "user": ["userId": comment["user"]?["id"]?.int ?? 0, "nickname": comment["user"]?["nickname"]?.string ?? "",
                             "avatarUrl": comment["user"]?["avatarUrl"]?.string ?? ""],
                ]
                if let reply = comment["replyTo"] {
                    object["beReplied"] = [["content": reply["content"]?.string ?? "",
                                            "user": ["userId": 0, "nickname": reply["nickname"]?.string ?? ""]]]
                }
                return object
            }
        }
        let comments = mapped(value["comments"])
        return try PlatformCatalogStore.decode(SongCommentsPage.self, [
            "comments": comments, "hotComments": value["hotComments"].map(mapped) ?? (sort == .hot ? comments : []),
            "total": value["total"]?.int ?? comments.count, "more": value["hasMore"]?.bool ?? false,
        ])
    }

    func likeComment(trackID: Int, commentID: Int, like: Bool) async throws {
        let song = try store.song(trackID)
        _ = try await checked("coda.comments@1", "likeComment", PluginModels.json(song), .string(String(commentID)), .bool(like))
    }

    func sendComment(trackID: Int, content: String, replyingTo commentID: Int?) async throws {
        let song = try store.song(trackID)
        _ = try await checked("coda.comments@1", "postComment", PluginModels.json(song), .string(content),
                              commentID.map { .string(String($0)) } ?? .null)
    }

    func deleteComment(trackID: Int, commentID: Int) async throws {
        let song = try store.song(trackID)
        _ = try await checked("coda.comments@1", "deleteComment", PluginModels.json(song), .string(String(commentID)))
    }
}

// MARK: - Playback

extension ScriptPlatform: PlatformPlayback, PlatformAudioQualities, PlatformPlaybackReporting, PlatformRecentPlayLogging {
    func stream(for song: ProviderSong, quality: ProviderAudioQuality, level: String, single: Bool) async throws -> PlatformStream {
        let value: JSONValue
        do {
            value = try await call("playback.audio@1", "getAudioSource", PluginModels.json(song), .string(level),
                                   timeout: runtime.streamTimeout(source: source.id))
        } catch {
            if single { throw error }
            return .init(url: nil)
        }
        return .init(url: ScriptAudioSource.stream(value)?.absoluteString, durationMS: value["durationMs"]?.int,
                     bitrate: value["bitrate"]?.int, size: value["size"]?.int, format: value["format"]?.string,
                     level: value["quality"]?.string ?? level)
    }

    func qualityOptions(for song: ProviderSong, id: Int) async throws -> [AudioQualityOption] {
        guard has("playback.audio@1", "qualityOptions") else {
            return (registration.value("playback.audio@1", "qualities")?.array ?? [])
                .compactMap { $0.string.flatMap(AudioQuality.init(rawValue:)) }
                .map { AudioQualityOption(quality: $0, title: AudioQualityOption.unifiedTitle(quality: $0, provider: provider)) }
        }
        return ScriptAudioSource.options(try await call("playback.audio@1", "qualityOptions", PluginModels.json(song)))
    }

    func makePlayReporter() -> any PlatformPlayReporter { ScriptPlayReporter(platform: self) }

    func recentPlay(of track: Track) -> PlatformRecentPlay? {
        guard has("reports@1", "recentPlay"), hasSession, let song = store.song(of: track), song.source == provider else { return nil }
        let json = PluginModels.json(song)
        return PlatformRecentPlay { [weak self] in _ = try await self?.call("reports@1", "recentPlay", json) }
    }
}

/// Hands the start and end of each of the platform's own playbacks to
/// `reports@1.reportPlayback`.
@MainActor
final class ScriptPlayReporter: PlatformPlayReporter {
    private weak var platform: ScriptPlatform?
    private var current: JSONValue?

    init(platform: ScriptPlatform) { self.platform = platform }

    func begin(_ report: PlaybackReport) {
        guard let platform, platform.has("reports@1", "reportPlayback"), let song = platform.store.song(of: report.track),
              song.source == platform.provider else { current = nil; return }
        let json = PluginModels.json(song)
        current = json
        send(["type": "start", "song": json, "position": .number(report.position),
              "quality": report.quality.map(JSONValue.string) ?? .null])
    }

    func finish(_ end: PlaybackEnd) {
        guard let song = current else { return }
        current = nil
        send(["type": "end", "song": song, "position": .number(end.position), "progress": .number(end.progress),
              "duration": .number(end.duration), "completed": .bool(end.completed)])
    }

    func flush(position: TimeInterval) {
        finish(.init(position: position, progress: 0, duration: 0, completed: false))
    }

    func skipCurrent() { current = nil }

    private func send(_ event: JSONValue) {
        guard let platform else { return }
        Task { _ = try? await platform.call("reports@1", "reportPlayback", event) }
    }
}

// MARK: - Writes

extension ScriptPlatform: PlatformFavorites, PlatformPlaylistEditing, PlatformPlaylistSubscriptions {
    func setLiked(_ song: ProviderSong, liked: Bool) async throws {
        _ = try await call("mutations@1", "likeSong", PluginModels.json(song), .bool(liked))
    }

    func createPlaylist(name: String, isPrivate: Bool) async throws -> Int {
        let value = try await checked("mutations@1", "createPlaylist", .string(name), .bool(isPrivate))
        guard var item = PluginModels.playlist(value, provider: provider) else { throw MusicProviderError.missingTrack }
        item.isOwned = true
        item.ownerID = item.ownerID ?? activeUserID
        var pending = store.catalog.pendingCreated ?? [:]; pending[item.id] = item; store.catalog.pendingCreated = pending
        let summary = try store.playlist(item, owned: true)
        AccountStore.shared.insertCreatedPlaylist(summary)
        return summary.id
    }

    func deletePlaylist(id: Int) async throws {
        let item = try catalogPlaylist(id)
        _ = try await checked("mutations@1", "deletePlaylist", PluginModels.json(item))
        store.catalog.pendingCreated?[item.id] = nil
        store.catalog.playlists[id] = nil
        store.persist()
        AccountStore.shared.removeCreatedPlaylist(id: id)
    }

    func renamePlaylist(id: Int, name: String) async throws -> String {
        var item = try catalogPlaylist(id)
        let verified = try await checked("mutations@1", "renamePlaylist", PluginModels.json(item), .string(name)).string ?? name
        item.name = verified
        store.catalog.playlists[id] = item
        store.catalog.pendingCreated?[item.id]?.name = verified
        store.persist()
        AccountStore.shared.renameCreatedPlaylist(id: id, name: verified)
        return verified
    }

    func updatePlaylistTracks(id: Int, trackIDs: [Int], adding: Bool) async throws {
        let item = try catalogPlaylist(id)
        let songs = try trackIDs.map { PluginModels.json(try store.song($0)) }
        _ = try await checked("mutations@1", "updatePlaylistTracks", PluginModels.json(item), .array(songs), .bool(adding))
        AccountStore.shared.invalidateLibrary()
        SidebarResources.libraryChanged()
    }

    func setPlaylistSubscribed(id: Int, subscribed: Bool) async throws {
        var item = try catalogPlaylist(id)
        _ = try await checked("mutations@1", "subscribePlaylist", PluginModels.json(item), .bool(subscribed))
        item.isSubscribed = subscribed
        store.catalog.playlists[id] = item
        store.persist()
        SidebarResources.libraryChanged()
    }

    func canSubscribe(to detail: PlaylistDetail) -> Bool {
        guard let item = try? store.catalogPlaylist(detail.id) else { return false }
        let data = item.reference.pluginData
        return data?[PluginModels.kindKey] == nil && data?[PluginModels.fixedKey]?.bool != true
            && !store.isFavoritesPlaylist(item) && item.ownerID != activeUserID
    }
}

// MARK: - Home and explore

extension ScriptPlatform: PlatformHomeFeed, PlatformExplore, PlatformQishuiFeed {
    func homeFeed() async throws -> [HomeDiscoverySlot: HomeDiscoveryContent] { try await homeFeed(refresh: false) }

    func homeFeed(refresh: Bool) async throws -> [HomeDiscoverySlot: HomeDiscoveryContent] {
        let value = try await checked("coda.home@1", "getHomeFeed", .bool(refresh))
        var content: [HomeDiscoverySlot: HomeDiscoveryContent] = [:]
        for block in descriptor.homeFeed {
            guard let entry = value[block.slot.rawValue] else { continue }
            switch block.layout {
            case .songs: content[block.slot] = .songs(try tracks(entry))
            case .playlists:
                var seen = Set<Int>()
                content[block.slot] = .playlists(try summaries(entry).filter { seen.insert($0.id).inserted })
            }
        }
        return content
    }

    func homeSongs(areaID: Int) async throws -> [Track] {
        if has("coda.home@1", "getHomeSongs") {
            return try tracks(try await checked("coda.home@1", "getHomeSongs", .number(Double(areaID))))
        }
        guard areaID == 0, has("recommendations@1", "getRecommendedSongs") || has("recommendations@1", "getDailySongs") else {
            throw MusicProviderError.unsupported
        }
        return try await recommendedSongs()
    }

    func isDailyPlaylist(_ id: Int) -> Bool {
        guard let playlist = store.catalog.playlists[id] else { return false }
        if playlist.bodian?.aiIndex == 0 { return true }
        let data = playlist.reference.pluginData
        return data?[PluginModels.dailyKey]?.bool == true || (provider == .bodian && data?["aiIndex"]?.int == 0)
    }

    func listeningScenes() async throws -> [QishuiListeningScene] {
        let value = try await checked("coda.home@1", "getListeningScenes")
        return PluginModels.items(value).compactMap { entry -> QishuiListeningScene? in
            guard let title = entry["title"]?.string, !title.isEmpty,
                  let mode = entry["mode"]?.string, !mode.isEmpty else { return nil }
            return QishuiListeningScene(title: title, mode: mode, sceneID: entry["sceneId"]?.int)
        }
    }

    func continueQishuiFeed(_ state: QishuiFeedState, excluding ids: Set<String>,
                            played: [QishuiPlayedMedia]) async throws -> QishuiFeedPage {
        var request: [String: JSONValue] = [
            "state": [
                "startedAt": .number(Double(state.startedAt)),
                "requestCount": .number(Double(state.requestCount)),
                "cursor": .string(state.cursor),
                "hasMore": .bool(state.hasMore),
            ],
            "excluding": .array(ids.sorted().map(JSONValue.string)),
            "played": .array(played.map(\.json)),
        ]
        switch state.kind {
        case .scene(let scene):
            request["kind"] = "scene"
            request["scene"] = [
                "title": .string(scene.title),
                "mode": .string(scene.mode),
                "sceneId": scene.sceneID.map { .number(Double($0)) } ?? .null,
            ]
        case .radio(let id, let radio):
            request["kind"] = "radio"
            request["radio"] = [
                "id": .string(id),
                "flowType": .number(Double(radio.flowType)),
                "triggerInfo": .string(radio.triggerInfo),
            ]
        }
        let value = try await call("coda.home@1", "getSceneFeed", .object(request))
        var next = state
        if let nextState = value["state"] {
            if let count = nextState["requestCount"]?.int { next.requestCount = count }
            if let cursor = nextState["cursor"]?.string { next.cursor = cursor }
            if let hasMore = nextState["hasMore"]?.bool { next.hasMore = hasMore }
        }
        return QishuiFeedPage(songs: PluginModels.songs(value["songs"], provider: provider), state: next)
    }

    private static func mapShelves(_ items: [JSONValue]) -> [ExploreShelf] {
        items.compactMap { shelf in
            guard let id = shelf["id"]?.string, let title = shelf["title"]?.string else { return nil }
            let tier: ExploreTier = switch shelf["tier"]?.string {
            case "recommended": .recommended
            case "popular": .popular
            case "curated": .curated
            default: .styles
            }
            return ExploreShelf(title: title, feed: id == "recommended" ? .recommended : ExploreFeed(id), tier: tier)
        }
    }

    var exploreShelves: [ExploreShelf] {
        dynamicExploreShelves ?? Self.mapShelves(registration.value("explore@1", "shelves")?.array ?? [])
    }

    func refreshExploreShelves() async -> Bool? {
        guard has("explore@1", "getShelves") else { return false }
        guard let value = try? await call("explore@1", "getShelves") else { return nil }
        let fresh = Self.mapShelves(PluginModels.items(value))
        guard !fresh.isEmpty else { return false }
        guard fresh.map(\.feed) != exploreShelves.map(\.feed) else { return false }
        dynamicExploreShelves = fresh
        return true
    }

    func explorePage(_ feed: ExploreFeed, cursor: ExploreCursor) async throws -> ExplorePage {
        let size = 50
        let value = try await checked("explore@1", "getSectionItems", .string(feed.id), .number(Double(cursor.offset)), .number(Double(size)))
        var next = cursor
        next.offset += size
        let playlists = try summaries(value)
        return .init(playlists: playlists, next: (value["hasMore"]?.bool ?? (playlists.count >= size)) ? next : nil)
    }
}


// MARK: - Browse, rankings, cloud drive and artist extras
//
// Swift conformance is static: every plugin platform adopts these. One that
// does not serve a member behaves as a platform without the protocol would
// (the fallbacks below mirror MusicLibrary's), or throws `unsupported` where
// the interface already hides the feature by its descriptor.

extension ScriptPlatform: PlatformNewAlbums, PlatformTopArtists, PlatformCategoryPlaylists, PlatformHighQualityPlaylists,
                          PlatformDailyPlaylists, PlatformRadarPlaylists {
    func newAlbums(limit: Int, offset: Int) async throws -> [AlbumSummary] {
        let value = try await checked("coda.browse@1", "getNewAlbums", .number(Double(limit)), .number(Double(offset)))
        return try store.registerProviderAlbums(PluginModels.albums(value, provider: provider), provider: provider)
    }

    func topArtists(limit: Int) async throws -> [ArtistSummary] {
        let value = try await checked("coda.browse@1", "getTopArtists", .number(Double(limit)))
        return try store.registerProviderArtists(PluginModels.artists(value, provider: provider), provider: provider)
    }

    /// Without categories, recommendations stand in for 「全部」.
    func categoryPlaylists(category: String, order: String, limit: Int, offset: Int) async throws -> CategoryPlaylistsPage {
        guard has("coda.browse@1", "getCategoryPlaylists") else {
            guard ["全部", "推荐歌单"].contains(category) else { throw MusicProviderError.unsupported }
            return .init(playlists: offset == 0 ? try await playlistRecommendations(limit: limit) : [], total: nil, more: false)
        }
        let value = try await checked("coda.browse@1", "getCategoryPlaylists", .string(category), .string(order),
                                      .number(Double(limit)), .number(Double(offset)))
        return .init(playlists: try summaries(value), total: value["total"]?.int, more: value["hasMore"]?.bool)
    }

    /// `before` is the plugin's own cursor, passed back as it gave it.
    func highQualityPlaylists(category: String, limit: Int, before: Int) async throws -> HighQualityPlaylistsPage {
        let value = try await checked("coda.browse@1", "getHighQualityPlaylists", .string(category),
                                      .number(Double(limit)), .number(Double(before)))
        return .init(playlists: try summaries(value), lasttime: value["before"]?.int, more: value["hasMore"]?.bool)
    }

    /// Without daily playlists, recommendations stand in.
    func dailyPlaylists() async throws -> [PlaylistSummary] {
        guard has("coda.browse@1", "getDailyCollections") else { return try await playlistRecommendations(limit: 30) }
        return try summaries(try await checked("coda.browse@1", "getDailyCollections"))
    }

    func radarPlaylists() async throws -> [RadarPlaylist] {
        let value = try await checked("coda.browse@1", "getRadarPlaylists")
        let items = PluginModels.items(value)
        return try zip(items, summaries(.array(items))).map { item, summary in
            RadarPlaylist(id: summary.id, title: summary.name, subtitle: item["subtitle"]?.string, coverURL: summary.coverURL)
        }
    }
}

extension ScriptPlatform: PlatformRankingPeriods, PlatformProfileStatistics {
    private func records(_ value: JSONValue) throws -> [PlayRecordItem] {
        try PluginModels.items(value).compactMap { item in
            guard let song = PluginModels.song(item["song"] ?? item, provider: provider) else { return nil }
            return PlayRecordItem(song: try store.register(song), playCount: item["playCount"]?.int ?? 0)
        }
    }

    func playRanking(week: Bool) async throws -> [PlayRecordItem] {
        try records(try await checked("coda.stats@1", "getPlayRanking", .null, .bool(week)))
    }

    func playRanking(uid: Int, week: Bool) async throws -> [PlayRecordItem] {
        let user: JSONValue = uid == 0 || String(uid) == activeUserID ? .null : .string(String(uid))
        return try records(try await checked("coda.stats@1", "getPlayRanking", user, .bool(week)))
    }

    /// Empty when the plugin has no periods of its own: the account page then
    /// offers 最近一周 / 全部时间.
    var rankingPeriods: [(title: String, value: Int)] {
        (registration.capabilities["coda.stats@1"]?.values["periods"]?.array ?? []).compactMap { period in
            guard let title = period["title"]?.string, let value = period["value"]?.int else { return nil }
            return (title, value)
        }
    }

    func listeningRank(period: Int) async throws -> [PlayRecordItem] {
        try records(try await checked("coda.stats@1", "getListeningRank", .number(Double(period))))
    }

    func profileStatistics(uid: Int) async throws -> ProfileStatistics {
        let value = try await checked("coda.stats@1", "getProfileStatistics", .string(String(uid)))
        return try PlatformCatalogStore.decode(ProfileStatistics.self, [
            "level": value["level"]?.int as Any, "listenSongs": value["listenSongs"]?.int as Any,
            "profile": ["follows": value["follows"]?.int as Any, "followeds": value["followeds"]?.int as Any,
                        "playlistCount": value["playlistCount"]?.int as Any],
        ].compactMapValues { $0 is NSNull ? nil : $0 })
    }
}

extension ScriptPlatform: PlatformCloudChanges {
    func cloudSongs() async throws -> CloudPage {
        let value = try await checked("coda.cloud@1", "getCloudTracks")
        var items: [CloudSongItem] = []
        var entries: [Int: JSONValue] = [:]
        for item in PluginModels.items(value) {
            if let songValue = item["song"], !songValue.isNull, let song = PluginModels.song(songValue, provider: provider) {
                let track = try store.register(song)
                entries[track.id] = item["cloudId"] ?? .null
                items.append(CloudSongItem(track: track, fileSize: item["fileSize"]?.int ?? 0))
            } else if item["song"] == nil, let song = PluginModels.song(item, provider: provider) {
                let track = try store.register(song)
                entries[track.id] = item["cloudId"] ?? .null
                items.append(CloudSongItem(track: track, fileSize: item["fileSize"]?.int ?? 0))
            } else if let fileID = item["fileId"]?.string, !fileID.isEmpty, let fileName = item["fileName"]?.string {
                let id = PlatformCatalogStore.identifier(provider: provider, kind: "cloudFile", value: fileID)
                items.append(try PlatformCatalogStore.decode(CloudSongItem.self, ["songId": id, "songName": fileName]))
            }
        }
        cloudEntries = entries
        return CloudPage(data: items, hasMore: value["hasMore"]?.bool ?? false,
                         size: value["size"]?.double.map { Int64($0) }, maxSize: value["maxSize"]?.double.map { Int64($0) })
    }

    func uploadToCloud(fileAt url: URL) async throws {
        let handle = runtime.registerFile(url)
        _ = try await call("coda.cloud@1", "uploadCloudFile", .string(handle), timeout: PluginRuntime.uploadTimeout)
    }

    func deleteFromCloud(_ track: Track, cloudSongID: Int) async throws {
        let song = try store.song(track.id)
        let entry = cloudEntries[track.id] ?? cloudEntries[cloudSongID] ?? .null
        _ = try await checked("coda.cloud@1", "deleteCloudTrack", PluginModels.json(song), entry)
        cloudEntries[track.id] = nil
    }
}

extension ScriptPlatform: PlatformArtistTracks, PlatformArtistFollowState, PlatformArtistAliases, PlatformPlaylistCovers {
    /// Without paging, the artist page's songs, all at once.
    func artistTracks(id: Int, limit: Int, offset: Int) async throws -> (name: String, tracks: [Track], hasMore: Bool) {
        guard has("catalog@1", "getArtistTracks") else {
            let page = try await artist(id: id)
            return (page.artist.name, offset == 0 ? page.hotSongs : [], false)
        }
        let item = try store.catalogArtist(id, on: provider)
        let value = try await checked("catalog@1", "getArtistTracks", PluginModels.json(item), .number(Double(limit)), .number(Double(offset)))
        let songs = try tracks(value["items"] ?? value)
        return (value["name"]?.string ?? item.name, songs, value["hasMore"]?.bool ?? (songs.count >= limit))
    }

    /// Without a direct check, the followed-artists list decides.
    func isArtistFollowed(id: Int) async throws -> Bool {
        let item = try store.catalogArtist(id, on: provider)
        if has("mutations@1", "isArtistFollowed") {
            return try await checked("mutations@1", "isArtistFollowed", PluginModels.json(item)).bool ?? false
        }
        guard has("library@1", "getFollowedArtists") else { throw MusicProviderError.unsupported }
        return try await followedArtists().contains { $0.id == id || $0.name == item.name }
    }

    func artistAliases(id: Int) async throws -> [String] {
        guard has("catalog@1", "getArtistAliases") else { return [] }
        let item = try store.catalogArtist(id, on: provider)
        return (try await checked("catalog@1", "getArtistAliases", PluginModels.json(item)).array ?? []).compactMap(\.string)
    }

    /// Without one, the cover comes from the playlist's detail page.
    func playlistCover(id: Int) async throws -> String? {
        let item = try catalogPlaylist(id)
        if has("catalog@1", "getPlaylistCover") {
            return try await checked("catalog@1", "getPlaylistCover", PluginModels.json(item)).string
        }
        let detail = try await playlistDetail(id: id).playlist
        return PlaylistCoverSource.firstValid([detail.coverURL, detail.tracks.first?.album.picUrl])
    }
}

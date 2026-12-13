import Foundation

// Capabilities a platform adopts when it registers the matching features in
// its descriptor (`PlatformCapabilityTests` keeps the two in step). IDs are
// Coda's stable IDs; adapters look the platform's own handles up in the
// catalog (`PlatformCatalogStore`).

/// Coda's search page.
/// Coda's artist page: the artist and their popular songs.

/// `.searchSongs`, `.searchArtists`, `.searchAlbums`, `.searchPlaylists`.
@MainActor
protocol PlatformSearching: MusicPlatform {
    func search(_ keyword: String, kind: SearchKind, limit: Int, offset: Int) async throws -> SearchPage
}

/// `.userPlaylists`: the account's created and saved playlists, 「我喜欢」 marked.
@MainActor
protocol PlatformLibrary: MusicPlatform {
    func userPlaylists() async throws -> [PlaylistSummary]
    /// The playlists of the account `uid` (NetEase reads any account's; the
    /// others read the signed-in one).
    func userPlaylists(uid: Int) async throws -> [PlaylistSummary]
}

extension PlatformLibrary {
    func userPlaylists(uid: Int) async throws -> [PlaylistSummary] { try await userPlaylists() }
}

/// `.likedSongs`. By default the songs of the 「我喜欢」 playlist.
@MainActor
protocol PlatformLikedSongs: PlatformLibrary {
    func likedSongs() async throws -> [Track]
    /// The liked songs, given the account's playlists already loaded; by
    /// default the contents of the liked-songs list among them.
    func likedSongs(among playlists: [PlaylistSummary]) async throws -> [Track]
    func likedTrackIDs(uid: Int) async throws -> [Int]
    /// The liked songs' IDs, given the account's playlists already loaded.
    func likedTrackIDs(uid: Int, among playlists: [PlaylistSummary]) async throws -> [Int]
}

extension PlatformLikedSongs {
    func likedSongs() async throws -> [Track] { try await likedSongs(among: userPlaylists()) }

    func likedSongs(among playlists: [PlaylistSummary]) async throws -> [Track] {
        guard let liked = playlists.first(where: \.isLikedSongsList) else { return [] }
        return try await MusicLibrary.playlistDetail(id: liked.id).playlist.tracks
    }

    func likedTrackIDs(uid: Int) async throws -> [Int] { try await likedSongs().map(\.id) }

    func likedTrackIDs(uid: Int, among playlists: [PlaylistSummary]) async throws -> [Int] {
        try await likedSongs(among: playlists).map(\.id)
    }
}

/// `.recentPlays`: the account's recently played songs, newest first.
@MainActor
protocol PlatformRecentPlays: MusicPlatform {
    func recentSongs(limit: Int) async throws -> [RecentSongPlayRecord]
}

/// `.playRanking`: the account's most played songs.
@MainActor
protocol PlatformPlayRanking: MusicPlatform {
    func playRanking(week: Bool) async throws -> [PlayRecordItem]
    func playRanking(uid: Int, week: Bool) async throws -> [PlayRecordItem]
}

extension PlatformPlayRanking {
    func playRanking(uid: Int, week: Bool) async throws -> [PlayRecordItem] { try await playRanking(week: week) }
}

/// A listening ranking over several periods (QQ Music: day, week, month, year).
@MainActor
protocol PlatformRankingPeriods: PlatformPlayRanking {
    /// The periods offered, as (title, value) in order.
    var rankingPeriods: [(title: String, value: Int)] { get }
    func listeningRank(period: Int) async throws -> [PlayRecordItem]
}

/// An artist's songs, page by page, apart from the artist page's hot songs.
@MainActor
protocol PlatformArtistTracks: MusicPlatform {
    func artistTracks(id: Int, limit: Int, offset: Int) async throws -> (name: String, tracks: [Track], hasMore: Bool)
}

/// `.newAlbums`.
@MainActor
protocol PlatformNewAlbums: MusicPlatform {
    func newAlbums(limit: Int, offset: Int) async throws -> [AlbumSummary]
}

/// `.topArtists`.
@MainActor
protocol PlatformTopArtists: MusicPlatform {
    func topArtists(limit: Int) async throws -> [ArtistSummary]
}

/// A playlist's songs and Coda's view of it, as its platform loaded them.
struct PlatformPlaylistContent {
    var playlist: ProviderPlaylist
    var songs: [ProviderSong]
    var qishuiFeed: QishuiFeedState? = nil
    var isOwned = false
    /// The account's 「我喜欢」.
    var isLiked = false
    /// A chart shown as a playlist, with chart artwork and no editing.
    var isChart = false
    var description: String? = nil
}

/// `.playlistDetail`. `item` is the catalog entry behind `id`.
@MainActor
protocol PlatformPlaylistReading: PlatformPlaylistPages {
    func loadPlaylist(_ item: ProviderPlaylist, id: Int) async throws -> PlatformPlaylistContent
}

typealias ToplistPreview = (tracks: [Track], previousRanks: [Int: Int], growthRatios: [Int: Double])

/// `.toplists`.
@MainActor
protocol PlatformToplists: PlatformChartPages {
    func toplists() async throws -> [ProviderPlaylist]
    /// A chart's leading entries with their rank changes; nil shows its first ten songs.
    func toplistPreview(id: Int) async throws -> ToplistPreview?
}

extension PlatformToplists {
    func toplistPreview(id: Int) async throws -> ToplistPreview? { nil }
}

/// `.recommendedPlaylists`.
@MainActor
protocol PlatformRecommendedPlaylists: PlatformPlaylistRecommendations {
    func recommendedPlaylists(limit: Int) async throws -> [ProviderPlaylist]
}

/// `.recommendedSongs`.
@MainActor
protocol PlatformRecommendedSongs: MusicPlatform {
    func recommendedSongs() async throws -> [Track]
}

/// `.personalFM`: the next batch of the endless personal radio.
@MainActor
protocol PlatformPersonalFM: MusicPlatform {
    func personalFM() async throws -> [Track]
}

/// `.dailySongs`: the platform's daily picks, apart from its recommendations.
@MainActor
protocol PlatformDailySongs: MusicPlatform {
    func dailySongs() async throws -> [Track]
    /// `afresh` asks for a new set where the platform offers one.
    func dailySongs(afresh: Bool) async throws -> [Track]
}

extension PlatformDailySongs {
    func dailySongs(afresh: Bool) async throws -> [Track] { try await dailySongs() }
}

extension PlatformDailySongs where Self: PlatformRecommendedSongs {
    /// Platforms whose daily picks are their recommended songs.
    func dailySongs() async throws -> [Track] { try await recommendedSongs() }
}

/// `.personalizedSuggestions`: songs like the one given.
@MainActor
protocol PlatformSimilarSongs: MusicPlatform {
    func similarSongs(id: Int, limit: Int) async throws -> [Track]
}

/// `.similarArtists`.
@MainActor
protocol PlatformSimilarArtists: MusicPlatform {
    func similarArtists(id: Int) async throws -> [ArtistSummary]
}

/// `.albumDetail`.
@MainActor
protocol PlatformAlbumReading: MusicPlatform {
    func album(id: Int) async throws -> AlbumDetailResponse
}

/// `.artistDetail`.
@MainActor
protocol PlatformArtistReading: MusicPlatform {
    func artist(id: Int) async throws -> ArtistPage
}

/// `.artistAlbums`: one page of an artist's albums.
@MainActor
protocol PlatformArtistAlbums: PlatformArtistAlbumPages {
    func artistAlbums(_ artist: ProviderArtist, limit: Int, offset: Int) async throws -> (albums: [ProviderAlbum], hasMore: Bool)
}

/// `.lyrics`.
@MainActor
protocol PlatformLyrics: PlatformLyricPages {
    func lyric(for song: ProviderSong) async throws -> LyricResponse
}

/// `.comments`.
@MainActor
protocol PlatformComments: PlatformSongComments {
    func comments(for song: ProviderSong, sort: SongCommentSort, offset: Int, before: Double, limit: Int) async throws -> SongCommentsPage
}

/// One song's stream as its platform serves it. Fields the platform does not
/// report stay nil (the duration then comes from the song).
struct PlatformStream {
    var url: String?
    var durationMS: Int? = nil
    var bitrate: Int? = nil
    var size: Int? = nil
    var format: String? = nil
    var level: String? = nil
}

/// `.playback`: stream URLs.
@MainActor
protocol PlatformPlayback: PlatformStreams {
    /// The stream for `song` at `quality` (`level` is the raw request). With
    /// `single`, the only song asked for, a refusal is thrown so the listener
    /// learns why; a batch gets a stream without a URL instead.
    func stream(for song: ProviderSong, quality: ProviderAudioQuality, level: String, single: Bool) async throws -> PlatformStream
}

/// `.audioQualities`: the tiers a song offers.
@MainActor
protocol PlatformAudioQualities: MusicPlatform {
    func qualityOptions(for song: ProviderSong, id: Int) async throws -> [AudioQualityOption]
    /// The tiers known from the song's metadata, without asking for a stream.
    func knownQualities(for song: ProviderSong, id: Int) async throws -> [AudioQuality]
}

extension PlatformAudioQualities {
    func knownQualities(for song: ProviderSong, id: Int) async throws -> [AudioQuality] { [] }
}

/// A playback as it starts.
struct PlaybackReport {
    let track: Track
    /// The engine's position.
    let position: TimeInterval
    /// The playlist, album or other source it plays from.
    let sourceID: Int
    let quality: String?
    let bitrate: Int?
}

/// A playback as it ends.
struct PlaybackEnd {
    /// The engine's position.
    let position: TimeInterval
    /// How far the listener got, as the player shows it.
    let progress: TimeInterval
    let duration: TimeInterval
    let completed: Bool
}

/// Follows one playback from start to end and reports it to the platform.
/// Tracks of other platforms are ignored by the reporter itself.
@MainActor
protocol PlatformPlayReporter: AnyObject {
    func begin(_ report: PlaybackReport)
    func sample(position: TimeInterval, advancing: Bool)
    func willSeek(position: TimeInterval)
    func finish(_ end: PlaybackEnd)
    /// A new playback starts (another track, or the same one again).
    func restart()
    /// The current playback is not to be reported (restored at launch, or stopped for an account change).
    func skipCurrent()
    /// Sends what was heard so far: the app quits or the account changes.
    func flush(position: TimeInterval)
    func waitForPendingSubmissions(timeout: TimeInterval) async
}

extension PlatformPlayReporter {
    func sample(position: TimeInterval, advancing: Bool) {}
    func willSeek(position: TimeInterval) {}
    func restart() {}
    func skipCurrent() {}
    func flush(position: TimeInterval) {}
    func waitForPendingSubmissions(timeout: TimeInterval) async {}
}

/// `.playbackReporting`: the player hands each playback to the platform's reporter.
@MainActor
protocol PlatformPlaybackReporting: MusicPlatform {
    func makePlayReporter() -> any PlatformPlayReporter
}

/// One recently played entry, ready to send once the song has been heard.
struct PlatformRecentPlay {
    /// Sends the entry as the account that started the song.
    let send: @MainActor () async throws -> Void
}

/// `.playbackReporting` for platforms whose own apps list recently played
/// songs: one entry per playback, sent once audio has been heard.
@MainActor
protocol PlatformRecentPlayLogging: MusicPlatform {
    /// Nil when the track is not the platform's or no account is signed in.
    func recentPlay(of track: Track) -> PlatformRecentPlay?
}


/// `.cloud`: the account's cloud drive.
@MainActor
protocol PlatformCloudDrive: MusicPlatform {
    func cloudSongs() async throws -> CloudPage
}

/// `.cloudChanges`: uploading to and deleting from the cloud drive.
@MainActor
protocol PlatformCloudChanges: PlatformCloudDrive {
    func uploadToCloud(fileAt url: URL) async throws
    /// `cloudSongID` is the drive's own entry ID, which may differ from the matched track's.
    func deleteFromCloud(_ track: Track, cloudSongID: Int) async throws
}

/// `.favoriteChanges`: like and unlike songs.
@MainActor
protocol PlatformFavorites: PlatformLikes {
    func setLiked(_ song: ProviderSong, liked: Bool) async throws
}

/// `.playlistCreation`, `.playlistDeletion`, `.playlistTrackAddition`, `.playlistChanges`:
/// the account's own playlists.
@MainActor
protocol PlatformPlaylistEditing: MusicPlatform {
    /// The new playlist's ID.
    func createPlaylist(name: String, isPrivate: Bool) async throws -> Int
    func deletePlaylist(id: Int) async throws
    /// The name the platform saved.
    func renamePlaylist(id: Int, name: String) async throws -> String
    func updatePlaylistTracks(id: Int, trackIDs: [Int], adding: Bool) async throws
}

/// `.playlistSubscriptions`: save other people's playlists.
@MainActor
protocol PlatformPlaylistSubscriptions: MusicPlatform {
    func setPlaylistSubscribed(id: Int, subscribed: Bool) async throws
    /// Whether this playlist can be saved (charts, radios and generated lists often cannot).
    func canSubscribe(to detail: PlaylistDetail) -> Bool
}

extension PlatformPlaylistSubscriptions {
    func canSubscribe(to detail: PlaylistDetail) -> Bool { true }
}

/// `.collectionAlbums`: save albums.
@MainActor
protocol PlatformAlbumCollection: MusicPlatform {
    func savedAlbums() async throws -> [AlbumSummary]
    func setAlbumSaved(id: Int, saved: Bool) async throws
    /// Whether the album is saved; nil when the platform does not say.
    func isAlbumSaved(id: Int) async throws -> Bool?
    /// Whether the album is saved, and how many saved it where the platform says.
    func albumSavedState(id: Int) async throws -> AlbumSavedState
}

/// `.collectionArtists`: follow artists.
@MainActor
protocol PlatformArtistFollowing: MusicPlatform {
    func followedArtists() async throws -> [ArtistSummary]
    func setArtistFollowed(id: Int, followed: Bool) async throws
}

/// Platforms that report an artist's follow state directly, rather than
/// through the account's followed-artists list.
@MainActor
protocol PlatformArtistFollowState: PlatformArtistFollowing {
    func isArtistFollowed(id: Int) async throws -> Bool
}

extension PlatformAlbumCollection {
    func isAlbumSaved(id: Int) async throws -> Bool? { throw MusicProviderError.unsupported }
    func albumSavedState(id: Int) async throws -> AlbumSavedState { .init(isSub: try await isAlbumSaved(id: id), subCount: nil) }
}

/// Each capability and the features it serves. A platform that registers
/// one of the features must adopt the capability, and one that adopts it
/// must register at least one of them.
enum PlatformCapabilityContract {
    struct Requirement {
        let name: String
        let features: Set<MusicServiceFeature>
        let isAdopted: @MainActor (any MusicPlatform) -> Bool
    }

    static let requirements: [Requirement] = [
        .init(name: "PlatformSearching", features: [.searchSongs, .searchArtists, .searchAlbums, .searchPlaylists]) {
            $0 is any PlatformSearching
        },
        .init(name: "PlatformLibrary", features: [.userPlaylists]) { $0 is any PlatformLibrary },
        .init(name: "PlatformPlaylistPages", features: [.playlistDetail]) { $0 is any PlatformPlaylistPages },
        .init(name: "PlatformChartPages", features: [.toplists]) { $0 is any PlatformChartPages },
        .init(name: "PlatformPlaylistRecommendations", features: [.recommendedPlaylists]) { $0 is any PlatformPlaylistRecommendations },
        .init(name: "PlatformRecommendedSongs", features: [.recommendedSongs]) { $0 is any PlatformRecommendedSongs },
        .init(name: "PlatformPersonalFM", features: [.personalFM]) { $0 is any PlatformPersonalFM },
        .init(name: "PlatformDailySongs", features: [.dailySongs]) { $0 is any PlatformDailySongs },
        .init(name: "PlatformSimilarSongs", features: [.personalizedSuggestions]) { $0 is any PlatformSimilarSongs },
        .init(name: "PlatformSimilarArtists", features: [.similarArtists]) { $0 is any PlatformSimilarArtists },
        .init(name: "PlatformAlbumReading", features: [.albumDetail]) { $0 is any PlatformAlbumReading },
        .init(name: "PlatformArtistReading", features: [.artistDetail]) { $0 is any PlatformArtistReading },
        .init(name: "PlatformArtistAlbumPages", features: [.artistAlbums]) { $0 is any PlatformArtistAlbumPages },
        .init(name: "PlatformStreams", features: [.playback]) { $0 is any PlatformStreams },
        .init(name: "PlatformPlaybackReporting", features: [.playbackReporting]) {
            $0 is any PlatformPlaybackReporting || $0 is any PlatformRecentPlayLogging
        },
        .init(name: "PlatformCloudDrive", features: [.cloud]) { $0 is any PlatformCloudDrive },
        .init(name: "PlatformCloudChanges", features: [.cloudChanges]) { $0 is any PlatformCloudChanges },
        .init(name: "PlatformLyricPages", features: [.lyrics]) { $0 is any PlatformLyricPages },
        .init(name: "PlatformSongComments", features: [.comments]) { $0 is any PlatformSongComments },
        .init(name: "PlatformCommentWriting", features: [.commentChanges]) { $0 is any PlatformCommentWriting },
        .init(name: "PlatformLikedSongs", features: [.likedSongs]) { $0 is any PlatformLikedSongs },
        .init(name: "PlatformRecentPlays", features: [.recentPlays]) { $0 is any PlatformRecentPlays },
        .init(name: "PlatformPlayRanking", features: [.playRanking]) { $0 is any PlatformPlayRanking },
        .init(name: "PlatformNewAlbums", features: [.newAlbums]) { $0 is any PlatformNewAlbums },
        .init(name: "PlatformTopArtists", features: [.topArtists]) { $0 is any PlatformTopArtists },
        .init(name: "PlatformLikes", features: [.favoriteChanges]) { $0 is any PlatformLikes },
        .init(name: "PlatformRecommendationFeedback", features: [.recommendationFeedback, .fmFeedback]) { $0 is any PlatformRecommendationFeedback },
        .init(name: "PlatformIntelligenceMode", features: [.intelligenceList]) { $0 is any PlatformIntelligenceMode },
        .init(name: "PlatformHighQualityPlaylists", features: [.highQualityPlaylists]) { $0 is any PlatformHighQualityPlaylists },
        .init(name: "PlatformRadarPlaylists", features: [.radarPlaylists]) { $0 is any PlatformRadarPlaylists },
        .init(name: "PlatformProfileStatistics", features: [.profileStatistics]) { $0 is any PlatformProfileStatistics },
        .init(name: "PlatformPlaylistEditing", features: [.playlistCreation, .playlistDeletion, .playlistTrackAddition]) {
            $0 is any PlatformPlaylistEditing
        },
        .init(name: "PlatformPlaylistSubscriptions", features: [.playlistSubscriptions]) { $0 is any PlatformPlaylistSubscriptions },
        .init(name: "PlatformAlbumCollection", features: [.collectionAlbums]) { $0 is any PlatformAlbumCollection },
        .init(name: "PlatformArtistFollowing", features: [.collectionArtists]) { $0 is any PlatformArtistFollowing },
    ]
}

/// The platform a request goes to: the active one, or the one a scope names.
@MainActor
enum MusicLibrary {
    static var current: any MusicPlatform { MusicProviderContext.shared.current.platform }

    /// The current platform as `P`, or `unsupported` when it does not serve it.
    static func capability<P>(_ type: P.Type) throws -> P {
        guard let value = current as? P else { throw MusicProviderError.unsupported }
        return value
    }
}

// MARK: - What Coda asks for, in Coda's models
//
// The unified entry point (`MusicLibrary+Routing.swift`) asks these. A
// platform whose adapter fetches its own models adopts the refining protocol
// above (e.g. `PlatformPlaylistReading`) and gets these from the catalog,
// which maps the models into Coda's IDs; NetEase answers them directly.

/// `.playlistDetail`.
@MainActor
protocol PlatformPlaylistPages: MusicPlatform {
    func playlistDetail(id: Int) async throws -> PlaylistDetailPage
}

extension PlatformPlaylistReading {
    func playlistDetail(id: Int) async throws -> PlaylistDetailPage { try await PlatformCatalogStore.shared.playlistDetail(id: id) }
}

/// `.toplists`.
@MainActor
protocol PlatformChartPages: MusicPlatform {
    func toplistItems() async throws -> [ToplistItem]
    /// The first songs of a chart and their rank changes, for its card.
    func toplistPreviewTracks(id: Int) async throws -> ToplistPreview
}

extension PlatformToplists {
    func toplistItems() async throws -> [ToplistItem] { try await PlatformCatalogStore.shared.topLists() }
    func toplistPreviewTracks(id: Int) async throws -> ToplistPreview { try await PlatformCatalogStore.shared.toplistPreviewTracks(id: id) }
}

/// `.recommendedPlaylists`.
@MainActor
protocol PlatformPlaylistRecommendations: MusicPlatform {
    func playlistRecommendations(limit: Int) async throws -> [PlaylistSummary]
}

extension PlatformRecommendedPlaylists {
    func playlistRecommendations(limit: Int) async throws -> [PlaylistSummary] {
        try await PlatformCatalogStore.shared.recommendedPlaylists(limit: limit)
    }
}

/// The playlists recommended for the day, apart from the general recommendations (NetEase).
@MainActor
protocol PlatformDailyPlaylists: MusicPlatform {
    func dailyPlaylists() async throws -> [PlaylistSummary]
}

/// Playlists by category name, page by page (NetEase's 「全部」「官方」「华语」…).
@MainActor
protocol PlatformCategoryPlaylists: MusicPlatform {
    func categoryPlaylists(category: String, order: String, limit: Int, offset: Int) async throws -> CategoryPlaylistsPage
}

/// `.highQualityPlaylists`.
@MainActor
protocol PlatformHighQualityPlaylists: MusicPlatform {
    func highQualityPlaylists(category: String, limit: Int, before: Int) async throws -> HighQualityPlaylistsPage
}

/// `.artistAlbums`.
@MainActor
protocol PlatformArtistAlbumPages: MusicPlatform {
    func artistAlbums(id: Int, limit: Int, offset: Int) async throws -> ArtistAlbumsPage
}

extension PlatformArtistAlbums {
    func artistAlbums(id: Int, limit: Int, offset: Int) async throws -> ArtistAlbumsPage {
        try await PlatformCatalogStore.shared.artistAlbums(id: id, limit: limit, offset: offset)
    }
}

/// `.lyrics`.
@MainActor
protocol PlatformLyricPages: MusicPlatform {
    func lyric(id: Int) async throws -> LyricResponse
}

extension PlatformLyrics {
    func lyric(id: Int) async throws -> LyricResponse { try await PlatformCatalogStore.shared.lyric(id: id) }
}

/// `.comments`. `before` is the time cursor of platforms that page by time.
@MainActor
protocol PlatformSongComments: MusicPlatform {
    func songComments(id: Int, sort: SongCommentSort, offset: Int, before: Double, limit: Int) async throws -> SongCommentsPage
}

extension PlatformComments {
    func songComments(id: Int, sort: SongCommentSort, offset: Int, before: Double, limit: Int) async throws -> SongCommentsPage {
        try await PlatformCatalogStore.shared.comments(id: id, sort: sort, offset: offset, before: before, limit: limit)
    }
}

/// `.commentChanges`: like, write and delete comments.
@MainActor
protocol PlatformCommentWriting: MusicPlatform {
    func likeComment(trackID: Int, commentID: Int, like: Bool) async throws
    func sendComment(trackID: Int, content: String, replyingTo commentID: Int?) async throws
    func deleteComment(trackID: Int, commentID: Int) async throws
}

/// `.playback` and `.audioQualities`, by Coda song ID.
@MainActor
protocol PlatformStreams: MusicPlatform {
    func songURLs(ids: [Int], level: String) async throws -> [SongURLData]
    /// The best stream at or below `quality`; with `alwaysHighest`, the best the account may play.
    func preferredSongURL(id: Int, quality: AudioQuality, alwaysHighest: Bool) async throws -> SongURLData?
    func streamQualityOptions(id: Int) async throws -> [AudioQualityOption]
    func streamQualities(id: Int) async throws -> [AudioQuality]
}

extension PlatformPlayback {
    func songURLs(ids: [Int], level: String) async throws -> [SongURLData] {
        try await PlatformCatalogStore.shared.songURLs(ids: ids, level: level)
    }
    func preferredSongURL(id: Int, quality: AudioQuality, alwaysHighest: Bool) async throws -> SongURLData? {
        try await PlatformCatalogStore.shared.songURLs(ids: [id], level: quality.rawValue).first
    }
    func streamQualityOptions(id: Int) async throws -> [AudioQualityOption] {
        try await PlatformCatalogStore.shared.songAudioQualityOptions(id: id)
    }
    func streamQualities(id: Int) async throws -> [AudioQuality] {
        try await PlatformCatalogStore.shared.songAudioQualities(id: id)
    }
}

/// `.favoriteChanges`, by Coda song ID.
@MainActor
protocol PlatformLikes: MusicPlatform {
    func setLiked(id: Int, liked: Bool) async throws
}

extension PlatformFavorites {
    func setLiked(id: Int, liked: Bool) async throws { try await PlatformCatalogStore.shared.like(id: id, liked: liked) }
}

/// Songs by Coda ID, with their current details.
@MainActor
protocol PlatformSongDetails: MusicPlatform {
    func songDetails(ids: [Int]) async throws -> SongDetailPage
}

extension PlatformSongCatalog {
    /// Songs already in the catalog, as tracks.
    func songDetails(ids: [Int]) async throws -> SongDetailPage {
        let store = PlatformCatalogStore.shared
        return .init(songs: try ids.map { try store.register(store.song($0)) }, privileges: nil)
    }
}

/// `.recommendationFeedback` and `.fmFeedback`.
@MainActor
protocol PlatformRecommendationFeedback: MusicPlatform {
    /// Removes a song from the daily picks and returns its replacement.
    func dislikeRecommendedSong(id: Int) async throws -> Track
    /// Tells personal FM not to play the song again.
    func trashFromFM(id: Int) async throws
}

/// `.intelligenceList`: songs like the seed, continuing from a playlist (NetEase 「心动模式」).
@MainActor
protocol PlatformIntelligenceMode: MusicPlatform {
    func intelligenceList(songID: Int, playlistID: Int) async throws -> [Track]
}

/// The search page's keyword chips: hot words for an empty field, suggestions otherwise.
@MainActor
protocol PlatformSearchKeywords: MusicPlatform {
    func searchKeywords(for keyword: String, limit: Int) async throws -> [String]
}

/// `.radarPlaylists`: playlists generated for the listener.
@MainActor
protocol PlatformRadarPlaylists: MusicPlatform {
    func radarPlaylists() async throws -> [RadarPlaylist]
}

/// `.profileStatistics`: the account page's counts.
@MainActor
protocol PlatformProfileStatistics: MusicPlatform {
    func profileStatistics(uid: Int) async throws -> ProfileStatistics
}

/// A playlist cover where the playlist's own entry has none. Without it, the
/// cover comes from the playlist's detail page.
@MainActor
protocol PlatformPlaylistCovers: MusicPlatform {
    func playlistCover(id: Int) async throws -> String?
}

/// Other names the platform records for an artist (aliases, translated
/// names), used to match lyrics from other sources.
@MainActor
protocol PlatformArtistAliases: MusicPlatform {
    func artistAliases(id: Int) async throws -> [String]
}

extension MusicLibrary {
    static func radarPlaylists() async throws -> [RadarPlaylist] {
        try await capability((any PlatformRadarPlaylists).self).radarPlaylists()
    }

    static func profileStatistics(uid: Int) async throws -> ProfileStatistics {
        try await capability((any PlatformProfileStatistics).self).profileStatistics(uid: uid)
    }

    static func playlistCover(id: Int) async throws -> String? {
        if let owner = await MusicProviderContext.shared.route(for: id) {
            return try await MusicProviderContext.scope(owner) { try await playlistCover(id: id) }
        }
        if let covers = await current as? any PlatformPlaylistCovers { return try await covers.playlistCover(id: id) }
        let detail = try await playlistDetail(id: id).playlist
        return PlaylistCoverSource.firstValid([detail.coverURL, detail.tracks.first?.album.picUrl])
    }

    static func artistAliases(id: Int) async throws -> [String] {
        try await capability((any PlatformArtistAliases).self).artistAliases(id: id)
    }
}


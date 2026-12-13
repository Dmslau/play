import Foundation

/// Coda's one entry point for catalog and library requests. A request that
/// names an ID goes to the platform that owns it (`MusicProviderContext.route`);
/// every request is then answered by the current platform's capability, or
/// rejected as `unsupported` when the platform does not serve it.
extension MusicLibrary {
    /// Runs `request` on the platform that owns `id` when that is not the current one.
    private static func routed<T>(_ id: Int?, _ request: () async throws -> T) async throws -> T {
        if let owner = await MusicProviderContext.shared.route(for: id) {
            return try await MusicProviderContext.scope(owner) { try await request() }
        }
        return try await request()
    }

    // MARK: - Account library

    static func userPlaylists(uid: Int) async throws -> [PlaylistSummary] {
        try await capability((any PlatformLibrary).self).userPlaylists(uid: uid)
    }

    static func likedTrackIDs(uid: Int) async throws -> [Int] {
        try await capability((any PlatformLikedSongs).self).likedTrackIDs(uid: uid)
    }

    /// `playlists` are the account's playlists, already loaded.
    static func likedTrackIDs(uid: Int, among playlists: [PlaylistSummary]) async throws -> [Int] {
        try await capability((any PlatformLikedSongs).self).likedTrackIDs(uid: uid, among: playlists)
    }

    static func likeTrack(id: Int, like: Bool) async throws {
        if let owner = await MusicProviderContext.shared.route(for: id) {
            return try await MusicProviderContext.scope(owner) { try await likeTrack(id: id, like: like) }
        }
        try await capability((any PlatformLikes).self).setLiked(id: id, liked: like)
    }

    /// A platform without saved albums has an empty list.
    static func likedAlbums() async throws -> [AlbumSummary] {
        try await (current as? any PlatformAlbumCollection)?.savedAlbums() ?? []
    }

    /// A platform without followed artists has an empty list.
    static func likedArtists() async throws -> [ArtistSummary] {
        try await (current as? any PlatformArtistFollowing)?.followedArtists() ?? []
    }

    static func playRecords(uid: Int, week: Bool) async throws -> [PlayRecordItem] {
        try await capability((any PlatformPlayRanking).self).playRanking(uid: uid, week: week)
    }

    static func recentSongs(limit: Int = 100) async throws -> [RecentSongPlayRecord] {
        try await capability((any PlatformRecentPlays).self).recentSongs(limit: limit)
    }

    // MARK: - Recommendations

    static func personalizedPlaylists(limit: Int = 30) async throws -> [PlaylistSummary] {
        try await capability((any PlatformPlaylistRecommendations).self).playlistRecommendations(limit: limit)
    }

    /// The day's playlists; a platform without them offers its recommendations.
    static func recommendResource() async throws -> [PlaylistSummary] {
        if let daily = await current as? any PlatformDailyPlaylists { return try await daily.dailyPlaylists() }
        return try await personalizedPlaylists(limit: 30)
    }

    /// A platform without separate daily picks offers its recommended songs.
    static func dailyRecommendSongs(afresh: Bool = false) async throws -> [Track] {
        if let daily = await current as? any PlatformDailySongs { return try await daily.dailySongs(afresh: afresh) }
        return try await capability((any PlatformRecommendedSongs).self).recommendedSongs()
    }

    static func dislikeRecommendedSong(id: Int) async throws -> Track {
        try await routed(id) { try await capability((any PlatformRecommendationFeedback).self).dislikeRecommendedSong(id: id) }
    }

    static func personalFM() async throws -> [Track] {
        if let owner = MusicProviderContext.shared.fmProvider, owner != MusicProviderContext.shared.current {
            return try await MusicProviderContext.scope(owner) { try await personalFM() }
        }
        return try await capability((any PlatformPersonalFM).self).personalFM()
    }

    static func fmTrash(id: Int) async throws {
        try await routed(id) { try await capability((any PlatformRecommendationFeedback).self).trashFromFM(id: id) }
    }

    static func intelligenceList(songID: Int, playlistID: Int) async throws -> [Track] {
        try await routed(songID) {
            try await capability((any PlatformIntelligenceMode).self).intelligenceList(songID: songID, playlistID: playlistID)
        }
    }

    static func similarSongs(id: Int, limit: Int = 30) async throws -> [Track] {
        try await routed(id) { try await capability((any PlatformSimilarSongs).self).similarSongs(id: id, limit: limit) }
    }

    static func similarArtists(id: Int) async throws -> [ArtistSummary] {
        try await routed(id) { try await capability((any PlatformSimilarArtists).self).similarArtists(id: id) }
    }

    static func newAlbums(limit: Int = 30, offset: Int = 0) async throws -> [AlbumSummary] {
        try await capability((any PlatformNewAlbums).self).newAlbums(limit: limit, offset: offset)
    }

    static func topArtists(limit: Int = 100) async throws -> [ArtistSummary] {
        try await capability((any PlatformTopArtists).self).topArtists(limit: limit)
    }

    // MARK: - Playlists

    static func playlistDetail(id: Int) async throws -> PlaylistDetailPage {
        try await routed(id) { try await capability((any PlatformPlaylistPages).self).playlistDetail(id: id) }
    }

    static func toplists() async throws -> [ToplistItem] {
        try await capability((any PlatformChartPages).self).toplistItems()
    }

    static func toplistPreviewTracks(id: Int) async throws -> ToplistPreview {
        try await routed(id) { try await capability((any PlatformChartPages).self).toplistPreviewTracks(id: id) }
    }

    /// Playlists by category; a platform without categories offers its
    /// recommendations as 「全部」.
    static func topPlaylists(category: String, order: String = "hot",
                             limit: Int = 50, offset: Int = 0) async throws -> CategoryPlaylistsPage {
        if let categories = await current as? any PlatformCategoryPlaylists {
            return try await categories.categoryPlaylists(category: category, order: order, limit: limit, offset: offset)
        }
        guard ["全部", "推荐歌单"].contains(category) else { throw MusicProviderError.unsupported }
        return .init(playlists: offset == 0 ? try await personalizedPlaylists(limit: limit) : [], total: nil, more: false)
    }

    static func highQualityPlaylists(category: String = "全部", limit: Int = 50,
                                     before: Int = 0) async throws -> HighQualityPlaylistsPage {
        try await capability((any PlatformHighQualityPlaylists).self).highQualityPlaylists(category: category, limit: limit, before: before)
    }

    static func createPlaylist(name: String, isPrivate: Bool) async throws -> Int? {
        try await capability((any PlatformPlaylistEditing).self).createPlaylist(name: name, isPrivate: isPrivate)
    }

    static func deletePlaylist(id: Int) async throws {
        try await routed(id) { try await capability((any PlatformPlaylistEditing).self).deletePlaylist(id: id) }
    }

    static func subscribePlaylist(id: Int, subscribe: Bool) async throws {
        try await routed(id) {
            try await capability((any PlatformPlaylistSubscriptions).self).setPlaylistSubscribed(id: id, subscribed: subscribe)
        }
    }

    /// `op` is "add" or "del".
    static func playlistTracks(op: String, playlistID: Int, trackIDs: [Int]) async throws {
        try await routed(playlistID) {
            guard op == "add" || op == "del" else { throw MusicProviderError.unsupported }
            try await capability((any PlatformPlaylistEditing).self)
                .updatePlaylistTracks(id: playlistID, trackIDs: trackIDs, adding: op == "add")
        }
    }

    // MARK: - Songs

    static func songDetails(ids: [Int]) async throws -> SongDetailPage {
        try await routed(ids.first) { try await capability((any PlatformSongDetails).self).songDetails(ids: ids) }
    }

    static func lyric(id: Int) async throws -> LyricResponse {
        try await routed(id) { try await capability((any PlatformLyricPages).self).lyric(id: id) }
    }

    static func songAudioQualityOptions(id: Int) async throws -> [AudioQualityOption] {
        try await routed(id) { try await capability((any PlatformStreams).self).streamQualityOptions(id: id) }
    }

    static func songAudioQualities(id: Int) async throws -> [AudioQuality] {
        try await routed(id) { try await capability((any PlatformStreams).self).streamQualities(id: id) }
    }

    static func preferredSongURL(id: Int, quality: AudioQuality, alwaysHighest: Bool) async throws -> SongURLData? {
        try await routed(id) {
            try await capability((any PlatformStreams).self).preferredSongURL(id: id, quality: quality, alwaysHighest: alwaysHighest)
        }
    }

    static func songURL(ids: [Int], level: String) async throws -> [SongURLData] {
        try await routed(ids.first) { try await capability((any PlatformStreams).self).songURLs(ids: ids, level: level) }
    }

    // MARK: - Comments

    static func songComments(id: Int, sort: SongCommentSort, offset: Int = 0,
                             before: Double = 0, limit: Int = 20) async throws -> SongCommentsPage {
        try await routed(id) {
            try await capability((any PlatformSongComments).self)
                .songComments(id: id, sort: sort, offset: offset, before: before, limit: limit)
        }
    }

    static func likeSongComment(trackID: Int, commentID: Int, like: Bool) async throws {
        try await routed(trackID) {
            try await capability((any PlatformCommentWriting).self).likeComment(trackID: trackID, commentID: commentID, like: like)
        }
    }

    static func sendSongComment(trackID: Int, content: String, replyingTo commentID: Int? = nil) async throws {
        try await routed(trackID) {
            try await capability((any PlatformCommentWriting).self).sendComment(trackID: trackID, content: content, replyingTo: commentID)
        }
    }

    static func deleteSongComment(trackID: Int, commentID: Int) async throws {
        try await routed(trackID) {
            try await capability((any PlatformCommentWriting).self).deleteComment(trackID: trackID, commentID: commentID)
        }
    }

    // MARK: - Albums and artists

    static func album(id: Int) async throws -> AlbumDetailResponse {
        try await routed(id) { try await capability((any PlatformAlbumReading).self).album(id: id) }
    }

    static func albumDynamic(id: Int) async throws -> AlbumSavedState {
        try await routed(id) { try await capability((any PlatformAlbumCollection).self).albumSavedState(id: id) }
    }

    static func subscribeAlbum(id: Int, subscribe: Bool) async throws {
        try await routed(id) { try await capability((any PlatformAlbumCollection).self).setAlbumSaved(id: id, saved: subscribe) }
    }

    static func artist(id: Int) async throws -> ArtistPage {
        try await routed(id) { try await capability((any PlatformArtistReading).self).artist(id: id) }
    }

    static func artistAlbums(id: Int, limit: Int = 100, offset: Int = 0) async throws -> ArtistAlbumsPage {
        try await routed(id) { try await capability((any PlatformArtistAlbumPages).self).artistAlbums(id: id, limit: limit, offset: offset) }
    }

    static func subscribeArtist(id: Int, subscribe: Bool) async throws {
        try await routed(id) { try await capability((any PlatformArtistFollowing).self).setArtistFollowed(id: id, followed: subscribe) }
    }

    // MARK: - Search

    static func search(_ keywords: String, type: SearchKind,
                       limit: Int = 30, offset: Int = 0) async throws -> SearchPage {
        try await capability((any PlatformSearching).self).search(keywords, kind: type, limit: limit, offset: offset)
    }

    // MARK: - Cloud drive

    static func cloudSongs() async throws -> CloudPage {
        try await capability((any PlatformCloudDrive).self).cloudSongs()
    }

    static func uploadToCloud(fileAt url: URL) async throws {
        try await capability((any PlatformCloudChanges).self).uploadToCloud(fileAt: url)
    }

    /// `cloudSongID` is the drive's own entry ID, which may differ from the matched track's.
    static func deleteFromCloud(_ track: Track, cloudSongID: Int) async throws {
        try await capability((any PlatformCloudChanges).self).deleteFromCloud(track, cloudSongID: cloudSongID)
    }
}

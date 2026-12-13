import Foundation

/// Semantic operations used by the shared music UI. An unavailable operation
/// is hidden or rejected, never silently sent to a different platform.
enum MusicServiceFeature: String, CaseIterable {
    case login, profile, profileStatistics, playRanking
    case recommendedPlaylists, recommendedSongs, personalizedSuggestions, regionalSongs, radarPlaylists
    case dailySongs, recommendationFeedback, personalFM, fmFeedback, intelligenceList, newAlbums, topArtists
    case toplists, toplistSongs, highQualityPlaylists, playlistDetail, songDetails
    case userPlaylists, likedSongs, favoriteChanges, collectionAlbums, collectionArtists
    case searchSongs, searchArtists, searchAlbums, searchPlaylists, searchSuggestions
    case albumDetail, artistDetail, artistAlbums, similarArtists
    case playback, playbackReporting, audioQualities, lyrics, comments, commentChanges
    case playlistCreation, playlistDeletion, playlistTrackAddition, playlistChanges, playlistSubscriptions, recentPlays, cloud, cloudChanges
}

/// The capability contract: each platform registers its endpoints in its own
/// adapter (`<Platform>Platform.descriptor`); this reads them together.
enum MusicServiceCatalog {
    static func endpoint(_ feature: MusicServiceFeature, for provider: MusicProvider) -> PlatformEndpoint? {
        provider.descriptor.endpoints[feature]
    }
}

extension MusicProvider {
    func supports(_ feature: MusicServiceFeature) -> Bool {
        descriptor.endpoints[feature] != nil
    }
    var dailySongsTitle: String { descriptor.dailySongsTitle }
    var playlistSectionTitle: String { descriptor.playlistSectionTitle }
}

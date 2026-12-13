import Foundation

/// The interface operation a platform registers for one feature, as listed in
/// docs/architecture/music-platforms.md.
struct PlatformEndpoint: Sendable, Hashable {
    let endpoint: String
    /// A semantic limitation, rather than presenting an approximation as the
    /// platform's original personalized/realtime/full-library endpoint.
    var note = ""

    init(_ endpoint: String, note: String = "") {
        self.endpoint = endpoint
        self.note = note
    }
}

/// What Coda needs to know about a platform without asking it anything:
/// names, colours, and which features it registers. Readable anywhere.
struct PlatformDescriptor: Sendable {
    let provider: MusicProvider
    let name: String
    let shortName: String
    /// Four related tones from the platform's icon (0xRRGGBB), for its generated mix covers.
    let palette: [UInt32]
    /// The platform's mark on a 24-point grid, as SwiftUI's `Path` description
    /// (`Path(String)`), filled; nil draws Coda's own mark or a letter.
    var glyph: String? = nil
    /// Every feature the platform serves. A feature that is absent is hidden or
    /// rejected, never silently sent to a different platform.
    let endpoints: [MusicServiceFeature: PlatformEndpoint]
    var dailySongsTitle = String(localized: "每日推荐")
    var playlistSectionTitle = String(localized: "我的歌单")
    /// Whether the account's own playlists can be renamed, when the platform
    /// also registers `playlistChanges`.
    var renamesPlaylists = true
    /// The platform's label in the login sheet's platform switcher.
    var loginTabName: String? = nil
    /// The modules the platform puts on the home page, in order.
    var homeModules: [HomeModule] = []
    /// The blocks of the platform's home feed, in loading order.
    var homeFeed: [HomeFeedBlock] = []
    /// The daily songs card's title on the home page, when it differs from `dailySongsTitle`.
    var homeDailyTitle: String? = nil
    /// The platform's official stream source, tried for tracks of other platforms.
    var audioSource: (any AudioSource)? = nil
    /// Its stream source fetches (and decrypts) the whole file per request
    /// (Qishui): given longer to answer, and left out of prefetch.
    var audioSourceFetchesWholeFile = false
    /// When the daily songs change, shown under their title (NetEase: 「每天 6:00 更新」).
    var dailySongsRefreshNote: String? = nil
    /// The continuous recommendation the home page offers a signed-in listener;
    /// nil falls back to personal FM where the platform serves it.
    var homeContinuousMix: HomeContinuousMix? = nil
    /// Followed artists are matched by name too (KuGou credits artists by name).
    var followsArtistsByName = false
    /// How many recently played songs to ask for.
    var recentPlaysLimit = 100
    /// The platform names its own quality tiers instead of the unified names.
    var namesOwnQualityTiers = false
    /// Cloud files without a catalog match are listed by file name.
    var listsUnmatchedCloudFiles = false
    /// A failed comments load offers signing in.
    var commentsNeedLogin = false
    /// A song's menu opens the platform's page of related content (QQ Music's similar songs, versions and playlists).
    var offersSongRelatedPage = false
    /// Changes whenever the platform's login credentials change, even for the
    /// same account (NetEase's cookie fingerprint); nil for a guest. Results
    /// loaded under other credentials are then dropped. Platforms without it
    /// are keyed by account alone.
    var sessionFingerprint: (@Sendable () -> String?)? = nil
    /// Every signed-in account has a liked-songs list, so 「我喜欢的音乐」 shows
    /// before the library loads and the first playlist stands in for an unflagged one.
    var likedSongsAlwaysAvailable = false
    /// The offline scope of files saved without an account; nil is `<platform>:guest`
    /// (NetEase keeps the scope it had before other platforms existed).
    var guestOfflineScope: String? = nil
    /// The account's playlists are loaded in the background after each library
    /// refresh, so they open offline.
    var keepsPlaylistsOffline = false
}

/// One music platform plugged into Coda: it maps its own data into the shared
/// presentation models, and the interface never asks which platform it is.
/// Capabilities are separate protocols (see `PlatformCapabilities.swift`);
/// a platform adopts only those it serves, matching its registered endpoints.
@MainActor
protocol MusicPlatform: PlatformSession {
    nonisolated var descriptor: PlatformDescriptor { get }
}

extension MusicPlatform {
    nonisolated var provider: MusicProvider { descriptor.provider }
}

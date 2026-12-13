import Foundation

// A song's or playlist's handles on the platform it comes from. Shared code
// keeps one reference per item instead of every platform's fields; the
// platform the reference names is the item's source.
//
// Persisted JSON keeps the flat keys older versions write (`qqMid`,
// `kugouHash`, `qishui`, …): see `ProviderSong` and `ProviderPlaylist`'s
// Codable conformances, pinned by `PlatformGoldenTests`.

struct QQTrackReference: Hashable, Sendable {
    /// songmid: playback URLs and lyrics.
    var mid: String?
    /// The audio file's media_mid; differs from `mid` for some songs and wins when requesting a vkey.
    var mediaMid: String?
    var albumMID: String?
    var artists: [ProviderArtist]?
}

struct KugouTrackReference: Hashable, Sendable {
    /// The file hash: playback URLs and lyrics.
    var hash: String?
    var albumAudioID: String?
    /// Account history/CSCC identifier. Search can return AlbumAudioID and
    /// MixSongID together; playback resource handles are not reporting IDs.
    var mixSongID: String?
    var albumID: String?
    var qualityHashes: [String: String]?
    /// Set for songs in the account's KuGou cloud drive.
    var cloud: KugouCloudReference?
}

struct QishuiTrackReference: Codable, Hashable, Sendable {
    let trackID: String
    var albumID: String? = nil
    var artists: [ProviderArtist]? = nil
}

struct QishuiPlaylistReference: Codable, Hashable, Sendable {
    let playlistID: String
    let type: Int
    var radio: QishuiRadioReference? = nil
}

struct QishuiRadioReference: Codable, Hashable, Sendable {
    let flowType: Int
    let triggerInfo: String
}

struct BodianTrackReference: Codable, Hashable, Sendable {
    let musicID: String
    var freeSign: String? = nil
    var albumID: String? = nil
    var artists: [ProviderArtist]? = nil
}

struct BodianPlaylistReference: Codable, Hashable, Sendable {
    let playlistID: String
    /// Bodian's playlist source: 4 public, 5 the account's own lists, 6 album.
    let source: Int
    /// A home-page AI playlist (个性化歌单 / 主题歌单), opened by position.
    var aiIndex: Int? = nil
    var passRecName: String? = nil
    /// A 波波排行榜 chart, whose tracks come from `service/bang/{id}/musics`.
    var isChart: Bool? = nil

    static func ai(index: Int, passRecName: String) -> Self {
        .init(playlistID: "ai:\(index):\(passRecName)", source: 0, aiIndex: index, passRecName: passRecName)
    }
}

enum PlatformTrackReference: Hashable, Sendable {
    case netease
    case qq(QQTrackReference)
    case kugou(KugouTrackReference)
    case qishui(QishuiTrackReference?)
    case bodian(BodianTrackReference?)
    /// A song of any other platform: its plugin's private data, handed back unchanged.
    case plugin(MusicProvider, PluginData)

    var source: ProviderSongSource {
        switch self {
        case .netease: .netease
        case .qq: .qq
        case .kugou: .kugou
        case .qishui: .qishui
        case .bodian: .bodian
        case .plugin(let source, _): source
        }
    }

    /// An empty reference on `source`.
    init(source: ProviderSongSource) {
        switch source {
        case .netease: self = .netease
        case .qq: self = .qq(.init())
        case .kugou: self = .kugou(.init())
        case .qishui: self = .qishui(nil)
        case .bodian: self = .bodian(nil)
        default: self = .plugin(source, [:])
        }
    }

    var pluginData: PluginData? { if case .plugin(_, let data) = self { data } else { nil } }
}

struct QQPlaylistReference: Hashable, Sendable {
    var directoryID: Int?
    var isRadio: Bool?
}

struct KugouPlaylistReference: Hashable, Sendable {
    // Cloud-list IDs belong to an account; public collection IDs identify the source.
    var globalCollectionID: String?
    var createUserID: String?
    var createListID: String?
    var createGID: String?
    /// Sent back unchanged by modify_list, which rewrites every listed field.
    var intro: String?
    var tags: String?
    var sort: Int?
}

enum PlatformPlaylistReference: Hashable, Sendable {
    case netease
    case qq(QQPlaylistReference)
    case kugou(KugouPlaylistReference)
    case qishui(QishuiPlaylistReference?)
    case bodian(BodianPlaylistReference?)
    /// A playlist of any other platform: its plugin's private data.
    case plugin(MusicProvider, PluginData)

    var source: ProviderSongSource {
        switch self {
        case .netease: .netease
        case .qq: .qq
        case .kugou: .kugou
        case .qishui: .qishui
        case .bodian: .bodian
        case .plugin(let source, _): source
        }
    }

    /// An empty reference on `source`.
    init(source: ProviderSongSource) {
        switch source {
        case .netease: self = .netease
        case .qq: self = .qq(.init())
        case .kugou: self = .kugou(.init())
        case .qishui: self = .qishui(nil)
        case .bodian: self = .bodian(nil)
        default: self = .plugin(source, [:])
        }
    }

    var pluginData: PluginData? { if case .plugin(_, let data) = self { data } else { nil } }
}

extension ProviderSong {
    /// The platform's own handle for the song: the basis of its Coda ID.
    var platformHandle: String {
        func first(_ values: String?...) -> String? { values.compactMap { $0 }.first { !$0.isEmpty } }
        switch reference {
        case .netease: return String(id)
        case .qq(let qq): return first(qq.mid) ?? String(id)
        case .kugou(let kugou): return first(kugou.hash?.lowercased(), kugou.albumAudioID) ?? String(id)
        case .qishui(let qishui): return qishui?.trackID ?? String(id)
        case .bodian(let bodian): return bodian?.musicID ?? String(id)
        case .plugin(_, let data): return data[PluginData.handleKey]?.string ?? String(id)
        }
    }
}

/// How a platform's songs enter Coda's catalog.
@MainActor
protocol PlatformSongCatalog: PlatformSongDetails {
    /// Registers the song's artists and album so their pages open.
    func registerReferences(of song: ProviderSong)
    /// The song's artist and album references, starting from its names alone.
    func credits(of song: ProviderSong, names: (artists: [ArtistRef], album: AlbumRef)) -> (artists: [ArtistRef], album: AlbumRef)
}

extension PluginData {
    /// Where a plugin item keeps the plugin's own id for it.
    static let handleKey = "_id"
}

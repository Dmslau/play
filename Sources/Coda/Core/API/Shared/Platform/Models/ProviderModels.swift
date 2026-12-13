// Adapted from XIaodou0416/Beans-Music (MIT); see ThirdPartyNotices/Beans-Music.md.
import Foundation

/// 音质等级。
enum ProviderAudioQuality: String, CaseIterable, Identifiable {
    case standard
    case higher
    case exhigh
    case lossless
    case hires
    /// The surround mix (KuGou 蝰蛇全景声). Raw values match `AudioQuality`.
    case sky
    /// The master tier (KuGou 蝰蛇超清, 96 kHz/24-bit).
    case jymaster

    var id: String { rawValue }

    /// The unified name (`AudioQuality.displayName`); raw values match.
    var displayName: String {
        AudioQuality(rawValue: rawValue)?.displayName ?? rawValue
    }

    /// Tiers above Hi-Res that only some platforms serve.
    var isExtended: Bool { self == .sky || self == .jymaster }

    /// 网易云 songURL 的 level 参数
    var level: String { rawValue }

    /// 当前官方播放音质（默认 Hi-Res；不可用时由各平台接口自行降级）。
    static var current: ProviderAudioQuality {
        let raw = Self.exhigh.rawValue
        return ProviderAudioQuality(rawValue: raw) ?? .hires
    }
}

/// 歌曲来源：发出它的平台。
typealias ProviderSongSource = MusicProvider

struct KugouCloudReference: Hashable, Codable, Sendable {
    let ownerID: String
    let fileID: String
    let audioID: String
    let name: String
    let byteCount: Int64
}

struct ProviderSong: Identifiable, Hashable, Codable, Sendable {
    let id: Int
    let name: String
    let artists: String
    let album: String
    let coverURL: URL?
    let duration: TimeInterval
    /// The song's handles on its platform, which is its source.
    let reference: PlatformTrackReference
    /// 付费/VIP 标记（网易云：0 免费、1 VIP、4 付费单曲；QQ：0 免费、非 0 付费）
    let fee: Int

    /// 歌曲来源
    var source: ProviderSongSource { reference.source }
    var qq: QQTrackReference? { if case .qq(let value) = reference { value } else { nil } }
    var kugou: KugouTrackReference? { if case .kugou(let value) = reference { value } else { nil } }
    var qishui: QishuiTrackReference? { if case .qishui(let value) = reference { value } else { nil } }
    var bodian: BodianTrackReference? { if case .bodian(let value) = reference { value } else { nil } }

    /// 跨平台唯一标识（避免网易云与 QQ 音乐歌曲 id 撞车）
    var identityKey: String {
        switch reference {
        case .qq(let qq): "qq-\(qq.mid ?? String(id))"
        case .qishui(let qishui): "qishui-\(qishui?.trackID ?? String(id))"
        case .bodian(let bodian): "bodian-\(bodian?.musicID ?? String(id))"
        case .kugou: "kugou-\(id)"
        case .netease: "netease-\(id)"
        case .plugin(let source, _): "\(source.rawValue)-\(platformHandle)"
        }
    }

    init(id: Int, name: String, artists: String, album: String, coverURL: URL?, duration: TimeInterval,
         reference: PlatformTrackReference, fee: Int = 0) {
        self.id = id
        self.name = name
        self.artists = artists
        self.album = album
        self.coverURL = coverURL
        self.duration = duration
        self.reference = reference
        self.fee = fee
    }

    /// Builds the reference for `source` from the platform fields given;
    /// fields of other platforms are ignored.
    init(id: Int, name: String, artists: String, album: String, coverURL: URL?, duration: TimeInterval, source: ProviderSongSource = .netease, qqMid: String? = nil, qqMediaMid: String? = nil, qqAlbumMID: String? = nil, qqArtistReferences: [ProviderArtist]? = nil, kugouHash: String? = nil, kugouAlbumAudioId: String? = nil, kugouMixSongID: String? = nil, kugouAlbumId: String? = nil, kugouQualityHashes: [String: String]? = nil, kugouCloud: KugouCloudReference? = nil, qishui: QishuiTrackReference? = nil, bodian: BodianTrackReference? = nil, fee: Int = 0) {
        let reference: PlatformTrackReference = switch source {
        case .netease: .netease
        case .qq: .qq(.init(mid: qqMid, mediaMid: qqMediaMid, albumMID: qqAlbumMID, artists: qqArtistReferences))
        case .kugou: .kugou(.init(hash: kugouHash, albumAudioID: kugouAlbumAudioId, mixSongID: kugouMixSongID,
                                  albumID: kugouAlbumId, qualityHashes: kugouQualityHashes, cloud: kugouCloud))
        case .qishui: .qishui(qishui)
        case .bodian: .bodian(bodian)
        default: .plugin(source, [:])
        }
        self.init(id: id, name: name, artists: artists, album: album, coverURL: coverURL, duration: duration,
                  reference: reference, fee: fee)
    }

    init?(json: [String: Any]) {
        guard let id = json["id"] as? Int else { return nil }
        self.id = id
        name = json["name"] as? String ?? ""
        let artistsArray = json["artists"] as? [[String: Any]] ?? (json["ar"] as? [[String: Any]]) ?? []
        artists = artistsArray.compactMap { $0["name"] as? String }.joined(separator: " / ")
        if let albumDict = json["album"] as? [String: Any] {
            album = albumDict["name"] as? String ?? ""
            let pic = albumDict["picUrl"] as? String ?? (albumDict["blurPicUrl"] as? String ?? "")
            coverURL = pic.isEmpty ? nil : URL(string: pic)
        } else if let al = json["al"] as? [String: Any] {
            album = al["name"] as? String ?? ""
            let pic = al["picUrl"] as? String ?? ""
            coverURL = pic.isEmpty ? nil : URL(string: pic)
        } else {
            album = ""
            coverURL = nil
        }
        let ms = json["duration"] as? Int ?? (json["dt"] as? Int) ?? 0
        duration = Double(ms) / 1000.0
        reference = .netease
        fee = json["fee"] as? Int ?? 0
    }

    /// The same song with another cover.
    func with(coverURL: URL?) -> ProviderSong {
        ProviderSong(id: id, name: name, artists: artists, album: album, coverURL: coverURL, duration: duration,
                     reference: reference, fee: fee)
    }

    // The flat keys older versions read and write.
    private enum CodingKeys: String, CodingKey { case id, name, artists, album, coverURL, duration, source, qqMid, qqMediaMid, qqAlbumMID, qqArtistReferences, kugouHash, kugouAlbumAudioId, kugouMixSongID, kugouAlbumId, kugouQualityHashes, kugouCloud, qishui, bodian, pluginData, fee }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(Int.self, forKey: .id),
            name: try c.decode(String.self, forKey: .name),
            artists: try c.decodeIfPresent(String.self, forKey: .artists) ?? "",
            album: try c.decodeIfPresent(String.self, forKey: .album) ?? "",
            coverURL: try c.decodeIfPresent(URL.self, forKey: .coverURL),
            duration: try c.decodeIfPresent(TimeInterval.self, forKey: .duration) ?? 0,
            source: try c.decodeIfPresent(ProviderSongSource.self, forKey: .source) ?? .netease,
            qqMid: try c.decodeIfPresent(String.self, forKey: .qqMid),
            qqMediaMid: try c.decodeIfPresent(String.self, forKey: .qqMediaMid),
            qqAlbumMID: try c.decodeIfPresent(String.self, forKey: .qqAlbumMID),
            qqArtistReferences: try c.decodeIfPresent([ProviderArtist].self, forKey: .qqArtistReferences),
            kugouHash: try c.decodeIfPresent(String.self, forKey: .kugouHash),
            kugouAlbumAudioId: try c.decodeIfPresent(String.self, forKey: .kugouAlbumAudioId),
            kugouMixSongID: try c.decodeIfPresent(String.self, forKey: .kugouMixSongID),
            kugouAlbumId: try c.decodeIfPresent(String.self, forKey: .kugouAlbumId),
            kugouQualityHashes: try c.decodeIfPresent([String: String].self, forKey: .kugouQualityHashes),
            kugouCloud: try c.decodeIfPresent(KugouCloudReference.self, forKey: .kugouCloud),
            qishui: try c.decodeIfPresent(QishuiTrackReference.self, forKey: .qishui),
            bodian: try c.decodeIfPresent(BodianTrackReference.self, forKey: .bodian),
            fee: try c.decodeIfPresent(Int.self, forKey: .fee) ?? 0)
        if case .plugin(let source, _) = reference {
            self = with(reference: .plugin(source, try c.decodeIfPresent(PluginData.self, forKey: .pluginData) ?? [:]))
        }
    }

    /// The same song with another reference.
    func with(reference: PlatformTrackReference) -> ProviderSong {
        ProviderSong(id: id, name: name, artists: artists, album: album, coverURL: coverURL, duration: duration,
                     reference: reference, fee: fee)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(artists, forKey: .artists)
        try c.encode(album, forKey: .album)
        try c.encodeIfPresent(coverURL, forKey: .coverURL)
        try c.encode(duration, forKey: .duration)
        try c.encode(source, forKey: .source)
        switch reference {
        case .netease: break
        case .qq(let qq):
            try c.encodeIfPresent(qq.mid, forKey: .qqMid)
            try c.encodeIfPresent(qq.mediaMid, forKey: .qqMediaMid)
            try c.encodeIfPresent(qq.albumMID, forKey: .qqAlbumMID)
            try c.encodeIfPresent(qq.artists, forKey: .qqArtistReferences)
        case .kugou(let kugou):
            try c.encodeIfPresent(kugou.hash, forKey: .kugouHash)
            try c.encodeIfPresent(kugou.albumAudioID, forKey: .kugouAlbumAudioId)
            try c.encodeIfPresent(kugou.mixSongID, forKey: .kugouMixSongID)
            try c.encodeIfPresent(kugou.albumID, forKey: .kugouAlbumId)
            try c.encodeIfPresent(kugou.qualityHashes, forKey: .kugouQualityHashes)
            try c.encodeIfPresent(kugou.cloud, forKey: .kugouCloud)
        case .qishui(let qishui): try c.encodeIfPresent(qishui, forKey: .qishui)
        case .bodian(let bodian): try c.encodeIfPresent(bodian, forKey: .bodian)
        case .plugin(_, let data): if !data.isEmpty { try c.encode(data, forKey: .pluginData) }
        }
        try c.encode(fee, forKey: .fee)
    }
}

/// 歌手搜索结果（网易云 / QQ音乐通用）
struct ProviderArtist: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let name: String
    let coverURL: URL?
    let source: ProviderSongSource
}

/// 专辑搜索结果（网易云 / QQ音乐通用）
struct ProviderAlbum: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let name: String
    let artistName: String
    let coverURL: URL?
    let source: ProviderSongSource
    var trackCount: Int?
    var releaseType: String? = nil
    var releaseDateMS: Int? = nil
}

struct ProviderPlaylist: Identifiable, Hashable, Codable, Sendable {
    /// The playlist's handles on its platform, which is its source.
    var reference: PlatformPlaylistReference
    var ownerID: String? = nil
    var isOwned: Bool? = nil
    var isSubscribed: Bool? = nil
    let id: Int
    var name: String
    var coverURL: URL?
    let trackCount: Int
    let creatorName: String
    let specialType: Int

    /// 歌单来源，非网易云歌单用对应接口加载
    var source: ProviderSongSource { reference.source }

    // Setters apply only on the playlist's own platform.
    var qq: QQPlaylistReference? {
        get { if case .qq(let value) = reference { value } else { nil } }
        set { if case .qq = reference, let newValue { reference = .qq(newValue) } }
    }
    var kugou: KugouPlaylistReference? {
        get { if case .kugou(let value) = reference { value } else { nil } }
        set { if case .kugou = reference, let newValue { reference = .kugou(newValue) } }
    }
    var qishui: QishuiPlaylistReference? {
        get { if case .qishui(let value) = reference { value } else { nil } }
        set { if case .qishui = reference { reference = .qishui(newValue) } }
    }
    var bodian: BodianPlaylistReference? {
        get { if case .bodian(let value) = reference { value } else { nil } }
        set { if case .bodian = reference { reference = .bodian(newValue) } }
    }

    init(id: Int, name: String, coverURL: URL?, trackCount: Int = 0, source: ProviderSongSource = .netease) {
        self.id = id
        self.name = name
        self.coverURL = coverURL
        self.trackCount = trackCount
        self.creatorName = ""
        self.specialType = 0
        self.reference = .init(source: source)
    }

    init?(json: [String: Any]) {
        guard let id = json["id"] as? Int else { return nil }
        self.id = id
        name = json["name"] as? String ?? ""
        trackCount = json["trackCount"] as? Int ?? 0
        let pic = json["coverImgUrl"] as? String ?? json["picUrl"] as? String ?? ""
        coverURL = pic.isEmpty ? nil : URL(string: pic)
        creatorName = (json["creator"] as? [String: Any])?["nickname"] as? String ?? ""
        specialType = json["specialType"] as? Int ?? 0
        reference = .netease
    }

    init?(personalizedJSON json: [String: Any]) {
        guard let id = json["id"] as? Int else { return nil }
        self.id = id
        name = json["name"] as? String ?? ""
        trackCount = 0
        let pic = json["picUrl"] as? String ?? ""
        coverURL = pic.isEmpty ? nil : URL(string: pic)
        creatorName = ""
        specialType = json["specialType"] as? Int ?? 0
        reference = .netease
    }

    // The flat keys older versions read and write.
    private enum CodingKeys: String, CodingKey {
        case qqDirectoryID, isQQRadio, qishui, bodian, kugouGlobalCollectionID, kugouCreateUserID, kugouCreateListID,
             kugouCreateGID, kugouIntro, kugouTags, kugouSort, ownerID, isOwned, isSubscribed, id, name, coverURL,
             trackCount, creatorName, specialType, source, pluginData
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        coverURL = try c.decodeIfPresent(URL.self, forKey: .coverURL)
        trackCount = try c.decode(Int.self, forKey: .trackCount)
        creatorName = try c.decode(String.self, forKey: .creatorName)
        specialType = try c.decode(Int.self, forKey: .specialType)
        ownerID = try c.decodeIfPresent(String.self, forKey: .ownerID)
        isOwned = try c.decodeIfPresent(Bool.self, forKey: .isOwned)
        isSubscribed = try c.decodeIfPresent(Bool.self, forKey: .isSubscribed)
        let source = try c.decode(ProviderSongSource.self, forKey: .source)
        switch source {
        case .netease: reference = .netease
        case .qq:
            reference = .qq(.init(directoryID: try c.decodeIfPresent(Int.self, forKey: .qqDirectoryID),
                                  isRadio: try c.decodeIfPresent(Bool.self, forKey: .isQQRadio)))
        case .kugou:
            reference = .kugou(.init(
                globalCollectionID: try c.decodeIfPresent(String.self, forKey: .kugouGlobalCollectionID),
                createUserID: try c.decodeIfPresent(String.self, forKey: .kugouCreateUserID),
                createListID: try c.decodeIfPresent(String.self, forKey: .kugouCreateListID),
                createGID: try c.decodeIfPresent(String.self, forKey: .kugouCreateGID),
                intro: try c.decodeIfPresent(String.self, forKey: .kugouIntro),
                tags: try c.decodeIfPresent(String.self, forKey: .kugouTags),
                sort: try c.decodeIfPresent(Int.self, forKey: .kugouSort)))
        case .qishui: reference = .qishui(try c.decodeIfPresent(QishuiPlaylistReference.self, forKey: .qishui))
        case .bodian: reference = .bodian(try c.decodeIfPresent(BodianPlaylistReference.self, forKey: .bodian))
        default: reference = .plugin(source, try c.decodeIfPresent(PluginData.self, forKey: .pluginData) ?? [:])
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch reference {
        case .netease: break
        case .qq(let qq):
            try c.encodeIfPresent(qq.directoryID, forKey: .qqDirectoryID)
            try c.encodeIfPresent(qq.isRadio, forKey: .isQQRadio)
        case .kugou(let kugou):
            try c.encodeIfPresent(kugou.globalCollectionID, forKey: .kugouGlobalCollectionID)
            try c.encodeIfPresent(kugou.createUserID, forKey: .kugouCreateUserID)
            try c.encodeIfPresent(kugou.createListID, forKey: .kugouCreateListID)
            try c.encodeIfPresent(kugou.createGID, forKey: .kugouCreateGID)
            try c.encodeIfPresent(kugou.intro, forKey: .kugouIntro)
            try c.encodeIfPresent(kugou.tags, forKey: .kugouTags)
            try c.encodeIfPresent(kugou.sort, forKey: .kugouSort)
        case .qishui(let qishui): try c.encodeIfPresent(qishui, forKey: .qishui)
        case .bodian(let bodian): try c.encodeIfPresent(bodian, forKey: .bodian)
        case .plugin(_, let data): if !data.isEmpty { try c.encode(data, forKey: .pluginData) }
        }
        try c.encodeIfPresent(ownerID, forKey: .ownerID)
        try c.encodeIfPresent(isOwned, forKey: .isOwned)
        try c.encodeIfPresent(isSubscribed, forKey: .isSubscribed)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(coverURL, forKey: .coverURL)
        try c.encode(trackCount, forKey: .trackCount)
        try c.encode(creatorName, forKey: .creatorName)
        try c.encode(specialType, forKey: .specialType)
        try c.encode(source, forKey: .source)
    }
}

/// QQ 峰尖榜总览项
struct QQTopInfo: Identifiable, Hashable {
    let id: Int
    let name: String
    let subTitle: String
    let topSongNames: [String]
    let coverURL: URL?
}

/// 酷狗官方排行榜总览项
struct KugouTopInfo: Identifiable, Hashable {
    let id: Int
    let name: String
    let updateFrequency: String
    let coverURL: URL?
}

// MARK: - 歌曲评论

struct ProviderSongComment: Identifiable, Hashable {
    let id: Int
    let content: String
    let nickname: String
    let avatarURL: URL?
    let time: Date
    let likedCount: Int
    let isHot: Bool

    init(id: Int, content: String, nickname: String, avatarURL: URL?, time: Date, likedCount: Int, isHot: Bool = false) {
        self.id = id
        self.content = content
        self.nickname = nickname
        self.avatarURL = avatarURL
        self.time = time
        self.likedCount = likedCount
        self.isHot = isHot
    }

    init?(json: [String: Any], isHot: Bool = false) {
        guard let id = json["commentId"] as? Int else { return nil }
        self.id = id
        content = json["content"] as? String ?? ""
        let user = json["user"] as? [String: Any]
        nickname = user?["nickname"] as? String ?? ""
        let avatar = user?["avatarUrl"] as? String ?? ""
        avatarURL = avatar.isEmpty ? nil : URL(string: avatar)
        let ms = json["time"] as? Int ?? 0
        time = Date(timeIntervalSince1970: Double(ms) / 1000.0)
        likedCount = json["likedCount"] as? Int ?? 0
        self.isHot = isHot
    }
}

struct QQMusicCatalogOption: Identifiable, Hashable {
    let id: Int
    let name: String
}

struct QQMusicRecommendationMode: Identifiable, Hashable {
    let id: String
    let name: String
    let poolID: String?

    /// QQ's own "guess you like" radio, played when no scene pool is chosen.
    static let guessYouLike = Self(id: "guess-you-like", name: String(localized: "猜你喜欢"), poolID: nil)
}

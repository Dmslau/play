import Foundation

/// Converts between the JSON shapes plugins exchange (PluginSDK/coda.d.ts,
/// after folia's Folium source shapes) and Coda's provider models.
///
/// Items a plugin returns are stored as `.plugin(provider, data)`; the
/// plugin's own id is kept under `PluginData.handleKey`, so a song's Track ID
/// is `identifier(provider, "song", id)` as for every platform. Items saved
/// by the Swift platforms Coda used to carry (`.qq`, `.bodian`…) reach the
/// plugin with their old flat fields in `data` (docs/architecture/plugin-system.md §6).
enum PluginModels {
    static let artistsKey = "_artists"
    static let albumKey = "_album"
    static let likedKey = "_liked"
    static let dailyKey = "_daily"
    static let playCountKey = "_playCount"
    static let copywriterKey = "_copywriter"
    static let creatorNameKey = "_creatorName"
    static let creatorAvatarKey = "_creatorAvatar"
    static let kindKey = "_kind"
    /// Lists the account cannot save to its library (generated or AI lists).
    static let fixedKey = "_fixed"

    // MARK: Plugin → Coda

    static func song(_ value: JSONValue, provider: MusicProvider) -> ProviderSong? {
        guard let object = value.object, let id = object["id"]?.string, !id.isEmpty else { return nil }
        var data = object["data"]?.object ?? [:]
        data[PluginData.handleKey] = .string(id)
        let artists = credits(object["artists"] ?? object["artist"])
        if artists.contains(where: { $0.id != nil }) {
            data[artistsKey] = .array(artists.map { ["id": $0.id.map(JSONValue.string) ?? .null, "name": .string($0.name)] })
        }
        var albumName = ""
        switch object["album"] {
        case .string(let name): albumName = name
        case .object(let album):
            albumName = album["name"]?.string ?? album["title"]?.string ?? ""
            if let albumID = album["id"]?.string, !albumID.isEmpty { data[albumKey] = ["id": .string(albumID), "name": .string(albumName)] }
        default: break
        }
        let fee = object["fee"]?.int ?? (object["vip"]?.bool == true ? 1 : 0)
        if let kind = object["kind"]?.string, !kind.isEmpty { data[kindKey] = .string(kind) }
        return ProviderSong(
            id: Int(id) ?? 0, name: object["title"]?.string ?? object["name"]?.string ?? "",
            artists: artists.map(\.name).joined(separator: " / "), album: albumName,
            coverURL: url(object["coverUrl"]), duration: (object["durationMs"]?.double ?? 0) / 1000,
            reference: .plugin(provider, data), fee: fee)
    }

    static func songs(_ value: JSONValue?, provider: MusicProvider) -> [ProviderSong] {
        items(value).compactMap { song($0, provider: provider) }
    }

    static func playlist(_ value: JSONValue, provider: MusicProvider) -> ProviderPlaylist? {
        guard let object = value.object, let id = object["id"]?.string, !id.isEmpty else { return nil }
        var data = object["data"]?.object ?? [:]
        data[PluginData.handleKey] = .string(id)
        let type = object["type"]?.string ?? "playlist"
        if type != "playlist" { data[kindKey] = .string(type) }
        if object["isLiked"]?.bool == true { data[likedKey] = true }
        if object["isDaily"]?.bool == true { data[dailyKey] = true }
        if let playCount = object["playCount"]?.int, playCount > 0 { data[playCountKey] = .number(Double(playCount)) }
        if let copywriter = object["copywriter"]?.string, !copywriter.isEmpty { data[copywriterKey] = .string(copywriter) }
        if let creatorName = object["creatorName"]?.string, !creatorName.isEmpty { data[creatorNameKey] = .string(creatorName) }
        if let avatar = url(object["creatorAvatarUrl"]) { data[creatorAvatarKey] = .string(avatar.absoluteString) }
        if object["subscribable"]?.bool == false { data[fixedKey] = true }
        var playlist = ProviderPlaylist(id: Int(id) ?? 0, name: object["title"]?.string ?? object["name"]?.string ?? "",
                                        coverURL: url(object["coverUrl"]), trackCount: object["trackCount"]?.int ?? 0,
                                        source: provider)
        playlist.reference = .plugin(provider, data)
        playlist.ownerID = object["ownerId"]?.string
        playlist.isOwned = object["isOwned"]?.bool
        playlist.isSubscribed = object["isSubscribed"]?.bool
        return playlist
    }

    static func playlists(_ value: JSONValue?, provider: MusicProvider) -> [ProviderPlaylist] {
        items(value).compactMap { playlist($0, provider: provider) }
    }

    static func album(_ value: JSONValue, provider: MusicProvider) -> ProviderAlbum? {
        guard let object = value.object, let id = object["id"]?.string, !id.isEmpty else { return nil }
        let artist: String = switch object["artist"] ?? object["artists"] {
        case .string(let name): name
        case let other?: credits(other).map(\.name).joined(separator: " / ")
        case nil: ""
        }
        return ProviderAlbum(id: id, name: object["title"]?.string ?? object["name"]?.string ?? "", artistName: artist,
                             coverURL: url(object["coverUrl"]), source: provider, trackCount: object["trackCount"]?.int,
                             releaseType: object["releaseType"]?.string, releaseDateMS: object["releaseDate"]?.int)
    }

    static func albums(_ value: JSONValue?, provider: MusicProvider) -> [ProviderAlbum] {
        items(value).compactMap { album($0, provider: provider) }
    }

    static func artist(_ value: JSONValue, provider: MusicProvider) -> ProviderArtist? {
        guard let object = value.object, let id = object["id"]?.string, !id.isEmpty else { return nil }
        return ProviderArtist(id: id, name: object["name"]?.string ?? "", coverURL: url(object["coverUrl"]), source: provider)
    }

    static func artists(_ value: JSONValue?, provider: MusicProvider) -> [ProviderArtist] {
        items(value).compactMap { artist($0, provider: provider) }
    }

    /// A list, or a page's `items`.
    static func items(_ value: JSONValue?) -> [JSONValue] {
        value?.array ?? value?["items"]?.array ?? []
    }

    static func url(_ value: JSONValue?) -> URL? {
        guard let text = value?.string, !text.isEmpty else { return nil }
        return URL(string: text) ?? LXScriptRuntime.url(text)
    }

    private static func credits(_ value: JSONValue?) -> [(id: String?, name: String)] {
        switch value {
        case .string(let text):
            return text.isEmpty ? [] : [(nil, text)]
        case .array(let list):
            return list.compactMap { item in
                if case .string(let name) = item { return (nil, name) }
                guard let name = item["name"]?.string else { return nil }
                let id = item["id"]?.string
                return (id?.isEmpty == false ? id : nil, name)
            }
        case .object:
            return value?["name"]?.string.map { [(value?["id"]?.string, $0)] } ?? []
        default:
            return []
        }
    }

    // MARK: Coda → plugin

    /// A song as the plugin sees it: its own id and data, or for a song the
    /// old Swift platform saved, the platform handle and the saved fields.
    static func json(_ song: ProviderSong) -> JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(song.platformHandle), "title": .string(song.name), "album": .string(song.album),
            "durationMs": .number((song.duration * 1000).rounded()), "fee": .number(Double(song.fee)),
        ]
        object["artists"] = .array(song.artists.components(separatedBy: " / ").filter { !$0.isEmpty }.map { ["name": .string($0)] })
        if let cover = song.coverURL { object["coverUrl"] = .string(cover.absoluteString) }
        object["data"] = .object(data(of: song))
        return .object(object)
    }

    static func data(of song: ProviderSong) -> PluginData {
        if case .plugin(_, let data) = song.reference { return data }
        var fields = legacyFields(song) ?? [:]
        if case .qq = song.reference, song.id > 0 { fields["qqSongId"] = .number(Double(song.id)) }
        return fields
    }

    static func json(_ playlist: ProviderPlaylist) -> JSONValue {
        var object: [String: JSONValue] = ["title": .string(playlist.name), "trackCount": .number(Double(playlist.trackCount))]
        if let cover = playlist.coverURL { object["coverUrl"] = .string(cover.absoluteString) }
        if let owner = playlist.ownerID { object["ownerId"] = .string(owner) }
        if let owned = playlist.isOwned { object["isOwned"] = .bool(owned) }
        if let subscribed = playlist.isSubscribed { object["isSubscribed"] = .bool(subscribed) }
        let data: PluginData
        if case .plugin(_, let own) = playlist.reference { data = own } else { data = legacyFields(playlist) ?? [:] }
        object["id"] = data[PluginData.handleKey] ?? .string(playlist.bodian?.playlistID ?? playlist.qishui?.playlistID ?? String(playlist.id))
        if data[likedKey]?.bool == true { object["isLiked"] = true }
        object["type"] = data[kindKey] ?? (playlist.qq?.isRadio == true ? "radio" : "playlist")
        object["data"] = .object(data)
        return .object(object)
    }

    static func json(_ album: ProviderAlbum) -> JSONValue {
        var object: [String: JSONValue] = ["id": .string(album.id), "title": .string(album.name), "artist": .string(album.artistName)]
        if let cover = album.coverURL { object["coverUrl"] = .string(cover.absoluteString) }
        return .object(object)
    }

    static func json(_ artist: ProviderArtist) -> JSONValue {
        var object: [String: JSONValue] = ["id": .string(artist.id), "name": .string(artist.name)]
        if let cover = artist.coverURL { object["coverUrl"] = .string(cover.absoluteString) }
        return .object(object)
    }

    /// The flat keys an old platform saved, as JSON, without the common fields.
    private static func legacyFields<T: Encodable>(_ value: T) -> PluginData? {
        guard let data = try? JSONEncoder().encode(value),
              var object = try? JSONDecoder().decode(PluginData.self, from: data) else { return nil }
        for key in ["id", "name", "artists", "album", "coverURL", "duration", "source", "fee", "trackCount", "creatorName", "specialType"] {
            object[key] = nil
        }
        return object
    }

    // MARK: Lyrics

    /// `lyrics@1.getLyrics` → `LyricResponse`. Encrypted QRC / KRC are opened
    /// by `ContentDecryption`; QRC, KRC and lrcx word timing become YRC.
    static func lyrics(_ value: JSONValue) throws -> LyricResponse {
        if value["instrumental"]?.bool == true { return AlternativeLyricsAPI.instrumentalResponse() }
        var lrc = value["lrc"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        var yrc = value["yrc"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        let translation = value["translation"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        let romanization = value["romanization"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        if let main = value["main"], let text = main["text"]?.string, !text.isEmpty {
            let format = (main["format"]?.string ?? "lrc").lowercased()
            let encrypted = main["encrypted"]?.bool == true
            switch format {
            case "qrc":
                let plain = encrypted ? try ContentDecryption.lyrics(.qrc, text) : text
                if AlternativeLyricsAPI.isQQInstrumental(plain) { return AlternativeLyricsAPI.instrumentalResponse() }
                let normalized = QRCLyricNormalizer.normalize(plain)
                if !normalized.isEmpty, LyricsParser.parseYRC(normalized).contains(where: { $0.words?.isEmpty == false }) {
                    yrc = normalized
                    lrc = lrc ?? lrcLines(fromYRC: normalized)
                } else {
                    lrc = lrc ?? plain
                }
            case "krc":
                let plain = encrypted ? try ContentDecryption.lyrics(.krc, text) : text
                var response = try AlternativeLyricsAPI.parseKRC(plain)
                if let translation, response.tlyric == nil { response.tlyric = .init(lyric: translation) }
                return response
            case "lrcx":
                var response = LRCXTiming.lyricResponse(text)
                if let translation, response.tlyric == nil { response.tlyric = .init(lyric: translation) }
                return response
            case "yrc":
                yrc = text
                lrc = lrc ?? lrcLines(fromYRC: text)
            default:
                lrc = text
            }
        }
        if let lrc, AlternativeLyricsAPI.isQQInstrumental(lrc) {
            return AlternativeLyricsAPI.instrumentalResponse()
        }
        guard let lrc, !lrc.isEmpty else {
            return LyricResponse(lrc: nil, tlyric: nil, romalrc: nil, yrc: nil, ytlrc: nil, yromalrc: nil,
                                 lyricUser: nil, transUser: nil, nolyric: true, uncollected: nil)
        }
        return LyricResponse(lrc: .init(lyric: lrc), tlyric: translation.map { .init(lyric: $0) },
                             romalrc: romanization.map { .init(lyric: $0) }, yrc: yrc.map { .init(lyric: $0) },
                             ytlrc: nil, yromalrc: nil, lyricUser: nil, transUser: nil, nolyric: nil, uncollected: nil)
    }

    static func lrcLines(fromYRC yrc: String) -> String {
        LyricsParser.parseYRC(yrc).map { line in
            let milliseconds = Int((line.time * 1000).rounded())
            return String(format: "[%02d:%02d.%03d]%@", milliseconds / 60000, milliseconds / 1000 % 60, milliseconds % 1000, line.text)
        }.joined(separator: "\n")
    }
}

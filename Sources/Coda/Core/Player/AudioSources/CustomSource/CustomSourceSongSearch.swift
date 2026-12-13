import CryptoKit
import Foundation

/// Finds a song on the platforms LX Music scripts serve that Coda has no
/// session pool for: Kuwo (through Bodian, Kuwo's own catalog, anonymously),
/// Migu (through the search LX Music itself uses) and Qishui (anonymously). Each answer, a match
/// or no match, is kept for a while so playback, downloads and the source
/// list search each platform once.
actor CustomSourceSongSearch {
    static let shared = CustomSourceSongSearch()
    private static let lifetime: TimeInterval = 10 * 60

    /// What LX Music's `musicInfo` needs from a platform.
    struct Song: Sendable, Equatable {
        let songmid: String
        var copyrightID: String?
        var albumID: String?
    }

    private struct Key: Hashable {
        let platform: String
        let query: AudioSourceQuery
    }

    private var entries: [Key: (expiry: Date, task: Task<Song?, Error>)] = [:]

    func song(platform: String, query: AudioSourceQuery) async throws -> Song? {
        let key = Key(platform: platform, query: query)
        let now = Date()
        if entries.count > 300 { entries = entries.filter { $0.value.expiry > now } }
        let task: Task<Song?, Error>
        if let entry = entries[key], entry.expiry > now {
            task = entry.task
        } else {
            task = Task {
                switch platform {
                case "kw": return try await Self.kuwo(query)
                case "mg": return try await Self.migu(query)
                case "qs": return try await Self.qishui(query)
                default: return nil
                }
            }
            entries[key] = (now.addingTimeInterval(Self.lifetime), task)
        }
        do {
            return try await task.value
        } catch {
            // Errors are transient; only a definite answer is remembered.
            entries[key] = nil
            throw error
        }
    }

    // MARK: Kuwo

    /// Bodian's catalog IDs are Kuwo's song IDs (`rid`).
    private static func kuwo(_ query: AudioSourceQuery) async throws -> Song? {
        let songs = try await PluginManager.shared.searchSongs(provider: .bodian, keyword: query.keyword, limit: 10)
        let candidates = songs.compactMap { song -> AudioSourceCandidate<String>? in
            let id = song.bodian?.musicID ?? song.platformHandle
            guard !id.isEmpty else { return nil }
            return AudioSourceCandidate(title: song.name, artist: song.artists, album: song.album,
                                    durationMS: Int(song.duration * 1000), payload: id)
        }
        return AudioSourceTrackMatcher.best(query, in: candidates).map { Song(songmid: $0) }
    }

    // MARK: Qishui

    private static func qishui(_ query: AudioSourceQuery) async throws -> Song? {
        let songs = try await PluginManager.shared.searchSongs(provider: .qishui, keyword: query.keyword, limit: 10)
        let candidates = songs.compactMap { song -> AudioSourceCandidate<String>? in
            let id = song.qishui?.trackID ?? song.platformHandle
            guard !id.isEmpty else { return nil }
            return AudioSourceCandidate(title: song.name, artist: song.artists, album: song.album,
                                    durationMS: Int(song.duration * 1000), payload: id)
        }
        return AudioSourceTrackMatcher.best(query, in: candidates).map { Song(songmid: $0) }
    }

    // MARK: Migu

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 10
        return URLSession(configuration: configuration)
    }()

    private static let miguDevice = "963B7AA0D21511ED807EE5846EC87D20"

    /// LX Music's Migu search: the signature is an MD5 over the keyword, two
    /// app constants, the device and the time.
    static func miguSignature(keyword: String, time: String) -> String {
        let text = keyword + "6cdc72a439cef99a3418d2a78aa28c73" + "yyapp2d16148780a1dcc7408e06336b98cfd50" + miguDevice + time
        return Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func migu(_ query: AudioSourceQuery) async throws -> Song? {
        let keyword = query.keyword
        guard !keyword.isEmpty else { return nil }
        var components = URLComponents(string: "https://jadeite.migu.cn/music_search/v3/search/searchAll")!
        components.queryItems = [
            .init(name: "isCorrect", value: "0"), .init(name: "isCopyright", value: "1"),
            .init(name: "searchSwitch", value: #"{"song":1,"album":0,"singer":0,"tagSong":1,"mvSong":0,"bestShow":1,"songlist":0,"lyricSong":0}"#),
            .init(name: "pageSize", value: "10"), .init(name: "text", value: keyword),
            .init(name: "pageNo", value: "1"), .init(name: "sort", value: "0"), .init(name: "sid", value: "USS"),
        ]
        // `URLComponents` leaves `+` and `&` inside values alone; the keyword must not.
        components.percentEncodedQuery = components.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { return nil }
        let time = String(Int(Date().timeIntervalSince1970 * 1000))
        var request = URLRequest(url: url)
        request.setValue("A_music_3.6.1", forHTTPHeaderField: "uiVersion")
        request.setValue(miguDevice, forHTTPHeaderField: "deviceId")
        request.setValue(time, forHTTPHeaderField: "timestamp")
        request.setValue(miguSignature(keyword: keyword, time: time), forHTTPHeaderField: "sign")
        request.setValue("0146921", forHTTPHeaderField: "channel")
        request.setValue("Mozilla/5.0 (Linux; U; Android 11.0.0; zh-cn; MI 11 Build/OPR1.170623.032) AppleWebKit/534.30 (KHTML, like Gecko) Version/4.0 Mobile Safari/534.30",
                         forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AudioSourceMiss.noStream(String(localized: "咪咕音乐搜索失败"))
        }
        guard json["code"] as? String == "000000" else {
            throw AudioSourceMiss.noStream(String(localized: "咪咕音乐搜索失败：\(json["info"] as? String ?? "")"))
        }
        return best(query, in: json)
    }

    /// The best match among Migu's search results, which come as groups.
    static func best(_ query: AudioSourceQuery, in json: [String: Any]) -> Song? {
        let groups = (json["songResultData"] as? [String: Any])?["resultList"] as? [[[String: Any]]] ?? []
        let candidates = groups.flatMap { $0 }.compactMap { item -> AudioSourceCandidate<Song>? in
            guard let songID = text(item["songId"]), let copyrightID = text(item["copyrightId"]) else { return nil }
            let singers = (item["singerList"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            let seconds = (item["duration"] as? NSNumber)?.intValue ?? Int(text(item["duration"]) ?? "") ?? 0
            return AudioSourceCandidate(title: item["name"] as? String ?? "", artist: singers.joined(separator: " / "),
                                    album: item["album"] as? String ?? "", durationMS: seconds * 1000,
                                    payload: Song(songmid: songID, copyrightID: copyrightID, albumID: text(item["albumId"])))
        }
        return AudioSourceTrackMatcher.best(query, in: candidates)
    }

    private static func text(_ value: Any?) -> String? {
        switch value {
        case let value as String: return value.isEmpty ? nil : value
        case let value as NSNumber: return value.stringValue
        default: return nil
        }
    }
}

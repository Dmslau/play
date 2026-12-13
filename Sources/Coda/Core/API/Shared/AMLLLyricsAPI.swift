// AMLL TTML DB (https://github.com/amll-dev/amll-ttml-db, CC0-1.0): curated
// word-timed TTML lyrics keyed by NetEase, QQ Music, Apple Music and Spotify
// ids. The request profile follows MeloX's AMLLLyricsClient; see
// ThirdPartyNotices/AMLL-TTML-DB.md.
import Foundation

enum AMLLLyricsAPI {
    /// Folders of the database, each named by one platform's song id.
    enum Folder: String, CaseIterable {
        case ncm = "ncm-lyrics", qq = "qq-lyrics", appleMusic = "am-lyrics", spotify = "spotify-lyrics"
    }

    /// The AMLL lyrics site mirrors the platform folders and is reachable
    /// without GitHub; jsDelivr and raw GitHub serve the repository itself.
    static let fileBases = [
        "https://amlldb.bikonoo.com/",
        "https://cdn.jsdelivr.net/gh/amll-dev/amll-ttml-db@main/",
        "https://raw.githubusercontent.com/amll-dev/amll-ttml-db/main/",
    ]

    static func candidates(for track: Track) async throws -> [LyricsCandidate] {
        try Task.checkCancellation()
        let index = await AMLLLyricsIndex.shared.entries()
        try Task.checkCancellation()

        let neteaseID = track.provider == .netease && track.id > 0 ? String(track.id) : nil
        let qqMid: String? = {
            if let mid = track.platformSong?.qq?.mid, !mid.isEmpty { return mid }
            guard track.provider == .qq, let song = track.platformSong else { return nil }
            let raw = song.reference.pluginData?["qqMid"]?.string ?? song.platformHandle
            return raw.isEmpty ? nil : raw
        }()

        guard let index else {
            // Without the index only a NetEase id can be asked for directly.
            guard let neteaseID, let ttml = try await file(folder: .ncm, id: neteaseID, bases: [fileBases[0]]),
                  let candidate = candidate(ttml: ttml, id: neteaseID, track: track, matchedByID: true) else { return [] }
            return [candidate]
        }

        // The track's own id in this database names its recording.
        if let own = index.first(where: { entry in
            (neteaseID.map(entry.ncmMusicIDs.contains) ?? false) || (qqMid.map(entry.qqMusicIDs.contains) ?? false)
        }) {
            let path = neteaseID.flatMap { own.ncmMusicIDs.contains($0) ? Folder.ncm.rawValue + "/\($0).ttml" : nil }
                ?? qqMid.map { Folder.qq.rawValue + "/\($0).ttml" } ?? own.path
            if let ttml = try await file(path: path),
               let candidate = candidate(ttml: ttml, id: own.key, track: track, matchedByID: true) {
                return [candidate]
            }
        }

        // Otherwise the same song submitted under another platform's id.
        let matches = await AlternativeLyricsAPI.rankedHits(index, track: track) { entry in
            (entry.musicNames.first ?? "", entry.artists, entry.album, nil)
        }
        var results: [LyricsCandidate] = []
        for entry in matches.prefix(2) {
            try Task.checkCancellation()
            guard let ttml = try? await file(path: entry.path),
                  let candidate = candidate(ttml: ttml, id: entry.key, track: track, matchedByID: false) else { continue }
            results.append(candidate)
        }
        return results
    }

    private static func candidate(ttml: String, id: String, track: Track, matchedByID: Bool) -> LyricsCandidate? {
        guard let root = TTMLDocument.parse(ttml), let response = try? response(root: root, source: ttml) else { return nil }
        let metadata = TTMLDocument.metadata(in: root)
        let title = metadata["musicName"]?.first ?? track.name
        let artists = metadata["artists"] ?? []
        let album = metadata["album"]?.first
        let duration = root.descendants { $0.localName == "body" }.first
            .flatMap { TTMLLyricParser.parseTime($0.attribute("dur")) }
        if matchedByID {
            // A few files carry another song's metadata under a correct-looking
            // id; never let one win automatic priority.
            guard idMatchAgrees(title: metadata["musicName"]?.first, artists: artists, track: track) else { return nil }
            return LyricsCandidate(source: .amll, id: id, title: track.name, artists: track.artists.map(\.name),
                                   album: track.album.name, duration: track.duration, response: response, matchedByID: true)
        }
        let candidate = LyricsCandidate(source: .amll, id: id, title: title, artists: artists.isEmpty ? [""] : artists,
                                        album: album, duration: duration, response: response)
        return LyricsMatching.score(candidate, for: track) == nil ? nil : candidate
    }

    /// Documents without names come from old AMLL versions; the id is the
    /// only signal. With names, the title or an artist has to agree.
    static func idMatchAgrees(title: String?, artists: [String], track: Track) -> Bool {
        func key(_ text: String) -> String {
            RecordingMatcher.normalized(text.replacingOccurrences(
                of: #"[\(（\[【][^\)）\]】]*[\)）\]】]"#, with: "", options: .regularExpression))
        }
        func rough(_ lhs: String, _ rhs: String) -> Bool {
            !lhs.isEmpty && !rhs.isEmpty && (lhs == rhs || lhs.contains(rhs) || rhs.contains(lhs))
        }
        let names = artists.flatMap(RecordingMatcher.credits(in:)).map(key)
        guard title != nil || !names.isEmpty else { return true }
        let titleAgrees = title.map { title in
            rough(RecordingMatcher.normalized(title), RecordingMatcher.normalized(track.name))
                || rough(key(title), key(track.name))
                || (track.alias + track.transNames).contains { rough(key(title), key($0)) }
        } ?? false
        let own = track.artists.map { key($0.name) }
        let artistAgrees = names.isEmpty || own.isEmpty
            || names.contains { name in own.contains { rough(name, $0) } }
        if title == nil { return artistAgrees }
        if names.isEmpty { return titleAgrees }
        return titleAgrees || artistAgrees
    }

    static func response(ttml: String) throws -> LyricResponse {
        guard let root = TTMLDocument.parse(ttml) else { throw AlternativeLyricsAPI.Failure.invalidResponse }
        return try response(root: root, source: ttml)
    }

    /// Keeps the TTML for the timeline parser and derives LRC/YRC text for
    /// consumers that read raw lyrics (sidecars, translations, matching).
    private static func response(root: TTMLNode, source: String) throws -> LyricResponse {
        let lines = TTMLLyricParser.parse(root: root)
        guard !lines.isEmpty else { throw AlternativeLyricsAPI.Failure.noMatch }
        func stamp(_ time: TimeInterval) -> String {
            let milliseconds = max(0, Int((time * 1000).rounded()))
            return String(format: "[%02d:%02d.%03d]", milliseconds / 60000, milliseconds / 1000 % 60, milliseconds % 1000)
        }
        func ms(_ time: TimeInterval) -> Int { max(0, Int((time * 1000).rounded())) }
        let lrc = lines.map { stamp($0.time) + $0.text }.joined(separator: "\n")
        let yrc = lines.filter(\.isSyllableSynced).map { line in
            let words = line.syllables.map { "(\(ms($0.startTime)),\(ms($0.endTime) - ms($0.startTime)),0)\($0.text)" }
            return "[\(ms(line.time)),\(ms(line.duration ?? 0))]" + words.joined()
        }.joined(separator: "\n")
        let translation = lines.compactMap { line in line.translation.map { stamp(line.time) + $0 } }
        let romanization = lines.compactMap { line in line.romanization.map { stamp(line.time) + $0 } }
        let author = TTMLDocument.metadata(in: root)["ttmlAuthorGithubLogin"]?.joined(separator: "、")
        var response = LyricResponse(
            lrc: .init(lyric: lrc),
            tlyric: translation.isEmpty ? nil : .init(lyric: translation.joined(separator: "\n")),
            romalrc: romanization.isEmpty ? nil : .init(lyric: romanization.joined(separator: "\n")),
            yrc: yrc.isEmpty ? nil : .init(lyric: yrc), ytlrc: nil, yromalrc: nil,
            lyricUser: author.map { LyricContributor(nickname: $0) }, transUser: nil, nolyric: nil, uncollected: nil)
        response.ttml = .init(lyric: source)
        return response
    }

    static func file(folder: Folder, id: String, bases: [String] = fileBases) async throws -> String? {
        try await file(path: "\(folder.rawValue)/\(id).ttml", bases: bases)
    }

    /// The first mirror holding the file wins; a missing file on one mirror
    /// may still be on another that synced later.
    static func file(path: String, bases: [String] = fileBases) async throws -> String? {
        for base in bases {
            try Task.checkCancellation()
            guard let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                  let url = URL(string: base + encoded) else { continue }
            var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 10)
            request.httpShouldHandleCookies = false
            request.setValue("Coda/1.0", forHTTPHeaderField: "User-Agent")
            request.setValue("application/ttml+xml, application/xml;q=0.9, text/xml;q=0.8", forHTTPHeaderField: "Accept")
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let text = String(data: data, encoding: .utf8), text.contains("<tt") else { continue }
                return text
            } catch {
                try Task.checkCancellation()
            }
        }
        return nil
    }
}

/// One submission listed in the database's `metadata/raw-lyrics-index.jsonl`.
struct AMLLLyricsIndexEntry: Hashable, Sendable {
    let musicNames: [String]
    let artists: [String]
    let album: String?
    let ncmMusicIDs: [String]
    let qqMusicIDs: [String]
    let appleMusicIDs: [String]
    let spotifyIDs: [String]
    let rawLyricFile: String

    /// The platform folder holds the latest reviewed version of a song; the
    /// raw file is only that one submission.
    var path: String {
        if let id = ncmMusicIDs.first { return "\(AMLLLyricsAPI.Folder.ncm.rawValue)/\(id).ttml" }
        if let id = qqMusicIDs.first { return "\(AMLLLyricsAPI.Folder.qq.rawValue)/\(id).ttml" }
        if let id = appleMusicIDs.first { return "\(AMLLLyricsAPI.Folder.appleMusic.rawValue)/\(id).ttml" }
        if let id = spotifyIDs.first { return "\(AMLLLyricsAPI.Folder.spotify.rawValue)/\(id).ttml" }
        return "raw-lyrics/\(rawLyricFile)"
    }

    var key: String { ncmMusicIDs.first ?? qqMusicIDs.first ?? appleMusicIDs.first ?? spotifyIDs.first ?? rawLyricFile }

    init?(json: [String: Any]) {
        guard let file = json["rawLyricFile"] as? String, !file.isEmpty,
              let pairs = json["metadata"] as? [[Any]] else { return nil }
        var values: [String: [String]] = [:]
        for pair in pairs where pair.count == 2 {
            guard let key = pair[0] as? String, let list = pair[1] as? [String] else { continue }
            values[key] = list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        musicNames = values["musicName"] ?? []
        artists = values["artists"] ?? []
        album = values["album"]?.first
        ncmMusicIDs = values["ncmMusicId"] ?? []
        qqMusicIDs = values["qqMusicId"] ?? []
        appleMusicIDs = values["appleMusicId"] ?? []
        spotifyIDs = values["spotifyId"] ?? []
        rawLyricFile = file
    }

    /// Later lines are resubmissions; only the newest per song is kept.
    static func parse(jsonl: String) -> [AMLLLyricsIndexEntry] {
        var entries: [AMLLLyricsIndexEntry] = []
        var positionByKey: [String: Int] = [:]
        for line in jsonl.split(whereSeparator: \.isNewline) {
            guard let data = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let entry = AMLLLyricsIndexEntry(json: json), !entry.musicNames.isEmpty else { continue }
            if let position = positionByKey[entry.key] {
                entries[position] = entry
            } else {
                positionByKey[entry.key] = entries.count
                entries.append(entry)
            }
        }
        return entries
    }
}

/// The index is a few megabytes; it is refreshed at most daily and kept on
/// disk, and a stale copy still serves when the network fails.
actor AMLLLyricsIndex {
    static let shared = AMLLLyricsIndex()

    static let urls = [
        "https://cdn.jsdelivr.net/gh/amll-dev/amll-ttml-db@main/metadata/raw-lyrics-index.jsonl",
        "https://raw.githubusercontent.com/amll-dev/amll-ttml-db/main/metadata/raw-lyrics-index.jsonl",
    ]
    private static let maxAge: TimeInterval = 24 * 3600
    private static let retryDelay: TimeInterval = 10 * 60

    private var cached: (entries: [AMLLLyricsIndexEntry], date: Date)?
    private var loading: Task<[AMLLLyricsIndexEntry]?, Never>?
    private var lastFailure: Date?

    private var fileURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("AMLL", isDirectory: true)
            .appendingPathComponent("raw-lyrics-index.jsonl")
    }

    func entries() async -> [AMLLLyricsIndexEntry]? {
        if cached == nil, let disk = readDisk() { cached = disk }
        if let cached, Date().timeIntervalSince(cached.date) < Self.maxAge { return cached.entries }
        if let lastFailure, Date().timeIntervalSince(lastFailure) < Self.retryDelay { return cached?.entries }
        if loading == nil {
            loading = Task { await Self.download() }
        }
        let downloaded = await loading?.value
        loading = nil
        guard let downloaded else {
            lastFailure = Date()
            return cached?.entries
        }
        return downloaded
    }

    private func store(_ text: String) -> [AMLLLyricsIndexEntry]? {
        let entries = AMLLLyricsIndexEntry.parse(jsonl: text)
        guard !entries.isEmpty else { return nil }
        cached = (entries, Date())
        if let fileURL {
            try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: fileURL, options: .atomic)
        }
        return entries
    }

    private func readDisk() -> (entries: [AMLLLyricsIndexEntry], date: Date)? {
        guard let fileURL, let data = try? Data(contentsOf: fileURL),
              let date = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        else { return nil }
        let entries = AMLLLyricsIndexEntry.parse(jsonl: String(decoding: data, as: UTF8.self))
        return entries.isEmpty ? nil : (entries, date)
    }

    private static func download() async -> [AMLLLyricsIndexEntry]? {
        for link in urls {
            guard let url = URL(string: link) else { continue }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            request.httpShouldHandleCookies = false
            request.setValue("Coda/1.0", forHTTPHeaderField: "User-Agent")
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { continue }
            if let entries = await shared.store(String(decoding: data, as: UTF8.self)) { return entries }
        }
        return nil
    }
}

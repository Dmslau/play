import CryptoKit
import Foundation
import ImageIO

/// A song's lyrics as they were last found, kept with a download or a cached
/// copy so the song shows them without a network.
struct OfflineLyrics: Codable, Sendable {
    /// The source the listener had chosen for the song (`LyricsSource`),
    /// automatic included.
    var requested: String
    /// The provider the lyrics came from; nil when none had any.
    var source: String?
    var response: LyricResponse?
    /// The providers searched, and whether each had lyrics for the song.
    var checks: [String: Bool] = [:]
    /// Active plugin providers present when this entry was saved.
    var activeProviders: [String]? = nil
    /// Schema version; older entries written before plugin lyrics routing
    /// still render offline and refresh silently when online.
    var version: Int? = nil
    var savedAt: Date

    /// Current schema version for newly stored lyrics.
    static let currentVersion = 2
    /// Found lyrics are asked again after a month; "none found" after a day.
    static let lifetime: TimeInterval = 30 * 24 * 3600
    static let missLifetime: TimeInterval = 24 * 3600

    init(requested: LyricsSource, selection: LyricsSelection?, checks: [LyricsSource: Bool],
         activeProviders: [LyricsSource]? = nil, savedAt: Date = Date()) {
        self.requested = requested.rawValue
        source = selection?.source.rawValue
        response = selection?.response
        self.checks = Dictionary(uniqueKeysWithValues: checks.map { ($0.key.rawValue, $0.value) })
        self.activeProviders = activeProviders?.map(\.rawValue)
        version = Self.currentVersion
        self.savedAt = savedAt
    }

    func isFresh(at now: Date = Date(), activeProviders current: [LyricsSource] = []) -> Bool {
        guard version == Self.currentVersion else { return false }
        guard now.timeIntervalSince(savedAt) < (response == nil ? Self.missLifetime : Self.lifetime) else { return false }
        if !current.isEmpty, requested == LyricsSource.automatic.rawValue {
            let known = Set(activeProviders ?? [])
            if current.contains(where: { !known.contains($0.rawValue) }) { return false }
        }
        return true
    }
}

/// Small track and artwork data stays separate from audio bytes.
actor OfflineMetadataStore {
    static let shared = OfflineMetadataStore(directory: OfflineStore.shared.directory.appendingPathComponent("metadata"))
    nonisolated let directory: URL
    private var lastCleanup = Date.distantPast

    init(directory: URL) { self.directory = directory }

    static func key(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated func folder(_ scope: String) -> URL { directory.appendingPathComponent(Self.key(scope), isDirectory: true) }

    /// Moves display data kept for other accounts into `target`; what
    /// `target` already holds wins.
    func adoptScopes(into target: String) throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let destination = folder(target)
        for source in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])
        where source.lastPathComponent != destination.lastPathComponent
            && (try? source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            for file in try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                let to = destination.appendingPathComponent(file.lastPathComponent)
                if FileManager.default.fileExists(atPath: to.path) { try FileManager.default.removeItem(at: file) }
                else { try FileManager.default.moveItem(at: file, to: to) }
            }
            try FileManager.default.removeItem(at: source)
        }
    }

    func save(track: Track, scope: String) throws {
        try write(JSONEncoder().encode(track), to: folder(scope).appendingPathComponent("track-\(track.id).json"))
    }

    func track(id: Int, scope: String) -> Track? {
        guard let data = try? Data(contentsOf: folder(scope).appendingPathComponent("track-\(id).json")) else { return nil }
        return try? JSONDecoder().decode(Track.self, from: data)
    }

    func saveArtwork(_ data: Data, url: URL, scope: String) throws {
        guard data.count <= 12 * 1024 * 1024,
              let image = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceCreateImageAtIndex(image, 0, nil) != nil else {
            throw OfflineAudioError.invalidResource
        }
        try write(data, to: artworkURL(url, scope: scope))
    }

    func artwork(url: URL, scope: String) -> Data? {
        cachedArtworkData(url: url, scope: scope)
    }

    /// Reads offline artwork off-actor so concurrent ImageCache misses during
    /// fast scrolling never serialize behind OfflineMetadataStore maintenance.
    nonisolated func cachedArtworkData(url: URL, scope: String) -> Data? {
        let file = artworkURL(url, scope: scope)
        if let data = try? Data(contentsOf: file) { return data }
        // Move artwork saved under a track's tiered QQ URL to the shared key,
        // so ImageCache finds it whichever tier a surface asks for.
        let legacy = artworkURL(url, scope: scope, sizeIndependent: false)
        guard legacy != file, let data = try? Data(contentsOf: legacy) else { return nil }
        try? FileManager.default.moveItem(at: legacy, to: file)
        return data
    }

    /// Artwork, and lyrics looked for (found or not).
    func hasDisplayData(track: Track, scope: String) -> Bool {
        let hasArtwork = track.album.picUrl.flatMap(URL.init(string:)).map {
            FileManager.default.fileExists(atPath: artworkURL($0, scope: scope).path)
                || FileManager.default.fileExists(atPath: artworkURL($0, scope: scope, sizeIndependent: false).path)
        } ?? true
        return hasArtwork && hasLyrics(trackID: track.id, scope: scope)
    }

    func hasLyrics(trackID: Int, scope: String) -> Bool {
        FileManager.default.fileExists(atPath: lyricsURL(trackID: trackID, scope: scope).path)
    }

    /// A download's record, artwork and lyrics; what is already kept is not
    /// fetched again.
    func fetchDisplayData(track: Track, scope: String) async {
        guard !Task.isCancelled else { return }
        do { try save(track: track, scope: scope) } catch { return }
        await keepArtwork(track: track, scope: scope)
        await keepLyrics(track: track, scope: scope)
    }

    /// What a song the cache holds needs to show offline like a download: its
    /// record, artwork and lyrics. Each is fetched once.
    func keepPlaybackData(track: Track, scope: String) async {
        try? save(track: track, scope: scope)
        await keepArtwork(track: track, scope: scope)
        await keepLyrics(track: track, scope: scope)
    }

    private func keepArtwork(track: Track, scope: String) async {
        guard !Task.isCancelled, let url = track.album.picUrl.flatMap(URL.init(string:)),
              artwork(url: url, scope: scope) == nil else { return }
        if let (url, data) = await fetchArtwork(track: track), !Task.isCancelled {
            try? saveArtwork(data, url: url, scope: scope)
        }
    }

    // MARK: - Lyrics

    func saveLyrics(_ lyrics: OfflineLyrics, trackID: Int, scope: String) throws {
        try write(JSONEncoder().encode(lyrics), to: lyricsURL(trackID: trackID, scope: scope))
    }

    func lyrics(trackID: Int, scope: String) -> OfflineLyrics? {
        guard let data = try? Data(contentsOf: lyricsURL(trackID: trackID, scope: scope)) else { return nil }
        return try? JSONDecoder().decode(OfflineLyrics.self, from: data)
    }

    /// Looks for lyrics once for a song that has none kept, from the source
    /// the listener chose for it. "None found" is kept too; a failed request
    /// keeps nothing, so a later pass asks again. A few songs at a time, so a
    /// large download does not flood the lyrics providers.
    func keepLyrics(track: Track, scope: String) async {
        guard !Task.isCancelled, lyrics(trackID: track.id, scope: scope) == nil else { return }
        await acquireLyricsSlot()
        defer { releaseLyricsSlot() }
        guard !Task.isCancelled, lyrics(trackID: track.id, scope: scope) == nil else { return }
        let requested = LyricsSource.saved(for: track.id)
        await MainActor.run { PlatformCatalogStore.shared.restore(track) }
        let checks = LyricsSourceChecks()
        let selection: LyricsSelection?
        do {
            selection = try await AlternativeLyricsAPI.resolve(track: track, source: requested,
                                                               onChecked: { await checks.record($0, $1) })
        } catch AlternativeLyricsAPI.Failure.noMatch {
            selection = nil
        } catch {
            return
        }
        guard !Task.isCancelled else { return }
        let activeProviders = await MainActor.run { LyricsSource.activeProviders }
        try? saveLyrics(OfflineLyrics(requested: requested, selection: selection, checks: await checks.values,
                                      activeProviders: activeProviders),
                        trackID: track.id, scope: scope)
    }

    private static let lyricsConcurrency = 2
    private var lyricsInFlight = 0
    private var lyricsWaiting: [CheckedContinuation<Void, Never>] = []

    private func acquireLyricsSlot() async {
        if lyricsInFlight < Self.lyricsConcurrency {
            lyricsInFlight += 1
            return
        }
        await withCheckedContinuation { lyricsWaiting.append($0) }
    }

    private func releaseLyricsSlot() {
        if lyricsWaiting.isEmpty {
            lyricsInFlight -= 1
        } else {
            // The slot passes straight to the next one waiting.
            lyricsWaiting.removeFirst().resume()
        }
    }

    private func lyricsURL(trackID: Int, scope: String) -> URL {
        folder(scope).appendingPathComponent("lyrics-\(trackID).json")
    }

    /// Keep display data for audio, pending downloads and the current queue.
    /// Recent writes get a short grace period for in-flight playback/download setup.
    func pruneUnused(audio: OfflineStore, protectedTracks: [String: Set<Int>], force: Bool = false) async throws {
        let now = Date()
        guard force || now.timeIntervalSince(lastCleanup) >= 300 else { return }
        let previousCleanup = lastCleanup
        lastCleanup = now
        do {
            var kept = try await audio.metadataTrackIDs()
            for (scope, ids) in protectedTracks { kept[scope, default: []].formUnion(ids) }
            var filesToKeep: [String: Set<String>] = [:]
            for (scope, ids) in kept {
                let key = Self.key(scope)
                for id in ids {
                    filesToKeep[key, default: []].formUnion(["track-\(id).json", "lyrics-\(id).json"])
                    if let cover = track(id: id, scope: scope)?.album.picUrl.flatMap(URL.init(string:)) {
                        filesToKeep[key, default: []].formUnion([
                            artworkURL(cover, scope: scope).lastPathComponent,
                            artworkURL(cover, scope: scope, sizeIndependent: false).lastPathComponent,
                        ])
                    }
                }
            }
            guard FileManager.default.fileExists(atPath: directory.path) else { return }
            let folders = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])
            for folder in folders where (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                let protected = filesToKeep[folder.lastPathComponent] ?? []
                for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) {
                    let name = file.lastPathComponent
                    guard !protected.contains(name), ["track-", "lyrics-", "art-"].contains(where: name.hasPrefix),
                          let modified = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                          modified < now.addingTimeInterval(-60) else { continue }
                    try FileManager.default.removeItem(at: file)
                }
                if try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty { try FileManager.default.removeItem(at: folder) }
            }
        } catch {
            lastCleanup = previousCleanup
            throw error
        }
    }

    private func fetchArtwork(track: Track) async -> (URL, Data)? {
        guard let original = track.album.picUrl.flatMap(URL.init(string:)),
              let url = track.album.picUrl?.resizedImageURL(640),
              let (data, response) = try? await URLSession.shared.data(from: url.imageSourceURL),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        return (original, data)
    }

    /// `sizeIndependent: false` is the key artwork saved before QQ tiers were
    /// folded together; it is still read and kept so existing files survive.
    private nonisolated func artworkURL(_ url: URL, scope: String, sizeIndependent: Bool = true) -> URL {
        var components = URLComponents(url: url.imageSourceURL, resolvingAgainstBaseURL: false)
        let queryItems = components?.queryItems?.filter { $0.name != "param" }
        components?.queryItems = queryItems
        if components?.queryItems?.isEmpty == true { components?.queryItems = nil }
        // http/https and thumbnail sizes refer to the same artwork. A track
        // keeps QQ's R300 tier while ImageCache asks for another tier.
        components?.scheme = "https"
        if sizeIndependent, String.isQQImageHost(components?.host?.lowercased() ?? ""), let path = components?.path {
            components?.path = String.qqImageIdentityPath(path)
        }
        return folder(scope).appendingPathComponent("art-\(Self.key(components?.string ?? url.absoluteString))")
    }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        var directory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #endif
    }
}

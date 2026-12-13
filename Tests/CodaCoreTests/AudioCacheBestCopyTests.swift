import Foundation
import Testing
@testable import CodaCore

/// The song cache judged by the tier a file actually serves, never replaced
/// by a worse copy, and trusted for a while when it was the best on offer.
@Suite("Audio cache best copy")
struct AudioCacheBestCopyTests {
    private let strictLossless = QualityRace.Goal(wanted: .lossless, strict: true)

    @Test func aCopyIsJudgedByTheTierItServes() async throws {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        // Asked for Hi-Res, served Hi-Res: a lower slider still takes it.
        try await write(1, requested: "hires", served: "hires", into: cache)
        #expect(try await cache.entry(for: 1, goal: strictLossless) != nil)
        #expect(try await cache.entry(for: 1, goal: QualityRace.Goal(wanted: .exhigh, strict: true)) != nil)
        // A copy below the goal, with nothing else known, does not.
        try await write(2, requested: "lossless", served: "exhigh", into: cache)
        #expect(try await cache.entry(for: 2, goal: strictLossless) == nil)
    }

    /// What the sources lately had for a goal decides whether a local copy
    /// below it still plays without asking them again.
    @Test func theBestOnOfferIsRememberedPerSong() async {
        let memory = BestOfferMemory(fileURL: nil)
        #expect(await memory.floor(trackID: 1, goal: strictLossless) == nil)
        await memory.record(trackID: 1, goal: strictLossless, best: "exhigh")
        let floor = await memory.floor(trackID: 1, goal: strictLossless)
        #expect(floor == AudioCache.rank("exhigh"))
        // A lower goal of the same kind is covered; a higher one or another kind is not.
        #expect(await memory.floor(trackID: 1, goal: QualityRace.Goal(wanted: .exhigh, strict: true)) != nil)
        #expect(await memory.floor(trackID: 1, goal: QualityRace.Goal(wanted: .hires, strict: true)) == nil)
        #expect(await memory.floor(trackID: 1, goal: QualityRace.Goal(wanted: .lossless)) == nil)
        let later = Date().addingTimeInterval(AudioCache.bestLifetime + 60)
        #expect(await memory.floor(trackID: 1, goal: strictLossless, now: later) == nil)
    }

    @Test func theBestOnOfferPlaysForTheSameGoalUntilItGoesStale() async throws {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await write(1, requested: "lossless", served: "exhigh", bestFor: strictLossless, into: cache)
        #expect(try await cache.entry(for: 1, goal: strictLossless) != nil)
        // A lower goal of the same kind is covered; a higher one or another kind is not.
        #expect(try await cache.entry(for: 1, goal: QualityRace.Goal(wanted: .exhigh, strict: true)) != nil)
        #expect(try await cache.entry(for: 1, goal: QualityRace.Goal(wanted: .hires, strict: true)) == nil)
        #expect(try await cache.entry(for: 1, goal: QualityRace.Goal(wanted: .lossless, strict: false)) == nil)
        let later = Date().addingTimeInterval(AudioCache.bestLifetime + 60)
        #expect(try await cache.entry(for: 1, goal: strictLossless, now: later) == nil)
    }

    @Test func aWorseStreamNeverReplacesTheCachedCopy() async throws {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await write(1, requested: "lossless", served: "lossless", into: cache)
        #expect(try await cache.keeps(trackID: 1, served: "exhigh") == false)
        #expect(try await cache.keeps(trackID: 1, served: nil) == false)
        #expect(try await cache.keeps(trackID: 1, served: "lossless"))
        #expect(try await cache.keeps(trackID: 2, served: nil))
        await #expect(throws: AudioCacheError.self) {
            try await cache.beginWrite(trackID: 1, requestedQuality: "lossless", servedQuality: "exhigh",
                                       source: .netease, fileExtension: "mp3", maximumSizeMB: 100)
        }
        #expect(try await cache.storedEntry(for: 1)?.metadata.servedQuality == "lossless")
        // An equal or better one does.
        try await write(1, requested: "hires", served: "hires", into: cache)
        #expect(try await cache.storedEntry(for: 1)?.metadata.servedQuality == "hires")
    }

    /// A fresh resolution that finds only worse streams confirms the cached
    /// copy as the best there is for its goal.
    @Test func aWorseBestConfirmsTheCachedCopy() async throws {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let hires = QualityRace.Goal(wanted: .hires, strict: true)
        try await write(1, requested: "lossless", served: "lossless", into: cache)
        #expect(try await cache.entry(for: 1, goal: hires) == nil)
        _ = try? await cache.beginWrite(trackID: 1, requestedQuality: "hires", servedQuality: "exhigh", source: .netease,
                                        origin: AudioCacheOrigin(bestFor: hires), fileExtension: "mp3", maximumSizeMB: 100)
        #expect(try await cache.entry(for: 1, goal: hires) != nil)
    }

    @Test func theSourceIsRecordedWithTheFile() async throws {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pin = CustomSourcePin(sourceID: "script", sourceName: "脚本", platform: "kw", token: "flac")
        try await write(1, requested: "lossless", served: "lossless", source: .external("自定义音源"),
                        origin: AudioCacheOrigin(sourceID: .custom, pin: pin, bestFor: strictLossless), into: cache)
        let metadata = try #require(try await cache.storedEntry(for: 1)?.metadata)
        #expect(metadata.sourceID == "custom")
        #expect(metadata.pin == pin)
        #expect(metadata.bestFor == strictLossless)
        #expect(metadata.bestCheckedAt != nil)
    }

    @Test func entriesWrittenBeforeTheSourceWasRecordedStillDecode() throws {
        let legacy = Data(#"""
        {"trackID":1,"requestedQuality":"lossless","servedQuality":"lossless","source":{"netease":{}},
         "fileName":"1-x.mp3","byteCount":10,"completedAt":0}
        """#.utf8)
        let metadata = try JSONDecoder().decode(AudioCacheMetadata.self, from: legacy)
        #expect(metadata.pin == nil && metadata.bestFor == nil)
        #expect(AudioCache.satisfies(metadata, goal: strictLossless))
    }

    private func makeCache() -> (AudioCache, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioCacheBestCopyTests-\(UUID().uuidString)", isDirectory: true)
        return (AudioCache(cacheDirectory: directory), directory)
    }

    private func write(_ trackID: Int, requested: String, served: String?, source: AudioCacheSource = .netease,
                       bestFor: QualityRace.Goal? = nil, origin: AudioCacheOrigin? = nil,
                       into cache: AudioCache) async throws {
        let session = try await cache.beginWrite(trackID: trackID, requestedQuality: requested, servedQuality: served,
                                                 source: source, origin: origin ?? AudioCacheOrigin(bestFor: bestFor),
                                                 fileExtension: "mp3", maximumSizeMB: AudioCache.defaultMaximumSizeMB)
        let data = Data(repeating: UInt8(trackID), count: 1_024)
        try data.write(to: session.partialFileURL)
        guard case .retained(_, let lease) = try await cache.commitAndRetain(
            session, byteCount: Int64(data.count), contentType: "audio/mpeg") else {
            Issue.record("The cache did not keep the file")
            return
        }
        try await cache.release(lease)
    }
}

@Suite("Offline lyrics")
struct OfflineLyricsTests {
    @Test func lyricsAreKeptWithTheSongAndCountAsDisplayData() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("OfflineLyricsTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let metadata = OfflineMetadataStore(directory: root)
        let track = try JSONDecoder().decode(Track.self, from: Data(#"{"id":7,"name":"Song","dt":3000}"#.utf8))
        #expect(await metadata.hasDisplayData(track: track, scope: "account") == false)

        let response = try JSONDecoder().decode(LyricResponse.self, from: Data(#"{"lrc":{"lyric":"[00:01.00]Hello"}}"#.utf8))
        let kept = OfflineLyrics(requested: .automatic, selection: LyricsSelection(source: .lrclib, response: response),
                                 checks: [.lrclib: true, .kugou: false])
        try await metadata.saveLyrics(kept, trackID: 7, scope: "account")
        let read = try #require(await metadata.lyrics(trackID: 7, scope: "account"))
        #expect(read.source == "lrclib")
        #expect(read.response?.lrc?.lyric == "[00:01.00]Hello")
        #expect(read.checks == ["lrclib": true, "kugou": false])
        #expect(await metadata.hasDisplayData(track: track, scope: "account"))
        #expect(await metadata.lyrics(trackID: 7, scope: "other") == nil)
    }

    @Test func noLyricsIsBelievedForADayAndLyricsForAMonth() {
        let now = Date()
        let none = OfflineLyrics(requested: .automatic, selection: nil, checks: [:], savedAt: now.addingTimeInterval(-2 * 24 * 3600))
        #expect(!none.isFresh(at: now))
        #expect(OfflineLyrics(requested: .automatic, selection: nil, checks: [:], savedAt: now).isFresh(at: now))
    }
}

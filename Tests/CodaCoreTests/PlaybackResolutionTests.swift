import Foundation
import Testing
@testable import CodaCore

private struct StubSource: AudioSource {
    let id: AudioSourceID
    var delay: TimeInterval = 0
    let answer: @Sendable () throws -> AudioSourceStream?

    func isAvailable() async -> Bool { true }
    func isSignedIn() async -> Bool { false }
    func qualityOptions(_ query: AudioSourceQuery) async throws -> [AudioQualityOption] { [] }
    func resolve(_ query: AudioSourceQuery, quality: AudioQuality) async throws -> AudioSourceStream? {
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        return try answer()
    }
}

@Suite("Playback resolution")
struct PlaybackResolutionTests {
    /// A custom stream that will not play only loses its script, platform and
    /// tier, a few times; any other source is dropped at once.
    @Test @MainActor func failedStreamsAreRetriedTheSameWayOnBothPlayers() async throws {
        let attempts = StreamAttempts()
        let track = try PlatformCatalogStore.decode(Track.self, ["id": 42, "name": "重试"])
        let pin = CustomSourcePin(sourceID: "s", sourceName: "甲", platform: "tx", token: "flac24bit")
        attempts.resolved([.custom, .qq])
        for _ in 0..<StreamAttempts.customRetryLimit {
            await attempts.streamFailed(.custom, pin: pin, track: track, error: nil)
            #expect(!attempts.excluded.contains(.custom))
            attempts.resolved([.custom])
        }
        await attempts.streamFailed(.custom, pin: pin, track: track, error: nil)
        #expect(attempts.excluded.contains(.custom))
        await attempts.streamFailed(.kugou, pin: nil, track: track, error: nil)
        #expect(attempts.excluded == [.custom, .qq, .kugou])
        attempts.reset()
        #expect(attempts.excluded.isEmpty)
    }

    /// A flaky refusal asks the same script tier once more, as LX Music does;
    /// a second one, or an expired address, rules the tier out.
    @Test @MainActor func aFlakyRefusalIsAskedOnceMore() async throws {
        let attempts = StreamAttempts()
        let track = try PlatformCatalogStore.decode(Track.self, ["id": 43, "name": "再问"])
        let query = AudioSourceQuery(track: track)
        let pin = CustomSourcePin(sourceID: "flaky", sourceName: "甲", platform: "kw", token: "atmos")
        let refused = AudioPlayerError.networkError(.badStatus(400))
        #expect(StreamAttempts.asksAgain(refused))
        #expect(!StreamAttempts.asksAgain(AudioPlayerError.networkError(.badStatus(403))))
        await attempts.streamFailed(.custom, pin: pin, track: track, error: refused)
        #expect(!CustomSourceResults.shared.hasFailedPlaying(query, pin))
        await attempts.streamFailed(.custom, pin: pin, track: track, error: refused)
        #expect(CustomSourceResults.shared.hasFailedPlaying(query, pin))
    }

    /// A stream the parser cannot read is downloaded whole; a dead server is not.
    @Test func onlyUnreadableStreamsAreDownloadedWhole() {
        #expect(StreamAttempts.playsAsWholeFile(AudioPlayerError.streamParseBytesFailure(.invalidFile)))
        #expect(!StreamAttempts.playsAsWholeFile(AudioPlayerError.networkError(.badStatus(403))))
        #expect(!StreamAttempts.playsAsWholeFile(URLError(.timedOut)))
        #expect(!StreamAttempts.playsAsWholeFile(nil))
    }

    @Test func wholeFilesAreNamedForWhatTheyAre() {
        #expect(WholeFileDownload.fileExtension(header: Data("fLaC\0\0\0\"".utf8)) == "flac")
        #expect(WholeFileDownload.fileExtension(header: Data([0, 0, 0, 0x20]) + Data("ftypM4A ".utf8)) == "m4a")
        #expect(WholeFileDownload.fileExtension(header: Data("ID3\u{3}".utf8)) == "mp3")
        #expect(WholeFileDownload.fileExtension(header: Data([0xFF, 0xFB, 0x90])) == "mp3")
        #expect(WholeFileDownload.fileExtension(header: Data([0xFF, 0xF1, 0x50])) == "aac")
        #expect(WholeFileDownload.fileExtension(header: Data("<html>".utf8)) == nil)
    }

    /// Named by the bytes, not by the server: an ID3 tag in front of FLAC
    /// (QQ Music) still reads as FLAC, for playback and for downloads alike.
    @Test func aTaggedFLACIsStillFLAC() throws {
        let tag = Data("ID3".utf8) + Data([4, 0, 0, 0, 0, 0, 20]) + Data(count: 20)
        let flac = Data("fLaC".utf8) + Data([0, 0, 0, 34]) + Data(count: 34)
        #expect(AudioContainer.sniff(tag + flac) == .flac)
        #expect(AudioContainer.sniff(tag + Data([0xFF, 0xFB, 0x90, 0])) == .mp3)
        #expect(AudioContainer.sniff(Data("{\"code\":403}".utf8)) == nil)
        #expect(CustomSourceDownload.format(header: flac) == .flac)
        #expect(CustomSourceDownload.format(header: Data("OggS".utf8)) == .ogg)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try (tag + flac).write(to: file)
        #expect(WholeFileDownload.fileExtension(header: try WholeFileDownload.audioHeader(of: file)) == "flac")
    }

    @MainActor @Test func onlyEnabledPlatformsAreAsked() async {
        await TestPlatformRegistry.withDefaults {
            let saved = AudioSourceResolver.enabledPlatforms
            defer { AudioSourceResolver.enabledPlatforms = saved }
            AudioSourceResolver.enabledPlatforms = { [.qq, .netease] }
            let query = AudioSourceQuery(origin: .netease, title: "歌", artists: ["歌手"], album: "", durationMS: 200_000)
            let ids = await AudioSourceResolver.platformCandidates(query, excluding: [.custom]).map(\.id)
            // The song's own platform is asked as the official answer, not here.
            #expect(ids == [.qq])
        }
    }

    /// Qishui fetches a whole file per request, so it has longer to answer.
    @MainActor @Test func qishuiHasLongerToAnswer() {
        TestPlatformRegistry.withDefaults {
            #expect(AudioSourceResolver.timeout(for: .qishui) == AudioSourceResolver.qishuiTimeout)
            #expect(AudioSourceResolver.timeout(for: .qq) == AudioSourceResolver.sourceTimeout)
        }
    }

    @MainActor @Test func platformMissesAreRememberedAndImportedOnesAreNot() async {
        await TestPlatformRegistry.withDefaults {
            let query = Self.query("记忆-\(UUID().uuidString)")
            _ = await AudioSourceResolver.attempt(StubSource(id: .netease) { nil }, query: query, quality: .exhigh, timeout: 5)
            _ = await AudioSourceResolver.attempt(StubSource(id: .custom) { nil }, query: query, quality: .exhigh, timeout: 5)
            _ = await AudioSourceResolver.attempt(StubSource(id: .qq) { throw URLError(.timedOut) }, query: query,
                                              quality: .exhigh, timeout: 5)
            #expect(await AudioSourceFailureMemory.shared.reason(.netease, query) != nil)
            #expect(await AudioSourceFailureMemory.shared.reason(.custom, query) == nil)
            // A transient error is not a miss.
            #expect(await AudioSourceFailureMemory.shared.reason(.qq, query) == nil)
        }
    }

    private static func query(_ title: String) -> AudioSourceQuery {
        AudioSourceQuery(origin: .bodian, title: title, artists: ["歌手"], album: "", durationMS: 200_000)
    }
    private static func stream(_ host: String) -> AudioSourceStream {
        AudioSourceStream(url: URL(string: "https://\(host)/a.mp3")!, quality: .exhigh)
    }

    private static func stream(_ host: String, _ quality: AudioQuality) -> AudioSourceStream {
        AudioSourceStream(url: URL(string: "https://\(host)/a.mp3")!, quality: quality)
    }

    /// One race entry: a script on a platform that answers after `delay`.
    private static func entry(_ quality: AudioQuality, after delay: TimeInterval = 0)
        -> @Sendable () async -> QualityRace.Answer<AudioQuality> {
        {
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            return .found(quality, quality)
        }
    }

    /// The list order ranks nothing: the first answer at the expected tier plays.
    @Test func theFirstAnswerMeetingTheTierWins() async {
        let (winner, _) = await QualityRace.run([
            Self.entry(.exhigh, after: 0.3),
            Self.entry(.exhigh),
        ], wanted: .exhigh)
        #expect(winner == 1)
    }

    /// Staged: the next entry starts only once the first has failed, and an
    /// entry after a winner is never started.
    @Test func entriesStartOneAtATime() async {
        final class Started: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Set<Int> = []
            func insert(_ index: Int) { lock.lock(); value.insert(index); lock.unlock() }
            var all: Set<Int> { lock.lock(); defer { lock.unlock() }; return value }
        }
        let started = Started()
        let entries: [@Sendable () async -> QualityRace.Answer<AudioQuality>] = [
            { started.insert(0); return .failed("没有", nil) },
            { started.insert(1); return .found(.exhigh, .exhigh) },
            { started.insert(2); return .found(.exhigh, .exhigh) },
        ]
        let (winner, _) = await QualityRace.run(entries, wanted: .exhigh, initial: 1, hedge: nil)
        #expect(winner == 1)
        #expect(started.all == [0, 1])
    }

    /// An encrypted answer at the tier waits briefly for one that plays at
    /// once, and still plays when none comes.
    @Test func aQuickAnswerBeatsAnEncryptedOne() async {
        let slow: @Sendable (AudioQuality) -> Bool = { $0 == .jymaster }
        let (quick, _) = await QualityRace.run([
            { .found(.jymaster, .jymaster) },
            Self.entry(.hires, after: 0.3),
        ], wanted: .hires, initial: 1, hedge: nil, isSlow: slow)
        #expect(quick == 1)
        let clock = ContinuousClock()
        let start = clock.now
        let (fallback, _) = await QualityRace.run([
            { .found(.jymaster, .jymaster) },
            Self.entry(.hires, after: 5),
        ], wanted: .hires, initial: 1, hedge: nil, slowGrace: 0.3, isSlow: slow)
        #expect(fallback == 0)
        #expect(clock.now - start < .seconds(2))
    }

    /// Without an answer for `hedge` seconds, one more entry starts.
    @Test func aSlowEntryIsHedged() async {
        let clock = ContinuousClock()
        let start = clock.now
        let (winner, _) = await QualityRace.run([
            Self.entry(.exhigh, after: 3),
            Self.entry(.exhigh),
        ], wanted: .exhigh, initial: 1, hedge: 0.2)
        #expect(winner == 1)
        #expect(clock.now - start < .seconds(2))
    }

    /// A ready answer below the tier waits for a better one inside the window.
    @Test func aLowerAnswerWaitsForTheExpectedTier() async {
        let (winner, _) = await QualityRace.run([
            Self.entry(.exhigh),
            Self.entry(.lossless, after: 0.2),
        ], wanted: .lossless)
        #expect(winner == 1)
    }

    /// Past the window, the best ready answer plays without waiting longer.
    @Test func theWindowEndsTheWaitForABetterTier() async {
        let started = Date()
        let (winner, _) = await QualityRace.run([
            Self.entry(.lossless, after: 60),
            Self.entry(.exhigh),
        ], wanted: .lossless, window: 0.3)
        #expect(winner == 1)
        #expect(Date().timeIntervalSince(started) < 25)
    }

    /// When every entry has answered below the tier, the best one plays at once.
    @Test func theBestLowerAnswerPlaysOnceAllHaveAnswered() async {
        let started = Date()
        let (winner, _) = await QualityRace.run([
            Self.entry(.standard),
            Self.entry(.exhigh, after: 0.1),
        ], wanted: .hires, window: 30)
        #expect(winner == 1)
        #expect(Date().timeIntervalSince(started) < 10)
    }

    /// Once the lead entries (the platforms) have all answered short of the
    /// tier, the rest get `catchUp` seconds rather than the whole window.
    @Test func theOthersCatchUpRatherThanWaitTheWholeWindow() async {
        let clock = ContinuousClock()
        let start = clock.now
        let (winner, _) = await QualityRace.run([
            Self.entry(.exhigh),
            Self.entry(.lossless, after: 0.1),
            Self.entry(.jymaster, after: 30),
        ], goal: QualityRace.Goal(wanted: .jymaster, strict: true), window: 20,
           catchUp: (lead: 2, seconds: 0.3))
        #expect(winner == 1)
        #expect(clock.now - start < .seconds(3))
    }

    /// A better answer inside the catch-up still beats the platforms'.
    @Test func aBetterAnswerInsideTheCatchUpWins() async {
        let (winner, _) = await QualityRace.run([
            Self.entry(.exhigh),
            Self.entry(.hires, after: 0.2),
        ], goal: QualityRace.Goal(wanted: .jymaster, strict: true), window: 20,
           catchUp: (lead: 1, seconds: 2))
        #expect(winner == 1)
    }

    /// A nested race ends before the race around it, even when that one's
    /// deadline is pulled in after both have started, so its best counts.
    @Test func aNestedRaceEndsBeforeTheOuterOne() async {
        let outer = QualityRace.Deadline(after: 20)
        let clock = ContinuousClock()
        let start = clock.now
        let inner = QualityRace.Deadline(after: 20, within: outer)
        Task {
            try? await Task.sleep(nanoseconds: 100_000_000)
            outer.pull(to: ContinuousClock.now + .milliseconds(400))
        }
        let (winner, _) = await QualityRace.run([
            Self.entry(.exhigh),
            Self.entry(.jymaster, after: 30),
        ], goal: QualityRace.Goal(wanted: .jymaster, strict: true), deadline: inner)
        #expect(winner == 0)
        #expect(clock.now < outer.instant)
        #expect(clock.now - start < .seconds(3))
    }

    /// A deadline moves only earlier.
    @Test func aDeadlineIsNeverPushedOut() {
        let deadline = QualityRace.Deadline(after: 1)
        let first = deadline.instant
        deadline.pull(to: first + .seconds(5))
        #expect(deadline.instant == first)
        deadline.pull(to: first - .milliseconds(500))
        #expect(deadline.instant == first - .milliseconds(500))
    }

    @Test func alwaysHighestIsMetByHighResolution() {
        #expect(QualityRace.meets(.hires, wanted: .jymaster))
        #expect(!QualityRace.meets(.lossless, wanted: .jymaster))
        #expect(!QualityRace.meets(nil, wanted: .standard))
    }

    /// The "母带" stop wants the master tier itself; "最高" takes Hi-Res.
    @Test func theMasterStopNeedsTheMasterTier() {
        let master = QualityRace.Goal(wanted: .jymaster, strict: true)
        #expect(!master.meets(.hires))
        #expect(master.meets(.jymaster))
        #expect(QualityRace.Goal(wanted: .lossless, strict: true).meets(.hires))
        #expect(!QualityRace.Goal(wanted: .exhigh).meets(.higher))
    }

    /// With the spatial mix wanted, it wins at once; without it, the first
    /// answer meeting the tier plays rather than the highest one.
    @Test func theSpatialMixWinsAndOtherwiseTheTierDecides() async {
        let goal = QualityRace.Goal(wanted: .exhigh, spatial: true)
        let late: [@Sendable () async -> QualityRace.Answer<String>] = [
            { .found("exhigh", .exhigh) },
            { try? await Task.sleep(nanoseconds: 100_000_000); return .found("hires", .hires) },
            { try? await Task.sleep(nanoseconds: 200_000_000); return .found("sky", .sky) },
        ]
        let (winner, _) = await QualityRace.run(late, goal: goal, window: 5)
        #expect(winner == 2)
        let none: [@Sendable () async -> QualityRace.Answer<String>] = [
            { .found("standard", .standard) },
            { try? await Task.sleep(nanoseconds: 50_000_000); return .found("exhigh", .exhigh) },
            { try? await Task.sleep(nanoseconds: 100_000_000); return .found("hires", .hires) },
        ]
        let (fallback, _) = await QualityRace.run(none, goal: goal, window: 5)
        #expect(fallback == 1)
    }

    @Test func everyFailureKeepsItsReason() async {
        let query = Self.query("原因-\(UUID().uuidString)")
        func reason(_ source: StubSource) async -> String? {
            guard case .failed(let reason) = await AudioSourceResolver.attempt(source, query: query, quality: .exhigh,
                                                                           timeout: 5) else { return nil }
            return reason
        }
        #expect(await reason(StubSource(id: .custom) { throw AudioSourceMiss.noStream("脚本错误") }) == "脚本错误")
        #expect(await reason(StubSource(id: .custom) { nil }) == AudioSourceMiss.noMatch.localizedDescription)
        #expect(await reason(StubSource(id: .custom) { throw URLError(.timedOut) })
                == PlaybackFailure.describe(URLError(.timedOut)))
        guard case .found(let stream) = await AudioSourceResolver.attempt(
            StubSource(id: .custom) { Self.stream("custom") }, query: query, quality: .exhigh, timeout: 5) else {
            Issue.record("expected a stream"); return
        }
        #expect(stream.url.host == "custom")
    }

    @Test func theDeadlineHoldsForWorkThatIgnoresCancellation() async {
        let started = Date()
        await #expect(throws: AudioSourceResolver.TimeoutError.self) {
            try await AudioSourceResolver.withTimeout(0.2) { () -> Int in
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 40) { continuation.resume() }
                }
                return 1
            }
        }
        #expect(Date().timeIntervalSince(started) < 25)
    }

    @Test func theOfficialAnswerLeadsTheMessage() {
        let failure = PlaybackFailure(platform: "QQ音乐", official: "登录已失效", sources: [
            .init(source: .netease, reason: "没有找到同一首歌"),
        ])
        #expect(failure.lines == [
            "QQ音乐：登录已失效",
            "\(AudioSourceID.netease.displayName)：没有找到同一首歌",
        ])
    }

    @MainActor @Test func theMessageNamesEverySourceOnce() throws {
        TestPlatformRegistry.withDefaults {
            let failure = PlaybackFailure(reason: "没有可用的音源", sources: [
                .init(source: .netease, reason: "没有找到同一首歌"),
                .init(source: .custom, reason: "「甲」请求超时"),
                .init(source: .kugou, reason: "没有找到同一首歌"),
            ])
            #expect(failure.lines == [
                "没有可用的音源",
                "\(AudioSourceID.custom.displayName)：「甲」请求超时",
                "\(AudioSourceID.netease.displayName)、\(AudioSourceID.kugou.displayName)：没有找到同一首歌",
            ])
        }
    }

}

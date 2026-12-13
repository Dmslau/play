import Foundation
import os.log

/// Finds a full-length stream for a track from sources other than its own
/// platform's: the enabled custom sources (each script on each platform, a
/// tier at a time, `CustomAudioSource`) and the other enabled platforms' own
/// interfaces, Qishui among them, all asked at once. The first answer that
/// serves the expected tier wins (`QualityRace`).
enum AudioSourceResolver {
    enum Purpose {
        case playback
        /// Prefetch skips the platforms that fetch a whole file per request
        /// (Qishui): it would download every song twice.
        case prefetch
    }

    /// Why one source could not serve the song.
    struct Failure: Sendable, Equatable {
        let source: AudioSourceID
        let reason: String
    }

    struct Resolution {
        let source: ResolvedAudioSource?
        /// Sources that were tried and failed, plus the one returned.
        let attemptedSources: Set<AudioSourceID>
        /// One entry per source that failed, in the order they are preferred.
        var failures: [Failure] = []
    }

    /// A platform's own interface.
    static let sourceTimeout: TimeInterval = 10
    /// Imported scripts load, search and call their own servers in turn.
    static let importedTimeout: TimeInterval = 25
    /// Qishui fetches and decrypts the whole file before it answers.
    static let qishuiTimeout: TimeInterval = 20

    /// How many winning streams that cannot be decrypted are set aside, one
    /// after another, before the song gives up.
    static let decryptRetryLimit = 3

    private static let log = Logger(subsystem: "wow.caicai.coda", category: "audio-source")
    /// Every platform's own interface, in the platforms' order.
    /// Every served platform's own stream source; read anew as plugins come and go.
    private static var platformSources: [any AudioSource] { MusicProvider.allCases.compactMap { $0.descriptor.audioSource } }
    /// The platforms that fetch a whole file per request.
    private static var wholeFileSources: Set<AudioSourceID> {
        Set(MusicProvider.allCases.compactMap { $0.descriptor.audioSourceFetchesWholeFile ? $0.descriptor.audioSource?.id : nil })
    }

    /// How long one platform has to answer.
    static func timeout(for id: AudioSourceID) -> TimeInterval {
        wholeFileSources.contains(id) ? qishuiTimeout : sourceTimeout
    }

    /// The platforms the user has switched on, signed in or as a guest: the
    /// only ones asked for a stream. Tests replace it.
    nonisolated(unsafe) static var enabledPlatforms: @Sendable () async -> Set<MusicProvider> = {
        await MainActor.run { Set(AggregateMode.shared.browsingProviders) }
    }

    /// The other enabled platforms, asked at once for a track; never the
    /// track's own platform (asked as the official answer) or the custom
    /// sources. Prefetch leaves out the platforms that fetch whole files.
    static func platformCandidates(_ query: AudioSourceQuery, excluding excluded: Set<AudioSourceID>,
                                   purpose: Purpose = .playback) async -> [any AudioSource] {
        let origin = AudioSourceID(platform: query.origin)
        let enabled = await enabledPlatforms()
        var usable: [any AudioSource] = []
        let plugins = await MainActor.run { PluginManager.shared.foreignAudioSources }
        for source in plugins + platformSources where source.id != origin && !excluded.contains(source.id) {
            if purpose == .prefetch, wholeFileSources.contains(source.id) { continue }
            if let platform = source.id.platform, !enabled.contains(platform) { continue }
            if await source.isAvailable() { usable.append(source) }
        }
        return usable
    }

    /// The enabled custom sources alone. An encrypted winner that cannot be
    /// decrypted is set aside and the next one asked.
    static func resolve(
        _ track: Track,
        quality: AudioQuality,
        excluding excluded: Set<AudioSourceID> = []
    ) async -> Resolution {
        let source = CustomAudioSource()
        guard !excluded.contains(source.id), await source.isAvailable() else {
            return Resolution(source: nil, attemptedSources: [])
        }
        let query = AudioSourceQuery(track: track)
        var failures: [Failure] = []
        for _ in 0...decryptRetryLimit {
            let stream: AudioSourceStream
            switch await attempt(source, query: query, quality: quality, timeout: importedTimeout) {
            case .found(let found): stream = found
            case .failed(let reason):
                failures.append(.init(source: source.id, reason: reason))
                return Resolution(source: nil, attemptedSources: [source.id], failures: failures)
            }
            let winner = ResolvedAudioSource(id: source.id, stream: stream)
            do {
                // An encrypted file plays from a decrypted copy.
                return Resolution(source: try await winner.playable(), attemptedSources: [source.id], failures: failures)
            } catch {
                let reason = PlaybackFailure.describe(error)
                failures.append(.init(source: source.id, reason: reason))
                guard !Task.isCancelled, let pin = winner.pin else { break }
                // The next lookup skips this script, platform and tier, so
                // another one plays instead of the song being given up.
                PlaybackDiagnostics.note("  decrypt failed \(pin.sourceName)/\(pin.platform)/\(pin.token): \(reason)")
                await CustomSourceResults.shared.markUnplayable(query, pin)
            }
        }
        return Resolution(source: nil, attemptedSources: [source.id], failures: failures)
    }

    /// One source alone: the custom sources, another platform or Qishui, for
    /// a switch to that source or a tier change on it.
    static func resolve(_ track: Track, source id: AudioSourceID, quality: AudioQuality) async -> Resolution {
        if id == .custom { return await resolve(track, quality: quality) }
        let plugins = await MainActor.run { PluginManager.shared.foreignAudioSources }
        guard let source = (plugins + platformSources).first(where: { $0.id == id }), await source.isAvailable() else {
            return Resolution(source: nil, attemptedSources: [])
        }
        switch await attempt(source, query: AudioSourceQuery(track: track), quality: quality, timeout: timeout(for: id)) {
        case .found(let stream):
            return Resolution(source: ResolvedAudioSource(id: id, stream: stream), attemptedSources: [id])
        case .failed(let reason):
            return Resolution(source: nil, attemptedSources: [id], failures: [.init(source: id, reason: reason)])
        }
    }

    /// The tiers another platform offers for the track, for the source picker.
    /// A platform that refuses this account everything throws `PlaybackRestriction`.
    static func qualityOptions(for track: Track, source id: AudioSourceID) async throws -> [AudioQualityOption] {
        let plugins = await MainActor.run { PluginManager.shared.foreignAudioSources }
        guard let source = (plugins + platformSources).first(where: { $0.id == id }) else { return [] }
        do {
            return AudioQualityOption.unified(try await source.qualityOptions(AudioSourceQuery(track: track)))
        } catch let restriction as PlaybackRestriction {
            throw restriction
        } catch {
            return []
        }
    }

    enum Outcome: Sendable { case found(AudioSourceStream), failed(String) }

    /// One source's answer, with the reason when it has no stream.
    static func attempt(
        _ source: any AudioSource,
        query: AudioSourceQuery,
        quality: AudioQuality,
        timeout: TimeInterval
    ) async -> Outcome {
        // Imported scripts can be edited, replaced or recover at any time.
        let remembers = !source.id.isImported
        if remembers, let reason = await AudioSourceFailureMemory.shared.reason(source.id, query) { return .failed(reason) }
        do {
            let stream = try await withTimeout(timeout) { try await source.resolve(query, quality: quality) }
            guard let stream else { throw AudioSourceMiss.noMatch }
            return .found(stream)
        } catch {
            let reason = PlaybackFailure.describe(error)
            if !Task.isCancelled {
                if remembers, let miss = error as? AudioSourceMiss {
                    await AudioSourceFailureMemory.shared.remember(miss, source: source.id, query)
                }
                log.error("source=\(source.id.rawValue, privacy: .public) operation=resolve error=\(reason, privacy: .public)")
            }
            return .failed(reason)
        }
    }

    struct TimeoutError: LocalizedError {
        var errorDescription: String? { String(localized: "查找超时") }
    }

    /// Returns at the deadline even when the operation ignores cancellation,
    /// e.g. while it waits for a shared script load or search.
    static func withTimeout<T: Sendable>(
        _ seconds: TimeInterval,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let gate = TimeoutGate<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.start(continuation)
                let work = Task {
                    do { gate.finish(.success(try await operation())) }
                    catch { gate.finish(.failure(error)) }
                }
                let timer = Task {
                    try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    gate.finish(.failure(TimeoutError()))
                }
                gate.own([work], timer)
            }
        } onCancel: {
            gate.finish(.failure(CancellationError()))
        }
    }

    private final class TimeoutGate<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var result: Result<T, Error>?
        private var work: [Task<Void, Never>] = []
        private var timer: Task<Void, Error>?

        func start(_ continuation: CheckedContinuation<T, Error>) {
            lock.lock()
            // Cancelled before it began.
            if let result { lock.unlock(); continuation.resume(with: result); return }
            self.continuation = continuation
            lock.unlock()
        }

        func own(_ work: [Task<Void, Never>], _ timer: Task<Void, Error>) {
            lock.lock()
            self.work = work
            self.timer = timer
            let done = result != nil
            lock.unlock()
            if done { work.forEach { $0.cancel() }; timer.cancel() }
        }

        func finish(_ value: Result<T, Error>) {
            lock.lock()
            guard result == nil else { lock.unlock(); return }
            result = value
            let waiting = continuation
            continuation = nil
            let tasks = work
            let timer = timer
            lock.unlock()
            tasks.forEach { $0.cancel() }
            timer?.cancel()
            waiting?.resume(with: value)
        }
    }
}

/// A source's definite answer that it cannot serve the song.
enum AudioSourceMiss: LocalizedError, Equatable {
    /// The platform has no copy of the same recording.
    case noMatch
    /// It has the recording but gave no full stream.
    case noStream(String)

    var errorDescription: String? {
        switch self {
        case .noMatch: return String(localized: "没有找到同一首歌")
        case .noStream(let reason): return reason
        }
    }

    /// Whether the platform has the song rarely changes; whether the account
    /// may play it can change at any moment.
    var lifetime: TimeInterval {
        switch self {
        case .noMatch: return 10 * 60
        case .noStream: return 60
        }
    }
}

/// Remembers, for a while, that a platform has no copy of a song, so skipping
/// back and forth does not search every platform again.
actor AudioSourceFailureMemory {
    static let shared = AudioSourceFailureMemory()

    private struct Key: Hashable {
        let source: AudioSourceID
        let query: AudioSourceQuery
    }

    private var misses: [Key: (reason: String, expiry: Date)] = [:]

    func reason(_ source: AudioSourceID, _ query: AudioSourceQuery) -> String? {
        let key = Key(source: source, query: query)
        guard let miss = misses[key] else { return nil }
        if miss.expiry > Date() { return miss.reason }
        misses[key] = nil
        return nil
    }

    func remember(_ miss: AudioSourceMiss, source: AudioSourceID, _ query: AudioSourceQuery) {
        let now = Date()
        if misses.count > 500 { misses = misses.filter { $0.value.expiry > now } }
        misses[Key(source: source, query: query)] = (PlaybackFailure.describe(miss), now.addingTimeInterval(miss.lifetime))
    }

    func removeAll() {
        misses.removeAll()
    }
}

/// Answers that arrive in any order, judged by the tier they serve: the first
/// one that meets the expected tier wins at once; otherwise the best one
/// (the earliest among equals) once every source has answered or the window
/// has passed, whichever comes first.
///
/// Entries start in the order given, `initial` at first; one more starts
/// when an answer fails or falls short of the goal, or when `hedge` seconds
/// pass without one, so a quota is spent only as far as needed.
///
/// A slow answer (`isSlow`: an encrypted file that has to be downloaded whole
/// before it plays) does not win at once even at the expected tier: for
/// `slowGrace` seconds the race looks on for one that plays straight away.
enum QualityRace {
    /// How long a ready answer below the expected tier waits for a better one.
    static let window: TimeInterval = 6
    /// How long a ready answer that meets the tier waits for the spatial mix.
    static let spatialWindow: TimeInterval = 3
    /// How long a slow answer that meets the goal waits for a quick one.
    static let slowGrace: TimeInterval = 2
    /// How much earlier than the race around it a nested race ends, so its
    /// best answer arrives while the outer race is still waiting.
    static let nestedLead: TimeInterval = 0.2
    /// How often a waiting race looks at its deadline, which may be pulled in.
    static let deadlinePoll: Duration = .milliseconds(100)

    /// When a race stops waiting for a better tier. It can be pulled in, never
    /// pushed out. A race nested in another (the custom sources inside
    /// playback's race) follows the outer one's, `nestedLead` earlier, so the
    /// two never wait for each other's window.
    final class Deadline: @unchecked Sendable {
        private let lock = NSLock()
        private var end: ContinuousClock.Instant
        private let outer: Deadline?
        private let lead: Duration

        init(after seconds: TimeInterval, within outer: Deadline? = nil, lead: TimeInterval = QualityRace.nestedLead) {
            end = ContinuousClock.now + .seconds(max(0, seconds))
            self.outer = outer
            self.lead = .seconds(lead)
        }

        var instant: ContinuousClock.Instant {
            lock.lock()
            let own = end
            lock.unlock()
            guard let outer else { return own }
            return min(own, outer.instant - lead)
        }

        func pull(to instant: ContinuousClock.Instant) {
            lock.lock()
            end = min(end, instant)
            lock.unlock()
        }
    }

    enum Answer<T: Sendable>: Sendable {
        case found(T, AudioQuality?)
        /// The reason, and whatever the source returned that still matters.
        case failed(String, T?)
    }

    /// What a race is after: the slider's tier, whether the master tier must
    /// be the master tier (the "母带" stop) rather than the best on offer (the
    /// "最高" stop, met by high-resolution lossless, where custom sources top
    /// out), and whether the spatial mix is wanted first.
    struct Goal: Sendable, Equatable, Codable {
        var wanted: AudioQuality
        var strict = false
        var spatial = false

        /// Whether an answer that was the best for this goal is also the best
        /// for `other`: the same kind of goal, asking no higher a tier.
        func covers(_ other: Goal) -> Bool {
            strict == other.strict && spatial == other.spatial
                && DownloadSourceSearch.rank(wanted) >= DownloadSourceSearch.rank(other.wanted)
        }

        @MainActor static var current: Goal {
            let settings = SettingsManager.shared
            return Goal(wanted: settings.preferredPlaybackQuality, strict: !settings.alwaysHighestAudioQuality,
                        spatial: settings.preferSpatialAudio)
        }

        /// The tier alone; the spatial mix is judged separately.
        func meetsTier(_ served: AudioQuality?) -> Bool {
            guard let served else { return false }
            let wantedRank = DownloadSourceSearch.rank(wanted)
            let needed = strict ? wantedRank : min(wantedRank, DownloadSourceSearch.rank(.hires))
            return DownloadSourceSearch.rank(served) >= needed
        }

        /// Wins at once: the spatial mix when it is wanted, else the tier.
        func meets(_ served: AudioQuality?) -> Bool {
            spatial ? served == .sky : meetsTier(served)
        }
    }

    static func meets(_ served: AudioQuality?, wanted: AudioQuality) -> Bool {
        Goal(wanted: wanted).meets(served)
    }

    private enum Event<T: Sendable>: Sendable {
        case answered(Int, Answer<T>)
        case windowEnded
        /// No answer came for a while: start one more entry.
        case hedge(Int)
        /// A slow answer has waited long enough for a quick one.
        case graceEnded
    }

    static func run<T: Sendable>(
        _ entries: [@Sendable () async -> Answer<T>],
        wanted: AudioQuality,
        window: TimeInterval = QualityRace.window,
        initial: Int = .max,
        hedge: TimeInterval? = nil,
        slowGrace: TimeInterval = QualityRace.slowGrace,
        isSlow: (@Sendable (T) -> Bool)? = nil
    ) async -> (winner: Int?, answers: [Answer<T>?]) {
        await run(entries, goal: Goal(wanted: wanted), window: window, initial: initial, hedge: hedge,
                  slowGrace: slowGrace, isSlow: isSlow)
    }

    /// When nothing wins at once: the spatial mix if it was wanted and came,
    /// then the first answer meeting the tier, then the highest tier.
    ///
    /// - Parameters:
    ///   - deadline: what the race goes by instead of `window`, when it is
    ///     shared with a race nested in one of the entries.
    ///   - catchUp: once the first `lead` entries have all answered and one
    ///     of them has a stream, the others have at most `seconds` more to
    ///     beat it, rather than the rest of the window.
    static func run<T: Sendable>(
        _ entries: [@Sendable () async -> Answer<T>],
        goal: Goal,
        window: TimeInterval = QualityRace.window,
        deadline shared: Deadline? = nil,
        initial: Int = .max,
        hedge: TimeInterval? = nil,
        catchUp: (lead: Int, seconds: TimeInterval)? = nil,
        slowGrace: TimeInterval = QualityRace.slowGrace,
        isSlow: (@Sendable (T) -> Bool)? = nil
    ) async -> (winner: Int?, answers: [Answer<T>?]) {
        guard !entries.isEmpty else { return (nil, []) }
        let deadline = shared ?? Deadline(after: window)
        return await withTaskGroup(of: Event<T>.self) { group in
            var started = 0
            var hedgeRound = 0
            for index in 0..<min(max(1, initial), entries.count) {
                let entry = entries[index]
                group.addTask { .answered(index, await entry()) }
                started += 1
            }
            if let hedge, started < entries.count {
                let round = hedgeRound
                group.addTask {
                    try? await Task.sleep(nanoseconds: UInt64(max(0, hedge) * 1_000_000_000))
                    return .hedge(round)
                }
            }
            group.addTask {
                // The deadline may be pulled in while the race waits.
                let clock = ContinuousClock()
                while !Task.isCancelled {
                    let left = deadline.instant - clock.now
                    if left <= .zero { break }
                    try? await Task.sleep(for: min(left, QualityRace.deadlinePoll))
                }
                return .windowEnded
            }
            defer { group.cancelAll() }

            var answers: [Answer<T>?] = Array(repeating: nil, count: entries.count)
            var remaining = entries.count
            var best: (index: Int, rank: Int)?
            var windowEnded = false
            var graceStarted = false
            var graceEnded = false
            var leadAnswered = 0
            var caughtUp = false
            for await event in group {
                var startNext = 0
                switch event {
                case .answered(let index, let answer):
                    answers[index] = answer
                    remaining -= 1
                    if let catchUp, index < catchUp.lead { leadAnswered += 1 }
                    if case .found(let value, let served) = answer {
                        let slow = isSlow?(value) == true
                        if goal.meets(served), !slow { return (index, answers) }
                        // Only reached with the spatial mix wanted, or for a
                        // slow answer: one meeting the goal, then the tier,
                        // outranks every other one; a quick one beats a slow
                        // one of the same rank.
                        var rank = goal.meets(served) ? 200 : goal.meetsTier(served) ? 100
                            : (served.map(DownloadSourceSearch.rank) ?? -1) * 2
                        if !slow { rank += 1 }
                        if best == nil || rank > best!.rank { best = (index, rank) }
                        if slow, goal.meets(served), !graceStarted {
                            graceStarted = true
                            group.addTask {
                                try? await Task.sleep(nanoseconds: UInt64(max(0, slowGrace) * 1_000_000_000))
                                return .graceEnded
                            }
                            // Look for a quick one while the slow one waits.
                            startNext += 1
                        }
                    }
                    // A failure or an answer short of the goal: look further.
                    startNext += 1
                case .windowEnded:
                    windowEnded = true
                case .graceEnded:
                    graceEnded = true
                case .hedge(let round):
                    startNext = round == hedgeRound ? 1 : 0
                }
                if graceEnded, let best, best.rank >= 200 { return (best.index, answers) }
                if let catchUp, !caughtUp, best != nil, leadAnswered >= min(catchUp.lead, entries.count) {
                    caughtUp = true
                    deadline.pull(to: ContinuousClock.now + .seconds(max(0, catchUp.seconds)))
                }
                for _ in 0..<startNext where started < entries.count && !(windowEnded && best != nil) {
                    let index = started
                    let entry = entries[index]
                    group.addTask { .answered(index, await entry()) }
                    started += 1
                    hedgeRound += 1
                    if let hedge, started < entries.count {
                        let round = hedgeRound
                        group.addTask {
                            try? await Task.sleep(nanoseconds: UInt64(max(0, hedge) * 1_000_000_000))
                            return .hedge(round)
                        }
                    }
                }
                if let best, windowEnded || remaining == 0 { return (best.index, answers) }
                if remaining == 0 { break }
            }
            return (best?.index, answers)
        }
    }
}

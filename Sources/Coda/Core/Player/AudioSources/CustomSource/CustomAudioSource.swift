import Foundation

/// The user's imported custom sources, as one external source. Every enabled
/// script on every platform it declares is a race entry: the track's own
/// platform with its own song ID, and NetEase, QQ Music, KuGou, Kuwo, Migu
/// and Qishui (which some scripts add) with the song ID Coda finds by search.
///
/// The entries are asked a tier at a time, from the wanted tier down: each
/// round asks every entry that offers the tier (`QualityRace`,
/// `CustomSourceStats`), and answers already known are reused
/// (`CustomSourceResults`).
struct CustomAudioSource: AudioSource {
    let id = AudioSourceID.custom

    /// Platforms Coda can supply a song ID for, in fallback order: every
    /// platform LX Music scripts serve.
    static let searchablePlatforms = ["wy", "tx", "kg", "kw", "mg", "qs"]
    /// Every quality token Coda understands, from lowest to highest, LX
    /// Music's own and the aliases scripts use (`LXQualityToken`).
    static let tokenOrder = LXQualityToken.all.map(\.token)
    /// The LX tokens a step down walks through: the spatial mixes (atmos) are
    /// a different version of the song, asked for only when wanted.
    static let ladder = ["128k", "192k", "320k", "flac", "flac24bit", "hires", "master"]
    /// The spatial mixes, the newer and better known first, tried before the
    /// ladder when the spatial mix is wanted.
    static let spatialTokens = ["atmos_plus", "atmos", "sky", "spatial"]
    /// What a script that lists no tokens is asked for: LX's basic four.
    static let basicTokens = ["128k", "320k", "flac", "flac24bit"]
    /// The browser LX Music presents itself as when it fetches audio; some
    /// audio servers answer browsers only.
    static let lxUserAgent = "Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/69.0.3497.100 Safari/537.36"
    /// Streams below this are previews or placeholders, not the track.
    static let minimumBitrate: Double = 96_000

    func isAvailable() async -> Bool {
        await CustomSourceStore.shared.hasEnabledSources
    }

    func isSignedIn() async -> Bool { false }

    /// The source picker lists each script's results itself (`CustomSourceResults`).
    func qualityOptions(_ query: AudioSourceQuery) async throws -> [AudioQualityOption] { [] }

    /// What went wrong, per script: the first platform tried is the track's own
    /// (or the closest to it), so its answer says the most.
    struct Failure: LocalizedError {
        var reasons: [(script: String, reason: String)]
        var errorDescription: String? {
            reasons.prefix(3).map { "「\($0.script)」\($0.reason)" }.joined(separator: "；")
        }
    }

    /// Asked for the playback preference, the race also follows the
    /// master-tier and spatial settings.
    func resolve(_ query: AudioSourceQuery, quality: AudioQuality) async throws -> AudioSourceStream? {
        let current = await QualityRace.Goal.current
        let goal = current.wanted == quality ? current : QualityRace.Goal(wanted: quality)
        return try await resolve(query, goal: goal, store: .shared)
    }

    /// One script on one platform. It answers in every round its tiers reach.
    struct Entry: Sendable {
        let script: String
        let scriptID: String
        let platform: String
        var label: String { "\(script)/\(platform)" }
    }

    /// Every enabled script on every platform Coda can find the song on, each
    /// a separate entry, most likely first: an address already known that
    /// serves the tier, the one the song last played from, the track's own
    /// platform, then each platform by how often the script found songs there.
    static func entries(_ query: AudioSourceQuery, quality: AudioQuality, spatial: Bool = false,
                        store: CustomSourceStore = .shared) async -> [Entry] {
        let goal = QualityRace.Goal(wanted: quality, spatial: spatial)
        let ranked: [(entry: Entry, score: Double)] = await MainActor.run {
            let results = CustomSourceResults.shared
            let stats = CustomSourceStats.shared
            let last = results.lastChosen(query)
            let everyPlatform = Dictionary(uniqueKeysWithValues: searchablePlatforms.map { ($0, [String]()) })
            return store.enabledSources.flatMap { script in
                // Platforms the script declared last time it loaded, or every one before that.
                let declared = script.capabilities ?? everyPlatform
                return platforms(for: query.origin, declared: declared).map { platform in
                    var score = stats.successRate(script.id, platform: platform) * 10
                    if platform == platforms(for: query.origin, declared: everyPlatform).first { score += 20 }
                    if last?.sourceID == script.id, last?.platform == platform { score += 50 }
                    let known = tokenOrder.compactMap { token -> AudioSourceStream? in
                        let pin = CustomSourcePin(sourceID: script.id, sourceName: script.name, platform: platform, token: token)
                        return results.found(query, pin)?.stream
                    }
                    // A stream that has to be downloaded whole before playing ranks behind an immediate one.
                    if known.contains(where: { goal.meets($0.quality) && !ContentDecryption.requiresWholeFileDecryption($0.url) }) {
                        score += 100
                    } else if !known.isEmpty {
                        score += 30
                    }
                    return (Entry(script: script.name, scriptID: script.id, platform: platform), score)
                }
            }
        }
        // Stable: equal scores keep the list order.
        return ranked.enumerated()
            .sorted { $0.element.score != $1.element.score ? $0.element.score > $1.element.score : $0.offset < $1.offset }
            .map(\.element.entry)
    }

    /// The round a token is asked in, higher first: a spatial mix (when
    /// wanted), the effect version (when wanted), then each tier down the
    /// ladder. Tokens of one tier (hires and flac24bit) share a round.
    static func round(of token: String) -> Int {
        guard let named = LXQualityToken.named(token) else { return 0 }
        switch named.kind {
        case .spatial: return 100
        case .effect: return 90
        case .ladder: return DownloadSourceSearch.rank(named.tier) * 10
        }
    }

    /// What one entry has learned so far in one resolve. Its rounds run one
    /// after another, never at once.
    private final class EntryState: @unchecked Sendable {
        let entry: Entry
        var runtime: LXScriptRuntime?
        /// The tokens to ask, from the wanted tier down.
        var tokens: [String] = []
        var info: [String: Any]?
        var firstError: Error?
        /// An address the server did not answer the check for, used only
        /// when no tier could be checked.
        var unchecked: (AudioSourceStream, String)?
        /// The entry will not answer at any lower tier.
        var done = false

        init(_ entry: Entry) { self.entry = entry }

        var reason: String? {
            firstError.map { "\(CustomAudioSource.platformName(entry.platform)) \(PlaybackFailure.describe($0))" }
        }

        /// Whether a round below `round` still has a tier to ask.
        func asks(below round: Int) -> Bool {
            !done && tokens.contains { CustomAudioSource.round(of: $0) < round }
        }
    }

    /// The rounds for `quality` alone, without the master-tier and spatial settings.
    func resolve(_ query: AudioSourceQuery, quality: AudioQuality, store: CustomSourceStore,
                 window: TimeInterval = QualityRace.window) async throws -> AudioSourceStream? {
        try await resolve(query, goal: QualityRace.Goal(wanted: quality), store: store, window: window)
    }

    /// A tier at a time, from the wanted one down: every script on every
    /// platform that offers the tier is asked for it at once. The first
    /// stream serving the expected tier wins; failing that, the best of the
    /// round, and the next round goes on only while a lower tier could still
    /// beat what was found. Playback asks a whole round at once; prefetch and
    /// background work start its entries a few at a time
    /// (`CustomSourcePriority.staging`).
    ///
    /// - Parameter outer: the deadline of the race this one runs inside;
    ///   this race ends a little before it, so its best answer counts there.
    func resolve(_ query: AudioSourceQuery, goal: QualityRace.Goal, store: CustomSourceStore,
                 window: TimeInterval = QualityRace.window,
                 within outer: QualityRace.Deadline? = nil) async throws -> AudioSourceStream? {
        let entries = await Self.entries(query, quality: goal.wanted, spatial: goal.spatial, store: store)
        guard !entries.isEmpty else { return nil }
        let states = entries.map(EntryState.init)
        await Self.prepare(states, goal: goal, store: store)
        try Task.checkCancellation()
        let priority = CustomSourcePriority.current
        let staging = priority == .user ? (initial: Int.max, hedge: TimeInterval?.none) : priority.staging
        let deadline = QualityRace.Deadline(after: goal.spatial ? min(window, QualityRace.spatialWindow) : window,
                                            within: outer)
        let rounds = Set(states.filter { !$0.done }.flatMap { $0.tokens.map(Self.round(of:)) }).sorted(by: >)
        PlaybackDiagnostics.note("  race \(entries.count) entries, rounds \(rounds): "
            + entries.prefix(4).map(\.label).joined(separator: ", ") + (entries.count > 4 ? ", …" : ""))
        var best: (stream: AudioSourceStream, score: Int)?
        for (index, round) in rounds.enumerated() {
            let active = states.filter { state in !state.done && state.tokens.contains { Self.round(of: $0) == round } }
            guard !active.isEmpty else { continue }
            let runs: [@Sendable () async -> QualityRace.Answer<AudioSourceStream>] = active.map { state in
                { await Self.answer(state, round: round, query: query) }
            }
            let (winner, answers) = await QualityRace.run(runs, goal: goal, deadline: deadline,
                                                          initial: staging.initial, hedge: staging.hedge,
                                                          isSlow: { ContentDecryption.requiresWholeFileDecryption($0.url) })
            try Task.checkCancellation()
            if let winner, case .found(let stream, let served)? = answers[winner] {
                let slow = ContentDecryption.requiresWholeFileDecryption(stream.url)
                let score = Self.score(served, slow: slow, goal: goal)
                if best == nil || score > best!.score { best = (stream, score) }
                if goal.meets(served), !slow { break }
            }
            guard let found = best else { continue }
            // Past the window what was found plays, and a lower round cannot
            // beat a tier at or above its own.
            if goal.meets(found.stream.quality) || ContinuousClock.now >= deadline.instant { break }
            let next = rounds.dropFirst(index + 1).first { next in
                states.contains { state in !state.done && state.tokens.contains { Self.round(of: $0) == next } }
            }
            guard let next else { break }
            if (found.stream.quality.map { DownloadSourceSearch.rank($0) * 10 } ?? -1) >= next { break }
        }
        if let stream = best?.stream {
            if let pin = stream.pin { await CustomSourceResults.shared.choose(query, pin) }
            return stream
        }
        throw Self.failure(states)
    }

    /// How an answer ranks against the other rounds': meeting the goal, then
    /// the tier, then the tier served; a quick one above a slow one.
    private static func score(_ served: AudioQuality?, slow: Bool, goal: QualityRace.Goal) -> Int {
        var score = goal.meets(served) ? 200 : goal.meetsTier(served) ? 100 : (served.map(DownloadSourceSearch.rank) ?? -1) * 2
        if !slow { score += 1 }
        return score
    }

    /// Loads every script once (in parallel) and works out the tiers each
    /// entry asks; a script that fails to load, or a platform it does not
    /// serve, answers no round.
    private static func prepare(_ states: [EntryState], goal: QualityRace.Goal, store: CustomSourceStore) async {
        let scripts = Array(Set(states.map(\.entry.scriptID)))
        let loaded: [String: Result<(LXScriptRuntime, LXScriptRuntime.Capabilities), Error>] = await withTaskGroup(
            of: (String, Result<(LXScriptRuntime, LXScriptRuntime.Capabilities), Error>).self) { group in
            for id in scripts {
                group.addTask {
                    do { return (id, .success(try await store.runtime(for: id))) } catch { return (id, .failure(error)) }
                }
            }
            var loaded: [String: Result<(LXScriptRuntime, LXScriptRuntime.Capabilities), Error>] = [:]
            for await (id, result) in group { loaded[id] = result }
            return loaded
        }
        for state in states {
            switch loaded[state.entry.scriptID] {
            case .success(let (runtime, capabilities))?:
                guard let declared = capabilities[state.entry.platform] else {
                    state.firstError = AudioSourceMiss.noStream(String(localized: "不支持\(platformName(state.entry.platform))"))
                    state.done = true
                    continue
                }
                state.runtime = runtime
                state.tokens = tokens(for: goal.wanted, declared: declared, spatial: goal.spatial)
            case .failure(let error)?:
                state.firstError = error
                state.done = true
            case nil:
                state.done = true
            }
        }
    }

    /// One entry's answer in one round: the first of its tokens of that
    /// round that serves. A tier already answered is taken from
    /// `CustomSourceResults` without a request; a tier the script never
    /// serves is passed over; a script that times out or has no copy of the
    /// song answers no lower round. An address whose server did not answer
    /// the check is kept for the entry's last round.
    private static func answer(_ state: EntryState, round: Int,
                               query: AudioSourceQuery) async -> QualityRace.Answer<AudioSourceStream> {
        let entry = state.entry
        let script = (id: entry.scriptID, name: entry.script)
        let platform = entry.platform
        func found(_ stream: AudioSourceStream, _ token: String) -> QualityRace.Answer<AudioSourceStream> {
            var stream = stream
            stream.pin = CustomSourcePin(sourceID: script.id, sourceName: script.name, platform: platform, token: token)
            PlaybackDiagnostics.note("    \(entry.label) found \(token) -> \(stream.quality?.rawValue ?? "unchecked")")
            return .found(stream, stream.quality)
        }
        for (index, token) in state.tokens.enumerated() where Self.round(of: token) == round {
            guard !Task.isCancelled, !state.done else { break }
            let pin = CustomSourcePin(sourceID: script.id, sourceName: script.name, platform: platform, token: token)
            let (known, failedPlaying, neverServes) = await MainActor.run {
                (CustomSourceResults.shared.outcome(query, pin), CustomSourceResults.shared.hasFailedPlaying(query, pin),
                 CustomSourceStats.shared.neverServes(script.id, platform: platform, token: token))
            }
            if failedPlaying {
                state.firstError = state.firstError ?? AudioSourceMiss.noStream(String(localized: "该音质刚才无法播放"))
                PlaybackDiagnostics.note("    skip \(entry.label)/\(token): failed to play recently")
                continue
            }
            switch known {
            case .found(let result)?:
                if result.stream.quality != nil { return found(result.stream, token) }
                state.unchecked = state.unchecked ?? (result.stream, token)
                continue
            case .failed(let reason)?:
                state.firstError = state.firstError ?? AudioSourceMiss.noStream(reason)
                continue
            case nil:
                break
            }
            // Not the last tier: one the script never serves is not asked for.
            if neverServes, index < state.tokens.count - 1 {
                PlaybackDiagnostics.note("    skip \(entry.label)/\(token): never served")
                continue
            }
            do {
                if state.info == nil {
                    guard let info = try await musicInfo(platform: platform, query: query) else {
                        throw AudioSourceMiss.noMatch
                    }
                    state.info = info
                }
                guard let runtime = state.runtime, let info = state.info else { break }
                let result = try await ask(pin, info: info, runtime: runtime, query: query).stream
                // The server did not answer the check: a lower tier may.
                if result.quality == nil {
                    PlaybackDiagnostics.note("    \(entry.label)/\(token) address unreachable, trying lower tier")
                    state.unchecked = state.unchecked ?? (result, token)
                    state.firstError = state.firstError ?? AudioSourceMiss.noStream(String(localized: "播放地址无法连接"))
                    continue
                }
                return found(result, token)
            } catch is CancellationError {
                return .failed(PlaybackFailure.describe(CancellationError()), nil)
            } catch {
                PlaybackDiagnostics.note("    \(entry.label)/\(token) failed: \(PlaybackFailure.describe(error))")
                state.firstError = state.firstError ?? error
                // No copy of the song on this platform, or a server that does
                // not answer: no lower tier will do better.
                if (error as? AudioSourceMiss) == .noMatch { state.done = true }
                if case LXScriptRuntime.RuntimeError.requestTimedOut = error { state.done = true }
            }
        }
        if !state.asks(below: round), let unchecked = state.unchecked { return found(unchecked.0, unchecked.1) }
        return .failed(state.reason ?? AudioSourceMiss.noMatch.localizedDescription, nil)
    }

    /// What went wrong, per script, in list order: unsupported platforms left
    /// out unless nothing else failed.
    private static func failure(_ states: [EntryState]) -> Failure {
        let all = states.compactMap { state in state.reason.map { (script: state.entry.script, reason: $0) } }
        let meaningful = all.filter { !$0.reason.contains(String(localized: "不支持")) }
        return Failure(reasons: meaningful.isEmpty ? all : meaningful)
    }

    // MARK: - One request

    /// Asks one script for one platform and tier and reads the first bytes of
    /// the address. The answer is recorded in
    /// `CustomSourceResults` for every later reader; a request already sent
    /// still finishes and is recorded when the caller stops waiting, since
    /// the service counted it either way.
    static func ask(_ pin: CustomSourcePin, info: [String: Any], runtime: LXScriptRuntime,
                    query: AudioSourceQuery) async throws -> CustomSourceResults.Found {
        let durationMS = query.durationMS
        let request = Task<CustomSourceResults.Found, Error> {
            let clock = ContinuousClock()
            let start = clock.now
            do {
                let address = try await runtime.musicURL(platform: pin.platform, quality: pin.token, musicInfo: info)
                var found = try await checked(address, durationMS: durationMS, token: pin.token)
                let elapsed = (clock.now - start).components
                found.elapsed = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                let answer = found
                await MainActor.run {
                    CustomSourceResults.shared.record(query, pin, .found(answer))
                    CustomSourceStats.shared.note(pin.sourceID, platform: pin.platform, token: pin.token,
                                                  found: answer.stream.quality == nil ? nil : true)
                }
                return answer
            } catch {
                let reason = PlaybackFailure.describe(error)
                await MainActor.run {
                    guard !(error is CancellationError) else { return }
                    CustomSourceResults.shared.record(query, pin, .failed(reason))
                    CustomSourceStats.shared.note(pin.sourceID, platform: pin.platform, token: pin.token, found: false)
                }
                throw error
            }
        }
        return try await waitDetached(request)
    }

    /// The task's value, or `CancellationError` as soon as the caller is
    /// cancelled, leaving the task to finish on its own.
    private static func waitDetached<T: Sendable>(_ task: Task<T, Error>) async throws -> T {
        let gate = DetachedWait<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.start(continuation)
                Task {
                    do { gate.finish(.success(try await task.value)) } catch { gate.finish(.failure(error)) }
                }
            }
        } onCancel: {
            gate.finish(.failure(CancellationError()))
        }
    }

    private final class DetachedWait<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Error>?
        private var result: Result<T, Error>?

        func start(_ continuation: CheckedContinuation<T, Error>) {
            lock.lock()
            if let result { lock.unlock(); continuation.resume(with: result); return }
            self.continuation = continuation
            lock.unlock()
        }

        func finish(_ value: Result<T, Error>) {
            lock.lock()
            guard result == nil else { lock.unlock(); return }
            result = value
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(with: value)
        }
    }

    static func platformName(_ platform: String) -> String {
        switch platform {
        case "wy": return MusicProvider.netease.name
        case "tx": return MusicProvider.qq.name
        case "kg": return MusicProvider.kugou.name
        case "kw": return String(localized: "酷我音乐")
        case "mg": return String(localized: "咪咕音乐")
        case "qs": return MusicProvider.qishui.name
        default: return platform
        }
    }

    // MARK: - Platforms and tiers

    static func platforms(for origin: MusicProvider, declared: LXScriptRuntime.Capabilities) -> [String] {
        let own: String? = switch origin {
        case .netease: "wy"
        case .qq: "tx"
        case .kugou: "kg"
        case .bodian: "kw"
        case .qishui: "qs"
        default: nil
        }
        let order = (own.map { [$0] } ?? []) + searchablePlatforms.filter { $0 != own }
        return order.filter { declared[$0] != nil }
    }

    /// The highest declared token not above the wanted tier; the lowest when
    /// all are above it; the wanted token when the script lists none. 192k,
    /// which few scripts offer, becomes 320k rather than 128k.
    /// Works in LX tokens and answers in the script's own word for one
    /// (`LXQualityToken.spoken`): a script that lists only 24bit is asked for 24bit.
    static func token(for quality: AudioQuality, declared: [String]) -> String {
        let spoken = LXQualityToken.spoken(declared)
        if quality == .sky, let spatial = spatialTokens.first(where: { spoken[$0] != nil }) { return spoken[spatial]! }
        if quality == .jyeffect, let effect = spoken["jyeffect"] { return effect }
        let wanted: String
        switch quality {
        case .standard: wanted = "128k"
        case .higher: wanted = "192k"
        case .exhigh: wanted = "320k"
        case .lossless: wanted = "flac"
        case .hires, .jyeffect, .sky: wanted = "hires"
        case .jymaster: wanted = "master"
        }
        let known = ladder.filter { spoken[$0] != nil }
        guard !known.isEmpty else {
            // A script that lists nothing is asked in LX's basic terms.
            if wanted == "192k" { return "320k" }
            return basicTokens.contains(wanted) ? wanted : "flac24bit"
        }
        if wanted == "192k", !known.contains(wanted), known.contains("320k") { return spoken["320k"]! }
        let limit = ladder.firstIndex(of: wanted)!
        return spoken[known.last { ladder.firstIndex(of: $0)! <= limit } ?? known[0]]!
    }

    /// The tier from `token`, then each tier below it on the ladder; with the
    /// spatial mix wanted, the declared spatial tokens come first, and with
    /// the effect tier wanted, the declared effect token.
    static func tokens(for quality: AudioQuality, declared: [String], spatial: Bool = false) -> [String] {
        let spoken = LXQualityToken.spoken(declared)
        if spatial || quality == .sky {
            let mixes = spatialTokens.compactMap { spoken[$0] }
            let rest = tokens(for: quality == .sky ? .hires : quality, declared: declared)
            return mixes + rest.filter { !mixes.contains($0) }
        }
        if quality == .jyeffect, let effect = spoken["jyeffect"] {
            return [effect] + tokens(for: .hires, declared: declared).filter { $0 != effect }
        }
        let first = token(for: quality, declared: declared)
        let available = declared.isEmpty ? basicTokens : ladder.compactMap { spoken[$0] }
        let rung = { (token: String) in ladder.firstIndex(of: LXQualityToken.named(token)?.canonical ?? token) }
        guard let limit = rung(first) else { return [first] }
        return [first] + available.filter { rung($0)! < limit }.reversed()
    }

    /// The tier a file answers for the token asked: a master request served
    /// at high resolution is the master tier, and a spatial request served as
    /// a surround FLAC or an MP4 (Dolby) is the spatial mix. A stereo FLAC
    /// for a spatial request is the script stepping down.
    /// - Parameter channels: the MP4's channel count, when its header was read.
    static func labelled(_ served: AudioQuality?, token: String?, header: Data, channels: Int? = nil) -> AudioQuality? {
        guard let served, let token else { return served }
        let named = LXQualityToken.named(token)
        if named?.kind == .spatial {
            if let channels = AudioQualityCheck.flacChannels(header: header) ?? channels { return channels > 2 ? .sky : served }
            return AudioContainer.sniff(header) == .m4a ? .sky : served
        }
        if named?.canonical == "master", served == .hires { return .jymaster }
        return served
    }

    // MARK: - Song IDs

    /// The LX `musicInfo` for one platform, or nil when Coda cannot find the song there.
    static func musicInfo(platform: String, query: AudioSourceQuery) async throws -> [String: Any]? {
        var info: [String: Any] = [
            "name": query.title,
            "singer": query.artists.joined(separator: "、"),
            "albumName": query.album,
            "interval": interval(query.durationMS),
            "source": platform,
            "img": "",
            "albumId": "",
            "types": [] as [Any],
            "_types": [:] as [String: Any],
            "typeUrl": [:] as [String: Any],
        ]
        switch platform {
        case "wy":
            var id = query.neteaseID ?? (query.origin == .netease ? query.platformSongID : nil)
            if id == nil {
                let song = try await AudioSourceMatchCache.shared.song(.netease, query) {
                    try await PluginManager.shared.searchSongs(provider: .netease, keyword: query.keyword, limit: 10)
                }
                id = song?.id
            }
            guard let id, id > 0 else { return nil }
            info["songmid"] = String(id)
        case "tx":
            var mid = query.origin == .qq ? (query.qq?.mid ?? query.reference?.pluginData?["qqMid"]?.string ?? query.reference?.pluginData?[PluginData.handleKey]?.string) : nil
            var mediaMid = query.origin == .qq ? (query.qq?.mediaMid ?? query.reference?.pluginData?["qqMediaMid"]?.string) : nil
            var songID = query.origin == .qq ? (query.platformSongID ?? query.reference?.pluginData?["qqSongId"]?.int) : nil
            if mid == nil {
                let song = try await AudioSourceMatchCache.shared.song(.qq, query) {
                    try await PluginManager.shared.searchSongs(provider: .qq, keyword: query.keyword, limit: 10)
                }
                mid = song?.qq?.mid ?? song?.reference.pluginData?["qqMid"]?.string ?? song?.platformHandle
                mediaMid = song?.qq?.mediaMid ?? song?.reference.pluginData?["qqMediaMid"]?.string
                songID = (song?.id ?? 0) > 0 ? song?.id : song?.reference.pluginData?["qqSongId"]?.int
            }
            guard let mid, !mid.isEmpty else { return nil }
            info["songmid"] = mid
            info["strMediaMid"] = mediaMid ?? mid
            info["songId"] = songID ?? 0
        case "kg":
            var hash = query.origin == .kugou ? (query.kugou?.hash ?? query.reference?.pluginData?["kugouHash"]?.string ?? query.reference?.pluginData?[PluginData.handleKey]?.string) : nil
            var albumAudioID = query.origin == .kugou ? (query.kugou?.albumAudioID ?? query.reference?.pluginData?["kugouAlbumAudioId"]?.string) : nil
            if hash == nil {
                let song = try await AudioSourceMatchCache.shared.song(.kugou, query) {
                    try await PluginManager.shared.searchSongs(provider: .kugou, keyword: query.keyword, limit: 10)
                }
                hash = song?.kugou?.hash ?? song?.reference.pluginData?["kugouHash"]?.string ?? song?.platformHandle
                albumAudioID = song?.kugou?.albumAudioID ?? song?.reference.pluginData?["kugouAlbumAudioId"]?.string
            }
            guard let hash, !hash.isEmpty else { return nil }
            info["hash"] = hash.uppercased()
            info["songmid"] = albumAudioID ?? hash.uppercased()
            info["albumAudioId"] = albumAudioID ?? ""
        case "kw":
            if let id = query.kuwoID {
                info["songmid"] = id
            } else {
                guard let song = try await CustomSourceSongSearch.shared.song(platform: "kw", query: query) else { return nil }
                info["songmid"] = song.songmid
            }
        case "qs":
            if let id = query.qishuiID {
                info["songmid"] = id
            } else {
                guard let song = try await CustomSourceSongSearch.shared.song(platform: "qs", query: query) else { return nil }
                info["songmid"] = song.songmid
            }
            info["id"] = info["songmid"]
        case "mg":
            guard let song = try await CustomSourceSongSearch.shared.song(platform: "mg", query: query) else { return nil }
            info["songmid"] = song.songmid
            info["copyrightId"] = song.copyrightID ?? ""
            info["albumId"] = song.albumID ?? ""
        default:
            return nil
        }
        return info
    }

    private static func interval(_ durationMS: Int) -> String {
        let seconds = max(0, durationMS / 1000)
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    // MARK: - Stream check

    private static let probeSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 6
        return URLSession(configuration: configuration)
    }()

    /// Reads the first bytes of the address to learn its format and size, and
    /// drops previews: a short file over a full-length track reads as a very
    /// low bitrate. Only a definite refusal rejects the address; a probe that
    /// cannot connect or times out returns no tier, and the caller tries a
    /// lower tier before falling back to it.
    static func stream(_ address: String, durationMS: Int, token: String? = nil) async throws -> AudioSourceStream {
        try await checked(address, durationMS: durationMS, token: token).stream
    }

    /// `stream`, with the size and format the first bytes told.
    static func checked(_ address: String, durationMS: Int, token: String? = nil) async throws -> CustomSourceResults.Found {
        guard let parsed = LXScriptRuntime.url(address), parsed.host != nil else {
            throw AudioSourceMiss.noStream(String(localized: "返回的播放地址无效"))
        }
        // An encrypted file is checked through its key, which the address
        // keeps carrying to playback (`ContentDecryption`).
        let keyed = try await ContentDecryption.findKey(parsed)
        let url = keyed?.url ?? parsed
        guard let (file, bitrate) = try await audioFile(at: url, durationMS: durationMS, decryptor: keyed?.decryptor) else {
            return .init(stream: AudioSourceStream(url: url, quality: nil), elapsed: 0)
        }
        let seconds = Double(durationMS) / 1000
        let qishui = await qishuiHeader(url)
        let headerTier = qishui.flatMap(ContentDecryption.qishuiHeaderTier) ?? AudioQualityCheck.flacTier(header: file.header)
        let served = labelled(headerTier ?? AudioQualityCheck.lossyTier(bitrate: bitrate.map { $0 * 0.95 }),
                              token: token, header: file.header, channels: qishui.flatMap(ContentDecryption.qishuiChannelCount))
        let title = served.map {
            AudioQualityOption.unifiedTitle(quality: $0, reportedBitrate: nil,
                                            byteCount: file.byteCount, durationSeconds: seconds)
        }
        return .init(stream: AudioSourceStream(url: url, quality: served, bitrate: bitrate.map { Int($0) }, title: title),
                     byteCount: file.byteCount.map { Int64($0) }, format: CustomSourceDownload.format(header: file.header),
                     reached: true, elapsed: 0)
    }

    /// The `ftyp` + `moov` of Qishui's encrypted MP4 (not encrypted), for its
    /// lossless tier and channel count; nil for any other address.
    static func qishuiHeader(_ url: URL) async -> Data? {
        guard ContentDecryption.scheme(of: url) == .qishui else { return nil }
        return await QishuiAudio.fetchHeader(ContentDecryption.remote(url), session: probeSession, agent: lxUserAgent)
    }

    /// The probed file, or nil when the probe could not connect.
    private static func audioFile(at url: URL, durationMS: Int,
                                  decryptor: ContentDecryption.StreamDecryptor? = nil) async throws -> (file: Probe, bitrate: Double?)? {
        var probe = await probe(url, ranged: true, decryptor: decryptor)
        // Some servers refuse a range but serve the file.
        if case .refused = probe { probe = await Self.probe(url, ranged: false, decryptor: decryptor) }
        let file: Probe
        switch probe {
        case .file(let found): file = found
        case .refused(let status):
            throw AudioSourceMiss.noStream(String(localized: "播放地址已失效（HTTP \(status)）"))
        case .notAudio: throw AudioSourceMiss.noStream(String(localized: "返回的不是音频文件"))
        case .unknown: return nil
        }
        let seconds = Double(durationMS) / 1000
        let bitrate = AudioQualityOption.estimatedBitrate(byteCount: file.byteCount, durationSeconds: seconds)
        let minimum = file.isCompact ? minimumBitrate / 2 : minimumBitrate
        if let bitrate, bitrate < minimum { throw AudioSourceMiss.noStream(String(localized: "仅提供试听片段")) }
        return (file, bitrate)
    }

    // MARK: - Latency

    /// A long-standing song on every platform, asked for when measuring latency.
    static let latencyQuery: AudioSourceQuery = {
        var query = AudioSourceQuery(origin: .netease, title: "海阔天空", artists: ["Beyond"], album: "海阔天空",
                                 durationMS: 326_000, neteaseID: 347_230)
        query.reference = .bodian(BodianTrackReference(musicID: "5886682"))
        return query
    }()

    /// Milliseconds from asking the script for an address to the first audio
    /// bytes, on the first platform that answers. Includes the audio server
    /// because some scripts build the address without any request of their own.
    static func measureLatency(runtime: LXScriptRuntime, capabilities: LXScriptRuntime.Capabilities) async throws -> Int {
        let platforms = searchablePlatforms.filter { capabilities[$0] != nil }
        guard !platforms.isEmpty else {
            throw AudioSourceMiss.noStream(String(localized: "脚本不支持可匹配的平台"))
        }
        var firstError: Error?
        for platform in platforms {
            try Task.checkCancellation()
            do {
                // Finding the song is Coda's own request, so it is not timed.
                guard let info = try await musicInfo(platform: platform, query: latencyQuery) else {
                    throw AudioSourceMiss.noMatch
                }
                let token = token(for: .standard, declared: capabilities[platform] ?? [])
                let clock = ContinuousClock()
                let start = clock.now
                let address = try await runtime.musicURL(platform: platform, quality: token, musicInfo: info)
                guard let url = LXScriptRuntime.url(address), url.host != nil else {
                    throw AudioSourceMiss.noStream(String(localized: "返回的播放地址无效"))
                }
                guard try await audioFile(at: url, durationMS: latencyQuery.durationMS) != nil else {
                    throw AudioSourceMiss.noStream(String(localized: "音频服务器没有返回数据"))
                }
                let elapsed = (clock.now - start).components
                return max(1, Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                firstError = firstError ?? AudioSourceMiss.noStream("\(platformName(platform)) \(PlaybackFailure.describe(error))")
                // A server that does not answer will not answer for another platform.
                if case LXScriptRuntime.RuntimeError.requestTimedOut = error { break }
            }
        }
        throw firstError ?? AudioSourceMiss.noMatch
    }

    /// The first bytes and total size of a resolved address, for a download
    /// that has to know both before the transfer starts.
    static func downloadProbe(_ url: URL, decryptor: ContentDecryption.StreamDecryptor? = nil) async throws -> (header: Data, byteCount: Int64) {
        var result = await probe(url, ranged: true, decryptor: decryptor)
        if case .refused = result { result = await probe(url, ranged: false, decryptor: decryptor) }
        switch result {
        case .file(let file):
            guard let size = file.byteCount, size > 0 else { throw AudioSourceMiss.noStream(String(localized: "音源未提供文件大小")) }
            return (file.header, Int64(size))
        case .refused(let status): throw AudioSourceMiss.noStream(String(localized: "播放地址已失效（HTTP \(status)）"))
        case .notAudio: throw AudioSourceMiss.noStream(String(localized: "返回的不是音频文件"))
        case .unknown: throw URLError(.cannotConnectToHost)
        }
    }

    private enum ProbeResult { case file(Probe), refused(Int), notAudio, unknown }

    private struct Probe {
        let header: Data
        let byteCount: Double?
        /// AAC and Ogg sound full at rates where an MP3 could only be a preview.
        var isCompact: Bool { [.m4a, .aac, .ogg].contains(AudioContainer.sniff(header)) }
    }

    private static func probe(_ address: URL, ranged: Bool, decryptor: ContentDecryption.StreamDecryptor? = nil) async -> ProbeResult {
        let url = ContentDecryption.remote(address)
        // Some servers take several seconds to send the first bytes of a large lossless file.
        var request = URLRequest(url: url, timeoutInterval: 8)
        if ranged { request.setValue("bytes=0-41", forHTTPHeaderField: "Range") }
        request.setValue(lxUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (bytes, response) = try? await probeSession.bytes(for: request),
              let http = response as? HTTPURLResponse else { return .unknown }
        guard (200...299).contains(http.statusCode) else {
            return (400...499).contains(http.statusCode) ? .refused(http.statusCode) : .unknown
        }
        let type = http.mimeType?.lowercased() ?? ""
        if type == "text/html" || type == "application/json" { return .notAudio }
        var header = Data()
        do {
            for try await byte in bytes {
                header.append(byte)
                if header.count == 42 { break }
            }
        } catch { return .unknown }
        // An ID3 tag in front (QQ Music puts one on FLAC too) hides the
        // audio's own header: read the bytes just past it.
        if let decryptor { header = decryptor.decrypt(header, offset: 0) }
        if ranged, let tagEnd = AudioContainer.id3End([UInt8](header)),
           let inner = await audioBytes(of: url, from: tagEnd, decryptor: decryptor), AudioContainer.sniff(inner) != nil {
            header = inner
        }
        // Judged by the bytes, as a browser's player would: the type a server
        // names can be wrong (QQ Music calls FLAC `audio/x-ogg`), and an
        // encrypted or error body must not be taken for a song.
        guard AudioContainer.sniff(header) != nil else {
            PlaybackDiagnostics.note("    probe \(url.host ?? "?") .\(url.pathExtension) type=\(type) head=\(AudioContainer.hex(header)): not audio")
            return .notAudio
        }
        let total: Double?
        if http.statusCode == 206,
           let range = http.value(forHTTPHeaderField: "Content-Range"),
           let size = range.split(separator: "/").last.flatMap({ Double($0) }) {
            total = size
        } else if http.statusCode == 200, http.expectedContentLength > 0 {
            total = Double(http.expectedContentLength)
        } else {
            total = nil
        }
        return .file(Probe(header: header, byteCount: total))
    }

    /// 42 bytes from `offset`, or nil when the server will not send them.
    private static func audioBytes(of url: URL, from offset: Int, decryptor: ContentDecryption.StreamDecryptor? = nil) async -> Data? {
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("bytes=\(offset)-\(offset + 41)", forHTTPHeaderField: "Range")
        request.setValue(lxUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (bytes, response) = try? await probeSession.bytes(for: request),
              (response as? HTTPURLResponse)?.statusCode == 206 else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count == 42 { break }
            }
        } catch { return nil }
        return decryptor.map { $0.decrypt(data, offset: offset) } ?? data
    }
}

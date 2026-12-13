import Combine
import Foundation

/// One script, one platform and one LX tier: the download address the user
/// picked from the source list. A job that carries it asks that script again
/// on every attempt, instead of racing all sources.
struct CustomSourcePin: Codable, Hashable, Sendable {
    let sourceID: String
    let sourceName: String
    let platform: String
    let token: String

    /// The tier a token asks for. A token Coda does not know is never
    /// listed or asked; it counts as the lowest, so nothing is called below it.
    static func quality(token: String) -> AudioQuality {
        LXQualityToken.named(token)?.tier ?? .standard
    }

    /// The tier by its unified name, told apart where two tokens share a
    /// tier: the spatial mixes keep their product names beside it, and
    /// flac24bit (LX's original top tier) is marked 24bit beside hires.
    static func tokenTitle(_ token: String) -> String {
        LXQualityToken.named(token)?.title ?? token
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
}

/// What one script answers for one platform and tier, after the first bytes
/// of the address were read.
enum DownloadCandidateResult: Sendable, Equatable {
    struct Found: Sendable, Equatable {
        let quality: AudioQuality
        /// Nil when the answer came from playback and the bytes named no
        /// format a download keeps.
        let format: OfflineAudioFormat?
        let byteCount: Int64?
        let bitrate: Double?
        let elapsed: TimeInterval
        /// An encrypted file: it plays only once downloaded whole and decrypted.
        var isEncrypted = false
    }

    case found(Found)
    case failed(String)

    /// A recorded answer, as a source list shows it.
    init(_ outcome: CustomSourceResults.Outcome, token: String) {
        switch outcome {
        case .failed(let reason):
            self = .failed(reason)
        case .found(let found):
            guard found.reached else {
                self = .failed(String(localized: "播放地址无法连接"))
                return
            }
            self = .found(Found(quality: found.stream.quality ?? CustomSourcePin.quality(token: token),
                                format: found.format, byteCount: found.byteCount,
                                bitrate: found.stream.bitrate.map(Double.init), elapsed: found.elapsed,
                                isEncrypted: ContentDecryption.isEncrypted(found.stream.url)))
        }
    }
}

/// Every enabled custom source on every platform and tier it declares, as
/// the 音源优选 page and the download picker list them.
///
/// Opening the list asks nothing: each row shows what `CustomSourceResults`
/// already holds — from playback, prefetch or an earlier look — and stays
/// "未查询" otherwise. A row is asked for when the user taps it, the rest
/// when the user asks for them.
@MainActor
final class DownloadSourceSearch: ObservableObject {
    struct Row: Identifiable, Equatable {
        let pin: CustomSourcePin
        var result: DownloadCandidateResult?
        var isQuerying = false
        var id: String { "\(pin.platform)|\(pin.token)" }
    }

    struct Platform: Identifiable, Equatable {
        let code: String
        var rows: [Row]
        var id: String { code }
        var name: String { CustomSourcePin.platformName(code) }
    }

    struct Source: Identifiable, Equatable {
        let id: String
        let name: String
        var platforms: [Platform] = []
        var failure: String?
        var isLoading = false
    }

    /// How a row's request ended, for deciding what to ask next.
    private enum Asked { case found, failed, notFound }

    @Published private(set) var sources: [Source] = []
    @Published private(set) var isSearching = false

    let track: Track
    private let query: AudioSourceQuery
    private let store: CustomSourceStore
    /// Stops each platform at its first tier that answers, highest first:
    /// enough to learn the best a source offers, at a fraction of the requests.
    private let firstFoundOnly: Bool
    /// Answers not worth keeping for other readers (a refusal for asking too
    /// often, a script that would not load), by row.
    private var transient: [String: String] = [:]
    private var loadFailures: [String: String] = [:]
    private var querying: Set<String> = []
    private var loading: Set<String> = []
    private var tasks: [Task<Void, Never>] = []
    private var observers: [AnyCancellable] = []

    init(track: Track, store: CustomSourceStore? = nil, firstFoundOnly: Bool = true) {
        self.track = track
        self.store = store ?? .shared
        self.firstFoundOnly = firstFoundOnly
        query = AudioSourceQuery(track: track)
        refresh()
        // Answers that arrive from playback while the list is open show at once.
        observers.append(CustomSourceResults.shared.$revision.dropFirst()
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refresh() })
    }

    deinit { tasks.forEach { $0.cancel() } }

    /// Asks for every row without an answer and returns once all have one.
    func run() async {
        start()
        while let task = tasks.first {
            await task.value
            tasks.removeFirst()
        }
    }

    /// The best result found and what it serves.
    var best: (pin: CustomSourcePin, found: DownloadCandidateResult.Found)? {
        guard let pin = bestPin, let row = sources.flatMap({ $0.platforms.flatMap(\.rows) }).first(where: { $0.pin == pin }),
              case .found(let found)? = row.result else { return nil }
        return (pin, found)
    }

    /// Results found so far, best first: higher tier, then one that plays
    /// straight away over an encrypted one, then larger file.
    var bestPin: CustomSourcePin? {
        let found = sources.flatMap { $0.platforms.flatMap(\.rows) }.compactMap { row -> (CustomSourcePin, DownloadCandidateResult.Found)? in
            if case .found(let value)? = row.result { return (row.pin, value) }
            return nil
        }
        return found.max { lhs, rhs in
            let l = Self.rank(lhs.1.quality), r = Self.rank(rhs.1.quality)
            if l != r { return l < r }
            if lhs.1.isEncrypted != rhs.1.isEncrypted { return lhs.1.isEncrypted }
            return (lhs.1.byteCount ?? 0) < (rhs.1.byteCount ?? 0)
        }?.0
    }

    /// Rows nobody has asked about yet, of scripts that can be asked now.
    var hasUnasked: Bool {
        sources.contains { source in
            source.failure == nil
                && (source.platforms.isEmpty || source.platforms.contains { $0.rows.contains { $0.result == nil && !$0.isQuerying } })
        }
    }

    /// Comparable tiers, in the slider's order. The spatial mix and the
    /// effect tier sit with the master tier: none is better than the others.
    nonisolated static func rank(_ quality: AudioQuality) -> Int {
        switch quality {
        case .standard: return 0
        case .higher: return 1
        case .exhigh: return 2
        case .lossless: return 3
        case .hires: return 4
        case .jyeffect, .sky, .jymaster: return 5
        }
    }

    // MARK: - Showing what is known

    private static func key(_ pin: CustomSourcePin) -> String { "\(pin.sourceID)|\(pin.platform)|\(pin.token)" }

    /// Rebuilds the rows from the scripts' declared tiers and the answers on record.
    func refresh() {
        let results = CustomSourceResults.shared
        let rebuilt: [Source] = store.enabledSources.map { script in
            var source = Source(id: script.id, name: script.name)
            source.failure = loadFailures[script.id]
            if let capabilities = script.capabilities {
                let codes = Self.platforms(for: query, declared: capabilities)
                if codes.isEmpty, source.failure == nil { source.failure = String(localized: "脚本不支持可匹配的平台") }
                source.platforms = codes.map { code in
                    Platform(code: code, rows: Self.tokens(declared: capabilities[code] ?? []).map { token in
                        let pin = CustomSourcePin(sourceID: script.id, sourceName: script.name, platform: code, token: token)
                        var row = Row(pin: pin, isQuerying: querying.contains(Self.key(pin)))
                        if let reason = transient[Self.key(pin)] {
                            row.result = .failed(reason)
                        } else if results.hasFailedPlaying(query, pin) {
                            row.result = .failed(String(localized: "该音质刚才无法播放"))
                        } else if let outcome = results.outcome(query, pin) {
                            row.result = DownloadCandidateResult(outcome, token: token)
                        }
                        return row
                    })
                }
            }
            source.isLoading = loading.contains(script.id)
                || source.platforms.contains { $0.rows.contains(where: \.isQuerying) }
            return source
        }
        if rebuilt != sources { sources = rebuilt }
        let searching = !querying.isEmpty || !loading.isEmpty
        if searching != isSearching { isSearching = searching }
    }

    // MARK: - Asking

    /// Asks one row's script, platform and tier: one request.
    func query(_ pin: CustomSourcePin) {
        guard !querying.contains(Self.key(pin)) else { return }
        tasks.append(Task { [weak self] in _ = await self?.ask(pin) })
    }

    /// Asks every row without an answer, each platform stopping at its first
    /// tier that answers unless every tier is wanted.
    func start() {
        for script in store.enabledSources {
            let id = script.id
            tasks.append(Task { [weak self] in await self?.askRemaining(sourceID: id) })
        }
    }

    func cancel() {
        tasks.forEach { $0.cancel() }
        tasks = []
        querying.removeAll()
        loading.removeAll()
        refresh()
    }

    private func askRemaining(sourceID: String) async {
        if store.sources.first(where: { $0.id == sourceID })?.capabilities == nil || store.statuses[sourceID] != .ready {
            loading.insert(sourceID)
            refresh()
            do {
                _ = try await store.runtime(for: sourceID)
                loadFailures[sourceID] = nil
            } catch {
                loadFailures[sourceID] = String(localized: "音源加载失败：\(PlaybackFailure.describe(error))")
            }
            loading.remove(sourceID)
            refresh()
            guard loadFailures[sourceID] == nil else { return }
        }
        guard let platforms = sources.first(where: { $0.id == sourceID })?.platforms else { return }
        await withTaskGroup(of: Void.self) { group in
            for platform in platforms {
                group.addTask { [weak self] in await self?.askRemaining(sourceID: sourceID, platform: platform.code) }
            }
        }
    }

    private func askRemaining(sourceID: String, platform: String) async {
        func rows() -> [Row] {
            sources.first { $0.id == sourceID }?.platforms.first { $0.code == platform }?.rows ?? []
        }
        for pin in rows().map(\.pin) {
            guard !Task.isCancelled else { return }
            guard let row = rows().first(where: { $0.pin == pin }) else { continue }
            switch row.result {
            case .found?: if firstFoundOnly { return } else { continue }
            case .failed?: continue
            case nil: break
            }
            switch await ask(pin) {
            case .found: if firstFoundOnly { return }
            case .failed: continue
            case .notFound: return
            }
        }
    }

    private func ask(_ pin: CustomSourcePin) async -> Asked {
        let key = Self.key(pin)
        querying.insert(key)
        transient[key] = nil
        refresh()
        defer {
            querying.remove(key)
            refresh()
        }
        let query = query
        do {
            let (runtime, _) = try await store.runtime(for: pin.sourceID)
            guard let info = try await CustomAudioSource.musicInfo(platform: pin.platform, query: query) else {
                CustomSourceResults.shared.record(query, pin, .failed(String(localized: "未在该平台找到这首歌")))
                return .notFound
            }
            let found = try await CustomAudioSource.ask(pin, info: info, runtime: runtime, query: query)
            return found.reached ? .found : .failed
        } catch is CancellationError {
            return .failed
        } catch {
            let reason = PlaybackFailure.describe(error)
            // `ask` keeps every answer about the song; anything else stays with this list.
            if CustomSourceResults.shared.outcome(query, pin) == nil { transient[key] = reason }
            return .failed
        }
    }

    // MARK: - Platforms and tiers

    /// Platforms the script declares and Coda can find the song on, the
    /// track's own first.
    nonisolated static func platforms(for query: AudioSourceQuery, declared: LXScriptRuntime.Capabilities) -> [String] {
        CustomAudioSource.platforms(for: query.origin, declared: declared)
    }

    /// Every tier the script lists for the platform, LX Music's further
    /// tiers and the scripts' aliases included, each tier once, highest
    /// first; LX's basic four when it lists none Coda knows.
    nonisolated static func tokens(declared: [String]) -> [String] {
        let known = LXQualityToken.effective(declared)
        return (known.isEmpty ? CustomAudioSource.basicTokens : known).reversed()
    }
}

/// What the source picker on the player asks for: one custom source's address.
enum PlaybackSourceChoice: Equatable, Sendable {
    /// The track's own platform, at a tier.
    case official(AudioQuality)
    case custom(CustomSourcePin)
    /// Another enabled platform's stream of the same song, at a tier.
    case platform(AudioSourceID, AudioQuality)
    /// A downloaded copy on this device, by its record id.
    case downloaded(String)
    /// The song's copy in the playback cache.
    case cached

    static func switchedMessage(external: ResolvedAudioSource?, served: AudioQuality?) -> String {
        let quality = served.map { AudioQualityOption.unifiedTitle(quality: $0) } ?? String(localized: "未知音质")
        guard let external else { return String(localized: "已切换到官方音源（\(quality)）") }
        return String(localized: "已切换到\(external.displayName)（\(quality)）")
    }
}

struct PinnedPlaybackSource: Equatable, Sendable {
    let trackID: Int
    let pin: CustomSourcePin
}

extension CustomAudioSource {
    /// The stream one custom source gives for one platform and tier: the
    /// address already on record while it is fresh, else one request.
    static func resolve(track: Track, pin: CustomSourcePin) async throws -> ResolvedAudioSource {
        guard await CustomSourceStore.shared.sources.contains(where: { $0.id == pin.sourceID }) else {
            throw AudioSourceMiss.noStream(String(localized: "音源「\(pin.sourceName)」已被删除"))
        }
        let query = AudioSourceQuery(track: track)
        var stream: AudioSourceStream
        if let known = await CustomSourceResults.shared.found(query, pin), known.reached {
            PlaybackDiagnostics.note("  reuse \(pin.sourceName)/\(pin.platform)/\(pin.token)")
            stream = known.stream
        } else {
            let (runtime, _) = try await CustomSourceStore.shared.runtime(for: pin.sourceID)
            guard let info = try await musicInfo(platform: pin.platform, query: query) else { throw AudioSourceMiss.noMatch }
            stream = try await ask(pin, info: info, runtime: runtime, query: query).stream
        }
        try Task.checkCancellation()
        stream.pin = pin
        await CustomSourceResults.shared.choose(query, pin)
        return try await ResolvedAudioSource(id: .custom, stream: stream).playable()
    }
}

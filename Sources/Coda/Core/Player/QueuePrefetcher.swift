import Foundation

struct QueuePrefetchRequest: Equatable {
    let currentTrackID: Int
    let tracks: [Track]
    let quality: String
    let pendingDownloadTrackIDs: Set<Int>

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.currentTrackID == rhs.currentTrackID && lhs.tracks == rhs.tracks
            && lhs.quality == rhs.quality
    }
}

/// Where one upcoming song can be fetched from.
struct QueuePrefetchSource {
    let url: URL
    let servedQuality: String?
    /// Zero when the server did not say.
    let byteCount: Int64
    let fileExtension: String?
    /// The source the cache records, as playback records it.
    var cacheSource: AudioCacheSource = .netease
    var servedBitrate: Int? = nil
    /// The source and goal the cache records with the file.
    var origin = AudioCacheOrigin()
}

/// Fills the song cache with the next few songs while the network is free, so
/// the queue keeps playing when it is not. One bounded worker; every await is
/// followed by a generation check so a late answer cannot start work for a
/// replaced queue or account.
@MainActor
final class QueuePrefetcher {
    typealias Resolver = (Track, String) async throws -> QueuePrefetchSource?
    typealias Downloader = (URLRequest) async throws -> (URL, URLResponse)
    private let cache: AudioCache
    private let resolver: Resolver
    private let download: Downloader
    private let cacheLimitMB: () async -> Int
    private let isDownloaded: @MainActor (Int) -> Bool
    private let completion: (Track) async -> Void
    private let limits: PrefetchLimits
    private var request: QueuePrefetchRequest?
    private var generation = 0
    private var worker: Task<Void, Never>?
    private var pendingDownloadTrackIDs: Set<Int> = []
    private var windowBytes: Int64 = 0
    private var visitedTrackIDs: Set<Int> = []
    private var windowStopped = false
    /// Buffering holds the window: no new song is started, but nothing is
    /// thrown away either, so a seek or a song change does not restart it.
    private var held = false
    private var resolutions: [ResolutionKey: Resolution] = [:]
    private(set) var completedTrackIDs: [Int] = []

    private struct ResolutionKey: Hashable {
        let trackID: Int
        let quality: String
    }

    /// One song's answer from the sources, shared by every worker that asks
    /// for it. A resolve races several scripts and platforms at once; one
    /// cut short by a seek, a song change or buffering would otherwise start
    /// over from scratch.
    private enum Resolution {
        case running(Task<QueuePrefetchSource?, Error>)
        case finished(QueuePrefetchSource?, at: TimeInterval)
    }

    /// How long an answer is reused. A stream address expires, so a found one
    /// is kept briefly; a song no source can prefetch is not asked again soon.
    static let foundLifetime: TimeInterval = 3 * 60
    static let missingLifetime: TimeInterval = 10 * 60

    init(cache: AudioCache = .shared, limits: PrefetchLimits = .init(),
         cacheLimitMB: @escaping () async -> Int = { await SettingsManager.shared.effectiveAudioCacheSizeMB() },
         isDownloaded: @escaping @MainActor (Int) -> Bool = { DownloadManager.shared.isDownloaded(trackID: $0) },
         resolver: @escaping Resolver = QueuePrefetcher.resolveSongURL,
         download: @escaping Downloader = { try await URLSession.shared.download(for: $0) },
         completion: @escaping (Track) async -> Void = QueuePrefetcher.keepPlaybackData) {
        self.cache = cache
        self.limits = limits
        self.cacheLimitMB = cacheLimitMB
        self.isDownloaded = isDownloaded
        self.resolver = resolver
        self.download = download
        self.completion = completion
    }

    /// Only a free, unmetered network and a device not saving power fill the
    /// cache ahead of time.
    nonisolated static func permits(network: DownloadNetworkState, lowPower: Bool) -> Bool {
        network.connected && !network.expensive && !network.constrained && !lowPower
    }

    /// - Parameter held: playback is buffering. The window keeps its place
    ///   and the song in hand, and goes on once it is released.
    func update(_ next: QueuePrefetchRequest?, held: Bool = false) {
        // Pending explicit downloads are handled by the background session.
        let pending = next?.pendingDownloadTrackIDs ?? []
        let pendingChanged = pending != pendingDownloadTrackIDs
        pendingDownloadTrackIDs = pending
        let released = self.held && !held
        self.held = held
        if next == request {
            // An active worker rechecks eligibility after its current song.
            // An idle window resumes with its original byte/track accounting.
            if pendingChanged || released, let next, worker == nil, !windowStopped, !held { startWorker(next) }
            return
        }
        cancel()
        request = next
        completedTrackIDs = []
        windowBytes = 0
        visitedTrackIDs = next.map { Set([$0.currentTrackID]) } ?? []
        windowStopped = false
        guard let next else { return }
        forgetResolutions(keeping: Set(next.tracks.map(\.id)), quality: next.quality)
        guard !held else { return }
        startWorker(next)
    }

    func cancel() {
        generation += 1
        request = nil
        worker?.cancel()
        worker = nil
    }

    private func startWorker(_ request: QueuePrefetchRequest) {
        let ticket = generation
        worker = Task { [weak self] in
            guard let self, self.isCurrent(ticket) else { return }
            await self.run(request, ticket: ticket)
            if self.isCurrent(ticket) { self.worker = nil }
        }
    }

    private func isCurrent(_ ticket: Int) -> Bool { ticket == generation && !Task.isCancelled }

    /// The song's answer: a recent one, the one already being asked for, or a
    /// new resolve that outlives the worker that started it.
    private func resolve(_ track: Track, quality: String) async throws -> QueuePrefetchSource? {
        let key = ResolutionKey(trackID: track.id, quality: quality)
        let now = ProcessInfo.processInfo.systemUptime
        let task: Task<QueuePrefetchSource?, Error>
        switch resolutions[key] {
        case .finished(let source, let time)?
            where now - time < (source == nil ? Self.missingLifetime : Self.foundLifetime):
            return source
        case .running(let running)?:
            task = running
        default:
            let resolver = resolver
            task = Task { try await resolver(track, quality) }
            resolutions[key] = .running(task)
        }
        do {
            let source = try await task.value
            if case .running(let running)? = resolutions[key], running == task {
                resolutions[key] = .finished(source, at: ProcessInfo.processInfo.systemUptime)
            }
            return source
        } catch {
            if case .running(let running)? = resolutions[key], running == task { resolutions[key] = nil }
            throw error
        }
    }

    /// An address that failed to download is not offered again.
    private func forgetResolution(of trackID: Int, quality: String) {
        resolutions[ResolutionKey(trackID: trackID, quality: quality)] = nil
    }

    /// Drops the answers for songs that left the window, stopping those
    /// still being asked for: the queue moved on without them.
    private func forgetResolutions(keeping trackIDs: Set<Int>, quality: String) {
        for (key, resolution) in resolutions where !trackIDs.contains(key.trackID) || key.quality != quality {
            if case .running(let task) = resolution { task.cancel() }
            resolutions[key] = nil
        }
    }

    private func run(_ request: QueuePrefetchRequest, ticket: Int) async {
        let tracks = limits.window(request.tracks)
        while let track = tracks.first(where: { !visitedTrackIDs.contains($0.id) && !pendingDownloadTrackIDs.contains($0.id) }) {
            guard isCurrent(ticket) else { return }
            // Held: the next song waits for the release (`update`).
            guard !held else { return }
            visitedTrackIDs.insert(track.id)
            if isDownloaded(track.id) { continue }
            do {
                if let cached = try await cache.entry(for: track.id, goal: Self.goal(request.quality)) {
                    guard isCurrent(ticket) else { return }
                    guard cached.metadata.byteCount <= limits.bytes - windowBytes else { windowStopped = true; return }
                    windowBytes += cached.metadata.byteCount
                    continue
                }
                guard isCurrent(ticket) else { return }
                guard let source = try await resolve(track, quality: request.quality) else { continue }
                guard isCurrent(ticket) else { return }
                // A better copy is already cached: nothing to fetch.
                guard try await cache.keeps(trackID: track.id, served: source.servedQuality) else { continue }
                guard isCurrent(ticket) else { return }
                guard !pendingDownloadTrackIDs.contains(track.id) else { visitedTrackIDs.remove(track.id); continue }
                let limitMB = await cacheLimitMB()
                guard isCurrent(ticket) else { return }
                // A song the cache could never hold is skipped; one the window
                // has no room for ends the window.
                guard CachingAudioResourceLoader.canCache(contentLength: max(source.byteCount, 1), maximumSizeMB: limitMB) else { continue }
                guard source.byteCount <= limits.bytes - windowBytes else { windowStopped = true; return }
                let stored: Int64?
                do {
                    stored = try await store(source, track: track, quality: request.quality, limitMB: limitMB, ticket: ticket)
                } catch {
                    if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                        forgetResolution(of: track.id, quality: request.quality)
                    }
                    throw error
                }
                guard isCurrent(ticket) else { return }
                guard let stored else { continue }
                windowBytes += stored
                await completion(track)
                if isCurrent(ticket) { completedTrackIDs.append(track.id) }
            } catch {
                guard isCurrent(ticket) else { return }
                // Network trouble ends this window rather than retrying on a
                // playback timer; an unavailable song only consumes its slot.
                if error is URLError { windowStopped = true; return }
            }
        }
    }

    /// Downloads one song into the cache. Returns its byte count, or nil when
    /// the cache would not keep it: too large for the limit, cleared meanwhile,
    /// or of a type it cannot name.
    private func store(_ source: QueuePrefetchSource, track: Track, quality: String, limitMB: Int, ticket: Int) async throws -> Int64? {
        let fileManager = FileManager.default
        let temporary: URL
        let contentType: String?
        var decryptedExtension: String?
        if source.url.isFileURL {
            // A decrypted copy is already on disk; the cache keeps its own,
            // since the decrypted copies are pruned on their own schedule.
            temporary = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try fileManager.copyItem(at: source.url, to: temporary)
            contentType = nil
        } else {
            let lock = try ContentDecryption.fileLock(for: source.url)
            let remoteURL = ContentDecryption.remote(source.url)
            var urlRequest = URLRequest(url: NeteaseCDNHost.preferred(for: remoteURL))
            urlRequest.allowsExpensiveNetworkAccess = false
            urlRequest.allowsConstrainedNetworkAccess = false
            if lock != nil {
                urlRequest.setValue(CustomAudioSource.lxUserAgent, forHTTPHeaderField: "User-Agent")
                for (field, value) in EncryptedAudio.downloadHeaders(for: remoteURL) {
                    urlRequest.setValue(value, forHTTPHeaderField: field)
                }
            }
            let (downloaded, response) = try await downloadWithFailover(urlRequest, ticket: ticket)
            let http = response as? HTTPURLResponse
            guard let http, (200..<300).contains(http.statusCode) else {
                try? fileManager.removeItem(at: downloaded)
                throw URLError(.badServerResponse)
            }
            if let lock {
                defer { try? fileManager.removeItem(at: downloaded) }
                let plain = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                let decrypt = Task.detached(priority: .utility) { try lock.decryptFile(downloaded, to: plain) }
                let container = try await withTaskCancellationHandler { try await decrypt.value } onCancel: { decrypt.cancel() }
                temporary = plain
                decryptedExtension = container.fileExtension
                contentType = nil
            } else {
                temporary = downloaded
                contentType = http.mimeType ?? http.value(forHTTPHeaderField: "Content-Type")
            }
        }
        var kept = false
        defer { if !kept { try? fileManager.removeItem(at: temporary) } }
        guard isCurrent(ticket) else { return nil }
        let byteCount = Int64((try? temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        guard byteCount > 0 else { throw URLError(.zeroByteResource) }
        guard CachingAudioResourceLoader.canCache(contentLength: byteCount, maximumSizeMB: limitMB) else { return nil }
        guard let fileExtension = decryptedExtension.flatMap({ Self.sanitized($0) })
            ?? source.fileExtension.flatMap({ Self.sanitized($0) })
            ?? CachingAudioResourceLoader.fileExtension(for: source.url, contentType: contentType) else { return nil }
        let session = try await cache.beginWrite(trackID: track.id, requestedQuality: quality, servedQuality: source.servedQuality,
                                                 source: source.cacheSource, servedBitrate: source.servedBitrate,
                                                 origin: source.origin, fileExtension: fileExtension, maximumSizeMB: limitMB)
        do {
            try fileManager.removeItem(at: session.partialFileURL)
            try fileManager.moveItem(at: temporary, to: session.partialFileURL)
            kept = true
        } catch {
            try? await cache.discard(session)
            throw error
        }
        switch try await cache.commitAndRetain(session, byteCount: byteCount, contentType: contentType) {
        case .retained(_, let lease):
            try? await cache.release(lease)
            return byteCount
        case .deferredDiscard, .rejectedForCurrentLimit:
            try? await cache.discard(session)
            return nil
        }
    }

    private func downloadWithFailover(_ request: URLRequest, ticket: Int, canRetry: Bool = true) async throws -> (URL, URLResponse) {
        do {
            let result = try await download(request)
            if let url = result.1.url { NeteaseCDNHost.markReachable(url) }
            return result
        } catch {
            // The async download API does not expose the response on failure.
            // A timeout could be mid-body, so only report definite connection
            // failures here rather than poisoning a host that already answered.
            guard isCurrent(ticket), (error as NSError).code != NSURLErrorTimedOut,
                  let url = request.url,
                  let twin = NeteaseCDNHost.failover(from: url, after: error), canRetry else { throw error }
            var retry = request
            retry.url = twin
            return try await downloadWithFailover(retry, ticket: ticket, canRetry: false)
        }
    }

    private static func sanitized(_ fileExtension: String) -> String? {
        let value = fileExtension.lowercased()
        guard !value.isEmpty, value.count <= 10, value.unicodeScalars.allSatisfy(CharacterSet.alphanumerics.contains) else { return nil }
        return CachingAudioResourceLoader.resourceContentType(for: value) == nil ? nil : value
    }

    /// The stream playback would choose for the song (`PlaybackSourceResolver`),
    /// without Qishui, which downloads whole files. Trial fragments are left
    /// to playback, which knows how to fall back. An encrypted custom-source
    /// file arrives as its decrypted local copy, which the cache takes as it is.
    static func resolveSongURL(track: Track, quality: String) async throws -> QueuePrefetchSource? {
        await MainActor.run { PlatformCatalogStore.shared.restore(track) }
        // Behind playback in the custom sources' queue (`CustomSourcePriority`).
        let resolution = await CustomSourcePriority.$current.withValue(.prefetch) {
            await PlaybackSourceResolver.resolve(track, purpose: .prefetch)
        }
        if let source = resolution.external {
            let byteCount = source.url.isFileURL
                ? Int64((try? source.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) : 0
            return .init(url: source.url, servedQuality: source.quality?.rawValue, byteCount: byteCount,
                         fileExtension: source.url.pathExtension.isEmpty ? nil : source.url.pathExtension,
                         cacheSource: .external(source.displayName), servedBitrate: source.bitrate,
                         origin: AudioCacheOrigin(sourceID: source.id, pin: source.pin, bestFor: Self.goal(quality)))
        }
        guard let data = resolution.data, !resolution.isTrial, let url = resolution.url else { return nil }
        let byteCount = url.isFileURL
            ? Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            : Int64(max(data.size, 0))
        let ext = url.isFileURL && !url.pathExtension.isEmpty ? url.pathExtension : data.type
        return .init(url: url, servedQuality: data.level, byteCount: byteCount, fileExtension: ext,
                     cacheSource: .netease, servedBitrate: data.br > 0 ? data.br : nil,
                     origin: AudioCacheOrigin(bestFor: Self.goal(quality)))
    }

    /// The goal prefetch fills the cache for: the playback goal, at the
    /// request's tier. Prefetch runs only while "always highest" is off.
    static func goal(_ quality: String) -> QualityRace.Goal {
        var goal = QualityRace.Goal.current
        if let wanted = AudioQuality(rawValue: quality) { goal.wanted = wanted }
        return goal
    }

    /// Track metadata and artwork a cached song shows offline, like a download.
    static func keepPlaybackData(track: Track) async {
        await OfflineMetadataStore.shared.keepPlaybackData(track: track, scope: DownloadManager.scope)
    }
}

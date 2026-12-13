import Combine
import Foundation
import os.log

/// Songs played on this device, from every platform, newest first. Independent of
/// the platforms' own histories: it needs no account and no network.
@MainActor
final class LocalPlaybackHistory: ObservableObject {
    static let shared = LocalPlaybackHistory(file: CodaPaths.applicationSupport.appendingPathComponent("playback-history.json"))
    nonisolated static let limit = 500

    private struct Entry: Codable {
        let track: Track
        let playedAt: Date
    }

    private enum Operation {
        case play(RecentSongPlayRecord)
        case clear
    }

    private nonisolated static let log = Logger(subsystem: "wow.caicai.coda", category: "local-history")

    @Published private(set) var records: [RecentSongPlayRecord] = []
    @Published private(set) var isLoaded = false
    private let file: URL
    /// Changes made before the saved history could be read.
    private var pending: [Operation] = []
    private var loading: Task<Void, Never>?
    private var writing: Task<Void, Never>?

    init(file: URL) { self.file = file }

    var tracks: [Track] { records.map(\.song) }

    /// A file that exists but cannot be read yet (a locked device) is retried later,
    /// never replaced.
    func load() async {
        if isLoaded { return }
        if let loading { return await loading.value }
        let task = Task { [file] in
            let saved = await Task.detached(priority: .userInitiated) { Self.read(file) }.value
            guard let saved else { return }
            saved.forEach { PlatformCatalogStore.shared.restore($0.song) }
            var result = saved
            for operation in pending {
                switch operation {
                case .play(let record): result = Self.inserting(record, into: result)
                case .clear: result = []
                }
            }
            let changed = !pending.isEmpty
            pending = []
            records = result
            isLoaded = true
            if changed { save() }
        }
        loading = task
        await task.value
        loading = nil
    }

    func record(_ track: Track, at date: Date = .now) {
        let record = RecentSongPlayRecord(song: track, playedAt: date)
        if isLoaded {
            records = Self.inserting(record, into: records)
            save()
        } else {
            pending.append(.play(record))
            Task { await load() }
        }
    }

    func clear() {
        if isLoaded {
            records = []
            save()
        } else {
            pending = [.clear]
            Task { await load() }
        }
    }

    func waitForPendingWrites() async { await writing?.value }

    /// A song keeps only its latest play. IDs never repeat across platforms.
    nonisolated static func inserting(_ record: RecentSongPlayRecord, into records: [RecentSongPlayRecord]) -> [RecentSongPlayRecord] {
        Array(([record] + records.filter { $0.song.id != record.song.id }).prefix(limit))
    }

    private nonisolated static func read(_ file: URL) -> [RecentSongPlayRecord]? {
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        catch { return nil }
        guard let entries = try? JSONDecoder().decode([Entry].self, from: data) else {
            log.error("The saved local history is damaged; starting over")
            return []
        }
        return entries.map { RecentSongPlayRecord(song: $0.track, playedAt: $0.playedAt) }
    }

    private func save() {
        let entries = records.map { Entry(track: $0.song, playedAt: $0.playedAt) }
        let previous = writing
        writing = Task.detached(priority: .utility) { [file] in
            await previous?.value
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(entries).write(to: file, options: .atomic)
                try DownloadFileProtection.protect(file)
            } catch {
                Self.log.error("Local history was not saved: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

/// Adds a song to the local history once the engine has played audible audio,
/// whichever platform, account or source it came from, and logs how long each
/// play was heard for the listening report.
@MainActor
final class LocalHistoryRecorder {
    /// Listening logged while a song plays, so a killed app loses little.
    static let logInterval: TimeInterval = 30

    private let history: LocalPlaybackHistory
    private let log: ListeningLog
    private let clock: () -> TimeInterval
    private let now: () -> Date
    private var track: Track?
    private var listening = PlaybackListeningAccumulator()
    private var recorded = false
    private var event: ListeningEvent?
    private var loggedSeconds: TimeInterval = 0

    init(history: LocalPlaybackHistory? = nil, log: ListeningLog? = nil,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         now: @escaping () -> Date = { .now }) {
        self.history = history ?? .shared
        self.log = log ?? .shared
        self.clock = clock
        self.now = now
    }

    func begin(_ track: Track) {
        guard self.track?.id != track.id else { return }
        finish()
        self.track = track
        listening = PlaybackListeningAccumulator()
        recorded = false
        event = nil
        loggedSeconds = 0
    }

    func sample(position: TimeInterval, advancing: Bool) {
        guard let track else { return }
        listening.sample(position: position, advancing: advancing, uptime: clock())
        guard listening.seconds >= 0.25 else { return }
        if event == nil {
            event = ListeningEvent(id: UUID(), trackID: track.id, startedAt: now(), seconds: 0, duration: track.duration)
        }
        if !recorded {
            recorded = true
            history.record(track)
        }
        if listening.seconds - loggedSeconds >= Self.logInterval { logListening() }
    }

    func discontinuity() { listening.discontinuity() }

    /// Saves the listening so far without ending the play, before the app may be suspended.
    func checkpoint() { logListening() }

    func finish() {
        logListening()
        track = nil
        event = nil
    }

    private func logListening() {
        guard let track, var event, listening.seconds > loggedSeconds else { return }
        event.seconds = listening.seconds
        self.event = event
        loggedSeconds = listening.seconds
        log.record(event, track: track)
    }
}

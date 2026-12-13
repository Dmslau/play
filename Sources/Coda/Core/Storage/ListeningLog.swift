import Combine
import Foundation
import os.log
#if os(iOS)
import UIKit
#endif

/// One stretch of listening to one song, on one device.
struct ListeningEvent: Codable, Hashable, Identifiable {
    /// Unique across devices, so logs merged from several devices never double count.
    let id: UUID
    let trackID: Int
    /// When audible playback of this song began.
    let startedAt: Date
    /// Audio actually heard, not the position reached: seeks and stalls do not count.
    var seconds: TimeInterval
    /// The song's length, so short songs can count as a play before 30 seconds.
    let duration: TimeInterval

    private enum CodingKeys: String, CodingKey {
        case id, trackID = "t", startedAt = "at", seconds = "s", duration = "d"
    }

    /// Listening long enough to count as a play: 30 seconds, or half of a shorter song.
    var countsAsPlay: Bool {
        let threshold = duration > 0 ? min(30, max(duration / 2, ListeningLog.minimumSeconds)) : 30
        return seconds >= threshold
    }
}

/// The device a listening log was recorded on.
struct ListeningDevice: Codable, Hashable, Identifiable {
    enum Kind: String, Codable { case mac, iPhone, iPad, other }

    let id: String
    var name: String
    var kind: Kind

    var icon: String {
        switch kind {
        case .mac: return "laptopcomputer"
        case .iPhone: return "iphone"
        case .iPad: return "ipad"
        case .other: return "desktopcomputer"
        }
    }

    /// This device. The id is generated once and kept, so a renamed device keeps its log.
    @MainActor static let current: ListeningDevice = {
        let key = "listening.deviceID"
        let defaults = UserDefaults.standard
        let id = defaults.string(forKey: key) ?? {
            let id = UUID().uuidString
            defaults.set(id, forKey: key)
            return id
        }()
        #if os(macOS)
        return ListeningDevice(id: id, name: Host.current().localizedName ?? "Mac", kind: .mac)
        #else
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        return ListeningDevice(id: id, name: UIDevice.current.name, kind: pad ? .iPad : .iPhone)
        #endif
    }()
}

/// One device's whole log: the unit that is saved, and that a sync service
/// (WebDAV, iCloud Drive…) copies between devices. Each device only ever writes
/// its own snapshot, so devices never overwrite each other's listening.
struct ListeningLogSnapshot: Codable {
    static let currentFormat = 1

    var format = currentFormat
    var device: ListeningDevice
    var updatedAt: Date
    var tracks: [Track]
    var events: [ListeningEvent]

    /// The file name a snapshot is stored under, here and on a sync service.
    static func fileName(for deviceID: String) -> String { "listening-\(deviceID).json" }
    var fileName: String { Self.fileName(for: device.id) }

    func encoded() throws -> Data { try JSONEncoder().encode(self) }

    static func decode(_ data: Data) throws -> ListeningLogSnapshot {
        let snapshot = try JSONDecoder().decode(ListeningLogSnapshot.self, from: data)
        guard snapshot.format <= currentFormat else { throw ListeningLogError.newerFormat }
        return snapshot
    }
}

enum ListeningLogError: LocalizedError {
    case newerFormat
    case ownDevice

    var errorDescription: String? {
        switch self {
        case .newerFormat: return String(localized: "听歌记录来自更新版本的 Coda，请先更新应用")
        case .ownDevice: return String(localized: "这是本机的听歌记录")
        }
    }
}

/// Every play, with how long it was heard, for the listening report. Unlike
/// `LocalPlaybackHistory` it keeps repeated plays and needs no account.
///
/// This device's log is in `own`; logs copied from other devices sit next to it,
/// one snapshot per device, and `events` is all of them together.
@MainActor
final class ListeningLog: ObservableObject {
    static let shared = ListeningLog(directory: CodaPaths.applicationSupport.appendingPathComponent("ListeningLog"),
                                     device: .current)
    /// Shorter listens are skips: not kept at all.
    nonisolated static let minimumSeconds: TimeInterval = 5

    private enum Operation {
        case upsert(ListeningEvent, Track)
        case clear
    }

    private nonisolated static let log = Logger(subsystem: "wow.caicai.coda", category: "listening-log")

    /// Every device's listening, oldest first.
    @Published private(set) var events: [ListeningEvent] = []
    @Published private(set) var tracks: [Int: Track] = [:]
    /// Which device each event was played on.
    @Published private(set) var eventDevices: [UUID: String] = [:]
    /// This device first, then the ones imported.
    @Published private(set) var devices: [ListeningDevice] = []
    @Published private(set) var isLoaded = false

    let device: ListeningDevice
    private let directory: URL
    private var own: ListeningLogSnapshot
    private var others: [String: ListeningLogSnapshot] = [:]
    private var pending: [Operation] = []
    private var loading: Task<Void, Never>?
    private var writing: Task<Void, Never>?

    init(directory: URL, device: ListeningDevice) {
        self.directory = directory
        self.device = device
        own = ListeningLogSnapshot(device: device, updatedAt: .distantPast, tracks: [], events: [])
    }

    private var ownFile: URL { directory.appendingPathComponent(own.fileName) }

    func load() async {
        if isLoaded { return }
        if let loading { return await loading.value }
        let task = Task { [directory, device] in
            let saved = await Task.detached(priority: .userInitiated) { Self.read(directory, device: device) }.value
            guard let saved else { return }
            own = saved.own
            own.device = device
            others = saved.others
            // Songs from other platforms play again once their source details are known.
            for snapshot in [own] + Array(others.values) { snapshot.tracks.forEach { PlatformCatalogStore.shared.restore($0) } }
            for operation in pending {
                switch operation {
                case .upsert(let event, let track): Self.apply(event, track, to: &own)
                case .clear: own.events = []; own.tracks = []; others = [:]
                }
            }
            let changed = !pending.isEmpty
            pending = []
            publish()
            isLoaded = true
            if changed { save() }
        }
        loading = task
        await task.value
        loading = nil
    }

    /// Adds a listen, or updates the one with the same id as it goes on.
    func record(_ event: ListeningEvent, track: Track) {
        guard event.seconds >= Self.minimumSeconds else { return }
        if isLoaded {
            Self.apply(event, track, to: &own)
            own.updatedAt = .now
            publishIncremental(event, track: track)
            save(pruneUnusedTracks: false)
        } else {
            pending.append(.upsert(event, track))
            Task { await load() }
        }
    }

    /// Forgets all listening, this device's and the copies of other devices'.
    func clear() {
        if isLoaded {
            own.events = []
            own.tracks = []
            own.updatedAt = .now
            others = [:]
            publish()
            save(removingOthers: true)
        } else {
            pending = [.clear]
            Task { await load() }
        }
    }

    // MARK: Sync

    /// This device's snapshot, ready to upload.
    func exportSnapshot() async throws -> Data {
        await load()
        return try own.encoded()
    }

    /// Takes in another device's snapshot. A newer copy of the same device replaces
    /// the older one; listening is never double counted, since events keep their ids.
    @discardableResult
    func importSnapshot(_ data: Data) async throws -> ListeningLogSnapshot {
        await load()
        let snapshot = try ListeningLogSnapshot.decode(data)
        guard snapshot.device.id != device.id else { throw ListeningLogError.ownDevice }
        if let existing = others[snapshot.device.id], existing.updatedAt > snapshot.updatedAt { return existing }
        others[snapshot.device.id] = snapshot
        snapshot.tracks.forEach { PlatformCatalogStore.shared.restore($0) }
        publish()
        let file = directory.appendingPathComponent(snapshot.fileName)
        let previous = writing
        writing = Task.detached(priority: .utility) {
            await previous?.value
            Self.write(data, to: file)
        }
        return snapshot
    }

    func waitForPendingWrites() async { await writing?.value }

    // MARK: Storage

    private func publishIncremental(_ event: ListeningEvent, track: Track) {
        tracks[track.id] = track
        if let index = events.lastIndex(where: { $0.id == event.id }) {
            let updated = max(events[index].seconds, event.seconds)
            if updated > events[index].seconds {
                events[index].seconds = updated
            }
            if eventDevices[event.id] != device.id {
                eventDevices[event.id] = device.id
            }
            return
        }
        if events.last.map({ $0.startedAt <= event.startedAt }) ?? true {
            events.append(event)
            eventDevices[event.id] = device.id
            if devices.isEmpty { devices = [device] }
            return
        }
        publish()
    }

    private func publish() {
        var tracks: [Int: Track] = [:]
        var events: [UUID: ListeningEvent] = [:]
        var eventDevices: [UUID: String] = [:]
        // Other devices first, so this device's copy of a song wins.
        for snapshot in others.values.sorted(by: { $0.updatedAt < $1.updatedAt }) + [own] {
            for track in snapshot.tracks { tracks[track.id] = track }
            for event in snapshot.events {
                if let existing = events[event.id], existing.seconds >= event.seconds { continue }
                events[event.id] = event
                eventDevices[event.id] = snapshot.device.id
            }
        }
        self.tracks = tracks
        self.events = events.values.sorted { $0.startedAt < $1.startedAt }
        self.eventDevices = eventDevices
        devices = [device] + others.values.map(\.device).sorted { $0.name < $1.name }
    }

    private static func apply(_ event: ListeningEvent, _ track: Track, to snapshot: inout ListeningLogSnapshot) {
        if let index = snapshot.tracks.firstIndex(where: { $0.id == track.id }) {
            snapshot.tracks[index] = track
        } else {
            snapshot.tracks.append(track)
        }
        // Updates are for the listen in progress, almost always the last one.
        if let index = snapshot.events.lastIndex(where: { $0.id == event.id }) {
            snapshot.events[index].seconds = max(snapshot.events[index].seconds, event.seconds)
        } else {
            snapshot.events.append(event)
        }
    }

    private struct Saved {
        var own: ListeningLogSnapshot
        var others: [String: ListeningLogSnapshot]
    }

    private nonisolated static func read(_ directory: URL, device: ListeningDevice) -> Saved? {
        let empty = ListeningLogSnapshot(device: device, updatedAt: .distantPast, tracks: [], events: [])
        let ownName = ListeningLogSnapshot.fileName(for: device.id)
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: directory.path) }
        catch CocoaError.fileReadNoSuchFile { return Saved(own: empty, others: [:]) }
        catch { return nil }
        var saved = Saved(own: empty, others: [:])
        for name in names where name.hasPrefix("listening-") && name.hasSuffix(".json") {
            let data: Data
            // A file that exists but cannot be read yet (a locked device) is retried later, never replaced.
            do { data = try Data(contentsOf: directory.appendingPathComponent(name)) } catch { return nil }
            guard let snapshot = try? ListeningLogSnapshot.decode(data) else {
                log.error("Skipping a damaged listening log: \(name, privacy: .public)")
                continue
            }
            if name == ownName { saved.own = snapshot } else { saved.others[snapshot.device.id] = snapshot }
        }
        return saved
    }

    private func save(removingOthers: Bool = false, pruneUnusedTracks: Bool = true) {
        if pruneUnusedTracks {
            // Only songs still listened to are kept with the log.
            let used = Set(own.events.map(\.trackID))
            own.tracks.removeAll { !used.contains($0.id) }
        }
        let snapshot = own
        let file = ownFile
        let directory = directory
        let previous = writing
        writing = Task.detached(priority: .utility) {
            await previous?.value
            if removingOthers, let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) {
                for name in names where name != file.lastPathComponent {
                    try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
                }
            }
            do { Self.write(try snapshot.encoded(), to: file) }
            catch { Self.log.error("The listening log was not encoded: \(error.localizedDescription, privacy: .public)") }
        }
    }

    private nonisolated static func write(_ data: Data, to file: URL) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            try DownloadFileProtection.protect(file)
        } catch {
            log.error("The listening log was not saved: \(error.localizedDescription, privacy: .public)")
        }
    }
}

// MARK: - Sync

/// Where devices exchange their listening logs: a folder on a WebDAV server,
/// iCloud Drive and so on. It only stores files by name; merging happens here.
protocol ListeningSyncTransport: Sendable {
    /// The names of the files in the shared folder.
    func listFiles() async throws -> [String]
    func download(_ name: String) async throws -> Data
    func upload(_ data: Data, as name: String) async throws
}

/// Uploads this device's log and takes in every other device's.
@MainActor
enum ListeningLogSync {
    struct Result {
        var imported: [ListeningDevice] = []
        var failures: [String: Error] = [:]
    }

    static func sync(_ log: ListeningLog, using transport: ListeningSyncTransport) async throws -> Result {
        let ownName = ListeningLogSnapshot.fileName(for: log.device.id)
        try await transport.upload(try await log.exportSnapshot(), as: ownName)
        var result = Result()
        for name in try await transport.listFiles()
        where name != ownName && name.hasPrefix("listening-") && name.hasSuffix(".json") {
            do {
                result.imported.append(try await log.importSnapshot(try await transport.download(name)).device)
            } catch {
                result.failures[name] = error
            }
        }
        return result
    }
}

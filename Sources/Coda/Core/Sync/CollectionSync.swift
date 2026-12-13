import CryptoKit
import Foundation
import os

/// One thing in a synced list: a saved account, a plugin, a plugin index.
protocol SyncedItem: Codable, Equatable, Sendable {
    /// What counts as a change worth publishing. Values that every device
    /// refreshes by itself (a nickname, an avatar) stay out of it.
    var contentDigest: String { get }
    /// On the first contact between a device's own copy and a synced one:
    /// whether the synced copy replaces this one.
    func yields(to remote: Self) -> Bool
}

extension SyncedItem {
    static func digest(of value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return Data(SHA256.hash(data: (try? encoder.encode(value)) ?? Data())).hexString
    }
}

struct SyncedEntry<Value: SyncedItem>: Codable, Equatable, Sendable {
    /// nil is a deletion: the item was signed out or uninstalled.
    let value: Value?
    let revision: SyncRevision
}

/// A device's view of a list. Every entry carries the revision of its last
/// edit, so the newest edit wins item by item, deletions included.
struct SyncedCollection<Value: SyncedItem>: Codable, Equatable, Sendable {
    var entries: [String: SyncedEntry<Value>] = [:]

    mutating func merge(_ other: Self) {
        entries.merge(other.entries) { $0.revision < $1.revision ? $1 : $0 }
    }
}

/// Access to the sync folder for items that keep files next to their record.
struct SyncTransport: Sendable {
    let repository: SyncRepository
    let connectionID: UUID
    let deviceID: UUID
}

enum SyncOutcome {
    case applied
    /// Not possible right now (the app is still starting, accounts are switching).
    case later
    /// Never possible on this device for this revision.
    case rejected
}

/// What a list on this device looks like and how to change it.
struct SyncSource<Value: SyncedItem> {
    var prepare: @MainActor () async -> Void = {}
    var items: @MainActor () -> [String: Value]
    var apply: @MainActor (String, Value, SyncTransport) async throws -> SyncOutcome
    var remove: @MainActor (String) async throws -> SyncOutcome
    /// Runs once after a round changed something here.
    var finish: @MainActor () async -> Void = {}
    /// Uploads the files the published items need, before the record names them.
    var uploadFiles: @MainActor ([String: Value], SyncTransport, _ force: Bool) async throws -> Void = { _, _, _ in }

    /// A list nothing is in and nothing is added to.
    static var empty: Self {
        Self(items: { [:] }, apply: { _, _, _ in .rejected }, remove: { _ in .rejected })
    }
}

/// Keeps one list the same on every device.
///
/// Deletions are only published when the user asked for one
/// (`recordRemoval`). An item that is merely missing, say because the
/// keychain could not be read, is restored instead of deleted everywhere.
@MainActor
final class CollectionSync<Value: SyncedItem> {
    private struct Known: Codable, Equatable {
        /// nil once deleted.
        var digest: String?
        var revision: SyncRevision
    }

    /// Holds digests, never credentials: this is kept in UserDefaults.
    private struct State: Codable, Equatable {
        var deviceID: UUID?
        var known: [String: Known] = [:]
        var removed: Set<String> = []
    }

    private let domain: SyncRepository.Domain
    private let source: SyncSource<Value>
    private let defaults: UserDefaults
    private let log = Logger(subsystem: "wow.caicai.coda", category: "collection-sync")
    private var stateKey: String { "sync.collection.\(domain.rawValue)" }
    private var state: State
    private var savedState: State
    /// This device's published entries, including ones it could not apply.
    private var published: SyncedCollection<Value>?
    private var rejected: [String: SyncRevision] = [:]
    private var needsInitialRead = true
    private var forcesPublication = false
    private var hasWithdrawn = false

    init(domain: SyncRepository.Domain, source: SyncSource<Value>, defaults: UserDefaults) {
        self.domain = domain
        self.source = source
        self.defaults = defaults
        state = defaults.data(forKey: "sync.collection.\(domain.rawValue)")
            .flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
        savedState = state
    }

    func resetConnection() {
        published = nil
        rejected = [:]
        needsInitialRead = true
        forcesPublication = false
        hasWithdrawn = false
    }

    /// The user turned this list off on this device. Nothing changes here or
    /// on other devices; only this device's copies leave the folder. Its
    /// deletions stay, for devices that have not seen them yet. Turning the
    /// list on again is a first contact, so what is here then is kept.
    func withdraw(repository: SyncRepository, connectionID: UUID, clock: SyncRevisionClock) async throws {
        guard !hasWithdrawn else { return }
        state = State()
        persist()
        needsInitialRead = true
        forcesPublication = false
        let records: [SyncRecord<SyncedCollection<Value>>]
        // Another device's file may still be downloading; the next round tries again.
        do { records = try await repository.read(domain, as: SyncedCollection<Value>.self, connectionID: connectionID) }
        catch SyncError.downloading { return }
        try Task.checkCancellation()
        for record in records { clock.observe(record.revision.counter) }
        if var own = records.filter({ $0.id == clock.deviceID }).max(by: { $0.revision < $1.revision })?.payload,
           own.entries.values.contains(where: { $0.value != nil }) {
            own.entries = own.entries.filter { $0.value.value == nil }
            try await repository.write(try clock.makeRecord(own), domain: domain, connectionID: connectionID)
            try Task.checkCancellation()
        }
        try await source.uploadFiles([:], SyncTransport(repository: repository, connectionID: connectionID, deviceID: clock.deviceID), false)
        hasWithdrawn = true
    }

    /// The user deleted an item on this device; kept until it is published.
    func recordRemoval(_ id: String) {
        state.removed.insert(id)
        persist()
    }

    /// The next round rewrites this device's record and files even if unchanged.
    func forcePublication() { forcesPublication = true }

    /// Items refused before get another chance.
    func retryRejected() { rejected = [:] }

    func synchronize(reading: Bool, repository: SyncRepository, connectionID: UUID, clock: SyncRevisionClock) async throws {
        hasWithdrawn = false
        await source.prepare()
        try Task.checkCancellation()
        // A backup restored to another device brings this state but not the
        // keychain it describes. It says nothing about the new device's items.
        if let owner = state.deviceID, owner != clock.deviceID { state = State() }
        state.deviceID = clock.deviceID
        for known in state.known.values { clock.observe(known.revision.counter) }

        let transport = SyncTransport(repository: repository, connectionID: connectionID, deviceID: clock.deviceID)
        var deferred: Set<String> = []
        var failure: Error?
        let reads = reading || needsInitialRead || hasMissingItems
        if reads {
            let records = try await repository.read(domain, as: SyncedCollection<Value>.self, connectionID: connectionID)
            try Task.checkCancellation()
            var merged = SyncedCollection<Value>()
            for record in records {
                clock.observe(record.revision.counter)
                guard let payload = record.payload else { continue }
                for entry in payload.entries.values { clock.observe(entry.revision.counter) }
                merged.merge(payload)
            }
            published = records.filter { $0.id == clock.deviceID }.max { $0.revision < $1.revision }?.payload
            // Stamped after observing every revision, so an edit made here wins.
            try captureEdits(clock: clock)
            state.known = state.known.filter { $0.value.digest == nil || source.items()[$0.key] != nil }
            (deferred, failure) = try await apply(merged, transport: transport)
            needsInitialRead = false
        } else {
            try captureEdits(clock: clock)
        }
        for (id, value) in source.items() where state.known[id] == nil && !deferred.contains(id) && !state.removed.contains(id) {
            state.known[id] = Known(digest: value.contentDigest, revision: try clock.nextRevision())
        }
        persist()
        clock.persistCounter()
        try await publish(checksFiles: reads, transport: transport, clock: clock)
        if let failure { throw failure }
    }

    private var hasMissingItems: Bool {
        let items = source.items()
        return state.known.contains { $0.value.digest != nil && items[$0.key] == nil && !state.removed.contains($0.key) }
    }

    private func captureEdits(clock: SyncRevisionClock) throws {
        let items = source.items()
        for id in state.removed.sorted() where items[id] == nil {
            state.known[id] = Known(digest: nil, revision: try clock.nextRevision())
        }
        state.removed = []
        for (id, value) in items {
            guard let known = state.known[id], known.digest != value.contentDigest else { continue }
            state.known[id] = Known(digest: value.contentDigest, revision: try clock.nextRevision())
        }
        persist()
    }

    private func apply(_ merged: SyncedCollection<Value>, transport: SyncTransport) async throws -> (Set<String>, Error?) {
        var deferred: Set<String> = []
        var failure: Error?
        var changed = false
        for (id, entry) in merged.entries.sorted(by: { $0.key < $1.key }) {
            // Read again every time: the previous item may have taken a while.
            let local = source.items()[id]
            let known = state.known[id]
            if let known, known.revision >= entry.revision || known.digest != local?.contentDigest { continue }
            guard !state.removed.contains(id) else { continue }
            if entry.value?.contentDigest == local?.contentDigest {
                state.known[id] = Known(digest: local?.contentDigest, revision: entry.revision)
                continue
            }
            // First contact: an old deletion does not take what this device has.
            if known == nil, let local {
                guard let value = entry.value, local.yields(to: value) else { continue }
            }
            guard rejected[id] != entry.revision else { continue }
            do {
                let outcome: SyncOutcome
                if let value = entry.value { outcome = try await source.apply(id, value, transport) }
                else { outcome = try await source.remove(id) }
                try Task.checkCancellation()
                switch outcome {
                case .applied:
                    // What is here now is in sync, even where it differs in
                    // detail; stamping it as an edit would bounce between devices.
                    state.known[id] = Known(digest: source.items()[id]?.contentDigest, revision: entry.revision)
                    persist()
                    changed = true
                case .later: deferred.insert(id)
                case .rejected: rejected[id] = entry.revision
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch SyncError.unavailable {
                throw SyncError.unavailable
            } catch SyncError.downloading {
                deferred.insert(id)
                failure = failure ?? SyncError.downloading
            } catch {
                rejected[id] = entry.revision
                log.error("Could not apply \(self.domain.rawValue, privacy: .public) item: \(error.localizedDescription, privacy: .public)")
                RunLog.warning(.sync, "同步的\(domain == .plugins ? "插件" : "账号") \(id.prefix(while: { $0 != ":" })) 未能应用：\(error.localizedDescription)")
            }
        }
        if changed { await source.finish() }
        return (deferred, failure)
    }

    private func publish(checksFiles: Bool, transport: SyncTransport, clock: SyncRevisionClock) async throws {
        let items = source.items()
        // Entries this device published but cannot hold stay available to others.
        var next = published ?? SyncedCollection()
        for (id, known) in state.known {
            if known.digest == nil { next.entries[id] = SyncedEntry(value: nil, revision: known.revision) }
            else if let value = items[id] { next.entries[id] = SyncedEntry(value: value, revision: known.revision) }
        }
        let changed = next.entries.mapValues(\.revision) != (published?.entries.mapValues(\.revision) ?? [:])
        let force = forcesPublication
        guard changed || force || checksFiles else { return }
        try await source.uploadFiles(next.entries.compactMapValues(\.value), transport, force)
        try Task.checkCancellation()
        guard changed || (force && !next.entries.isEmpty) else { forcesPublication = false; return }
        let record = try clock.makeRecord(next)
        try await transport.repository.write(record, domain: domain, connectionID: transport.connectionID)
        try Task.checkCancellation()
        published = next
        forcesPublication = false
    }

    private func persist() {
        guard state != savedState, let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: stateKey)
        savedState = state
    }
}

import Foundation
import os

/// Each installation writes only its own directory. File coordination protects
/// access through both iCloud containers and user-authorized File Provider folders.
actor SyncRepository {
    enum Domain: String, CaseIterable {
        // Plugins come before the accounts that need them.
        case playback, preferences, plugins, accounts
    }

    private var directory: URL?
    private var scopedURL: URL?
    private var connectionID: UUID?
    private var conflicts: [String: [NSFileVersion]] = [:]
    private var presenter: SyncDirectoryPresenter?
    private let log = Logger(subsystem: "wow.caicai.coda", category: "sync-repository")
    private struct FileStamp: Equatable {
        let identity: any NSObjectProtocol
        let generation: any NSObjectProtocol

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.identity.isEqual(rhs.identity) && lhs.generation.isEqual(rhs.generation)
        }
    }
    private struct CachedRecord {
        let stamp: FileStamp?
        let data: Data
        // Type erasure stays inside the generic repository cache. A different
        // requested payload type must decode and validate its own record.
        let record: Any
    }
    private var decodedFiles: [String: CachedRecord] = [:]
    private var playbackStore: PlaybackSyncStore
    private struct Manifest: Codable {
        let application: String
        let schemaVersion: Int
    }

    init(now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        playbackStore = PlaybackSyncStore(now: now)
    }

    func connect(to selectedURL: URL, connectionID: UUID) throws -> Data {
        disconnect()
        if selectedURL.startAccessingSecurityScopedResource() { scopedURL = selectedURL }
        do {
            let containsRepository = FileManager.default.fileExists(
                atPath: selectedURL.appendingPathComponent("repository.json").path
            )
            let root = containsRepository || selectedURL.lastPathComponent == CodaIdentity.syncDirectoryName
                ? selectedURL : selectedURL.appendingPathComponent(CodaIdentity.syncDirectoryName, isDirectory: true)
            try coordinate(root, writing: true) { url in
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            }
            return try connectAuthorizedDirectory(root, connectionID: connectionID)
        } catch {
            disconnect()
            throw error
        }
    }

    func restore(bookmark: Data, connectionID: UUID) throws -> Data {
        disconnect()
        var stale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        #else
        let options: URL.BookmarkResolutionOptions = .withoutUI
        #endif
        let url: URL
        do {
            url = try URL(resolvingBookmarkData: bookmark, options: options, bookmarkDataIsStale: &stale)
        } catch {
            let failure = error as NSError
            log.error("Could not restore directory authorization: \(failure.domain, privacy: .public) (\(failure.code)): \(failure.localizedDescription, privacy: .public)")
            throw SyncError.unavailable
        }
        // A deleted authorized folder requires a new grant. Do not recreate it
        // through an old bookmark or publish into a location the user removed.
        if url.startAccessingSecurityScopedResource() { scopedURL = url }
        do {
            try checkDirectory(url)
            return try connectAuthorizedDirectory(url, connectionID: connectionID)
        } catch {
            disconnect()
            throw error
        }
    }

    /// The caller owns directory authorization until failure or disconnect.
    private func connectAuthorizedDirectory(_ root: URL, connectionID: UUID) throws -> Data {
        try validateRepository(at: root)
        let bookmark: Data
        do {
            #if os(macOS)
            bookmark = try root.bookmarkData(options: .withSecurityScope)
            #else
            bookmark = try root.bookmarkData(options: .minimalBookmark)
            #endif
        } catch {
            let failure = error as NSError
            log.error("Could not save directory authorization: \(failure.domain, privacy: .public) (\(failure.code)): \(failure.localizedDescription, privacy: .public)")
            throw SyncError.unavailable
        }
        directory = root
        self.connectionID = connectionID
        return bookmark
    }

    func disconnect(connectionID: UUID? = nil) {
        if let connectionID, self.connectionID != connectionID { return }
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
        directory = nil
        self.connectionID = nil
        conflicts.removeAll()
        decodedFiles.removeAll()
        playbackStore.reset()
        if let presenter { NSFileCoordinator.removeFilePresenter(presenter) }
        presenter = nil
    }

    func observeChanges(_ onChange: @escaping @Sendable (URL) -> Void) {
        guard let directory else { return }
        if let presenter { NSFileCoordinator.removeFilePresenter(presenter) }
        let observer = SyncDirectoryPresenter(directory: directory, onChange: onChange)
        presenter = observer
        NSFileCoordinator.addFilePresenter(observer)
    }

    func read<Payload: Codable>(_ domain: Domain, as type: Payload.Type, connectionID: UUID) throws -> [SyncRecord<Payload>] {
        let directory = try connectedDirectory(connectionID: connectionID)
        let devices: [URL] = try coordinate(directory, writing: false) { root in
            let devices = root.appendingPathComponent("Devices", isDirectory: true)
            guard FileManager.default.fileExists(atPath: devices.path) else { return [] }
            return try FileManager.default.contentsOfDirectory(at: devices, includingPropertiesForKeys: nil)
                .filter { UUID(uuidString: $0.lastPathComponent) != nil }
        }
        decodedFiles = decodedFiles.filter { FileManager.default.fileExists(atPath: $0.key) }
        return try devices.flatMap { device -> [SyncRecord<Payload>] in
            let file = device.appendingPathComponent(domain.rawValue).appendingPathExtension("json")
            guard FileManager.default.fileExists(atPath: file.path) else {
                try requestPlaceholderDownload(of: file)
                return []
            }
            do {
                return try coordinate(file, writing: false) { url in
                    let records: [SyncRecord<Payload>] = try self.readVersions(at: url)
                    guard records.allSatisfy({ $0.id.uuidString == device.lastPathComponent }) else {
                        throw SyncError.invalidRecord
                    }
                    return records
                }
            } catch {
                // Devices are independent here. A malformed file only hides that
                // device's edits; one still downloading may hold newer ones, so
                // nothing is decided before it arrives.
                guard domain == .accounts || domain == .plugins else { throw error }
                if case SyncError.downloading = error { throw error }
                log.error("Could not read \(domain.rawValue, privacy: .public) for device \(device.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return []
            }
        }
    }

    /// Cache only successfully decoded content. File generations identify in-place
    /// edits; resource identity also detects atomic replacements. Providers without
    /// these identifiers compare bytes, rather than trusting timestamps or size.
    func readRecord<Payload: Codable>(at url: URL) throws -> SyncRecord<Payload> {
        let key = fileKey(for: url)
        do {
            let values = try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey,
                                                         .fileResourceIdentifierKey, .generationIdentifierKey])
            if values.ubiquitousItemDownloadingStatus == .notDownloaded {
                try FileManager.default.startDownloadingUbiquitousItem(at: url)
                throw SyncError.downloading
            }
            let stamp: FileStamp?
            if let identity = values.fileResourceIdentifier, let generation = values.generationIdentifier {
                stamp = FileStamp(identity: identity, generation: generation)
            } else { stamp = nil }
            if let stamp, let cached = decodedFiles[key], cached.stamp == stamp,
               let record = cached.record as? SyncRecord<Payload> { return record }
            let data = try Data(contentsOf: url)
            if let cached = decodedFiles[key], cached.data == data,
               let record = cached.record as? SyncRecord<Payload> {
                decodedFiles[key] = CachedRecord(stamp: stamp, data: data, record: record)
                return record
            }
            let record: SyncRecord<Payload>
            do { record = try JSONDecoder().decode(SyncRecord<Payload>.self, from: data) }
            catch is DecodingError { throw SyncError.invalidRecord }
            decodedFiles[key] = CachedRecord(stamp: stamp, data: data, record: record)
            return record
        } catch {
            decodedFiles[key] = nil
            throw error
        }
    }

    /// The caller holds file coordination for the current item and its versions.
    func readVersions<Payload: Codable>(at url: URL) throws -> [SyncRecord<Payload>] {
        let versions = NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []
        let records = try ([url] + versions.map(\.url)).map { version -> SyncRecord<Payload> in
            try readRecord(at: version)
        }
        conflicts[fileKey(for: url)] = versions.isEmpty ? nil : versions
        return records
    }

    func invalidateCache(at url: URL) {
        let key = fileKey(for: url)
        decodedFiles[key] = nil
        conflicts[key] = nil
    }

    /// File coordination and enumeration can return /var and /private/var for
    /// the same item. Both caches must use its resolved path, not URL spelling.
    private func fileKey(for url: URL) -> String {
        url.resolvingSymlinksInPath().path
    }

    /// Before iOS 17 a file that is not downloaded yet is only a hidden
    /// `.name.icloud` placeholder, which must not be taken for a missing file.
    private func requestPlaceholderDownload(of file: URL) throws {
        let placeholder = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).icloud")
        guard FileManager.default.fileExists(atPath: placeholder.path) else { return }
        try? FileManager.default.startDownloadingUbiquitousItem(at: file)
        throw SyncError.downloading
    }

    // MARK: - Plugin packages

    /// Each device keeps the packages its own record names, so a package
    /// never disappears because another device cleaned up.
    private func packagesDirectory(_ root: URL, deviceID: UUID) -> URL {
        root.appendingPathComponent("Devices/\(deviceID.uuidString)/Packages", isDirectory: true)
    }

    private static func packageName(_ digest: String) throws -> String {
        guard digest.count == 64, digest.allSatisfy({ $0.isHexDigit }) else { throw SyncError.invalidRecord }
        return digest + ".json"
    }

    func hasPackage(_ digest: String, deviceID: UUID) -> Bool {
        guard let directory, let name = try? Self.packageName(digest) else { return false }
        let file = packagesDirectory(directory, deviceID: deviceID).appendingPathComponent(name)
        return [file, file.deletingLastPathComponent().appendingPathComponent(".\(name).icloud")]
            .contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    func writePackage(_ files: [String: Data], digest: String, deviceID: UUID, connectionID: UUID) throws {
        let directory = try connectedDirectory(connectionID: connectionID)
        let file = packagesDirectory(directory, deviceID: deviceID).appendingPathComponent(try Self.packageName(digest))
        let data = try JSONEncoder().encode(files)
        try coordinate(file.deletingLastPathComponent(), writing: true) { url in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        try coordinate(file, writing: true) { try data.write(to: $0, options: .atomic) }
    }

    /// The files of a package from whichever device has it. The record can
    /// arrive before the package, which then counts as still downloading.
    func readPackage(_ digest: String, connectionID: UUID) throws -> [String: Data] {
        let directory = try connectedDirectory(connectionID: connectionID)
        let name = try Self.packageName(digest)
        let devices = directory.appendingPathComponent("Devices", isDirectory: true)
        let identities = ((try? FileManager.default.contentsOfDirectory(atPath: devices.path)) ?? []).compactMap(UUID.init(uuidString:))
        for device in identities {
            let file = packagesDirectory(directory, deviceID: device).appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: file.path) else {
                try? requestPlaceholderDownload(of: file)
                continue
            }
            let values = try? file.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
            if values?.ubiquitousItemDownloadingStatus == .notDownloaded {
                try? FileManager.default.startDownloadingUbiquitousItem(at: file)
                continue
            }
            let files = try? coordinate(file, writing: false) { url in
                try JSONDecoder().decode([String: Data].self, from: Data(contentsOf: url))
            }
            if let files { return files }
        }
        throw SyncError.downloading
    }

    /// Cleanup is best effort: a leftover package only takes space.
    func prunePackages(keeping digests: Set<String>, deviceID: UUID) {
        guard let directory else { return }
        let folder = packagesDirectory(directory, deviceID: deviceID)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        where name.hasSuffix(".json") && !name.hasPrefix(".") && !digests.contains(String(name.dropLast(5))) {
            try? coordinate(folder.appendingPathComponent(name), writing: true) { try FileManager.default.removeItem(at: $0) }
        }
    }

    /// Older builds kept this device's NetEase cookies in `login.json`;
    /// `accounts.json` replaced it.
    func removeRetiredLogin(deviceID: UUID, connectionID: UUID) {
        guard self.connectionID == connectionID, let directory else { return }
        let file = directory.appendingPathComponent("Devices/\(deviceID.uuidString)/login.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        try? coordinate(file, writing: true) { try FileManager.default.removeItem(at: $0) }
    }

    /// The connected folder's name, shown in settings.
    var directoryName: String? { directory?.lastPathComponent }

    func write<Payload: Codable>(_ record: SyncRecord<Payload>, domain: Domain, connectionID: UUID) throws {
        let directory = try connectedDirectory(connectionID: connectionID)
        let file = directory.appendingPathComponent("Devices/\(record.id.uuidString)/\(domain.rawValue).json")
        try write(record, to: file)
    }

    func write<Payload: Codable>(_ record: SyncRecord<Payload>, to file: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(record)
        try coordinate(file.deletingLastPathComponent(), writing: true) { url in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        try coordinate(file, writing: true) { url in
            self.decodedFiles[self.fileKey(for: url)] = nil
            try data.write(to: url, options: .atomic)
            let key = self.fileKey(for: url)
            let values = try url.resourceValues(forKeys: [.fileResourceIdentifierKey, .generationIdentifierKey])
            let stamp: FileStamp?
            if let identity = values.fileResourceIdentifier, let generation = values.generationIdentifier {
                stamp = FileStamp(identity: identity, generation: generation)
            } else { stamp = nil }
            self.decodedFiles[key] = CachedRecord(stamp: stamp, data: data, record: record)
            // Only retire conflict versions already read into the domain merge;
            // a version that arrived since the read must survive the next cycle.
            for version in self.conflicts[key] ?? [] {
                version.isResolved = true
                try version.remove()
                self.decodedFiles[self.fileKey(for: version.url)] = nil
            }
            self.conflicts[key] = nil
        }
    }

    func readPlayback(connectionID: UUID) throws -> PlaybackSyncStore.ReadResult {
        _ = try connectedDirectory(connectionID: connectionID)
        return try playbackStore.read(from: self, connectionID: connectionID)
    }

    func loadPlayback(_ record: SyncRecord<PlaybackCheckpoint>, connectionID: UUID) throws -> PlaybackSession {
        let directory = try connectedDirectory(connectionID: connectionID)
        return try playbackStore.load(record, from: self, directory: directory)
    }

    func writePlayback(_ record: SyncRecord<PlaybackSession>, connectionID: UUID) throws {
        let directory = try connectedDirectory(connectionID: connectionID)
        try playbackStore.write(record, to: self, directory: directory, connectionID: connectionID)
    }

    private func connectedDirectory(connectionID: UUID) throws -> URL {
        guard self.connectionID == connectionID, let directory else { throw CancellationError() }
        try checkDirectory(directory)
        return directory
    }

    private func checkDirectory(_ url: URL) throws {
        do {
            var currentURL = url
            currentURL.removeAllCachedResourceValues()
            guard try currentURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw SyncError.unavailable
            }
        } catch {
            let failure = error as NSError
            log.error("Sync directory is unavailable: \(failure.domain, privacy: .public) (\(failure.code)): \(failure.localizedDescription, privacy: .public)")
            throw SyncError.unavailable
        }
    }

    private func validateRepository(at directory: URL) throws {
        let file = directory.appendingPathComponent("repository.json")
        try coordinate(file, writing: true) { url in
            if FileManager.default.fileExists(atPath: url.path) {
                do {
                    let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url))
                    guard manifest.application == "Coda" else { throw SyncError.invalidRecord }
                    guard manifest.schemaVersion == 1 else { throw SyncError.newerVersion }
                } catch is DecodingError { throw SyncError.invalidRecord }
            } else {
                let manifest = Manifest(application: "Coda", schemaVersion: 1)
                try JSONEncoder().encode(manifest).write(to: url, options: .atomic)
            }
        }
    }

    func coordinate<T>(_ url: URL, writing: Bool, access: @escaping (URL) throws -> T) throws -> T {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var result: Result<T, Error>?
        let accessor: (URL) -> Void = { coordinatedURL in
            result = Result { try access(coordinatedURL) }
        }
        if writing {
            coordinator.coordinate(writingItemAt: url, options: [], error: &coordinationError, byAccessor: accessor)
        } else {
            coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError, byAccessor: accessor)
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw SyncError.unavailable }
        return try result.get()
    }

    func coordinate<T>(reading file: URL, writing directory: URL, access: @escaping (URL, URL) throws -> T) throws -> T {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var result: Result<T, Error>?
        coordinator.coordinate(readingItemAt: file, options: [], writingItemAt: directory, options: [],
                               error: &coordinationError) { file, directory in
            result = Result { try access(file, directory) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw SyncError.unavailable }
        return try result.get()
    }
}

private final class SyncDirectoryPresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    let presentedItemURL: URL?
    let presentedItemOperationQueue: OperationQueue
    private let onChange: @Sendable (URL) -> Void

    init(directory: URL, onChange: @escaping @Sendable (URL) -> Void) {
        presentedItemURL = directory
        self.onChange = onChange
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        presentedItemOperationQueue = queue
        super.init()
    }

    func presentedItemDidChange() {
        if let presentedItemURL { onChange(presentedItemURL) }
    }
    func presentedSubitemDidChange(at url: URL) { onChange(url) }
    func presentedSubitemDidAppear(at url: URL) { onChange(url) }
    func presentedItemDidMove(to newURL: URL) { onChange(newURL) }
}

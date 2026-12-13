import Foundation

enum DownloadStatus: String, Codable {
    case queued, resolving, downloading, waitingNetwork, paused
    case verifying, complete, failed, unavailable, cancelled

    /// Catalogs from builds that tied downloads to an account may still hold
    /// `waitingAccount`; such a job simply queues again.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? .queued
    }

    var label: String {
        switch self {
        case .queued: return String(localized: "排队中")
        case .resolving: return String(localized: "获取下载地址")
        case .downloading: return String(localized: "下载中")
        case .waitingNetwork: return String(localized: "等待可用网络")
        case .paused: return String(localized: "已暂停")
        case .verifying: return String(localized: "校验中")
        case .complete: return String(localized: "已下载")
        case .failed: return String(localized: "下载失败")
        case .unavailable: return String(localized: "暂不可下载")
        case .cancelled: return String(localized: "已取消")
        }
    }

    var isWorking: Bool { [.resolving, .downloading, .verifying].contains(self) }
    var isInProgress: Bool { [.queued, .resolving, .downloading, .waitingNetwork, .verifying].contains(self) }
    var canResume: Bool { [.paused, .failed, .unavailable, .cancelled, .waitingNetwork].contains(self) }
}

struct DownloadJob: Codable, Identifiable {
    let id: UUID
    let track: Track
    let quality: String
    var owners: Set<String>
    var status: DownloadStatus = .queued
    var allowsMetered = false
    /// The network policy the live transfer's request was built with. Approval
    /// can widen mid-transfer without restarting it; nil in older catalogs.
    var transferAllowsMetered: Bool?
    var attempt: UUID?
    var descriptor: OfflineAudioDescriptor?
    var assetID: String?
    var receivedBytes: Int64 = 0
    var expectedBytes: Int64 = 0
    var errorMessage: String?
    var metadataPending = true
    var retries = 0
    /// The source the user picked for this song; nil lets every source race.
    var pin: CustomSourcePin?
    let createdAt: Date

    init(track: Track, quality: String, owner: String, allowsMetered: Bool) {
        id = UUID()
        self.track = track
        self.quality = quality
        owners = [owner]
        self.allowsMetered = allowsMetered
        createdAt = Date()
    }

    var token: String? { attempt.map { "\(id.uuidString).\($0.uuidString)" } }
    var liveTransferAllowsMetered: Bool { transferAllowsMetered ?? allowsMetered }
    var retentionOwner: String { "download:\(id.uuidString)" }

    mutating func resetTransferState() {
        attempt = nil
        descriptor = nil
        assetID = nil
        receivedBytes = 0
        expectedBytes = 0
    }

    var progress: Double? {
        guard expectedBytes > 0 else { return nil }
        return min(1, max(0, Double(receivedBytes) / Double(expectedBytes)))
    }
}

struct DownloadCollection: Codable, Identifiable {
    let id: String
    let name: String
    let tracks: [Track]
    let savedAt: Date
}

struct OfflineLibraryTrack: Identifiable {
    let track: Track
    let assets: [OfflineAudioRecord]
    var id: Int { track.id }
    var isDownloaded: Bool { assets.contains { !$0.retainedBy.isEmpty } }
    var byteCount: Int64 { assets.reduce(0) { $0 + $1.descriptor.byteCount } }
}

struct DownloadCatalog: Codable {
    var version = 1
    var revision: UInt64 = 0
    var jobs: [DownloadJob] = []
    var collections: [DownloadCollection] = []
}

struct DownloadNetworkState: Equatable {
    var connected: Bool
    var expensive: Bool
    var constrained: Bool
    var isKnown = true
    func permits(_ job: DownloadJob) -> Bool { connected && (job.allowsMetered || (!expensive && !constrained)) }
    /// Whole albums and queues confirm on any metered path; one song only asks in Low Data Mode.
    func needsMeteredConfirmation(bulk: Bool) -> Bool { bulk ? expensive || constrained : constrained }
    static let unknown = Self(connected: false, expensive: false, constrained: false, isKnown: false)
}

/// Monotonic revisions prevent slower, older saves overwriting a newer pause,
/// cancellation or account switch. Writes are serialized off the main actor.
actor DownloadCatalogStore {
    nonisolated let directory: URL
    private var lastRevision: UInt64 = 0
    init(directory: URL) { self.directory = directory }

    func load() throws -> DownloadCatalog {
        let url = directory.appendingPathComponent("downloads.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return DownloadCatalog() }
        let catalog = try JSONDecoder().decode(DownloadCatalog.self, from: Data(contentsOf: url))
        guard catalog.version == 1 else { throw OfflineAudioError.database("Unsupported download catalog") }
        lastRevision = catalog.revision
        return catalog
    }

    func save(_ catalog: DownloadCatalog) throws {
        guard catalog.revision >= lastRevision else { return }
        try DownloadFileProtection.prepareDirectory(directory)
        try JSONEncoder().encode(catalog).write(to: directory.appendingPathComponent("downloads.json"), options: .atomic)
        lastRevision = catalog.revision
    }

    func resumeData(jobID: UUID) -> Data? { try? Data(contentsOf: resumeURL(jobID)) }
    func saveResumeData(_ data: Data?, jobID: UUID) throws {
        if let data {
            try DownloadFileProtection.prepareDirectory(directory)
            try data.write(to: resumeURL(jobID), options: .atomic)
            try DownloadFileProtection.protect(resumeURL(jobID))
        } else if FileManager.default.fileExists(atPath: resumeURL(jobID).path) {
            try FileManager.default.removeItem(at: resumeURL(jobID))
        }
    }
    private func resumeURL(_ id: UUID) -> URL { directory.appendingPathComponent("\(id.uuidString).resume") }
}

/// URLSession failures that mean the network is unusable right now, as
/// opposed to a server that answered and refused.
enum ConnectivityFailure {
    /// The network error inside the streaming player's wrappers.
    static func unwrapped(_ error: Error) -> Error {
        if let player = error as? AudioPlayerError, case .networkError(.failure(let inner)) = player { return unwrapped(inner) }
        if let network = error as? NetworkError, case .failure(let inner) = network { return unwrapped(inner) }
        return error
    }

    static func matches(_ error: Error) -> Bool {
        var value = Self.unwrapped(error) as NSError
        for _ in 0..<4 {
            if value.domain == NSURLErrorDomain,
               [NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut,
                NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed,
                NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff].contains(value.code) { return true }
            guard let underlying = value.userInfo[NSUnderlyingErrorKey] as? NSError else { break }
            value = underlying
        }
        return false
    }
}

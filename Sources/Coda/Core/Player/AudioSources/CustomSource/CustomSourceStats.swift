import Foundation
import os.log

/// Who is asking a custom source for an address: playback the user is
/// waiting on, the prefetch of the next song, or work in the background
/// (scoring the queue). Set with `CustomSourcePriority.$current.withValue`;
/// child tasks inherit it.
enum CustomSourcePriority: Int, Sendable {
    case background = 0
    case prefetch = 1
    case user = 2

    @TaskLocal static var current: CustomSourcePriority = .user

    /// How many race entries start at once, and how long the race waits for
    /// an answer before starting one more (nil: only after a failure).
    var staging: (initial: Int, hedge: TimeInterval?) {
        switch self {
        case .user: return (2, 1)
        case .prefetch: return (1, 2)
        case .background: return (1, nil)
        }
    }
}

/// Per script and platform, how often a lookup worked (to try the likely one
/// first) and which tiers never come back (to stop asking for them).
@MainActor
final class CustomSourceStats {
    static let shared = CustomSourceStats()

    struct TokenStats: Codable, Equatable {
        var ok = 0
        var miss = 0
        var lastMiss: Date?
    }

    struct PlatformStats: Codable, Equatable {
        var ok = 0
        var miss = 0
        var tokens: [String: TokenStats] = [:]
    }

    struct Entry: Codable, Equatable {
        var platforms: [String: PlatformStats] = [:]
        var lastUsed: Date?
    }

    private(set) var entries: [String: Entry] = [:]
    private let fileURL: URL
    private var saveTask: Task<Void, Never>?
    private static let log = Logger(subsystem: "wow.caicai.coda", category: "custom-source")

    init(fileURL: URL = CodaDirectories.applicationSupport("CustomSources").appendingPathComponent("usage.json")) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let stored = try? JSONDecoder().decode([String: Entry].self, from: data) {
            // Scripts not used for a month are gone or forgotten.
            let cutoff = Date().addingTimeInterval(-30 * 24 * 3600)
            entries = stored.filter { ($0.value.lastUsed ?? .distantPast) > cutoff }
        }
    }

    /// What a request found, for ranking platforms and tiers; nil records nothing.
    func note(_ id: String, platform: String, token: String, found: Bool?) {
        guard let found else { return }
        var stats = entries[id, default: Entry()].platforms[platform] ?? PlatformStats()
        var tier = stats.tokens[token] ?? TokenStats()
        if found {
            stats.ok += 1
            tier.ok += 1
        } else {
            stats.miss += 1
            tier.miss += 1
            tier.lastMiss = Date()
        }
        stats.tokens[token] = tier
        entries[id, default: Entry()].platforms[platform] = stats
        entries[id]?.lastUsed = Date()
        scheduleSave()
    }

    /// How likely a lookup on this platform is to work, from 0 to 1; one half
    /// when nothing is known.
    func successRate(_ id: String, platform: String) -> Double {
        guard let stats = entries[id]?.platforms[platform] else { return 0.5 }
        return Double(stats.ok + 1) / Double(stats.ok + stats.miss + 2)
    }

    /// A tier the script declares but has never served here, missed three
    /// times within a day: not asked for again until the day is over.
    func neverServes(_ id: String, platform: String, token: String) -> Bool {
        guard let tier = entries[id]?.platforms[platform]?.tokens[token] else { return false }
        guard tier.ok == 0, tier.miss >= 3, let last = tier.lastMiss else { return false }
        return Date().timeIntervalSince(last) < 24 * 3600
    }

    // MARK: - Storage

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.save()
        }
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(entries)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            Self.log.error("save stats error=\(error.localizedDescription, privacy: .public)")
        }
    }
}

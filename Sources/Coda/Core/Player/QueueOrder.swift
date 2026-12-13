import Foundation

/// Which order the player walks its queue in. The raw `queue` is never
/// reordered, so leaving shuffle restores the list the user gave.
enum QueueOrder: String, Codable, Sendable, CaseIterable {
    case listed, shuffled

    /// Sessions written before the mode existed carry a bare `shuffle` bool;
    /// ones written by the former AutoMix order read as shuffled.
    init(migratingShuffle shuffle: Bool) {
        self = shuffle ? .shuffled : .listed
    }

    init?(persisted raw: String) {
        if raw == "autoMix" { self = .shuffled; return }
        self.init(rawValue: raw)
    }
}

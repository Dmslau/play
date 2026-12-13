import Foundation

/// Counts engine progress, bounded by monotonic elapsed time. A seek resets
/// the anchor; paused/buffering time and projected UI progress never count.
struct PlaybackListeningAccumulator {
    private var position: TimeInterval?
    private var uptime: TimeInterval?
    private var advancing = false
    private(set) var seconds: TimeInterval = 0

    mutating func sample(position next: TimeInterval, advancing nextAdvancing: Bool, uptime now: TimeInterval) {
        defer {
            position = next.isFinite && next >= 0 ? next : nil
            uptime = now.isFinite ? now : nil
            advancing = nextAdvancing
        }
        guard advancing, let position, let uptime, next.isFinite, now.isFinite else { return }
        let mediaDelta = next - position, elapsed = now - uptime
        guard elapsed > 0, mediaDelta >= 0, mediaDelta <= elapsed * 1.25 + 0.5 else { return }
        seconds += min(mediaDelta, elapsed)
    }

    mutating func discontinuity() { position = nil; uptime = nil; advancing = false }
}

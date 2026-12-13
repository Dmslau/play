import Foundation
import os.log

/// Adds a single cloud history entry once the engine has played audible audio,
/// for the platforms whose own apps show recently played songs
/// (`PlatformRecentPlayLogging`).
@MainActor
final class CloudHistoryReporter {
    private struct Session {
        let entry: PlatformRecentPlay
        let ticket: UUID
        var listening = PlaybackListeningAccumulator()
        var submitted = false
    }

    private static let log = Logger(subsystem: "wow.caicai.coda", category: "cloud-history")
    private var active: Session?
    private var submission: Task<Void, Never>?

    func begin(_ track: Track) {
        let context = MusicProviderContext.shared
        guard active == nil else { return }
        guard let logging = track.provider.platform as? any PlatformRecentPlayLogging,
              let entry = logging.recentPlay(of: track) else { return }
        active = Session(entry: entry, ticket: context.ticket)
    }

    func sample(position: TimeInterval, advancing: Bool) {
        guard var current = active, !current.submitted else { return }
        current.listening.sample(position: position, advancing: advancing, uptime: ProcessInfo.processInfo.systemUptime)
        if current.listening.seconds >= 0.25 {
            current.submitted = true
            submit(current)
        }
        active = current
    }

    func discontinuity() { active?.listening.discontinuity() }
    func finish() { active = nil }

    private func submit(_ current: Session) {
        let previous = submission
        submission = Task {
            await previous?.value
            do {
                try MusicProviderContext.shared.check(current.ticket)
                try await current.entry.send()
                try MusicProviderContext.shared.check(current.ticket)
                SidebarResources.playbackChanged()
            } catch is CancellationError {
                return
            } catch {
                Self.log.error("Recent play was not acknowledged")
            }
        }
    }
}

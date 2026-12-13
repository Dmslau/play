import Foundation

/// Picks the search hit on another platform that is the same recording, with
/// the shared rules (`RecordingMatcher`) under the strict `.playback` policy:
/// playing nothing beats playing the wrong version.
enum AudioSourceTrackMatcher {
    /// The hits of one search page. Some platforms (Qishui) rank covers
    /// above the original, which the identity checks still turn away.
    static let candidateLimit = 10

    /// The best acceptable candidate, or nil when none passes.
    static func best<Payload>(_ query: AudioSourceQuery, in candidates: [AudioSourceCandidate<Payload>]) -> Payload? {
        candidates.prefix(candidateLimit)
            .compactMap { candidate in score(query, candidate).map { (candidate.payload, $0) } }
            .max { $0.1 < $1.1 }?.0
    }

    /// Nil rejects the candidate; a higher score is a closer match.
    static func score<Payload>(_ query: AudioSourceQuery, _ candidate: AudioSourceCandidate<Payload>) -> Double? {
        RecordingMatcher.score(title: candidate.title, artists: [candidate.artist], album: candidate.album,
                               duration: TimeInterval(candidate.durationMS) / 1000,
                               target: query.target, policy: .playback)
    }
}

// SPDX-License-Identifier: GPL-3.0-only
// Synchronization loop adapted from MeloX NowPlayingLyricSynchronizer.
// See ThirdPartyNotices/MeloX.md for source revision and integration changes.
import Combine
import Foundation

/// One lyric clock drives line focus, overlapping vocals and per-glyph progress.
/// Engine samples replace its anchor; neither SwiftUI nor the scrubber owns time.
@MainActor
final class LyricsCursor: ObservableObject {
    @Published var activeIndex: Int?
    @Published private(set) var activeIndices: Set<Int> = []
    @Published var seekRevision: UInt = 0 {
        didSet { restartTransitions() }
    }

    private var clock = LyricPlaybackClock()
    private var lyrics: ParsedLyrics?
    /// The caller's lyrics revision; when given, it replaces comparing the
    /// whole lyrics on every clock sample.
    private var lyricsRevision: UInt?
    private var lines: [TimedLyricLine] = []
    private var indicesByID: [String: Int] = [:]
    private var rate: Double = 0
    private var duration: TimeInterval = 0
    private var advanceTime: TimeInterval = 0
    private var timeOffset: TimeInterval = 0
    private var transition: Task<Void, Never>?
    private var lastSample = Date.distantPast
    private var lastNextTransitionTime: TimeInterval?

    /// Larger differences are seeks or stalls and take effect at once.
    private static let slewLimit: TimeInterval = 0.12

    var playbackTime: TimeInterval { clock.position(duration: duration) + timeOffset }

    func timeUntilFocus(at lyricTime: TimeInterval) -> TimeInterval? {
        guard rate > 0 else { return nil }
        return (lyricTime - (playbackTime + advanceTime)) / rate
    }

    func synchronize(lyrics: ParsedLyrics?, revision: UInt? = nil, at time: TimeInterval, playing: Bool,
                     rate: Double = 1, duration: TimeInterval = 0,
                     advanceTime: TimeInterval = 0, timeOffset: TimeInterval = 0, sampledAt date: Date = Date()) {
        guard time.isFinite, timeOffset.isFinite else { return }
        let changed = revision.map { $0 != lyricsRevision } ?? (self.lyrics != lyrics)
        let nextRate = playing && rate.isFinite ? max(rate, 0) : 0
        let stateChanged = nextRate != self.rate || advanceTime != self.advanceTime || timeOffset != self.timeOffset
        let previousNextTransitionTime = lastNextTransitionTime
        if changed {
            self.lyrics = lyrics
            lyricsRevision = revision
            lines = lyrics?.synchronizedLines ?? []
            indicesByID = Dictionary(uniqueKeysWithValues: lines.enumerated().map { ($0.element.id, $0.offset) })
            lastNextTransitionTime = nil
        }
        // The engine reports whole render blocks, so samples jitter around the
        // true position. Snapping to each one stutters the wipe and can bounce
        // focus back across a line boundary; slew small errors, never reversing.
        var anchor = time
        if !changed, timeOffset == self.timeOffset, advanceTime == self.advanceTime,
           nextRate > 0, self.rate > 0 {
            let projected = clock.position(at: date, duration: self.duration)
            let drift = time - projected
            if abs(drift) < Self.slewLimit {
                let elapsed = max(date.timeIntervalSince(lastSample), 0)
                anchor = projected + max(drift * 0.08, -elapsed * self.rate * 0.5)
            }
        }
        lastSample = date
        self.duration = duration
        self.advanceTime = advanceTime
        self.timeOffset = timeOffset
        self.rate = nextRate
        clock.reanchor(to: anchor, rate: nextRate, at: date)
        let current = publishPosition(at: date)
        if changed || stateChanged || transition == nil
            || previousNextTransitionTime != current.nextTransitionTime {
            restartTransitions()
        }
    }

    @discardableResult
    private func publishPosition(at date: Date = Date()) -> LyricPlaybackPosition {
        let position = LyricPlaybackTimeline.position(
            at: clock.position(at: date, duration: duration) + timeOffset + advanceTime, in: lines)
        lastNextTransitionTime = position.nextTransitionTime
        let index = position.highlightedLyricID.flatMap { indicesByID[$0] }
        let active = Set(position.activeLyricIDs.compactMap { indicesByID[$0] })
        if activeIndex != index { activeIndex = index }
        if activeIndices != active { activeIndices = active }
        return position
    }

    private func nextTransitionDelay() -> TimeInterval? {
        let position = publishPosition()
        guard let next = position.nextTransitionTime else { return nil }
        return timeUntilFocus(at: next)
    }

    private func restartTransitions() {
        transition?.cancel()
        transition = nil
        guard rate > 0, !lines.isEmpty else { return }
        // Schedule the next authored transition, then consult the
        // projected engine clock again. A seek/pause/source change cancels it.
        transition = Task { [weak self] in
            while !Task.isCancelled {
                guard let remaining = self?.nextTransitionDelay() else { return }
                guard remaining > 0 else {
                    await Task.yield()
                    continue
                }
                do { try await Task.sleep(for: .seconds(remaining)) }
                catch { return }
            }
        }
    }

    deinit { transition?.cancel() }
}

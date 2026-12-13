// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 8dc11423 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
@preconcurrency import AVFoundation
#if os(macOS)
import CoreAudio
#endif

/// An address a deck can open, as AutoMix hands it around.
struct PlaybackSource: Equatable, Sendable {
    let url: URL
    /// File extension or container name, for the analyzer's staged copy.
    let format: String?
    var bufferDuration: TimeInterval = 8
}

/// MeloX's playback engine on both platforms: two `AudioPlaybackDeck`s behind
/// an `AutoMixDeckTransitionController`. Everything the player does to "the
/// deck" goes to whichever deck is active; AutoMix loads the other one and
/// hands playback over to it.
///
/// The active deck's callbacks and sinks are the player's. The standby deck
/// reports only to the transition controller, so a song being prepared can
/// neither end nor fail the song that is playing.
@MainActor
final class AudioPlaybackEngine {
    // MARK: Active-deck callbacks (the player's)

    var onStateChanged: (() -> Void)?
    var onSeekCompleted: (() -> Void)?
    var onEnded: (() -> Void)?
    var onFailure: ((Error) -> Void)?

    // MARK: AutoMix callbacks

    var onAutoMixTransitionBegan: ((Int, AutoMixTransitionPlan) -> Void)?
    var onAutoMixTransitionProgress: ((Double) -> Void)?
    /// The incoming deck now carries playback (transition midpoint).
    var onAutoMixPlaybackHandoff: ((Int) -> Void)?
    var onAutoMixTransitionCompleted: ((Int) -> Void)?
    var onAutoMixPreparationFailed: ((Int, Error) -> Void)?

    private let controller = AutoMixDeckTransitionController()
    private var wantsPlayback = false
    private var clockTask: Task<Void, Never>?
    private var outputVolume: Float = 1

    private var decks: [AudioPlaybackDeck] { controller.decks }
    private var activeDeck: AudioPlaybackDeck { controller.activeDeck }

    init() {
        bindDecks()
        bindController()
    }

    deinit { clockTask?.cancel() }

    // MARK: Active deck

    var state: AudioPlaybackState { activeDeck.state }
    var itemID: UUID? { activeDeck.itemID }
    var itemIdentifier: Int? { activeDeck.itemIdentifier }
    var error: Error? { activeDeck.error }
    var hasCurrentItem: Bool { activeDeck.hasCurrentItem }
    var isReady: Bool { activeDeck.isReady }
    var sourceURL: URL? { activeDeck.sourceURL }
    var channelCount: AVAudioChannelCount { activeDeck.channelCount }
    var currentPlaybackTime: TimeInterval? { activeDeck.currentPlaybackTime }
    var expectsPlaybackToContinue: Bool { wantsPlayback }

    func playbackDuration(referenceDuration: TimeInterval) -> TimeInterval? {
        activeDeck.playbackDuration(referenceDuration: referenceDuration)
    }

    /// Sinks for the next `load` on the active deck.
    var httpDataSink: ((HTTPAudioDataChunk) -> Void)? {
        get { activeDeck.httpDataSink }
        set { activeDeck.httpDataSink = newValue }
    }
    var sampleSink: ((AVAudioPCMBuffer) -> Void)? {
        get { activeDeck.sampleSink }
        set { activeDeck.sampleSink = newValue }
    }

    var rate: Float {
        get { activeDeck.rate }
        set {
            if newValue == 0 { pause() } else { wantsPlayback = true; activeDeck.rate = newValue }
        }
    }

    var volume: Float {
        get { outputVolume }
        set {
            outputVolume = newValue
            controller.setVolume(Double(newValue))
        }
    }

    func load(_ source: URL, identifier: Int? = nil,
              startAt: TimeInterval = 0, autoplay: Bool = false, bufferDuration: TimeInterval = 8,
              startTimeout: TimeInterval? = nil) async -> Bool {
        controller.cancel(wantsPlayback: false)
        wantsPlayback = autoplay
        startClock()
        return await activeDeck.load(source, identifier: identifier, startAt: startAt, autoplay: autoplay,
                                     bufferDuration: bufferDuration, startTimeout: startTimeout)
    }

    func play() {
        wantsPlayback = true
        activeDeck.play()
        controller.resumeIncomingIfNeeded()
        startClock()
    }

    func pause() {
        wantsPlayback = false
        controller.pauseAll()
    }

    func seek(to seconds: TimeInterval) {
        cancelAutoMix()
        activeDeck.seek(to: seconds)
    }

    /// Drops both decks; the next load starts on a clean engine.
    func clear() {
        wantsPlayback = false
        controller.reset()
        clockTask?.cancel()
        clockTask = nil
    }

    #if os(macOS)
    func setOutputDevice(_ deviceID: AudioDeviceID?) {
        for deck in decks { deck.setOutputDevice(deviceID) }
    }
    #endif

    // MARK: AutoMix

    var hasPreparedAutoMix: Bool { controller.hasPreparedTransition }

    func prepareAutoMix(_ source: PlaybackSource, identifier: Int, plan: AutoMixTransitionPlan,
                        httpDataSink: ((HTTPAudioDataChunk) -> Void)?,
                        sampleSink: ((AVAudioPCMBuffer) -> Void)?) async {
        await controller.prepare(source, identifier: identifier, plan: plan,
                                 httpDataSink: httpDataSink, sampleSink: sampleSink)
        controller.startIfNeeded(wantsPlayback: wantsPlayback)
    }

    func cancelAutoMix() { controller.cancel(wantsPlayback: wantsPlayback) }

    // MARK: Wiring

    /// Polls the hand-over start the way MeloX's engine clock does: the
    /// transition begins on the first tick past the plan's start time.
    private func startClock() {
        guard clockTask == nil else { return }
        clockTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
                guard let self else { return }
                guard self.activeDeck.state == .playing else { continue }
                self.controller.startIfNeeded(wantsPlayback: self.wantsPlayback)
            }
        }
    }

    private func isActive(_ deck: AudioPlaybackDeck) -> Bool { deck === activeDeck }

    private func bindDecks() {
        for (index, deck) in decks.enumerated() {
            deck.onStateChanged = { [weak self, weak deck] in
                guard let self, let deck, self.isActive(deck) else { return }
                self.onStateChanged?()
            }
            deck.onSeekCompleted = { [weak self, weak deck] in
                guard let self, let deck, self.isActive(deck) else { return }
                self.onSeekCompleted?()
            }
            deck.onEnded = { [weak self, weak deck] in
                guard let self, let deck else { return }
                if self.controller.finishIfOutgoingEnded(at: index, wantsPlayback: self.wantsPlayback) { return }
                guard self.isActive(deck) else { return }
                self.wantsPlayback = false
                self.onEnded?()
            }
            deck.onFailure = { [weak self, weak deck] error in
                guard let self, let deck else { return }
                if self.isActive(deck) {
                    self.wantsPlayback = false
                    self.controller.pauseAll()
                    self.onFailure?(error)
                } else {
                    self.controller.failPrepared(on: index, error: error)
                }
            }
        }
    }

    private func bindController() {
        controller.onTransitionBegan = { [weak self] identifier, plan in
            self?.onAutoMixTransitionBegan?(identifier, plan)
        }
        controller.onTransitionProgress = { [weak self] in self?.onAutoMixTransitionProgress?($0) }
        controller.onPlaybackHandoff = { [weak self] identifier in
            guard let self else { return }
            self.onAutoMixPlaybackHandoff?(identifier)
            self.onStateChanged?()
        }
        controller.onTransitionCompleted = { [weak self] identifier in
            guard let self else { return }
            self.onAutoMixTransitionCompleted?(identifier)
            self.onStateChanged?()
        }
        controller.onPreparationFailed = { [weak self] identifier, error in
            self?.onAutoMixPreparationFailed?(identifier, error)
        }
    }
}

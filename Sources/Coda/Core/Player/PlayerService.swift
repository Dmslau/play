import Combine
import AVFoundation
import Foundation
#if os(iOS)
import UIKit
#else
import AppKit
#endif

enum RepeatMode: String, CaseIterable {
    case off, all, one

    var next: RepeatMode {
        switch self {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }
}

/// Where playback started from — listed under "Recently Played" in the Dock
/// menu, where picking one reloads it and starts playing again.
///
/// This is deliberately separate from `PlaySource`: heartbeat mode plays out
/// of the liked-songs playlist for scrobbling purposes, but as a *place* it is
/// its own thing, and the recents page has no source at all.
struct PlayContext: Codable, Hashable {
    enum Kind: String, Codable {
        /// Reloaded by id.
        case playlist, album, artist
        /// Fixed per-account entry points, each reloaded from its own API.
        case daily, cloud, recents, heartbeat, fm
    }

    let kind: Kind
    /// Zero for the fixed entry points, which have no id of their own.
    let id: Int
    let name: String

    static func playlist(id: Int, name: String) -> PlayContext {
        .init(kind: .playlist, id: id, name: name)
    }

    static func album(id: Int, name: String) -> PlayContext {
        .init(kind: .album, id: id, name: name)
    }

    static func artist(id: Int, name: String) -> PlayContext {
        .init(kind: .artist, id: id, name: name)
    }

    static var daily: PlayContext { .init(kind: .daily, id: 0, name: String(localized: "每日推荐")) }
    static var cloud: PlayContext { .init(kind: .cloud, id: 0, name: String(localized: "音乐云盘")) }
    static var recents: PlayContext { .init(kind: .recents, id: 0, name: String(localized: "最近播放")) }
    static var heartbeat: PlayContext { .init(kind: .heartbeat, id: 0, name: String(localized: "心动模式")) }
    static var fm: PlayContext { .init(kind: .fm, id: 0, name: String(localized: "私人漫游")) }

    /// Identity is the place, not its current title — a renamed playlist is
    /// still the same entry in the recents list.
    static func == (lhs: PlayContext, rhs: PlayContext) -> Bool {
        lhs.kind == rhs.kind && lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(kind)
        hasher.combine(id)
    }
}

enum RightPanel {
    case lyrics, queue
}

/// The player on both platforms: queue, shuffle/repeat, personal FM, URL
/// resolution, lyrics and playback history, backed by MeloX's two-deck engine
/// (`AudioPlaybackEngine`), which also runs AutoMix hand-overs.
/// High-frequency playback position, isolated so per-tick updates only
/// re-render the scrubbers/lyrics that observe it — not every view holding
/// the PlayerService.
@MainActor
final class PlaybackClock: ObservableObject {
    @Published var progress: TimeInterval = 0
}

/// A running AutoMix hand-over, for the quality badge (MeloX's 混音中 pill).
/// Isolated like `PlaybackClock`: the engine reports progress about every
/// 80 ms, and only whole-percent changes are published, so the transition
/// re-renders that badge alone rather than every view holding the player.
@MainActor
final class AutoMixTransitionStatus: ObservableObject {
    /// Whole percent, 0...100; nil while no hand-over runs.
    @Published private(set) var percent: Int?
    /// The song being mixed in.
    @Published private(set) var incomingTitle: String?

    var isActive: Bool { percent != nil }

    fileprivate func begin(incomingTitle: String) {
        self.incomingTitle = incomingTitle
        percent = 0
    }

    fileprivate func update(progress: Double) {
        guard percent != nil, progress.isFinite else { return }
        let value = Int((min(max(progress, 0), 1) * 100).rounded(.down))
        if value != percent { percent = value }
    }

    fileprivate func end() {
        if percent != nil { percent = nil }
        if incomingTitle != nil { incomingTitle = nil }
    }
}

@MainActor
final class PlayerService: ObservableObject {
    static let shared = PlayerService()

    // MARK: - Observable state

    @Published private(set) var queue: [Track] = []
    @Published private(set) var shuffledQueue: [Track] = []
    @Published private(set) var playNextList: [Track] = []
    @Published private(set) var currentIndex = -1
    @Published private(set) var currentTrack: Track? {
        didSet {
            guard currentTrack?.id != oldValue?.id else { return }
            lyricsTimingSteps = currentTrack.map {
                UserDefaults.standard.integer(forKey: "lyrics.timing.\($0.id)")
            } ?? 0
        }
    }
    /// Positive values display lyrics earlier; integer tenths avoid rounding drift.
    @Published private(set) var lyricsTimingSteps = 0 {
        didSet {
            updateLyricsCursor(at: livePlaybackTime)
            lyricsCursor.seekRevision &+= 1
        }
    }
    var lyricsTimeOffset: TimeInterval { Double(lyricsTimingSteps) / 10 }

    func adjustLyricsTiming(by steps: Int) {
        setLyricsTiming(steps: lyricsTimingSteps + steps)
    }

    func setLyricsTiming(steps: Int) {
        guard let track = currentTrack else { return }
        lyricsTimingSteps = steps
        scheduleLyricsResync()
        let key = "lyrics.timing.\(track.id)"
        if steps == 0 { UserDefaults.standard.removeObject(forKey: key) }
        else { UserDefaults.standard.set(steps, forKey: key) }
    }
    private var playbackAccountID: Int?
    /// 当前这一路声音来自 Spotify 网页播放器（WKWebView），而不是原生音频引擎。
    @Published private(set) var isSpotifyWebPlayback = false
    private var spotifyWebAwaitingConfirm = false
    /// true：在 Coda 里点的曲目列表（按 Coda 队列切歌）；false：网页自己开始播的歌（接管显示）。
    private var spotifyWebQueueDriven = false
    private var spotifyWebAdoptTitle = ""
    private var spotifyWebAdoptTask: Task<Void, Never>?
    /// Coda 刚发出的暂停/继续指令（期望状态 + 过期时间）：在网页确认之前，网页回报的旧
    /// 播放状态不许把播放器按钮翻回去，不然会出现「点了暂停又自己跳回播放」。
    private var spotifyWebPending: (playing: Bool, deadline: Date)?
    @Published private(set) var source: PlaySource = .none
    private let qishuiContinuation = QishuiQueueContinuation()
    private var qishuiFeedDrained = false
    @Published private var isLoadingQishuiFeed = false
    @Published private(set) var pendingQishuiScene: QishuiListeningScene?
    @Published private var fmLoadID: UUID?

    var showsPlaybackLoading: Bool {
        isLoadingQishuiFeed || fmLoadID != nil
            || (isPlaying && (trackResolution?.generation == resolveGeneration || isBuffering))
    }
    @Published private var trackResolution: (generation: Int, task: Task<Void, Never>)?
    private var qishuiPrefetch: (trackID: String, quality: AudioQuality, task: Task<Void, Never>)?
    @Published private(set) var isPlaying = false {
        didSet {
            if oldValue != isPlaying {
                PlaybackDiagnostics.note("isPlaying \(isPlaying) engine=\(engine.state) at=\(Int(progress)) "
                    + "app=\(Self.appStateName)")
                // An idle clock ticks slowly; playing must not wait for its next tick.
                if isPlaying { startClockSampling() }
            }
            updateLyricsCursor(at: livePlaybackTime); samplePlaybackReporting()
        }
    }
    @Published private(set) var isBuffering = false {
        didSet { updateLyricsCursor(at: livePlaybackTime); samplePlaybackReporting() }
    }
    @Published private(set) var duration: TimeInterval = 0
    /// The file or address playing, for its bitrate (`PlaybackBitrate`).
    private(set) var currentAudioURL: URL?
    typealias AudioQualityBadgeState = PlaybackState.AudioQualityBadge
    /// Keep the last resolved badge while the next stream is being resolved.
    @Published private(set) var audioQualityBadgeState: AudioQualityBadgeState?
    @Published private(set) var servedQishuiQualityOption: AudioQualityOption?
    @Published private(set) var servedQuality: String? {
        didSet {
            // A third-party stream keeps its "external source" badge; the
            // badge reads the served tier alongside it.
            if let servedQuality, !servedQuality.isEmpty, externalSource == nil {
                audioQualityBadgeState = .quality(servedQuality)
            }
        }
    }
    @Published private(set) var isSwitchingAudioQuality = false
    private var isReplacingQualityStream = false
    /// The quality title of the third-party stream, with its bitrate.
    @Published private(set) var externalQualityTitle: String?
    /// Bits per second the third-party source reported, kept with its cached copy.
    private var externalBitrate: Int?
    @Published private(set) var externalSource: String? {
        didSet {
            if externalSource == nil { externalQualityTitle = nil; externalBitrate = nil }
            if externalSource != nil {
                audioQualityBadgeState = .externalSource
            } else if oldValue != nil, let servedQuality, !servedQuality.isEmpty {
                audioQualityBadgeState = .quality(servedQuality)
            }
        }
    }
    @Published private(set) var isTrial = false
    let clock = PlaybackClock()
    let lyricsCursor = LyricsCursor()
    let sleepTimer = SleepTimer()
    /// Passthrough to the clock so existing `progress` reads/writes keep working.
    var progress: TimeInterval {
        get { clock.progress }
        set { clock.progress = newValue }
    }
    @Published var repeatMode: RepeatMode = .off {
        didSet { UserDefaults.standard.set(repeatMode.rawValue, forKey: "player.repeat") }
    }

    @Published private(set) var shuffleEnabled = false {
        didSet { queueOrder = shuffleEnabled ? .shuffled : .listed }
    }
    /// The Mac menus' name for the same switch.
    @Published private(set) var queueOrder: QueueOrder = .listed

    func cycleQueueOrder() { toggleShuffle() }

    func setQueueOrder(_ order: QueueOrder) {
        guard (order == .shuffled) != shuffleEnabled else { return }
        toggleShuffle()
    }
    @Published var volume: Float = 1 {
        didSet {
            engine.volume = volume
            UserDefaults.standard.set(volume, forKey: "player.volume")
        }
    }

    @Published private(set) var isFMMode = false
    /// The QQ listening mode FM is playing; nil is the regular FM feed.
    @Published private(set) var qqFMSceneID: String?
    @Published private(set) var fmUpcoming: [Track] = []
    /// Where playback was most recently started from, newest first —
    /// surfaced as "Recently Played" in the Dock menu.
    @Published private(set) var recentContexts: [PlayContext] = []
    @Published private(set) var lyrics: ParsedLyrics? {
        didSet {
            lyricsRevision &+= 1
            lyricsHaveWordTiming = lyrics?.lines.contains(where: { $0.words?.isEmpty == false }) == true
            updateLyricsCursor(at: livePlaybackTime)
        }
    }
    /// Lets the lyric clock, sampled many times a second, skip comparing the whole lyrics.
    private var lyricsRevision: UInt = 0
    private var lyricsHaveWordTiming = false
    private var lyricsSettingsObservation: AnyCancellable?
    @Published private(set) var lyricsLoadFailed = false
    @Published private(set) var lyricsSource: LyricsSource = .automatic
    @Published private(set) var resolvedLyricsSource: LyricsSource?
    /// Providers whose search for the current track came back without lyrics;
    /// the lyrics source menu greys them out.
    @Published private(set) var lyricsSourcesWithoutLyrics: Set<LyricsSource> = []
    @Published private(set) var lyricsSourceLoading = false
    private var lyricsRequestID = UUID()
    @Published var activePanel: RightPanel? {
        didSet {
            if activePanel == .lyrics, clockIsActive {
                updateLyricsCursor(at: livePlaybackTime)
                startClockSampling()
            }
        }
    }
    @Published var showNowPlaying = false {
        didSet {
            if showNowPlaying, clockIsActive {
                updateLyricsCursor(at: livePlaybackTime)
                startClockSampling()
            }
        }
    }

    /// The list the player is walking through (shuffled or ordered).
    var activeQueue: [Track] { shuffleEnabled ? shuffledQueue : queue }

    var upcomingTracks: [Track] {
        guard !activeQueue.isEmpty, currentIndex >= 0 else { return playNextList }
        let rest = activeQueue.suffix(from: min(currentIndex + 1, activeQueue.count))
        return playNextList + Array(rest.prefix(200))
    }

    var hasCurrentTrack: Bool { currentTrack != nil }

    // MARK: - Engine

    private let engine = AudioPlaybackEngine()
    private var lastPlaybackCheckpoint = ContinuousClock.now
    #if os(iOS)
    private let backgroundKeepAlive = BackgroundPlaybackKeepAlive()
    #endif
    /// The current wait for sound while playback is wanted: when it began, how
    /// much of it the app was awake for, and for which resolve generation.
    private var playbackStall: (generation: Int, began: ContinuousClock.Instant,
                                awake: Duration, lastTick: ContinuousClock.Instant)?
    /// Automatic restarts spent on the current song by the stall watchdog.
    private var stallRecoveries: (trackID: Int, count: Int)?

    /// Live playback position straight from the player, for smooth per-frame
    /// karaoke highlighting (the published `progress` is intentionally coarse).
    var livePlaybackTime: TimeInterval {
        if let pendingSeek, engine.itemID == pendingSeek.itemID { return pendingSeek.target }
        return engine.currentPlaybackTime ?? progress
    }
    private var pendingSeek: (target: TimeInterval, itemID: UUID)?
    private var seekCompletion: (@MainActor () -> Void)?
    private var clockSampling: Task<Void, Never>?
    private var lyricsResync: Task<Void, Never>?
    private var streamCache: StreamingAudioCacheWriter?
    private var audioCacheLease: UUID?
    private var engineInstallationID = UUID()
    private var resolveGeneration = 0
    private var lyricsLoad: (trackID: Int, generation: Int, requestID: UUID, task: Task<Void, Never>)?
    private var consecutiveFailures = 0
    /// Sources used up for the current song; shared with the iOS player.
    private let attempts = StreamAttempts()
    /// Why the current track's sources failed so far, for the final message.
    private var playbackFailure: PlaybackFailure?
    /// The external loop owns failures of the stream it is opening.
    private var openingExternalGeneration: Int?
    @Published private(set) var currentExternalSourceID: AudioSourceID?
    /// The custom source the user picked for the current song, if any.
    @Published private(set) var pinnedSource: PinnedPlaybackSource?
    /// Where the stream being loaded came from, for the song cache to record.
    private var streamOrigin = AudioCacheOrigin()
    /// The resolve generation that already spent its one reload after a
    /// failed item, so a reload that fails too gives up instead of looping.
    private var itemRetryGeneration: Int?
    /// Set when a failure skips to the next song, so that skip keeps counting
    /// toward the stop after five in a row instead of resetting it.
    private var advancingAfterFailure = false
    private var reportingBitrate: Int?
    /// Each platform's own playback reporter (NetEase's play history, KuGou's CSCC upload).
    private var reportersByProvider: [MusicProvider: any PlatformPlayReporter] = [:]
    /// Each served platform's reporter, made once per platform as plugins come.
    private var platformReporters: [any PlatformPlayReporter] {
        for provider in MusicProvider.allCases where reportersByProvider[provider] == nil {
            guard let reporter = (provider.platform as? any PlatformPlaybackReporting)?.makePlayReporter() else { continue }
            reportersByProvider[provider] = reporter
        }
        return MusicProvider.allCases.compactMap { reportersByProvider[$0] }
    }
    private let cloudHistoryReporter = CloudHistoryReporter()
    private let localHistory = LocalHistoryRecorder()

    // MARK: - Offline playback (downloads)

    /// The song that could not play because it is not on this device.
    @Published var offlineIssue: OfflinePlaybackIssue?
    /// Held while the player item reads a downloaded file, so the download
    /// cannot be deleted from under it.
    private var offlinePlaybackLease: OfflinePlaybackLease?
    /// Whether the current song plays from its downloaded copy.
    var playsDownloadedCopy: Bool { offlinePlaybackLease != nil }
    /// The downloaded copy playing, by its record id.
    var playingDownloadID: String? { offlinePlaybackLease?.descriptor.identity.id }
    /// Whether the current song plays from its copy in the playback cache.
    var playsCachedCopy: Bool { offlinePlaybackLease == nil && audioCacheLease != nil }
    private var offlineScan: Task<Void, Never>?
    private var offlineScanID = UUID()
    private var networkState = DownloadNetworkState.unknown
    private var networkObservation: AnyCancellable?
    /// Set by an automatic advance and consumed by `startPlaying`: a song that
    /// turns out to be missing offline is skipped rather than reported.
    private var pendingAutoAdvance = false
    private var currentWasAdvanced = false

    // MARK: - Queue prefetch (song cache)

    /// Fills the cache with the next few songs while the network is free.
    private let queuePrefetcher = QueuePrefetcher()
    private var prefetchObservations: Set<AnyCancellable> = []
    private var prefetchUpdateScheduled = false

    private enum ResolvedURLLoadResult {
        case loaded
        /// The stream was still wanted but could not be opened.
        case failed
        case superseded
    }

    private init() {
        sleepTimer.onDeadlineReached = { [weak self] in
            PlaybackDiagnostics.note("sleep timer pause")
            self?.pause()
        }
        // Stopping after this song means no hand-over into the next one.
        sleepTimer.onStateChange = { [weak self] state in
            if state == .endOfCurrentTrack { self?.cancelAutoMixPreparation() }
        }
        // The iPad uses the system volume control; avoid a second persisted
        // gain underneath it. Other layouts retain their in-app volume control.
        #if os(iOS)
        volume = UIDevice.current.userInterfaceIdiom == .pad
            ? 1 : (UserDefaults.standard.object(forKey: "player.volume") as? Float ?? 0.8)
        #else
        volume = UserDefaults.standard.object(forKey: "player.volume") as? Float ?? 0.8
        #endif
        engine.volume = volume
        repeatMode = UserDefaults.standard.string(forKey: "player.repeat")
            .flatMap(RepeatMode.init) ?? .off

        #if os(iOS)
        do {
            try setSessionCategory(mixing: sessionMixesWithOthers)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            print("Failed to activate audio session: \(error)")
        }
        // @Published delivers before the setting is stored; apply afterwards.
        mixSettingObservation = SettingsManager.shared.$mixWithOtherApps
            .removeDuplicates().dropFirst().sink { [weak self] _ in
                Task { @MainActor in self?.applyMixSetting() }
            }

        // Resume after interruptions (phone calls, WeChat voice messages, …).
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                self?.handleAudioInterruption(note)
            }
        }
        // Pause when the output route disappears (headphones unplugged).
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let position = self.engine.currentPlaybackTime ?? self.progress
                for reporter in self.platformReporters { reporter.flush(position: position) }
            }
        }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self,
                      let reasonValue = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else { return }
                let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue)
                PlaybackDiagnostics.note("route change reason=\(reasonValue) outputs=\(outputs) playing=\(self.isPlaying)")
                guard reason == .oldDeviceUnavailable, self.isPlaying else { return }
                self.pause()
            }
        }
        // The media server restarted: every audio object is gone, ours too.
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMediaServicesReset() }
        }
        for (name, label) in [(UIApplication.didEnterBackgroundNotification, "background"),
                              (UIApplication.willEnterForegroundNotification, "foreground")] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    PlaybackDiagnostics.note("app \(label) playing=\(self.isPlaying) engine=\(self.engine.state) "
                        + "resolving=\(self.trackResolution != nil) at=\(Int(self.progress))")
                }
            }
        }
        #endif

        startClockSampling()

        lyricsSettingsObservation = SettingsManager.shared.$verbatimLyrics
            .removeDuplicates().dropFirst().sink { [weak self] enabled in
                guard let self else { return }
                // This switch changes presentation and lead time, not
                // the authored source timeline. @Published delivers before
                // the setting is stored, so use its incoming value explicitly.
                self.updateLyricsCursor(at: self.livePlaybackTime, wordByWord: enabled)
                self.lyricsCursor.seekRevision &+= 1
            }

        NowPlayingManager.shared.attach(to: self)
        SpotifyWebPlayer.shared.onStateChange = { [weak self] state in
            self?.spotifyWebStateChanged(state)
        }
        SpotifyWebPlayer.shared.onTrackDrift = { [weak self] in
            self?.spotifyWebTrackDrift()
        }
        networkObservation = DownloadManager.shared.$network.removeDuplicates().sink { [weak self] network in
            self?.networkState = network
        }
        observePrefetchInputs()
        setUpAutoMix()
        // The cache keeps its default limit until something writes to it, and
        // trims to that on every release; a cache-only session must not lose
        // songs on the way.
        if SettingsManager.shared.enableAudioCache {
            Task { try? await AudioCache.shared.enforce(maximumSizeMB: await SettingsManager.shared.effectiveAudioCacheSizeMB()) }
        }
        restoreState()
        // Restoring a paused session does not call startPlaying. Its lyrics
        // still need to load before the player is opened for the first time.
        Task { await loadCurrentLyricsIfNeeded() }
    }

    /// Set while the user drags the seek bar so the time observer doesn't fight the thumb.
    var isScrubbing = false

    private static var appStateName: String {
        #if os(iOS)
        switch UIApplication.shared.applicationState {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
        #else
        return NSApp?.isActive == true ? "active" : "inactive"
        #endif
    }

    #if os(iOS)
    private var wasPlayingBeforeInterruption = false
    private var sessionMixesWithOthers = SettingsManager.shared.mixWithOtherApps
    private var mixSettingObservation: AnyCancellable?

    /// The long-form policy and `mixWithOthers` cannot be combined.
    private func setSessionCategory(mixing: Bool) throws {
        try AVAudioSession.sharedInstance().setCategory(
            .playback, mode: .default,
            policy: mixing ? .default : .longFormAudio,
            options: mixing ? .mixWithOthers : [])
    }

    private func applyMixSetting() {
        let mixing = SettingsManager.shared.mixWithOtherApps
        guard mixing != sessionMixesWithOthers else { return }
        // Changing the policy can reroute the output: stop the hardware first
        // and let the resume reactivate the session and restart the engine.
        let resumes = engine.state == .playing
        if resumes { engine.pause() }
        do {
            try setSessionCategory(mixing: mixing)
            sessionMixesWithOthers = mixing
        } catch {
            // Keep the previous behavior, and the switch in step with it.
            SettingsManager.shared.mixWithOtherApps = sessionMixesWithOthers
            ToastCenter.shared.show("无法切换播放方式，请稍后重试")
        }
        guard resumes else { return }
        engine.play()
        isPlaying = engine.state == .playing || engine.state == .loading
        NowPlayingManager.shared.updateElapsed(progress, rate: isPlaying ? 1 : 0)
    }


    private func handleMediaServicesReset() {
        PlaybackDiagnostics.note("media services reset playing=\(isPlaying)")
        try? setSessionCategory(mixing: sessionMixesWithOthers)
        try? AVAudioSession.sharedInstance().setActive(true)
        guard isPlaying, let track = currentTrack else { return }
        startPlaying(track, resumeAt: progress)
    }

    private func handleAudioInterruption(_ note: Notification) {
        guard let typeValue = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
        let reasonValue = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
        let optionsValue = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
        let wasSuspended = reasonValue == AVAudioSession.InterruptionReason.appWasSuspended.rawValue
            || (note.userInfo?["AVAudioSessionInterruptionWasSuspendedKey"] as? Bool) == true
        PlaybackDiagnostics.note("interruption \(type == .began ? "began" : "ended") reason=\(reasonValue.map(String.init) ?? "-") "
            + "options=\(optionsValue.map(String.init) ?? "-") suspended=\(wasSuspended) playing=\(isPlaying) "
            + "engine=\(engine.state) app=\(Self.appStateName)")
        switch type {
        case .began where wasSuspended:
            // Not a new interruption: the system took the session while the
            // app was suspended, and says so once the app runs again. Playback
            // is still wanted; restart the output instead of pausing.
            guard isPlaying else { return }
            if engine.isReady {
                engine.pause()
                engine.play()
            }
        case .began:
            wasPlayingBeforeInterruption = isPlaying
            if isPlaying {
                // Freeze decoding too, so resume can restart the hardware after
                // the system releases our audio session.
                if isSpotifyWebPlayback {
                    spotifyWebPending = (false, Date().addingTimeInterval(4))
                    SpotifyWebPlayer.shared.pause()
                } else {
                    engine.pause()
                }
                isPlaying = false
                NowPlayingManager.shared.updateElapsed(progress, rate: 0)
                persistState()
            }
        case .ended:
            let optionsValue = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
            let shouldResume = wasPlayingBeforeInterruption && options.contains(.shouldResume)
            wasPlayingBeforeInterruption = false
            guard shouldResume else { return }
            if isSpotifyWebPlayback {
                spotifyWebPending = (true, Date().addingTimeInterval(4))
                SpotifyWebPlayer.shared.resume()
                isPlaying = true
                NowPlayingManager.shared.updateElapsed(progress, rate: 1)
                return
            }
            engine.play()
            isPlaying = engine.state == .playing || engine.state == .loading
            NowPlayingManager.shared.updateElapsed(progress, rate: isPlaying ? 1 : 0)
        @unknown default:
            break
        }
    }
    #endif

    // MARK: - Entry points

    /// - Parameter context: the place these tracks came from. Supplying it
    ///   lists that place in the Dock menu's recently played section; callers
    ///   playing an ad-hoc selection (search results, a single track) omit it.
    func play(tracks: [Track], source: PlaySource, startAt track: Track? = nil,
              context: PlayContext? = nil) {
        guard !tracks.isEmpty else { return }
        RunLog.info(.playback, "播放列表 \(tracks.count) 首，从 \(PlaybackDiagnostics.name(track ?? tracks[0])) 开始")
        tracks.forEach { PlatformCatalogStore.shared.restore($0) }
        if let context { recordRecent(context) }
        isFMMode = false
        queue = tracks
        self.source = source
        playNextList.removeAll()
        let startTrack = track ?? tracks[0]
        if shuffleEnabled {
            reshuffle(keeping: startTrack)
            currentIndex = 0
        } else {
            currentIndex = tracks.firstIndex(where: { $0.id == startTrack.id }) ?? 0
        }
        startPlaying(activeQueue[currentIndex])
        qishuiContinuation.reset()
    }

    func playQishuiScene(_ scene: QishuiListeningScene) {
        guard pendingQishuiScene != scene else { return }
        pause()
        let outgoing = currentTrack
        let played = QishuiPlayedMedia(track: outgoing, position: progress)
        let state = QishuiFeedState(kind: .scene(scene), startedAt: Int64(Date().timeIntervalSince1970))
        pendingQishuiScene = scene
        isLoadingQishuiFeed = true
        qishuiContinuation.load(state, excluding: [outgoing].compactMap { $0 },
                                played: [played].compactMap { $0 }) { [weak self] result in
            guard let self else { return }
            self.pendingQishuiScene = nil
            self.isLoadingQishuiFeed = false
            switch result {
            case .success(let batch):
                guard !batch.tracks.isEmpty else {
                    ToastCenter.shared.show(String(localized: "此场景暂无推荐歌曲"))
                    return
                }
                self.play(tracks: batch.tracks, source: .qishuiFeed(batch.state, playlistID: nil))
            case .failure(let error):
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func cancelQishuiFeedLoad() {
        qishuiContinuation.cancel()
        pendingQishuiScene = nil
        isLoadingQishuiFeed = false
    }

    func playTrack(_ track: Track) {
        if let idx = activeQueue.firstIndex(where: { $0.id == track.id }) {
            currentIndex = idx
            startPlaying(track)
        } else {
            play(tracks: [track], source: .none)
        }
    }

    /// Insert a track right after the current one.
    func addToPlayNext(_ track: Track, playNow: Bool = false) {
        playNextList.append(track)
        if playNow || currentTrack == nil {
            advanceToNext(userInitiated: true)
        } else {
            ToastCenter.shared.show(String(localized: "已添加到下一首播放"))
        }
    }

    func togglePlayPause() {
        RunLog.info(.playback, isPlaying ? "点击暂停" : "点击播放 \(currentTrack.map(PlaybackDiagnostics.name) ?? "（无歌曲）")")
        if isLoadingQishuiFeed || fmLoadID != nil {
            pause()
            return
        }
        guard let track = currentTrack else { return }
        if isSpotifyWebPlayback {
            if isPlaying {
                pause()
            } else {
                spotifyWebPending = (true, Date().addingTimeInterval(4))
                SpotifyWebPlayer.shared.resume()
                isPlaying = true
                NowPlayingManager.shared.updateElapsed(progress, rate: 1)
                persistState()
            }
            return
        }
        if !isPlaying, qishuiFeedDrained, source.qishuiFeed?.hasMore == true {
            advanceToNext(userInitiated: true)
            return
        }
        if isPlaying {
            pause()
            return
        } else if !engine.hasCurrentItem {
            zzTrace("toggle restart resumeAt=\(progress)")
            // Restored session: re-resolve the source.
            startPlaying(track, resumeAt: progress)
            return
        } else {
            engine.play()
            zzTrace("toggle engine.play state=\(engine.state) t=\(String(describing: engine.currentPlaybackTime)) progress=\(progress)")
            isPlaying = engine.state == .playing || engine.state == .loading
            if isPlaying { scrobbleStartIfNeeded() }
        }
        NowPlayingManager.shared.updateElapsed(progress, rate: isPlaying ? 1 : 0)
    }

    func pause() {
        if isSpotifyWebPlayback {
            if isPlaying { RunLog.info(.playback, "暂停 Spotify 网页 \(currentTrack?.id ?? 0) at=\(Int(progress))") }
            spotifyWebPending = (false, Date().addingTimeInterval(4))
            SpotifyWebPlayer.shared.pause()
            isPlaying = false
            AudioSpectrum.shared.reset()
            NowPlayingManager.shared.updateElapsed(progress, rate: 0)
            persistState()
            return
        }
        if isPlaying { RunLog.info(.playback, "暂停 \(currentTrack?.id ?? 0) at=\(Int(progress))") }
        fmLoadID = nil
        cancelQishuiFeedLoad()
        if let resolution = trackResolution, resolution.generation == resolveGeneration {
            resolveGeneration += 1
            resolution.task.cancel()
            trackResolution = nil
            clearEngine()
            releaseCurrentPlaybackResources()
        }
        engine.pause()
        isPlaying = false
        AudioSpectrum.shared.reset()
        NowPlayingManager.shared.updateElapsed(progress, rate: 0)
        persistState()
    }

    func next() {
        RunLog.info(.playback, "下一首（当前 \(currentTrack?.id ?? 0)）")
        if isSpotifyWebPlayback, !spotifyWebQueueDriven {
            // 网页自己开始播的歌：让 Spotify 网页播放器切它自己的下一首。
            SpotifyWebPlayer.shared.skipForward()
            return
        }
        advanceToNext(userInitiated: true)
    }

    func previous() {
        RunLog.info(.playback, "上一首（当前 \(currentTrack?.id ?? 0)）")
        if isSpotifyWebPlayback, !spotifyWebQueueDriven {
            SpotifyWebPlayer.shared.skipPrevious()
            return
        }
        guard let idx = PlaybackAdvancePlan.previousIndex(
            queueCount: activeQueue.count, currentIndex: currentIndex,
            isFM: isFMMode, repeatMode: repeatMode) else { return }
        currentIndex = idx
        startPlaying(activeQueue[idx])
    }

    // MARK: - Spotify 网页播放（WKWebView）

    /// 该曲目来自 Spotify 插件（`spotify` 平台）：声音交给 `SpotifyWebPlayer`。
    static func isSpotifyWebTrack(_ track: Track) -> Bool {
        track.provider.rawValue == "spotify"
    }

    private func startSpotifyWebPlayback(_ track: Track, generation: Int) {
        guard generation == resolveGeneration else { return }
        guard let trackID = track.platformSong?.platformHandle, !trackID.isEmpty else {
            isPlaying = false
            ToastCenter.shared.show(String(localized: "这首歌缺少 Spotify 曲目 ID，无法播放"))
            return
        }
        isSpotifyWebPlayback = true
        spotifyWebQueueDriven = true
        spotifyWebAwaitingConfirm = true
        spotifyWebAdoptTitle = ""
        spotifyWebAdoptTask?.cancel()
        spotifyWebPending = nil
        AudioSpectrum.shared.reset()
        progress = 0
        duration = track.duration
        RunLog.info(.playback, "Spotify 网页播放 \(track.name) id=\(trackID)")
        SpotifyWebPlayer.shared.play(trackID: trackID, title: track.name, artist: track.artistNames)
        NowPlayingManager.shared.updateElapsed(0, rate: 1)
        startClockSampling()
    }

    /// WKWebView 里的状态回报：同步播放状态、进度与时长。
    private func spotifyWebStateChanged(_ state: SpotifyWebPlayer.MediaState) {
        let playing = SpotifyWebPlayer.webIsPlaying(state)
        let hasTitle = !state.title.isEmpty
        // 网页自己开始播的歌（在网页里点的，或播完自动续播的）：Coda 这一侧没有对应的
        // 当前曲目时，用 Spotify 插件搜同一首接管为正在播放，播放器/锁屏就有信息了。
        // 只在网页真的在出声时接管：网页被暂停留下的旧歌名，不能盖掉正在播的其他歌。
        if !spotifyWebQueueDriven, hasTitle, playing {
            let known = isSpotifyWebPlayback && currentTrack.map {
                SpotifyWebPlayer.titleMatches(state.title, requestedTitle: $0.name)
            } == true
            if !known, state.title != spotifyWebAdoptTitle {
                startSpotifyWebAdoptLookup(title: state.title, artist: state.artist)
            }
        }
        guard isSpotifyWebPlayback, let track = currentTrack else { return }
        let matches = SpotifyWebPlayer.titleMatches(state.title, requestedTitle: track.name)
        if spotifyWebAwaitingConfirm {
            if matches, playing {
                spotifyWebAwaitingConfirm = false
            }
        }
        let webPlaying = SpotifyWebPlayer.webIsPlaying(state)
        // 指令还在路上时，网页回报的旧状态不覆盖本地已切好的按钮。
        var syncedPlaying: Bool? = webPlaying
        if let pending = spotifyWebPending {
            if webPlaying == pending.playing || Date() >= pending.deadline {
                spotifyWebPending = nil
            } else {
                syncedPlaying = nil
            }
        }
        if let syncedPlaying, syncedPlaying != isPlaying {
            // 正在等自动点击播放时，网页可能还停在暂停态，不要先把 UI 翻成暂停。
            if syncedPlaying || !spotifyWebAwaitingConfirm {
                isPlaying = syncedPlaying
                NowPlayingManager.shared.updateElapsed(progress, rate: syncedPlaying ? 1 : 0)
            }
        }
        if state.duration > 0, abs(state.duration - duration) > 0.75 {
            duration = state.duration
            NowPlayingManager.shared.updateMetadata(for: track, duration: duration)
        }
        if !isScrubbing, state.position >= 0, abs(state.position - progress) > 0.35 {
            progress = state.position
            updateLyricsCursor(at: state.position)
            NowPlayingManager.shared.updateElapsed(state.position, rate: isPlaying ? 1 : 0)
        }
        if isPlaying, lastPlaybackCheckpoint.duration(to: .now) >= .seconds(20) { persistState() }
    }

    /// 用 Spotify 插件（search@1.searchSongs）把网页里正在播的歌认成 Coda 的 Track。
    private func startSpotifyWebAdoptLookup(title: String, artist: String) {
        spotifyWebAdoptTitle = title
        spotifyWebAdoptTask?.cancel()
        spotifyWebAdoptTask = Task { [weak self] in
            let track = await PlayerService.lookupSpotifyTrack(title: title, artist: artist)
            guard !Task.isCancelled, let self, self.spotifyWebAdoptTitle == title, let track else { return }
            self.adoptSpotifyWebTrack(track, state: SpotifyWebPlayer.shared.state)
        }
    }

    @MainActor
    private static func lookupSpotifyTrack(title: String, artist: String) async -> Track? {
        guard let provider = MusicProvider(rawValue: "spotify"), PlatformRegistry.isServed(provider),
              let platform = PlatformRegistry.platform(for: provider) as? ScriptPlatform else { return nil }
        let keyword = [title, artist].filter { !$0.isEmpty }.joined(separator: " ")
        guard let page = try? await platform.search(keyword, kind: .songs, limit: 10, offset: 0),
              let songs = page.songs, !songs.isEmpty else { return nil }
        let artistKey = SpotifyWebPlayer.normalized(artist.split(separator: "/").first.map(String.init) ?? artist)
        let titleKey = SpotifyWebPlayer.normalized(title)
        let titled = songs.filter { SpotifyWebPlayer.titleMatches($0.name, requestedTitle: title) }
        var best: (track: Track, score: Int)?
        for candidate in titled {
            var score = 1
            let names = SpotifyWebPlayer.normalized(candidate.artistNames)
            if !artistKey.isEmpty, names.contains(artistKey) { score += 2 }
            if !titleKey.isEmpty, SpotifyWebPlayer.normalized(candidate.name) == titleKey { score += 2 }
            if best == nil || score > best!.score { best = (candidate, score) }
        }
        // 至少艺人（歌手）对得上、或标题完全一致才认；宁可不认，也别把别的歌认成这首。
        if let best, best.score >= 3 { return best.track }
        return nil
    }

    /// 接管网页自己正在播的歌：只设置当前曲目与播放信息，不让网页重新加载。
    private func adoptSpotifyWebTrack(_ track: Track, state: SpotifyWebPlayer.MediaState) {
        if !isSpotifyWebPlayback { engine.pause() }
        clearEngine()
        releaseCurrentPlaybackResources()
        isSpotifyWebPlayback = true
        spotifyWebQueueDriven = false
        spotifyWebAwaitingConfirm = false
        currentTrack = track
        if let idx = activeQueue.firstIndex(where: { $0.id == track.id }) {
            currentIndex = idx
        } else if queue.isEmpty {
            queue = [track]
            currentIndex = 0
        }
        progress = state.position
        duration = track.duration > 0 ? track.duration : state.duration
        spotifyWebPending = nil
        isPlaying = SpotifyWebPlayer.webIsPlaying(state)
        lyrics = nil
        resolvedLyricsSource = nil
        lyricsSourcesWithoutLyrics = []
        lyricsLoadFailed = false
        isTrial = false
        AudioSpectrum.shared.reset()
        resolveGeneration += 1
        let generation = resolveGeneration
        NowPlayingManager.shared.updateMetadata(for: track, duration: duration)
        NowPlayingManager.shared.updateElapsed(state.position, rate: isPlaying ? 1 : 0)
        if let id = track.platformSong?.platformHandle, !id.isEmpty {
            SpotifyWebPlayer.shared.adopt(trackID: id, title: track.name, observedTitle: state.title)
        }
        NowPlayingManager.shared.refreshLikeState()
        persistState()
        Task { await loadLyrics(for: track, generation: generation) }
        RunLog.info(.playback, "接管 Spotify 网页播放 \(track.name)")
    }

    /// 网页自己切到了别的歌（当前这首播完，Spotify 自动续播）：按 Coda 自己的队列切下一首。
    private func spotifyWebTrackDrift() {
        guard isSpotifyWebPlayback else { return }
        if !spotifyWebQueueDriven {
            // 网页自己续播的下一首：清掉接管记录，新歌的 state 一到就重新认歌。
            spotifyWebAdoptTitle = ""
            return
        }
        spotifyWebAwaitingConfirm = true
        let step = PlaybackAdvancePlan.next(
            queueCount: activeQueue.count, currentIndex: currentIndex,
            hasPlayNext: !playNextList.isEmpty, isFM: isFMMode,
            offlineHasCandidates: false, repeatMode: repeatMode,
            qishuiFeed: nil, isLoadingQishuiFeed: false)
        switch step {
        case .playNext:
            let track = playNextList.removeFirst()
            pendingAutoAdvance = true
            startPlaying(track)
        case .queue(let idx):
            currentIndex = idx
            pendingAutoAdvance = true
            startPlaying(activeQueue[idx])
        default:
            SpotifyWebPlayer.shared.stop()
            isPlaying = false
            NowPlayingManager.shared.updateElapsed(progress, rate: 0)
            persistState()
        }
    }

    /// Recomputes the current lyric line, publishing only on a change.
    /// Uses the same media-time basis as karaoke word highlighting.
    private func updateLyricsCursor(at seconds: TimeInterval, wordByWord: Bool? = nil) {
        let wordTimed = (wordByWord ?? SettingsManager.shared.verbatimLyrics) && lyricsHaveWordTiming
        // Line lyrics lead by 0.2s. Authored word timing uses its original timestamps.
        lyricsCursor.synchronize(lyrics: lyrics, revision: lyricsRevision, at: seconds, playing: isPlaying && !isBuffering && pendingSeek == nil,
            rate: Double(engine.rate), duration: duration, advanceTime: wordTimed ? 0 : 0.2, timeOffset: lyricsTimeOffset)
    }

    /// After a user adjustment (progress, lyrics timing/source, audio quality),
    /// wait until the engine is actually rendering again, then re-anchor the
    /// lyrics to its media time. A few follow-up checks catch a stream that
    /// settles late; they only redraw when the lyric clock has drifted.
    private func scheduleLyricsResync() {
        lyricsResync?.cancel()
        lyricsResync = Task { @MainActor [weak self] in
            let deadline = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline {
                guard !Task.isCancelled, let self else { return }
                if self.pendingSeek == nil, !self.isBuffering, !self.isScrubbing,
                   self.engine.currentPlaybackTime != nil { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            for (index, delay) in [0, 400, 1200, 3000].enumerated() {
                if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                guard !Task.isCancelled, let self else { return }
                self.resyncLyricsToPlayback(force: index == 0)
            }
        }
    }

    private func resyncLyricsToPlayback(force: Bool) {
        guard !isScrubbing, pendingSeek == nil, !isBuffering,
              let seconds = engine.currentPlaybackTime, seconds.isFinite else { return }
        let drift = abs(lyricsCursor.playbackTime - lyricsTimeOffset - seconds)
        progress = seconds
        updateLyricsCursor(at: seconds)
        if force || drift > 0.12 {
            zzTrace("lyricsResync t=\(seconds) drift=\(drift) force=\(force)")
            lyricsCursor.seekRevision &+= 1
            NowPlayingManager.shared.updateElapsed(seconds, rate: Double(engine.rate))
        }
    }

    func seek(to seconds: TimeInterval, completion: (@MainActor () -> Void)? = nil) {
        RunLog.info(.playback, "跳转 \(currentTrack?.id ?? 0) \(Int(progress))s → \(Int(seconds))s")
        guard seconds.isFinite else { return }
        if isSpotifyWebPlayback {
            guard SpotifyWebPlayer.shared.uaMode == .desktop, duration > 0 else {
                ToastCenter.shared.show(String(localized: "Spotify 手机版网页不支持拖动进度条"))
                completion?()
                return
            }
            let target = min(max(0, seconds), duration)
            progress = target
            updateLyricsCursor(at: target)
            NowPlayingManager.shared.updateElapsed(target, rate: isPlaying ? 1 : 0)
            SpotifyWebPlayer.shared.seek(toRatio: target / duration)
            completion?()
            return
        }
        scheduleLyricsResync()
        cancelQishuiFeedLoad()
        qishuiFeedDrained = false
        cloudHistoryReporter.discontinuity()
        localHistory.discontinuity()
        for reporter in platformReporters { reporter.willSeek(position: engine.currentPlaybackTime ?? progress) }
        let target = min(max(0, seconds), duration > 0 ? duration : max(0, seconds))
        zzTrace("seek target=\(target) item=\(engine.itemID != nil) state=\(engine.state) progress=\(progress)")
        progress = target
        guard let itemID = engine.itemID else {
            updateLyricsCursor(at: target)
            lyricsCursor.seekRevision &+= 1
            persistState()
            completion?()
            return
        }
        seekCompletion?()
        cancelAutoMix()
        pendingSeek = (target, itemID)
        seekCompletion = completion
        engine.seek(to: target)
        updateLyricsCursor(at: target)
        lyricsCursor.seekRevision &+= 1
        NowPlayingManager.shared.updateElapsed(target, rate: 0)
        persistState()
    }

    /// Resolve first while the old stream keeps playing. Only swap after a
    /// usable URL arrives; the queue, lyrics and current play/pause state stay put.
    func switchAudioQuality(to quality: AudioQuality?, alwaysHighest: Bool) async {
        await switchStream(to: quality, alwaysHighest: alwaysHighest, choice: nil)
    }

    /// Plays the current song from one source the user picked, without
    /// touching the quality preference.
    func switchSource(to choice: PlaybackSourceChoice) async {
        switch choice {
        case .downloaded, .cached: await switchToLocalCopy(choice)
        default: await switchStream(to: nil, alwaysHighest: true, choice: choice)
        }
    }

    /// Moves the current song onto its downloaded or cached file at the same
    /// position. Needs no network; a file that fails to open takes the
    /// ordinary failure path, which loads the song again without local copies.
    private func switchToLocalCopy(_ choice: PlaybackSourceChoice) async {
        guard !isSwitchingAudioQuality, let track = currentTrack else { return }
        var generation = resolveGeneration
        isSwitchingAudioQuality = true
        defer { isSwitchingAudioQuality = false }
        var offlineLease: OfflinePlaybackLease?
        var cached: (entry: AudioCacheEntry, lease: UUID)?
        switch choice {
        case .downloaded(let id):
            offlineLease = try? await OfflineStore.shared.acquire(id: id)
        case .cached:
            if let entry = try? await AudioCache.shared.fallbackEntry(for: track.id) {
                cached = (entry, await AudioCache.shared.retain(entry))
            }
        default:
            return
        }
        guard generation == resolveGeneration, currentTrack?.id == track.id,
              let url = offlineLease?.url ?? cached?.entry.fileURL else {
            if let offlineLease { Task { try? await OfflineStore.shared.release(offlineLease) } }
            if let cached { releaseAudioCacheLease(cached.lease) }
            if generation == resolveGeneration, currentTrack?.id == track.id {
                ToastCenter.shared.show(String(localized: "本地文件已不可用"))
            }
            return
        }
        // The load still in flight is superseded by the chosen file.
        if !engine.hasCurrentItem || isBuffering {
            resolveGeneration &+= 1
            generation = resolveGeneration
        }
        let position = livePlaybackTime
        progress = position
        pinnedSource = nil
        currentExternalSourceID = nil
        servedQishuiQualityOption = nil
        isTrial = false
        let reported = offlineLease?.descriptor.identity.quality ?? cached?.entry.metadata.servedQuality
        servedQuality = AudioQualityCheck.localLevel(url: url, reported: reported)
        if let cached, case .external(let name) = cached.entry.metadata.source {
            externalSource = name
            externalQualityTitle = cachedQualityTitle(cached.entry, track: track)
            externalBitrate = cached.entry.metadata.servedBitrate
            reportingBitrate = externalBitrate.map { $0 / 1000 }
        } else {
            externalSource = nil
            reportingBitrate = nil
        }
        AudioSpectrum.shared.beginPreparing()
        let loaded = await installResolvedAsset(AVURLAsset(url: url), for: track, generation: generation,
                                                durationMS: offlineLease.map { Int($0.descriptor.duration * 1000) },
                                                cacheLease: cached?.lease, offlineLease: offlineLease,
                                                resumeAt: position)
        guard generation == resolveGeneration, currentTrack?.id == track.id, case .loaded = loaded else { return }
        scheduleLyricsResync()
        persistState()
        let quality = servedQuality.flatMap(AudioQuality.init(rawValue:))
            .map { AudioQualityOption.unifiedTitle(quality: $0) } ?? String(localized: "未知音质")
        ToastCenter.shared.show(offlineLease != nil
            ? String(localized: "已切换到已下载的文件（\(quality)）")
            : String(localized: "已切换到已缓存的文件（\(quality)）"))
    }

    /// The source and tier a switch asks, when it is not the platform's own
    /// stream: a chosen platform, or the source serving a gray track.
    private func replacementTarget(_ choice: PlaybackSourceChoice?) -> (AudioSourceID, AudioQuality)? {
        let settings = SettingsManager.shared
        switch choice {
        case .platform(let id, let quality)?: return (id, quality)
        case nil:
            guard let id = currentExternalSourceID ?? (settings.playbackSourceMode == .custom ? .custom : nil) else { return nil }
            return (id, settings.preferredPlaybackQuality)
        default: return nil
        }
    }

    private func switchStream(to quality: AudioQuality?, alwaysHighest: Bool, choice: PlaybackSourceChoice?) async {
        guard !isSwitchingAudioQuality, !isSpotifyWebPlayback else { return }
        let settings = SettingsManager.shared
        if choice == nil {
            settings.alwaysHighestAudioQuality = alwaysHighest
            if let quality { settings.audioQuality = quality }
        }
        guard let track = currentTrack else { return }
        guard networkState.connected else {
            ToastCenter.shared.show(choice == nil ? String(localized: "音质偏好已保存，联网播放时生效") : String(localized: "联网后才能切换音源"))
            return
        }
        // A chosen source may replace a song that is still loading or stuck
        // buffering, which is when it is needed most; a preference change
        // waits for the next load.
        let replacesLoading = !engine.hasCurrentItem || isBuffering
        guard choice != nil || !replacesLoading else {
            ToastCenter.shared.show(String(localized: "音质偏好已保存，下次载入时生效"))
            return
        }
        var generation = resolveGeneration
        let scope = offlineAccountScope
        isSwitchingAudioQuality = true
        defer { isSwitchingAudioQuality = false }
        do {
            var url: URL
            let served: String?
            var qishuiOption: AudioQualityOption?
            var bitrate: Int?
            var durationMS: Int?
            var trial = false
            var external: ResolvedAudioSource?
            if case .custom(let pin)? = choice {
                let resolved: ResolvedAudioSource
                do {
                    resolved = try await CustomAudioSource.resolve(track: track, pin: pin)
                } catch is CancellationError {
                    return
                } catch {
                    guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
                    ToastCenter.shared.show(String(localized: "该音源暂时无法播放：\(PlaybackFailure.describe(error))"))
                    return
                }
                guard !Task.isCancelled, generation == resolveGeneration,
                      currentTrack?.id == track.id, scope == offlineAccountScope else { return }
                url = resolved.url
                served = resolved.quality?.rawValue
                external = resolved
            } else if let (sourceID, wanted) = replacementTarget(choice) {
                // A gray track switches tiers on the source that is serving
                // it; a chosen platform is asked for the chosen tier.
                let resolution = await AudioSourceResolver.resolve(track, source: sourceID, quality: wanted)
                guard !Task.isCancelled, generation == resolveGeneration,
                      currentTrack?.id == track.id, scope == offlineAccountScope else { return }
                guard let resolved = resolution.source else {
                    if choice != nil {
                        let reason = resolution.failures.first?.reason ?? String(localized: "没有找到这首歌")
                        ToastCenter.shared.show(String(localized: "该音源暂时无法播放：\(reason)"))
                    } else {
                        ToastCenter.shared.show("当前音源暂不支持此音质，继续原音质播放")
                    }
                    return
                }
                url = resolved.url
                served = resolved.quality?.rawValue
                external = resolved
            } else {
                let result: SongURLData?
                if case .official(let level)? = choice {
                    result = try await MusicLibrary.songURL(ids: [track.id], level: level.rawValue).first
                } else if alwaysHighest {
                    result = try await MusicLibrary.preferredSongURL(id: track.id,
                        quality: settings.preferredPlaybackQuality, alwaysHighest: true)
                } else {
                    result = try await MusicLibrary.songURL(ids: [track.id], level: settings.audioQuality.rawValue).first
                }
                guard !Task.isCancelled, generation == resolveGeneration,
                      currentTrack?.id == track.id, scope == offlineAccountScope else { return }
                guard let data = result, let address = data.url,
                      let platformURL = track.playbackURL(address) else {
                    ToastCenter.shared.show("当前歌曲或账号暂不支持此音质，继续原音质播放")
                    return
                }
                guard data.freeTrialInfo == nil || isTrial else {
                    ToastCenter.shared.show("此音质仅可试听，继续原音质完整播放")
                    return
                }
                url = platformURL
                served = data.resolvedAudioQuality?.rawValue ?? data.level
                qishuiOption = track.platformSong?.source == .qishui ? data.qishuiQualityOption : nil
                bitrate = data.br > 0 ? data.br / 1000 : nil
                durationMS = data.time
                trial = data.freeTrialInfo != nil
            }
            let actual = served.flatMap(AudioQuality.init(rawValue:))
            if choice == nil || external == nil, let served, served == servedQuality,
               external?.id == currentExternalSourceID, trial == isTrial {
                if choice != nil { pinnedSource = nil; return }
                if let actual, !alwaysHighest, actual != quality {
                    ToastCenter.shared.show("当前可播放音质为\(actual.displayName)")
                }
                return
            }
            if ContentDecryption.isEncrypted(url) {
                do {
                    url = try await ContentDecryption.prepareForPlayback(url)
                    if var ext = external {
                        ext.url = url
                        external = ext
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
                    ToastCenter.shared.show(String(localized: "该音源暂时无法播放：\(PlaybackFailure.describe(error))"))
                    return
                }
                guard !Task.isCancelled, generation == resolveGeneration,
                      currentTrack?.id == track.id, scope == offlineAccountScope else { return }
            }
            // The load still in flight is superseded by the chosen source.
            if replacesLoading {
                resolveGeneration &+= 1
                generation = resolveGeneration
            }
            let position = livePlaybackTime
            let previousURL = engine.sourceURL
            let previousQuality = servedQuality
            let previousQishuiQualityOption = servedQishuiQualityOption
            let previousBitrate = reportingBitrate
            let previousDuration = duration
            let previousTrial = isTrial
            let previousExternal = externalSource
            let previousExternalTitle = externalQualityTitle
            let previousExternalBitrate = externalBitrate
            let previousSourceID = currentExternalSourceID
            // Hold a file lease until the replacement succeeds, so a cache trim
            // cannot remove the rollback file while the new stream is buffering.
            let previousCacheLease = audioCacheLease
            let previousOfflineLease = offlinePlaybackLease
            audioCacheLease = nil
            offlinePlaybackLease = nil
            var transferredPreviousLeases = false
            defer {
                isReplacingQualityStream = false
                if !transferredPreviousLeases {
                    if let previousCacheLease { releaseAudioCacheLease(previousCacheLease) }
                    if let previousOfflineLease {
                        Task { try? await OfflineStore.shared.release(previousOfflineLease) }
                    }
                }
            }
            isReplacingQualityStream = true
            progress = position
            servedQuality = served
            servedQishuiQualityOption = qishuiOption
            reportingBitrate = bitrate
            isTrial = trial
            externalSource = external?.displayName
            externalQualityTitle = external?.title
            externalBitrate = external?.bitrate
            if let external { reportingBitrate = external.bitrate.map { $0 / 1000 } }
            currentExternalSourceID = external?.id
            streamOrigin = AudioCacheOrigin(sourceID: external?.id, pin: external?.pin)
            AudioSpectrum.shared.beginPreparing()
            let loaded = await loadResolvedURL(track, url: url, durationMS: durationMS,
                generation: generation, resumeAt: position)
            guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
            if case .loaded = loaded {
                scheduleLyricsResync()
                persistState()
                if case .custom(let pin)? = choice {
                    pinnedSource = PinnedPlaybackSource(trackID: track.id, pin: pin)
                } else {
                    pinnedSource = external?.pin.map { PinnedPlaybackSource(trackID: track.id, pin: $0) }
                }
                if choice != nil { ToastCenter.shared.show(PlaybackSourceChoice.switchedMessage(external: external, served: actual)) }
                if let actual, !alwaysHighest, actual != quality {
                    ToastCenter.shared.show("当前可播放音质为\(actual.displayName)")
                }
            } else if let previousURL {
                servedQuality = previousQuality
                servedQishuiQualityOption = previousQishuiQualityOption
                reportingBitrate = previousBitrate
                duration = previousDuration
                NowPlayingManager.shared.updateMetadata(for: track, duration: duration)
                isTrial = previousTrial
                externalSource = previousExternal
                externalQualityTitle = previousExternalTitle
                externalBitrate = previousExternalBitrate
                currentExternalSourceID = previousSourceID
                transferredPreviousLeases = true
                let restored = await installResolvedAsset(AVURLAsset(url: previousURL), for: track,
                    generation: generation, durationMS: nil,
                    remoteURL: previousURL.isFileURL ? nil : previousURL,
                    cacheLease: previousCacheLease, offlineLease: previousOfflineLease,
                    resumeAt: position)
                guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
                if case .loaded = restored {
                    scheduleLyricsResync()
                    ToastCenter.shared.show("音质切换失败，已恢复原音源")
                } else {
                    ToastCenter.shared.show("音质切换失败，请重试播放")
                }
            } else if replacesLoading {
                // Nothing played before: look for a source again from here.
                ToastCenter.shared.show(String(localized: "该音源暂时无法播放，正在查找其他音源"))
                await resolveAndLoad(track, generation: generation, resumeAt: position)
            }
        } catch is CancellationError { return }
        catch {
            guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
            ToastCenter.shared.show("音质切换失败，继续原音质播放")
        }
    }

    private func finishSeek() {
        guard let pendingSeek, engine.itemID == pendingSeek.itemID else { return }
        self.pendingSeek = nil
        progress = livePlaybackTime
        zzTrace("finishSeek progress=\(progress)")
        updateLyricsCursor(at: progress)
        lyricsCursor.seekRevision &+= 1
        NowPlayingManager.shared.updateElapsed(progress, rate: Double(engine.rate))
        let completion = seekCompletion
        seekCompletion = nil
        completion?()
        persistState()
    }

    private func clearEngine() {
        cancelAutoMix()
        engineInstallationID = UUID()
        engine.onStateChanged = nil
        engine.onSeekCompleted = nil
        engine.onEnded = nil
        engine.onFailure = nil
        pendingSeek = nil
        let completion = seekCompletion
        seekCompletion = nil
        engine.clear()
        engine.httpDataSink = nil
        isBuffering = false
        completion?()
    }

    /// Reanchor from the engine before showing lyrics after system overlays or
    /// background suspension; a projected clock may span missed engine events.
    func refreshPlaybackPresentation() {
        samplePlaybackClock()
        updateLyricsCursor(at: livePlaybackTime)
        lyricsCursor.seekRevision &+= 1
    }

    /// Playback is wanted but nothing sounds: a song resolving, opening or
    /// buffering. In the background the keep-alive holds the app awake through
    /// it; a wait that outlasts every source's timeouts is a stall the player
    /// will not leave by itself (a request frozen by a suspension, a lost
    /// callback), and gets the restart a manual pause and play would give it.
    /// Samples the engine's clock at 30 Hz while anything moves. Paused or
    /// stopped, nothing does: it then ticks once a second instead of waking
    /// the app 30 times a second, in the background too.
    private func startClockSampling() {
        clockSampling?.cancel()
        clockSampling = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let interval = self?.clockSampleInterval ?? .seconds(1)
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                self?.syncSpectrumSamplingEnabled()
                self?.superviseSoundGap()
                self?.samplePlaybackClock()
            }
        }
    }

    private var clockIsActive: Bool {
        isPlaying || isBuffering || engine.state == .playing || engine.state == .loading
    }

    private var clockSampleInterval: Duration {
        guard clockIsActive else { return .seconds(1) }
        #if os(iOS)
        if UIApplication.shared.applicationState == .background {
            return .milliseconds(500)
        }
        let showsLyrics = showNowPlaying || activePanel == .lyrics
        #else
        let showsLyrics = showNowPlaying || activePanel == .lyrics || SettingsManager.shared.showDesktopLyrics
        if !MainWindowVisibility.shared.isVisible && !SettingsManager.shared.showDesktopLyrics {
            return .milliseconds(500)
        }
        #endif
        return showsLyrics ? .milliseconds(33) : .milliseconds(200)
    }

    private func syncSpectrumSamplingEnabled() {
        #if os(iOS)
        let visible = UIApplication.shared.applicationState != .background
        #else
        let visible = MainWindowVisibility.shared.isVisible
        #endif
        if AudioSpectrum.isSamplingEnabled != visible {
            AudioSpectrum.isSamplingEnabled = visible
        }
    }

    private func superviseSoundGap() {
        if isSpotifyWebPlayback {
            #if os(iOS)
            backgroundKeepAlive.update(needed: false)
            #endif
            playbackStall = nil
            return
        }
        let waiting = isPlaying && currentTrack != nil && engine.state != .playing
        #if os(iOS)
        backgroundKeepAlive.update(needed: waiting && UIApplication.shared.applicationState != .active)
        #endif
        if isPlaying, engine.state == .playing, stallRecoveries?.trackID == currentTrack?.id {
            stallRecoveries = nil
        }
        guard waiting, let track = currentTrack else { playbackStall = nil; return }
        let now = ContinuousClock.now
        guard var stall = playbackStall, stall.generation == resolveGeneration else {
            playbackStall = (resolveGeneration, now, .zero, now)
            return
        }
        // Only time the app was running counts toward `awake`: after a
        // suspension the frozen requests get a moment to finish on their own.
        stall.awake += min(stall.lastTick.duration(to: now), .milliseconds(500))
        stall.lastTick = now
        playbackStall = stall
        guard stall.began.duration(to: now) >= .seconds(90), stall.awake >= .seconds(8) else { return }
        playbackStall = nil
        let count = stallRecoveries?.trackID == track.id ? stallRecoveries!.count : 0
        let resumeAt = progress
        PlaybackDiagnostics.note("stall \(track.id) for \(Int(stall.began.duration(to: now).components.seconds))s "
            + "awake=\(Int(stall.awake.components.seconds))s engine=\(engine.state) resolving=\(trackResolution != nil) "
            + "recoveries=\(count) -> \(count < 2 ? "restart at \(Int(resumeAt))" : "pause")")
        guard count < 2 else {
            stallRecoveries = nil
            pause()
            ToastCenter.shared.show(String(localized: "播放长时间没有响应，已暂停"))
            return
        }
        stallRecoveries = (track.id, count + 1)
        startPlaying(track, resumeAt: resumeAt)
    }

    private func samplePlaybackClock() {
        // Spotify 网页播放的进度由 WKWebView 里的状态回报驱动（spotifyWebStateChanged）。
        guard !isSpotifyWebPlayback else { return }
        guard !isScrubbing, pendingSeek == nil,
              let seconds = engine.currentPlaybackTime, seconds.isFinite else { return }
        samplePlaybackReporting(position: seconds, advancing: isPlaying && engine.state == .playing && !isBuffering)
        updateLyricsCursor(at: seconds)
        if let actualDuration = engine.playbackDuration(referenceDuration: currentTrack?.duration ?? duration), abs(actualDuration - duration) > 0.1 {
            duration = actualDuration
            if let track = currentTrack { NowPlayingManager.shared.updateMetadata(for: track, duration: duration) }
        }
        if abs(seconds - progress) > 0.45 {
            progress = seconds
            NowPlayingManager.shared.updateElapsed(seconds, rate: Double(engine.rate))
        }
        if isPlaying, lastPlaybackCheckpoint.duration(to: .now) >= .seconds(20) { persistState() }
        if lastAutoMixCheck.duration(to: .now) >= .milliseconds(250) {
            lastAutoMixCheck = .now
            prepareAutoMixIfNeeded()
        }
    }

    func toggleShuffle() {
        guard !isFMMode else { return }
        shuffleEnabled.toggle()
        RunLog.info(.playback, "随机播放：\(shuffleEnabled ? "开" : "关")")
        guard let current = currentTrack else { return }
        if shuffleEnabled {
            reshuffle(keeping: current)
            currentIndex = 0
        } else {
            currentIndex = queue.firstIndex(where: { $0.id == current.id }) ?? 0
        }
    }

    func cycleRepeatMode() {
        guard !isFMMode else { return }
        repeatMode = repeatMode.next
        RunLog.info(.playback, "循环模式：\(repeatMode.rawValue)")
    }

    /// Jump to a track in the upcoming list (queue panel click).
    func jumpTo(_ track: Track) {
        if let nextIdx = playNextList.firstIndex(where: { $0.id == track.id }) {
            playNextList.removeSubrange(0...nextIdx)
            startPlaying(track)
            return
        }
        if let idx = activeQueue.firstIndex(where: { $0.id == track.id }) {
            currentIndex = idx
            startPlaying(track)
        }
    }

    func removeFromUpcoming(_ track: Track) {
        if let idx = playNextList.firstIndex(where: { $0.id == track.id }) {
            playNextList.remove(at: idx)
            return
        }
        if let idx = queue.firstIndex(where: { $0.id == track.id }), idx != currentIndex || shuffleEnabled {
            queue.remove(at: idx)
        }
        if let idx = shuffledQueue.firstIndex(where: { $0.id == track.id }) {
            shuffledQueue.remove(at: idx)
        }
    }

    /// Queue rows carry their occurrence, so a repeated song selects the row
    /// the listener clicked rather than its first occurrence.
    func jumpToUpcoming(at index: Int, matching trackID: Int) {
        guard let selected = upcomingCandidate(at: index, matching: trackID) else { return }
        switch selected.origin {
        case .inserted(let offset):
            playNextList.removeSubrange(0...offset)
        case .queue(let offset):
            if !playNextList.isEmpty { playNextList.removeAll() }
            currentIndex = offset
        case .fm: return
        }
        startPlaying(selected.track)
    }

    /// Removes the row itself: a repeated song leaves the occurrence the
    /// listener chose, not its first one, so the current index stays put.
    func removeUpcoming(at index: Int, matching trackID: Int) {
        guard let selected = upcomingCandidate(at: index, matching: trackID) else { return }
        switch selected.origin {
        case .inserted(let offset): playNextList.remove(at: offset)
        case .queue(let offset): removeQueueRow(at: offset, trackID: selected.track.id)
        case .fm: return
        }
    }

    /// Match the displayed snapshot so a drag cannot edit a different row if
    /// playback advances before it is dropped. Index-based movement preserves
    /// separate occurrences of the same song.
    @discardableResult
    func moveUpcoming(from offsets: IndexSet, to destination: Int, matching trackIDs: [Int]) -> Bool {
        guard !isFMMode, upcomingTracks.map(\.id) == trackIDs,
              offsets.allSatisfy({ trackIDs.indices.contains($0) }),
              (0...trackIDs.count).contains(destination),
              let reordered = PlaybackQueuePlan.reorderingUpcoming(
                queue: activeQueue, currentIndex: currentIndex, inserted: playNextList,
                from: offsets, to: destination
              ) else { return false }
        if shuffleEnabled {
            // Keep the canonical order's membership in sync when priority
            // entries are promoted; only the active shuffled order is edited.
            queue.append(contentsOf: playNextList)
            shuffledQueue = reordered
        } else {
            queue = reordered
        }
        playNextList.removeAll()
        persistState()
        return true
    }

    /// The row sits after the current index in the active order; the other
    /// order drops one copy of the same song so both stay the same length.
    private func removeQueueRow(at offset: Int, trackID: Int) {
        if shuffleEnabled {
            shuffledQueue.remove(at: offset)
            if let idx = queue.firstIndex(where: { $0.id == trackID }) { queue.remove(at: idx) }
        } else {
            queue.remove(at: offset)
            if let idx = shuffledQueue.firstIndex(where: { $0.id == trackID }) { shuffledQueue.remove(at: idx) }
        }
    }

    /// The row at `index` of `upcomingTracks`, if it still shows `trackID`.
    private func upcomingCandidate(at index: Int, matching trackID: Int) -> PlaybackQueueCandidate? {
        let candidates = PlaybackQueuePlan.next(queue: activeQueue, currentIndex: currentIndex, inserted: playNextList,
                                                fm: [], isFM: false, repeatAll: false, limit: max(0, index + 1))
        guard candidates.indices.contains(index), candidates[index].track.id == trackID else { return nil }
        return candidates[index]
    }

    // MARK: - Personal FM

    /// - Parameter provider: the platform to roam; defaults to the active one.
    func startFM(provider: MusicProvider? = nil, qqScene: QQMusicRecommendationMode? = nil) {
        let context = MusicProviderContext.shared
        let provider = provider ?? context.current
        let switchesProvider = context.fmProvider != provider
        let switchesScene = qqScene?.id != qqFMSceneID || switchesProvider
        guard fmLoadID == nil, !isFMMode || !isPlaying || switchesScene else { return }
        context.fmProvider = provider
        if switchesProvider { fmUpcoming = [] }
        if provider == .qq {
            if switchesScene { fmUpcoming = [] }
            qqFMSceneID = qqScene?.id
        }
        qishuiContinuation.reset()
        qishuiFeedDrained = false
        recordRecent(.fm)
        isFMMode = true
        shuffleEnabled = false
        repeatMode = .off
        queue = []
        shuffledQueue = []
        playNextList = []
        currentIndex = -1
        source = .none
        Task { await fmAdvance() }
    }

    func fmNext() {
        guard isFMMode else { return }
        Task { await fmAdvance() }
    }

    func fmTrash() {
        guard isFMMode, let track = currentTrack else { return }
        Task {
            await fmAdvance()
            try? await MusicLibrary.fmTrash(id: track.id)
        }
    }

    private func fmAdvance() async {
        guard isFMMode, fmLoadID == nil else { return }
        if usesOfflineQueue {
            advanceOffline()
            return
        }
        if fmUpcoming.isEmpty {
            pause()
            let requestID = UUID()
            fmLoadID = requestID
            let refill = await PersonalFMRefill.load { self.fmLoadID == requestID }
            if refill == .superseded { return }
            if case .loaded(let tracks) = refill { fmUpcoming = tracks }
            fmLoadID = nil
        }
        guard !fmUpcoming.isEmpty else { return }
        let track = fmUpcoming.removeFirst()
        pendingAutoAdvance = true
        startPlaying(track)
        if fmUpcoming.isEmpty {
            let generation = resolveGeneration
            if let more = try? await MusicLibrary.personalFM(),
               isFMMode, fmLoadID == nil, generation == resolveGeneration {
                fmUpcoming.append(contentsOf: more)
            }
        }
    }

    // MARK: - Advancing

    private func advanceToNext(userInitiated: Bool) {
        if pendingQishuiScene != nil { cancelQishuiFeedLoad() }
        let step = PlaybackAdvancePlan.next(
            queueCount: activeQueue.count, currentIndex: currentIndex,
            hasPlayNext: !playNextList.isEmpty, isFM: isFMMode,
            offlineHasCandidates: usesOfflineQueue && !nextCandidates().isEmpty,
            repeatMode: repeatMode, qishuiFeed: source.qishuiFeed,
            isLoadingQishuiFeed: isLoadingQishuiFeed)
        switch step {
        case .offline:
            pendingAutoAdvance = !userInitiated
            advanceOffline()
        case .personalFM:
            Task { await fmAdvance() }
        case .playNext:
            let track = playNextList.removeFirst()
            pendingAutoAdvance = !userInitiated
            startPlaying(track)
        case .queue(let idx):
            currentIndex = idx
            pendingAutoAdvance = !userInitiated
            startPlaying(activeQueue[idx])
        case .loadMoreQishui(let feed):
            loadMoreQishui(feed, userInitiated: userInitiated)
        case .endOfQueue:
            if userInitiated {
                ToastCenter.shared.show(String(localized: "已经是最后一首了"))
            } else {
                if isSpotifyWebPlayback { SpotifyWebPlayer.shared.pause() }
                isPlaying = false
                NowPlayingManager.shared.updateElapsed(progress, rate: 0)
            }
        case .waitForQishui, .idle:
            break
        }
    }

    private func loadMoreQishui(_ state: QishuiFeedState, userInitiated: Bool) {
        pause()
        qishuiFeedDrained = true
        isLoadingQishuiFeed = true
        qishuiContinuation.record(currentTrack, position: progress)
        let excluded = PlaybackAdvancePlan.qishuiExclusions(
            queue: queue, playNext: playNextList, current: currentTrack)
        qishuiContinuation.load(state, excluding: excluded) { [weak self] result in
            guard let self else { return }
            self.isLoadingQishuiFeed = false
            let message: String
            switch result {
            case .success(let batch):
                self.source = self.source.withQishuiFeed(batch.state)
                let tracks = batch.tracks
                if !tracks.isEmpty {
                    self.queue.append(contentsOf: tracks)
                    if self.shuffleEnabled { self.shuffledQueue.append(contentsOf: tracks) }
                    self.advanceToNext(userInitiated: userInitiated)
                    return
                }
                message = String(localized: "汽水暂时没有新的推荐歌曲")
            case .failure(let error):
                message = error.localizedDescription
            }
            self.persistState()
            ToastCenter.shared.show(message)
        }
    }

    private func handleItemEnded() {
        PlaybackDiagnostics.note("ended \(currentTrack?.id ?? 0) at=\(Int(progress)) playing=\(isPlaying) app=\(Self.appStateName)")
        scrobbleIfNeeded(completed: true)

        if sleepTimer.consumeEndOfCurrentTrack() {
            progress = duration
            updateLyricsCursor(at: duration)
            pause()
            clearEngine()
            releaseCurrentPlaybackResources()
            return
        }

        guard isPlaying else { return }

        if repeatMode == .one, !isFMMode {
            for reporter in platformReporters { reporter.restart() }
            seek(to: 0)
            engine.play()
            isPlaying = true
            scrobbleStartIfNeeded()
            return
        }
        advanceToNext(userInitiated: false)
    }

    // MARK: - Source resolution

    private func startPlaying(_ track: Track,
                              localLease: OfflinePlaybackLease? = nil, resumeAt: TimeInterval = 0) {
        PlaybackDiagnostics.note("play \(PlaybackDiagnostics.name(track)) platform=\(track.provider.rawValue) "
            + "auto=\(pendingAutoAdvance) resumeAt=\(Int(resumeAt)) local=\(localLease != nil)")
        fmLoadID = nil
        cancelQishuiFeedLoad()
        qishuiFeedDrained = false
        PlatformCatalogStore.shared.restore(track)
        offlineScan?.cancel()
        offlineScan = nil
        offlineScanID = UUID()
        offlineIssue = nil
        currentWasAdvanced = pendingAutoAdvance
        pendingAutoAdvance = false
        scrobbleIfNeeded(completed: false)
        clearEngine()
        isSpotifyWebPlayback = false
        spotifyWebQueueDriven = false
        releaseCurrentPlaybackResources()
        currentTrack = track
        playbackAccountID = AccountStore.shared.profile?.userId
        progress = resumeAt
        duration = track.duration
        reportingBitrate = nil
        servedQishuiQualityOption = nil
        servedQuality = nil
        externalSource = nil
        currentExternalSourceID = nil
        attempts.reset()
        playbackFailure = nil
        isTrial = false
        lyrics = nil
        resolvedLyricsSource = nil
        lyricsSourcesWithoutLyrics = []
        lyricsLoadFailed = false
        for reporter in platformReporters { reporter.restart() }
        isPlaying = true
        lyricsCursor.activeIndex = nil
        // Before the URL is even resolved: holds the bars still rather than
        // letting them fall back to the decorative animation for the moment it
        // takes to find out whether this source can be tapped.
        AudioSpectrum.shared.beginPreparing()
        resolveGeneration += 1
        let generation = resolveGeneration
        if advancingAfterFailure {
            advancingAfterFailure = false
        } else {
            consecutiveFailures = 0
        }

        NowPlayingManager.shared.updateMetadata(for: track, duration: track.duration)
        persistState()

        // Spotify 插件只给元数据（FairPlay 音频给不了直链）：这一平台的声音由内置
        // WKWebView 里的 open.spotify.com 网页播放器出声，不走原生引擎。
        if Self.isSpotifyWebTrack(track) {
            startSpotifyWebPlayback(track, generation: generation)
            return
        }
        if SpotifyWebPlayer.shared.isActive { SpotifyWebPlayer.shared.stop() }

        trackResolution?.task.cancel()
        let resolution = Task {
            defer {
                if trackResolution?.generation == generation { trackResolution = nil }
            }
            guard generation == resolveGeneration else { return }
            await resolveAndLoad(track, generation: generation, localLease: localLease, resumeAt: resumeAt)
        }
        trackResolution = (generation, resolution)
        Task {
            await loadLyrics(for: track, generation: generation)
        }
    }

    /// Downloads first, then the song cache, then every enabled source at
    /// once (`PlaybackSourceResolver`). A local copy plays when it serves the
    /// expected tier, or was lately found as good as anything the sources had
    /// for it (`BestOfferMemory`, `AudioCacheMetadata.bestFor`); otherwise
    /// the sources are asked, and a local copy at least as good as their best
    /// still plays.
    ///
    /// - Parameter skipsLocalCopies: set when the downloaded or cached copy
    ///   just failed to play, so the reload fetches the song again instead
    ///   of the same file.
    private func resolveAndLoad(_ track: Track, generation: Int,
                                localLease: OfflinePlaybackLease? = nil,
                                skipsLocalCopies: Bool = false,
                                resumeAt: TimeInterval = 0) async {
        let goal = QualityRace.Goal.current
        let cacheEnabled = SettingsManager.shared.enableAudioCache && !skipsLocalCopies
        // A stream found by a fresh resolution is the best the sources had
        // for the goal; one found after a source failed may not be.
        streamOrigin = AudioCacheOrigin(bestFor: attempts.excluded.isEmpty ? goal : nil)

        // A downloaded copy beats the network, and is all there is without one.
        if !skipsLocalCopies, let lease = await acquireOfflineLease(for: track, generation: generation, reusing: localLease, goal: goal) {
            await playOfflineFile(lease, for: track, generation: generation, resumeAt: resumeAt)
            return
        }
        guard generation == resolveGeneration else { return }

        if cacheEnabled, !usesOfflineQueue, let cached = await goodCachedCopy(of: track, goal: goal) {
            guard generation == resolveGeneration else { return }
            await playCachedCopy(cached, for: track, generation: generation, resumeAt: resumeAt)
            return
        }
        guard generation == resolveGeneration else { return }

        // Without a network, the cache is the last place to look.
        if usesOfflineQueue {
            if cacheEnabled, await loadFallbackCache(for: track, generation: generation, resumeAt: resumeAt) { return }
            guard generation == resolveGeneration else { return }
            unavailableOffline(track, generation: generation)
            return
        }

        // The same chain for every platform: every enabled source at once,
        // then a local copy of any tier, then the platform's preview.
        guard let resolution = await openResolvedSource(track, official: nil, generation: generation,
                                                        prefersLocalCopy: !skipsLocalCopies, resumeAt: resumeAt) else { return }
        if resolution.url == nil || resolution.isTrial {
            // No full stream anywhere: any local copy beats a preview.
            if !skipsLocalCopies, let lease = await acquireOfflineLease(for: track, generation: generation, anyQuality: true) {
                await playOfflineFile(lease, for: track, generation: generation, resumeAt: resumeAt)
                return
            }
            guard generation == resolveGeneration else { return }
            if cacheEnabled, await loadFallbackCache(for: track, generation: generation, resumeAt: resumeAt) { return }
            guard generation == resolveGeneration else { return }
        }
        guard let url = resolution.url else {
            handleUnplayable(track)
            return
        }
        let data = resolution.data
        streamOrigin = AudioCacheOrigin(bestFor: streamOrigin.bestFor)
        if !skipsLocalCopies, !resolution.isTrial,
           await playBetterLocalCopy(track, than: data?.resolvedAudioQuality?.rawValue ?? data?.level,
                                     generation: generation, resumeAt: resumeAt) { return }

        servedQuality = data?.resolvedAudioQuality?.rawValue ?? data?.level
        servedQishuiQualityOption = track.platformSong?.source == .qishui ? data?.qishuiQualityOption : nil
        reportingBitrate = data.flatMap { $0.br > 0 ? $0.br / 1000 : nil }
        if data?.freeTrialInfo != nil {
            isTrial = true
            ToastCenter.shared.show(String(localized: "VIP 歌曲，当前为试听片段"))
        }
        _ = await loadResolvedURL(track, url: url, durationMS: data?.time, generation: generation, resumeAt: resumeAt)
    }

    /// The song's cached copy when it is good enough for `goal`: it serves the
    /// tier, it was the best on offer when cached, or the sources lately had
    /// nothing better.
    private func goodCachedCopy(of track: Track, goal: QualityRace.Goal) async -> AudioCacheEntry? {
        if let entry = try? await AudioCache.shared.entry(for: track.id, goal: goal) { return entry }
        guard let floor = await BestOfferMemory.shared.floor(trackID: track.id, goal: goal),
              let entry = try? await AudioCache.shared.storedEntry(for: track.id),
              AudioCache.rank(entry.metadata.servedQuality) >= floor else { return nil }
        return entry
    }

    private func playCachedCopy(_ cached: AudioCacheEntry, for track: Track, generation: Int,
                                resumeAt: TimeInterval) async {
        let lease = await AudioCache.shared.retain(cached)
        guard generation == resolveGeneration else {
            releaseAudioCacheLease(lease)
            return
        }
        servedQuality = AudioQualityCheck.localLevel(url: cached.fileURL, reported: cached.metadata.servedQuality)
        if case .external(let source) = cached.metadata.source {
            externalSource = source
            externalQualityTitle = cachedQualityTitle(cached, track: track)
        }
        _ = await installResolvedAsset(
            AVURLAsset(url: cached.fileURL),
            for: track,
            generation: generation,
            durationMS: nil,
            cacheLease: lease,
            resumeAt: resumeAt
        )
    }

    /// Resolves the track and opens replacement streams one after another until
    /// one plays. Returns nil when that happened (or the track was replaced),
    /// otherwise what is left: the platform's own stream, or nothing.
    private func openResolvedSource(
        _ track: Track,
        official: PlaybackSourceResolver.Official?,
        generation: Int,
        requiresActivePlayback: Bool = false,
        prefersLocalCopy: Bool = false,
        resumeAt: TimeInterval = 0
    ) async -> PlaybackSourceResolver.Resolution? {
        var official = official
        var pass = 0
        while true {
            guard generation == resolveGeneration, !requiresActivePlayback || isPlaying else { return nil }
            // After a stream failed, the next one is not known to be the best.
            if pass > 0 { streamOrigin.bestFor = nil }
            pass += 1
            let fresh = official == nil ? streamOrigin.bestFor : nil
            let resolution = await PlaybackSourceResolver.resolve(track, official: official, excluding: attempts.excluded)
            guard generation == resolveGeneration, !requiresActivePlayback || isPlaying else { return nil }
            attempts.resolved(resolution.attemptedSources)
            official = official ?? resolution.official
            noteFailure(resolution.failure)
            // Every source was asked: what won is the best there is for now.
            if let goal = fresh, resolution.url != nil, !resolution.isTrial {
                let data = resolution.data
                let best = resolution.external.map { $0.quality?.rawValue } ?? (data?.resolvedAudioQuality?.rawValue ?? data?.level)
                await BestOfferMemory.shared.record(trackID: track.id, goal: goal, best: best)
            }
            guard let external = resolution.external else { return resolution }
            if pass == 1, prefersLocalCopy,
               await playBetterLocalCopy(track, than: external.quality?.rawValue, generation: generation, resumeAt: resumeAt) {
                return nil
            }

            currentExternalSourceID = external.id
            pinnedSource = external.pin.map { PinnedPlaybackSource(trackID: track.id, pin: $0) }
            streamOrigin = AudioCacheOrigin(sourceID: external.id, pin: external.pin, bestFor: streamOrigin.bestFor)
            externalSource = external.displayName
            externalQualityTitle = external.title
            externalBitrate = external.bitrate
            reportingBitrate = external.bitrate.map { $0 / 1000 }
            servedQishuiQualityOption = nil
            servedQuality = external.quality?.rawValue
            isTrial = false
            openingExternalGeneration = generation
            let result = await loadResolvedURL(track, url: external.url, durationMS: nil,
                                               generation: generation, resumeAt: resumeAt)
            if openingExternalGeneration == generation { openingExternalGeneration = nil }
            guard case .failed = result else { return nil }
            let loadError = engine.error
            // The address answered but the stream parser could not read it:
            // the whole file usually plays, as it does on the Mac.
            if StreamAttempts.playsAsWholeFile(loadError) {
                PlaybackDiagnostics.note("load \(track.id) downloading whole file after: \(loadError.map(PlaybackFailure.describe) ?? "?")")
                isBuffering = true
                let file: URL?
                do {
                    file = try await WholeFileDownload.fetch(external.url)
                } catch {
                    file = nil
                    PlaybackDiagnostics.note("load \(track.id) whole file failed: \(PlaybackFailure.describe(error))")
                }
                if let file, generation == resolveGeneration, !requiresActivePlayback || isPlaying {
                    openingExternalGeneration = generation
                    let fileResult = await installResolvedAsset(AVURLAsset(url: file), for: track, generation: generation,
                                                                durationMS: nil, resumeAt: resumeAt)
                    if openingExternalGeneration == generation { openingExternalGeneration = nil }
                    guard case .failed = fileResult else { return nil }
                }
                guard generation == resolveGeneration else { return nil }
            }
            noteFailure(source: external.id, reason: loadError.map(PlaybackFailure.describe)
                        ?? String(localized: "音频无法播放"))
            await attempts.streamFailed(external.id, pin: external.pin, track: track, error: loadError)
            currentExternalSourceID = nil
            externalSource = nil
            externalQualityTitle = nil
            externalBitrate = nil
            reportingBitrate = nil
            servedQuality = nil
            clearEngine()
            releaseCurrentPlaybackResources()
            AudioSpectrum.shared.beginPreparing()
        }
    }

    /// Keeps the first answer of each source: a later pass excludes the ones already tried.
    private func noteFailure(_ failure: PlaybackFailure) {
        guard let previous = playbackFailure else { playbackFailure = failure; return }
        var merged = PlaybackFailure(platform: previous.platform ?? failure.platform,
                                     official: failure.official ?? previous.official,
                                     reason: failure.reason ?? previous.reason, sources: previous.sources)
        for item in failure.sources where !merged.sources.contains(where: { $0.source == item.source }) {
            merged.sources.append(item)
        }
        playbackFailure = merged
    }

    private func noteFailure(source: AudioSourceID, reason: String) {
        guard var failure = playbackFailure else { return }
        failure.sources.removeAll { $0.source == source }
        failure.sources.append(.init(source: source, reason: reason))
        playbackFailure = failure
    }

    private func handleUnplayable(_ track: Track) {
        consecutiveFailures += 1
        let failure = playbackFailure ?? (SettingsManager.shared.playbackSourceMode.usesOfficial
            ? PlaybackFailure(platform: PlaybackSourceResolver.platformName(track), official: String(localized: "没有返回播放地址"))
            : PlaybackSourceResolver.noSourceFailure)
        PlaybackDiagnostics.note("unplayable \(track.id) streak=\(consecutiveFailures) playing=\(isPlaying) -> skip: \(failure.lines)")
        ToastCenter.shared.show(failure.message(for: track))
        guard isPlaying else {
            clearEngine()
            releaseCurrentPlaybackResources()
            return
        }
        if consecutiveFailures < 5 {
            advancingAfterFailure = true
            advanceToNext(userInitiated: false)
        } else {
            isPlaying = false
        }
    }

    private func loadResolvedURL(
        _ track: Track,
        url: URL,
        durationMS: Int?,
        generation: Int,
        resumeAt: TimeInterval = 0
    ) async -> ResolvedURLLoadResult {
        // Skip a CDN host that just failed to connect (see NeteaseCDNHost).
        let remote = url.isFileURL ? url : NeteaseCDNHost.preferred(for: url)

        return await installResolvedAsset(
            AVURLAsset(url: remote), for: track, generation: generation,
            durationMS: durationMS, remoteURL: remote.isFileURL ? nil : remote, resumeAt: resumeAt
        )
    }

    /// The sources were asked and their best is no better than a local copy
    /// of the song: the copy plays instead, a download first. A cached copy is
    /// kept as the best there is for the goal.
    private func playBetterLocalCopy(_ track: Track, than served: String?, generation: Int,
                                     resumeAt: TimeInterval) async -> Bool {
        if let copy = try? await OfflineStore.shared.playableCopies(accountScope: DownloadManager.scope, trackID: track.id).first,
           AudioCache.rank(copy.descriptor.identity.quality) >= AudioCache.rank(served),
           let lease = try? await OfflineStore.shared.acquire(id: copy.descriptor.identity.id) {
            guard generation == resolveGeneration else {
                try? await OfflineStore.shared.release(lease)
                return true
            }
            PlaybackDiagnostics.note("download \(track.id) \(copy.descriptor.identity.quality) beats \(served ?? "?")")
            await playOfflineFile(lease, for: track, generation: generation, resumeAt: resumeAt)
            return true
        }
        guard generation == resolveGeneration, SettingsManager.shared.enableAudioCache,
              let cached = try? await AudioCache.shared.storedEntry(for: track.id),
              AudioCache.rank(cached.metadata.servedQuality) >= AudioCache.rank(served),
              generation == resolveGeneration else { return false }
        PlaybackDiagnostics.note("cache \(track.id) \(cached.metadata.servedQuality ?? "?") beats \(served ?? "?")")
        if let goal = streamOrigin.bestFor { try? await AudioCache.shared.confirmBest(trackID: track.id, for: goal) }
        return await loadFallbackCache(for: track, generation: generation, resumeAt: resumeAt)
    }

    private func loadFallbackCache(
        for track: Track,
        generation: Int,
        resumeAt: TimeInterval = 0
    ) async -> Bool {
        do {
            guard let cached = try await AudioCache.shared.fallbackEntry(for: track.id) else { return false }
            guard generation == resolveGeneration else { return true }
            let lease = await AudioCache.shared.retain(cached)
            guard generation == resolveGeneration else {
                releaseAudioCacheLease(lease)
                return true
            }
            servedQuality = AudioQualityCheck.localLevel(url: cached.fileURL, reported: cached.metadata.servedQuality)
            servedQishuiQualityOption = nil
            if case .external(let source) = cached.metadata.source {
                externalSource = source
                externalQualityTitle = cachedQualityTitle(cached, track: track)
            }
            _ = await installResolvedAsset(
                AVURLAsset(url: cached.fileURL),
                for: track,
                generation: generation,
                durationMS: nil,
                cacheLease: lease,
                resumeAt: resumeAt
            )
            return true
        } catch {
            print("Audio cache fallback lookup failed: \(error)")
            return false
        }
    }

    /// The bitrate the source reported when the file was cached; only older
    /// entries without one fall back to measuring the file.
    private func cachedQualityTitle(_ cached: AudioCacheEntry, track: Track) -> String? {
        servedQuality.flatMap(AudioQuality.init(rawValue:)).map { quality in
            if let bitrate = cached.metadata.servedBitrate {
                return AudioQualityOption.unifiedTitle(quality: quality, bitrate: Double(bitrate))
            }
            return AudioQualityOption.unifiedLocal(url: cached.fileURL, quality: quality, duration: track.duration).title
        }
    }

    private func installResolvedAsset(
        _ asset: AVURLAsset,
        for track: Track,
        generation: Int,
        durationMS: Int?,
        remoteURL: URL? = nil,
        cacheLease: UUID? = nil,
        offlineLease: OfflinePlaybackLease? = nil,
        resumeAt: TimeInterval = 0
    ) async -> ResolvedURLLoadResult {
        guard generation == resolveGeneration else {
            if let cacheLease { releaseAudioCacheLease(cacheLease) }
            if let offlineLease { Task { try? await OfflineStore.shared.release(offlineLease) } }
            return .superseded
        }
        currentAudioURL = asset.url
        clearEngine()
        releaseCurrentPlaybackResources()
        audioCacheLease = cacheLease
        offlinePlaybackLease = offlineLease
        let installationID = engineInstallationID
        let sourceID = currentExternalSourceID
        if let remoteURL, SettingsManager.shared.enableAudioCache, !isTrial, !ContentDecryption.isEncrypted(remoteURL) {
            let writer = await StreamingAudioCacheWriter.make(
                url: remoteURL, track: track,
                requestedQuality: SettingsManager.shared.alwaysHighestAudioQuality
                    ? (servedQuality ?? SettingsManager.shared.preferredPlaybackQuality.rawValue)
                    : SettingsManager.shared.preferredPlaybackQuality.rawValue,
                servedQuality: servedQuality,
                source: externalSource.map(AudioCacheSource.external) ?? .netease,
                servedBitrate: externalSource == nil ? nil : externalBitrate,
                origin: streamOrigin)
            guard generation == resolveGeneration, installationID == engineInstallationID else {
                writer?.cancel()
                return .superseded
            }
            streamCache = writer
            engine.httpDataSink = writer.map { writer in { chunk in writer.receive(chunk) } }
        }
        engine.sampleSink = AudioSpectrum.shared.makeStreamingSink()
        bindEngineCallbacks(track: track, generation: generation, installationID: installationID,
                            sourceID: sourceID, remoteURL: remoteURL, durationMS: durationMS)
        if let durationMS, durationMS > 0 {
            duration = TimeInterval(durationMS) / 1000
            NowPlayingManager.shared.updateMetadata(for: track, duration: duration)
        }
        let length = durationMS.map { TimeInterval($0) / 1000 } ?? duration
        let initialPosition = max(0, length > 0.1 ? min(resumeAt, length - 0.1) : resumeAt)
        zzTrace("install start=\(initialPosition) resumeAt=\(resumeAt) file=\(asset.url.isFileURL) ext=\(asset.url.pathExtension)")
        let extendedBuffer = !asset.url.isFileURL
            && ["lossless", "hires", "jyeffect", "sky", "jymaster"].contains(servedQuality ?? "")
        let loadStart = Date()
        PlaybackDiagnostics.note("load \(track.id) \(asset.url.isFileURL ? "file" : (asset.url.host ?? "?")) "
            + "source=\(sourceID?.rawValue ?? "official") quality=\(servedQuality ?? "?") at=\(Int(initialPosition))")
        let loaded = await engine.load(asset.url, identifier: track.id, startAt: initialPosition,
                                       autoplay: isPlaying, bufferDuration: extendedBuffer ? 16 : 8,
                                       startTimeout: asset.url.isFileURL ? nil : StreamAttempts.noDataTimeout)
        PlaybackDiagnostics.note("load \(track.id) \(loaded ? "playing" : "failed") in \(String(format: "%.1f", Date().timeIntervalSince(loadStart)))s"
            + (engine.error.map { " error=\(PlaybackFailure.describe($0))" } ?? ""))
        guard generation == resolveGeneration, installationID == engineInstallationID else { return .superseded }
        if loaded {
            itemBecameReady(generation: generation)
            if track.platformSong?.source == .qishui, asset.url.isFileURL,
               let option = AudioQualityOption.qishuiLocal(url: asset.url, level: servedQuality, duration: duration) {
                servedQishuiQualityOption = option
            }
            progress = livePlaybackTime
            updateLyricsCursor(at: progress)
            lyricsCursor.seekRevision &+= 1
            if isPlaying { scrobbleStartIfNeeded() }
            zzTrace("install loaded t=\(String(describing: engine.currentPlaybackTime)) progress=\(progress)")
        }
        return loaded ? .loaded : .failed
    }

    /// Routes the active deck's events to the song it plays. Called for every
    /// load and again when an AutoMix hand-over gives playback to the next
    /// song, so a late event from either can only reach its own song.
    private func bindEngineCallbacks(track: Track, generation: Int, installationID: UUID,
                                     sourceID: AudioSourceID?, remoteURL: URL?, durationMS: Int?) {
        engine.onStateChanged = { [weak self] in
            guard let self, generation == self.resolveGeneration, installationID == self.engineInstallationID else { return }
            if self.isPlaying, self.engine.state != .idle {
                PlaybackDiagnostics.note("engine \(self.engine.state) at=\(Int(self.livePlaybackTime)) app=\(Self.appStateName)")
            }
            self.isBuffering = self.engine.state == .loading
            self.updateLyricsCursor(at: self.livePlaybackTime)
            NowPlayingManager.shared.updateElapsed(self.livePlaybackTime, rate: Double(self.engine.rate))
        }
        engine.onSeekCompleted = { [weak self] in
            guard let self, installationID == self.engineInstallationID else { return }
            self.finishSeek()
        }
        engine.onEnded = { [weak self] in
            guard let self, generation == self.resolveGeneration, installationID == self.engineInstallationID else { return }
            self.progress = self.engine.currentPlaybackTime ?? self.duration
            self.handleItemEnded()
        }
        engine.onFailure = { [weak self] error in
            guard let self else { return }
            // Decided now, while the load that owns this failure is still
            // waiting: by the time the task below runs, the opener has already
            // cleared its flag and is retrying, and the failure must not be
            // handled a second time.
            let ownedByLoader = self.isReplacingQualityStream || self.openingExternalGeneration == generation
            // Leave the delegate stack before replacing/discarding its player.
            Task { @MainActor in
                guard generation == self.resolveGeneration, installationID == self.engineInstallationID else { return }
                // A quality replacement owns its rollback. It must not trigger
                // the ordinary failure path that may advance to another song.
                guard !ownedByLoader else { return }
                if let sourceID {
                    self.handleExternalItemFailure(track: track, generation: generation, sourceID: sourceID, error: error)
                } else {
                    self.handleItemFailure(track: track, generation: generation, remoteURL: remoteURL,
                                           durationMS: durationMS, error: error)
                }
            }
        }
    }

    private func handleExternalItemFailure(
        track: Track,
        generation: Int,
        sourceID: AudioSourceID,
        error: Error
    ) {
        guard generation == resolveGeneration,
              currentTrack?.id == track.id,
              currentExternalSourceID == sourceID
        else { return }

        noteFailure(source: sourceID, reason: PlaybackFailure.describe(error))
        PlaybackDiagnostics.note("stream failed \(track.id) source=\(sourceID.rawValue) at=\(Int(progress)): \(PlaybackFailure.describe(error))")
        let resumeAt = progress > 1 ? progress : 0
        let pin = pinnedSource.flatMap { $0.trackID == track.id ? $0.pin : nil }
        currentExternalSourceID = nil
        externalSource = nil
        clearEngine()
        releaseCurrentPlaybackResources()
        AudioSpectrum.shared.beginPreparing()

        guard isPlaying else {
            return
        }
        Task {
            await attempts.streamFailed(sourceID, pin: pin, track: track, error: error)
            guard generation == resolveGeneration else { return }
            openAnotherSource(track, generation: generation, reason: nil, requiresActivePlayback: true, resumeAt: resumeAt)
        }
    }

    /// The stream that was playing is beyond saving: try every source not yet
    /// tried, or say why nothing plays.
    private func openAnotherSource(_ track: Track, generation: Int, reason: Error?,
                                   requiresActivePlayback: Bool, resumeAt: TimeInterval) {
        Task {
            if let reason, ConnectivityFailure.matches(reason),
               let lease = await acquireOfflineLease(for: track, generation: generation, anyQuality: true) {
                await playOfflineFile(lease, for: track, generation: generation, resumeAt: resumeAt)
                return
            }
            guard generation == resolveGeneration else { return }
            let official = PlaybackSourceResolver.Official(error: reason)
            guard let rest = await openResolvedSource(track, official: official, generation: generation,
                                                      requiresActivePlayback: requiresActivePlayback,
                                                      resumeAt: resumeAt) else { return }
            guard generation == resolveGeneration, rest.url == nil else { return }
            handleUnplayable(track)
        }
    }

    /// The song is playing for real: the failure streak is over.
    private func itemBecameReady(generation: Int) {
        guard generation == resolveGeneration else { return }
        consecutiveFailures = 0
    }

    /// A NetEase stream or a cached file failed. The song gets one reload,
    /// resuming where it stopped: on the CDN twin when the host could not be
    /// reached (the caching loader already swaps hosts itself, so this covers
    /// streams that bypass it), otherwise from a freshly resolved URL, since a
    /// signature may have expired, the network changed, or the local file
    /// was bad. With no network at all, or when the reload fails for lack of
    /// one, a downloaded copy takes over; any other second failure goes to the
    /// third-party sources, then skips.
    private func handleItemFailure(
        track: Track,
        generation: Int,
        remoteURL: URL?,
        durationMS: Int?,
        error: Error?
    ) {
        guard generation == resolveGeneration,
              currentTrack?.id == track.id,
              currentExternalSourceID == nil
        else { return }

        PlaybackDiagnostics.note("stream failed \(track.id) source=official at=\(Int(progress)): \(error.map(PlaybackFailure.describe) ?? "?")")
        clearEngine()
        releaseCurrentPlaybackResources()
        let connectivity = error.map(ConnectivityFailure.matches) ?? false

        guard itemRetryGeneration != generation else {
            if connectivity, usesOfflineQueue {
                handleConnectivityItemFailure(track: track, generation: generation)
                return
            }
            openAnotherSource(track, generation: generation, reason: error, requiresActivePlayback: false,
                              resumeAt: progress > 1 ? progress : 0)
            return
        }
        itemRetryGeneration = generation
        let twin = remoteURL.flatMap { url in
            error.flatMap { NeteaseCDNHost.failover(from: url, after: $0) }
        }
        // No network at all: the downloaded copy is the only way on.
        if twin == nil, connectivity, usesOfflineQueue {
            handleConnectivityItemFailure(track: track, generation: generation)
            return
        }
        AudioSpectrum.shared.beginPreparing()
        let resumeAt = progress > 1 ? progress : 0
        zzTrace("itemFailure resumeAt=\(resumeAt) error=\(String(describing: error))")
        Task {
            if let twin {
                _ = await loadResolvedURL(track, url: twin, durationMS: durationMS, generation: generation, resumeAt: resumeAt)
            } else {
                await resolveAndLoad(track, generation: generation, skipsLocalCopies: remoteURL == nil, resumeAt: resumeAt)
            }
        }
    }

    private func releaseAudioCacheLease(_ leaseID: UUID) {
        Task {
            do {
                try await AudioCache.shared.release(leaseID)
            } catch {
                print("Audio cache could not release its playback lease: \(error)")
            }
        }
    }

    private func releaseCurrentPlaybackResources() {
        let cacheLease = audioCacheLease
        audioCacheLease = nil
        streamCache?.cancel()
        streamCache = nil
        if let cacheLease {
            releaseAudioCacheLease(cacheLease)
        }
        releaseOfflineLease()
    }

    private func displayLyrics(_ response: LyricResponse) {
        lyrics = LyricsParser.parse(response, track: currentTrack)
    }

    func selectLyricsSource(_ source: LyricsSource) async {
        guard let track = currentTrack else { return }
        lyricsLoad?.task.cancel()
        lyricsLoad = nil
        source.save(for: track.id)
        await loadLyrics(for: track, generation: resolveGeneration, userInitiated: true)
        scheduleLyricsResync()
    }

    func loadCurrentLyricsIfNeeded() async {
        guard lyrics == nil, let track = currentTrack else { return }
        await loadLyrics(for: track, generation: resolveGeneration)
    }

    private func loadLyrics(for track: Track, generation: Int, userInitiated: Bool = false) async {
        guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
        if let pending = lyricsLoad, pending.trackID == track.id, pending.generation == generation {
            await pending.task.value
            return
        }
        lyricsLoad?.task.cancel()
        lyricsLoadFailed = false
        // Owned by the player, so closing the lyric view does not cancel a
        // useful request. Startup and presentation share this same task.
        let requestID = UUID()
        lyricsRequestID = requestID
        let source = LyricsSource.saved(for: track.id)
        if lyrics == nil { lyricsSource = source }
        lyricsSourceLoading = true
        let task = Task { await fetchLyrics(for: track, generation: generation, source: source, requestID: requestID, userInitiated: userInitiated) }
        lyricsLoad = (track.id, generation, requestID, task)
        await task.value
        if lyricsLoad?.requestID == requestID {
            lyricsLoad = nil
        }
    }

    private func fetchLyrics(for track: Track, generation: Int, source: LyricsSource, requestID: UUID, userInitiated: Bool) async {
        defer { if lyricsRequestID == requestID { lyricsSourceLoading = false } }
        func isCurrent() -> Bool {
            lyricsRequestID == requestID && generation == resolveGeneration && currentTrack?.id == track.id
        }
        // Lyrics kept with a download or a cached copy show at once; offline
        // they are all there is, whichever source they came from. A source
        // the listener just picked is asked even when a copy is kept.
        let scope = DownloadManager.scope
        let offline = usesOfflineQueue
        let activeProviders = LyricsSource.activeProviders
        var showedStored = false
        if offline || !userInitiated, let stored = await OfflineMetadataStore.shared.lyrics(trackID: track.id, scope: scope),
           offline || stored.requested == source.rawValue {
            guard !Task.isCancelled, isCurrent() else { return }
            showStoredLyrics(stored, source: source)
            showedStored = stored.response != nil
            if offline || stored.isFresh(activeProviders: activeProviders) { return }
        }
        let checks = LyricsSourceChecks()
        do {
            guard !offline else { throw URLError(.notConnectedToInternet) }
            let selection = try await AlternativeLyricsAPI.resolve(track: track, source: source, onUpdate: { [weak self] interim in
                await MainActor.run {
                    guard let self, self.lyricsRequestID == requestID,
                          self.resolveGeneration == generation, self.currentTrack?.id == track.id else { return }
                    self.displayLyrics(interim.response)
                    self.lyricsSource = source
                    self.resolvedLyricsSource = interim.source
                    self.updateLyricsCursor(at: self.livePlaybackTime)
                }
            }, onChecked: { [weak self] checked, hasLyrics in
                await checks.record(checked, hasLyrics)
                await MainActor.run {
                    guard let self, self.lyricsRequestID == requestID,
                          self.resolveGeneration == generation, self.currentTrack?.id == track.id else { return }
                    if hasLyrics {
                        self.lyricsSourcesWithoutLyrics.remove(checked)
                    } else {
                        self.lyricsSourcesWithoutLyrics.insert(checked)
                    }
                }
            })
            guard !Task.isCancelled, isCurrent() else { return }
            displayLyrics(selection.response)
            lyricsSource = source
            resolvedLyricsSource = selection.source
            updateLyricsCursor(at: livePlaybackTime)
            await keepLyrics(OfflineLyrics(requested: source, selection: selection, checks: await checks.values,
                                           activeProviders: LyricsSource.activeProviders), for: track)
        } catch {
            guard !Task.isCancelled, isCurrent() else { return }
            if (error as? AlternativeLyricsAPI.Failure) == .noMatch {
                // "None found" is worth keeping too, so the song does not search again.
                await keepLyrics(OfflineLyrics(requested: source, selection: nil, checks: await checks.values,
                                               activeProviders: LyricsSource.activeProviders), for: track)
                guard isCurrent() else { return }
            }
            lyricsLoadFailed = lyrics == nil
            // Keep the displayed lyrics and their selection if a replacement fails.
            if lyrics != nil { lyricsSource.save(for: track.id) }
            // A refresh of kept lyrics fails quietly: they are still showing.
            guard !(showedStored && !userInitiated) else { return }
            if let message = source.failureToast(for: error, userInitiated: userInitiated, keptLyrics: !(lyrics?.isEmpty ?? true)) {
                ToastCenter.shared.show(message)
            }
        }
    }

    /// Shows lyrics kept on disk, as a finished load would.
    private func showStoredLyrics(_ stored: OfflineLyrics, source: LyricsSource) {
        for (raw, hasLyrics) in stored.checks {
            guard let checked = LyricsSource(rawValue: raw) else { continue }
            if hasLyrics { lyricsSourcesWithoutLyrics.remove(checked) } else { lyricsSourcesWithoutLyrics.insert(checked) }
        }
        guard let response = stored.response else {
            lyricsLoadFailed = lyrics == nil
            return
        }
        displayLyrics(response)
        lyricsSource = LyricsSource(rawValue: stored.requested) ?? source
        resolvedLyricsSource = stored.source.flatMap(LyricsSource.init(rawValue:))
        lyricsLoadFailed = false
        updateLyricsCursor(at: livePlaybackTime)
    }

    /// Keeps a song's lyrics with its download or cached copy, and its record
    /// and artwork with them. Only for songs that can play offline.
    private func keepLyrics(_ lyrics: OfflineLyrics, for track: Track) async {
        guard SettingsManager.shared.enableAudioCache || DownloadManager.shared.isDownloaded(trackID: track.id) else { return }
        let scope = DownloadManager.scope
        try? await OfflineMetadataStore.shared.saveLyrics(lyrics, trackID: track.id, scope: scope)
        await QueuePrefetcher.keepPlaybackData(track: track)
    }

    // MARK: - AutoMix (MeloX)

    private let autoMixAnalyzer = AutoMixAudioAnalyzer()
    private var autoMix: AutoMixPlaybackCoordinator!
    /// The running hand-over, for the now-playing quality badge.
    let autoMixStatus = AutoMixTransitionStatus()
    private var lastAutoMixCheck = ContinuousClock.now
    private var autoMixSettingObservation: AnyCancellable?
    /// The outgoing song's leases and cache writer: its deck keeps reading
    /// the file (or the stream keeps arriving) until the fade has finished.
    private var outgoingResources: (cacheLease: UUID?, offlineLease: OfflinePlaybackLease?,
                                    streamCache: StreamingAudioCacheWriter?)?

    private func setUpAutoMix() {
        autoMix = AutoMixPlaybackCoordinator(
            engine: engine, analyzer: autoMixAnalyzer,
            resolve: { [weak self] track in
                guard let self else { throw CancellationError() }
                return try await self.resolveAutoMixSource(for: track)
            },
            discard: { [weak self] incoming in self?.discardAutoMixSource(incoming) })
        autoMix.onTransitionBegan = { [weak self] context, plan in
            guard let self, context.outgoingTrackID == self.currentTrack?.id else { return }
            PlaybackDiagnostics.note("automix begin \(context.outgoingTrackID)->\(context.incoming.id) "
                + "\(plan.kind.rawValue) at=\(Int(self.livePlaybackTime))")
            self.autoMixStatus.begin(incomingTitle: context.incoming.name)
        }
        autoMix.onTransitionProgress = { [weak self] progress in
            self?.autoMixStatus.update(progress: progress)
        }
        autoMix.onPlaybackHandoff = { [weak self] context in self?.adoptAutoMixTrack(context) }
        autoMix.onTransitionCompleted = { [weak self] context in
            guard let self else { return }
            PlaybackDiagnostics.note("automix done \(context.incoming.id)")
            self.autoMixStatus.end()
            self.releaseOutgoingResources()
        }
        autoMixSettingObservation = SettingsManager.shared.$automixEnabled
            .removeDuplicates().dropFirst().sink { [weak self] enabled in
                if !enabled { self?.cancelAutoMixPreparation() }
            }
    }

    /// The song the player would move to on its own, when a hand-over into it
    /// is possible: not a trial, a repeated song, the offline queue, personal
    /// FM (fetched on demand) or the end of a Qishui feed.
    private func autoMixTarget() -> Track? {
        guard !isTrial, repeatMode != .one, !isFMMode, !usesOfflineQueue, pendingQishuiScene == nil,
              sleepTimer.state != .endOfCurrentTrack else { return nil }
        if let next = playNextList.first { return next }
        guard !activeQueue.isEmpty, currentIndex >= 0 else { return nil }
        let index = currentIndex + 1
        if index < activeQueue.count { return activeQueue[index] }
        return repeatMode == .all && source.qishuiFeed == nil ? activeQueue.first : nil
    }

    private func prepareAutoMixIfNeeded() {
        guard let track = currentTrack, let url = currentAudioURL else { return }
        let enabled = SettingsManager.shared.automixEnabled && !isSwitchingAudioQuality && pendingSeek == nil
        let target = enabled ? autoMixTarget() : nil
        guard let target else {
            cancelAutoMixPreparation()
            return
        }
        autoMix.prepareIfNeeded(
            isEnabled: true,
            isPlaying: isPlaying && engine.state == .playing,
            repeatsCurrentSong: repeatMode == .one,
            outgoing: track,
            outgoingSource: PlaybackSource(url: url, format: url.pathExtension.isEmpty ? nil : url.pathExtension),
            outgoingSourceIsLocal: url.isFileURL,
            outgoingDuration: duration,
            outgoingProgress: livePlaybackTime,
            incoming: target,
            configuration: AutoMixPreferences.shared.configuration)
    }

    /// Drops a preparation that has not started; a running hand-over goes on.
    private func cancelAutoMixPreparation() {
        guard !autoMixStatus.isActive else { return }
        autoMix?.cancelPreparation()
    }

    /// Stops AutoMix outright: a hard track change, a seek or a new load.
    private func cancelAutoMix() {
        autoMix?.cancel()
        autoMixStatus.end()
        releaseOutgoingResources()
    }

    private func releaseOutgoingResources() {
        guard let resources = outgoingResources else { return }
        outgoingResources = nil
        resources.streamCache?.cancel()
        if let lease = resources.cacheLease { releaseAudioCacheLease(lease) }
        if let lease = resources.offlineLease { Task { try? await OfflineStore.shared.release(lease) } }
    }

    /// The next song through the same chain as playback: a download, a
    /// cached copy good enough for the wanted tier, then the sources. A
    /// stream is mirrored into the song cache as an ordinary load is.
    private func resolveAutoMixSource(for track: Track) async throws -> AutoMixIncomingSource {
        let incoming = try await resolveAutoMixIncomingSource(for: track)
        incoming.spectrumChannel = AudioSpectrum.shared.makeDetachedChannel()
        return incoming
    }

    private func resolveAutoMixIncomingSource(for track: Track) async throws -> AutoMixIncomingSource {
        let settings = SettingsManager.shared
        let wanted = settings.preferredPlaybackQuality.rawValue
        let goal = QualityRace.Goal.current
        if let lease = try? await OfflineStore.shared.acquire(
            accountScope: DownloadManager.scope, trackID: track.id, preferredQuality: wanted,
            accepts: await downloadFilter(for: track, goal: goal)) {
            return AutoMixIncomingSource(
                source: PlaybackSource(url: lease.url, format: lease.url.pathExtension),
                isLocal: true,
                servedQuality: AudioQualityCheck.localLevel(url: lease.url, reported: lease.descriptor.identity.quality),
                durationMS: Int(lease.descriptor.duration * 1000),
                offlineLease: lease)
        }
        try Task.checkCancellation()
        if settings.enableAudioCache, let cached = await goodCachedCopy(of: track, goal: goal) {
            let lease = await AudioCache.shared.retain(cached)
            var name: String?
            if case .external(let source) = cached.metadata.source { name = source }
            return AutoMixIncomingSource(
                source: PlaybackSource(url: cached.fileURL, format: cached.fileURL.pathExtension),
                isLocal: true,
                servedQuality: AudioQualityCheck.localLevel(url: cached.fileURL, reported: cached.metadata.servedQuality),
                durationMS: nil,
                externalSourceName: name,
                externalQualityTitle: name == nil ? nil : cachedQualityTitle(cached, track: track),
                cacheLease: lease)
        }
        try Task.checkCancellation()
        let resolution = await PlaybackSourceResolver.resolve(track, purpose: .prefetch)
        try Task.checkCancellation()
        guard let url = resolution.url, !resolution.isTrial else { throw AutoMixPreparationError.itemFailed(nil) }
        let external = resolution.external
        let data = resolution.data
        let served = external?.quality?.rawValue ?? data?.resolvedAudioQuality?.rawValue ?? data?.level
        let remote = url.isFileURL ? url : NeteaseCDNHost.preferred(for: url)
        let quality = served.flatMap(AudioQuality.init(rawValue:))
        let incoming = AutoMixIncomingSource(
            source: PlaybackSource(
                url: remote, format: remote.pathExtension.isEmpty ? nil : remote.pathExtension,
                bufferDuration: !remote.isFileURL && [.lossless, .hires, .jyeffect, .sky, .jymaster].contains(quality)
                    ? 16 : 8),
            isLocal: remote.isFileURL,
            servedQuality: served,
            durationMS: external == nil ? data?.time : nil,
            externalSourceID: external?.id,
            externalSourceName: external?.displayName,
            externalQualityTitle: external?.title,
            externalBitrate: external?.bitrate)
        if !remote.isFileURL, settings.enableAudioCache, !ContentDecryption.isEncrypted(remote) {
            incoming.streamCache = await StreamingAudioCacheWriter.make(
                url: remote, track: track,
                requestedQuality: settings.alwaysHighestAudioQuality ? (served ?? wanted) : wanted,
                servedQuality: served,
                source: external.map { AudioCacheSource.external($0.displayName) } ?? .netease,
                servedBitrate: external?.bitrate,
                origin: AudioCacheOrigin(sourceID: external?.id, pin: external?.pin, bestFor: .current))
        }
        return incoming
    }

    /// Releases what an unused preparation held. Safe to call twice.
    private func discardAutoMixSource(_ incoming: AutoMixIncomingSource) {
        incoming.streamCache?.cancel()
        incoming.streamCache = nil
        incoming.spectrumChannel = nil
        if let lease = incoming.cacheLease { releaseAudioCacheLease(lease) }
        incoming.cacheLease = nil
        if let lease = incoming.offlineLease { Task { try? await OfflineStore.shared.release(lease) } }
        incoming.offlineLease = nil
    }

    /// Moves the queue onto `track` the way an automatic advance would,
    /// without loading anything. False when `track` is no longer next.
    private func advanceQueueForAutoMix(to track: Track) -> Bool {
        if let next = playNextList.first {
            guard next.id == track.id else { return false }
            playNextList.removeFirst()
            return true
        }
        guard !activeQueue.isEmpty, currentIndex >= 0 else { return false }
        let index = currentIndex + 1 < activeQueue.count ? currentIndex + 1 : (repeatMode == .all ? 0 : -1)
        guard index >= 0, activeQueue[index].id == track.id else { return false }
        currentIndex = index
        return true
    }

    /// The transition midpoint: the incoming deck now carries playback, and
    /// the player takes its song over — the same state `startPlaying` sets,
    /// without touching the engine.
    private func adoptAutoMixTrack(_ context: PreparedAutoMixContext) {
        let track = context.incoming
        let incoming = context.source
        guard context.outgoingTrackID == currentTrack?.id else { return }
        if !advanceQueueForAutoMix(to: track) {
            PlaybackDiagnostics.note("automix handoff \(track.id) is no longer next; adopting it anyway")
        }
        PlaybackDiagnostics.note("automix handoff \(context.outgoingTrackID)->\(track.id) "
            + "source=\(incoming.externalSourceID?.rawValue ?? "official") local=\(incoming.isLocal)")
        scrobbleIfNeeded(completed: true)

        releaseOutgoingResources()
        outgoingResources = (audioCacheLease, offlinePlaybackLease, streamCache)
        audioCacheLease = incoming.cacheLease
        offlinePlaybackLease = incoming.offlineLease
        streamCache = incoming.streamCache
        if let spectrumChannel = incoming.spectrumChannel {
            AudioSpectrum.shared.activate(spectrumChannel)
        }
        incoming.cacheLease = nil
        incoming.offlineLease = nil
        incoming.streamCache = nil
        incoming.spectrumChannel = nil

        trackResolution?.task.cancel()
        trackResolution = nil
        fmLoadID = nil
        qishuiFeedDrained = false
        PlatformCatalogStore.shared.restore(track)
        offlineScan?.cancel()
        offlineScan = nil
        offlineScanID = UUID()
        offlineIssue = nil
        currentWasAdvanced = true
        pendingAutoAdvance = false
        currentTrack = track
        playbackAccountID = AccountStore.shared.profile?.userId
        resolveGeneration += 1
        let generation = resolveGeneration
        engineInstallationID = UUID()
        pendingSeek = nil
        progress = engine.currentPlaybackTime ?? 0
        duration = incoming.durationMS.map { TimeInterval($0) / 1000 } ?? track.duration
        servedQishuiQualityOption = nil
        servedQuality = nil
        externalSource = incoming.externalSourceName
        externalQualityTitle = incoming.externalQualityTitle
        externalBitrate = incoming.externalBitrate
        servedQuality = incoming.servedQuality
        reportingBitrate = incoming.externalBitrate.map { $0 / 1000 }
        currentExternalSourceID = incoming.externalSourceID
        pinnedSource = nil
        attempts.reset()
        playbackFailure = nil
        itemRetryGeneration = nil
        isTrial = false
        lyrics = nil
        resolvedLyricsSource = nil
        lyricsSourcesWithoutLyrics = []
        lyricsLoadFailed = false
        for reporter in platformReporters { reporter.restart() }
        lyricsCursor.activeIndex = nil
        consecutiveFailures = 0
        currentAudioURL = incoming.source.url
        bindEngineCallbacks(track: track, generation: generation, installationID: engineInstallationID,
                            sourceID: incoming.externalSourceID,
                            remoteURL: incoming.source.url.isFileURL ? nil : incoming.source.url,
                            durationMS: incoming.durationMS)
        isBuffering = engine.state == .loading
        NowPlayingManager.shared.updateMetadata(for: track, duration: duration)
        NowPlayingManager.shared.updateElapsed(progress, rate: Double(engine.rate))
        updateLyricsCursor(at: progress)
        lyricsCursor.seekRevision &+= 1
        if isPlaying { scrobbleStartIfNeeded() }
        persistState()
        Task { await loadLyrics(for: track, generation: generation) }
        scheduleUpdatePrefetch()
    }

    // MARK: - Offline playback

    /// The signed-in account a quality switch started under.
    private var offlineAccountScope: String? { AccountStore.shared.offlineScope }
    private var usesOfflineQueue: Bool { networkState.isKnown && !networkState.connected }

    private func nextCandidates() -> [PlaybackQueueCandidate] {
        PlaybackQueuePlan.next(queue: activeQueue, currentIndex: currentIndex, inserted: playNextList,
                               fm: fmUpcoming, isFM: isFMMode, repeatAll: repeatMode == .all && source.qishuiFeed == nil)
    }

    /// Everything the prefetch window depends on. `@Published` fires before
    /// the value lands, so the update itself waits for the next turn.
    private func observePrefetchInputs() {
        let player: [AnyPublisher<Void, Never>] = [
            $queue.map { _ in }.eraseToAnyPublisher(), $shuffledQueue.map { _ in }.eraseToAnyPublisher(),
            $shuffleEnabled.map { _ in }.eraseToAnyPublisher(), $playNextList.map { _ in }.eraseToAnyPublisher(),
            $currentIndex.map { _ in }.eraseToAnyPublisher(), $currentTrack.map { _ in }.eraseToAnyPublisher(),
            $fmUpcoming.map { _ in }.eraseToAnyPublisher(), $isFMMode.map { _ in }.eraseToAnyPublisher(),
            $repeatMode.map { _ in }.eraseToAnyPublisher(), $isPlaying.map { _ in }.eraseToAnyPublisher(),
            $isBuffering.map { _ in }.eraseToAnyPublisher(),
        ]
        let environment: [AnyPublisher<Void, Never>] = [
            DownloadManager.shared.$network.map { _ in }.eraseToAnyPublisher(),
            DownloadManager.shared.$jobs.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$enableAudioCache.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$audioQuality.map { _ in }.eraseToAnyPublisher(),
            SettingsManager.shared.$alwaysHighestAudioQuality.map { _ in }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).map { _ in }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(player + environment)
            .sink { [weak self] _ in self?.scheduleUpdatePrefetch() }
            .store(in: &prefetchObservations)
    }

    private func scheduleUpdatePrefetch() {
        guard !prefetchUpdateScheduled else { return }
        prefetchUpdateScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.prefetchUpdateScheduled = false
            self.updatePrefetch()
        }
    }

    /// Buffering holds the window rather than ending it: a seek or a song
    /// change buffers briefly, and ending the window there threw away the
    /// sources' answers (several scripts and platforms each) only to ask
    /// for the same songs again a moment later.
    private func updatePrefetch() {
        guard isPlaying, SettingsManager.shared.enableAudioCache,
              let current = currentTrack,
              QueuePrefetcher.permits(network: networkState, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        else { cancelQishuiPrefetch(); queuePrefetcher.update(nil); return }
        if current.platformSong?.source == .qishui {
            queuePrefetcher.update(nil)
            cancelQishuiPrefetch()
            return
        }
        cancelQishuiPrefetch()
        guard !SettingsManager.shared.alwaysHighestAudioQuality else { queuePrefetcher.update(nil); return }
        let upcoming = PrefetchLimits().window(nextCandidates().map(\.track))
        guard !upcoming.isEmpty else { queuePrefetcher.update(nil); return }
        let pending = Set(DownloadManager.shared.pendingJobs.map(\.track.id))
        queuePrefetcher.update(.init(currentTrackID: current.id, tracks: upcoming,
                                     quality: SettingsManager.shared.preferredPlaybackQuality.rawValue,
                                     pendingDownloadTrackIDs: pending),
                              held: isBuffering)
    }

    private func cancelQishuiPrefetch() {
        qishuiPrefetch?.task.cancel()
        qishuiPrefetch = nil
    }

    /// A downloaded copy of the track. Online it must match the chosen quality
    /// or better; offline, any quality will do.
    /// Which downloaded tiers are good enough for `goal`: one serving its
    /// tier, or one at least as good as the best the sources lately had
    /// (`BestOfferMemory`). Without a network every tier is.
    private func downloadFilter(for track: Track, goal: QualityRace.Goal) async -> (@Sendable (String) -> Bool)? {
        guard networkState.connected else { return nil }
        let floor = await BestOfferMemory.shared.floor(trackID: track.id, goal: goal)
        return { quality in
            goal.meetsTier(AudioQuality(rawValue: quality)) || floor.map { AudioCache.rank(quality) >= $0 } == true
        }
    }

    /// A downloaded copy of the song to play. With a `goal` and a network,
    /// only one good enough for it: one serving the goal's tier, or one at
    /// least as good as the best the sources lately had (`BestOfferMemory`).
    /// Otherwise any tier, the best first.
    private func acquireOfflineLease(for track: Track, generation: Int, reusing lease: OfflinePlaybackLease? = nil,
                                     goal: QualityRace.Goal? = nil,
                                     anyQuality: Bool = false) async -> OfflinePlaybackLease? {
        var lease = lease
        if lease == nil {
            var accepts: (@Sendable (String) -> Bool)?
            if !anyQuality, let goal { accepts = await downloadFilter(for: track, goal: goal) }
            lease = try? await OfflineStore.shared.acquire(accountScope: DownloadManager.scope, trackID: track.id,
                preferredQuality: (goal?.wanted ?? SettingsManager.shared.preferredPlaybackQuality).rawValue,
                accepts: accepts)
        }
        guard let lease else { return nil }
        guard generation == resolveGeneration else {
            try? await OfflineStore.shared.release(lease)
            return nil
        }
        return lease
    }

    private func playOfflineFile(_ lease: OfflinePlaybackLease, for track: Track, generation: Int,
                                 resumeAt: TimeInterval = 0) async {
        servedQishuiQualityOption = nil
        servedQuality = AudioQualityCheck.localLevel(url: lease.url, reported: lease.descriptor.identity.quality)
        _ = await installResolvedAsset(AVURLAsset(url: lease.url), for: track, generation: generation,
                                       durationMS: Int(lease.descriptor.duration * 1000),
                                       offlineLease: lease, resumeAt: resumeAt)
    }

    /// The stream died for lack of network. A download of the same song picks
    /// up where it stopped; otherwise the song is reported or skipped.
    private func handleConnectivityItemFailure(track: Track, generation: Int) {
        guard generation == resolveGeneration, currentTrack?.id == track.id else { return }
        let position = max(progress, livePlaybackTime)
        resolveGeneration += 1
        let recovery = resolveGeneration
        clearEngine()
        releaseCurrentPlaybackResources()
        Task {
            if let lease = await acquireOfflineLease(for: track, generation: recovery, anyQuality: true) {
                await playOfflineFile(lease, for: track, generation: recovery, resumeAt: position)
                return
            }
            guard recovery == resolveGeneration else { return }
            unavailableOffline(track, generation: recovery, autoAdvance: currentWasAdvanced && position < 0.5)
        }
    }

    private func releaseOfflineLease() {
        guard let lease = offlinePlaybackLease else { return }
        offlinePlaybackLease = nil
        Task { try? await OfflineStore.shared.release(lease) }
    }

    private func unavailableOffline(_ track: Track, generation: Int, autoAdvance: Bool? = nil) {
        guard generation == resolveGeneration else { return }
        if autoAdvance ?? currentWasAdvanced {
            advanceOffline(initialSkipped: 1, excludingFailedCurrent: true)
            return
        }
        clearEngine()
        releaseCurrentPlaybackResources()
        isPlaying = false
        isBuffering = false
        offlineIssue = .init(kind: .missingTrack, trackName: track.name)
        NowPlayingManager.shared.updateElapsed(progress, rate: 0)
    }

    func playNextAvailableOffline() {
        offlineIssue = nil
        advanceOffline()
    }

    /// Walks the upcoming list for the first song that is on this device.
    private func advanceOffline(initialSkipped: Int = 0, excludingFailedCurrent: Bool = false) {
        offlineScan?.cancel()
        let requestID = UUID()
        offlineScanID = requestID
        resolveGeneration += 1
        let generation = resolveGeneration
        var candidates = nextCandidates()
        if excludingFailedCurrent { candidates.removeAll { $0.origin == .queue(currentIndex) } }
        clearEngine()
        releaseCurrentPlaybackResources()
        isPlaying = false
        offlineScan = Task { [weak self] in
            guard let self, !Task.isCancelled, self.offlineScanID == requestID else { return }
            let selected = try? await OfflineQueueSelector.firstAvailable(candidates,
                quality: SettingsManager.shared.preferredPlaybackQuality.rawValue, store: .shared,
                isCached: { await self.isCachedForOffline($0) })
            guard !Task.isCancelled, self.offlineScanID == requestID, self.resolveGeneration == generation else {
                if let lease = selected?.lease { try? await OfflineStore.shared.release(lease) }
                return
            }
            self.offlineScan = nil
            guard let selected else {
                self.pendingAutoAdvance = false
                self.offlineIssue = .init(kind: .emptyQueue, trackName: nil)
                self.isBuffering = false
                NowPlayingManager.shared.updateElapsed(self.progress, rate: 0)
                return
            }
            // The queue may have been edited while the scan ran.
            guard self.stillHolds(selected.candidate) else {
                if let lease = selected.lease { try? await OfflineStore.shared.release(lease) }
                self.advanceOffline(initialSkipped: initialSkipped, excludingFailedCurrent: excludingFailedCurrent)
                return
            }
            switch selected.candidate.origin {
            case .inserted(let index): self.playNextList.removeSubrange(0...index)
            case .queue(let index):
                if !self.playNextList.isEmpty { self.playNextList.removeAll() }
                self.currentIndex = index
            case .fm(let index): self.fmUpcoming.removeSubrange(0...index)
            }
            let skipped = initialSkipped + selected.skipped
            self.pendingAutoAdvance = true
            self.startPlaying(selected.candidate.track, localLease: selected.lease)
            if skipped > 0 { ToastCenter.shared.show(String(localized: "已跳过 \(skipped) 首未下载歌曲")) }
        }
    }

    /// Whether the song cache can play the track without the network.
    private func isCachedForOffline(_ trackID: Int) async -> Bool {
        guard SettingsManager.shared.enableAudioCache else { return false }
        return (try? await AudioCache.shared.fallbackEntry(for: trackID)) != nil
    }

    private func stillHolds(_ candidate: PlaybackQueueCandidate) -> Bool {
        switch candidate.origin {
        case .inserted(let index): return playNextList.indices.contains(index) && playNextList[index].id == candidate.track.id
        case .queue(let index): return activeQueue.indices.contains(index) && activeQueue[index].id == candidate.track.id
        case .fm(let index): return fmUpcoming.indices.contains(index) && fmUpcoming[index].id == candidate.track.id
        }
    }

    // MARK: - Scrobble

    private func samplePlaybackReporting() {
        guard !isScrubbing, pendingSeek == nil else { return }
        samplePlaybackReporting(position: engine.currentPlaybackTime ?? progress,
            advancing: isPlaying && !isBuffering && engine.state == .playing)
    }


    private func samplePlaybackReporting(position: TimeInterval, advancing: Bool) {
        for reporter in platformReporters { reporter.sample(position: position, advancing: advancing) }
        cloudHistoryReporter.sample(position: position, advancing: advancing)
        localHistory.sample(position: position, advancing: advancing)
    }

    private func scrobbleStartIfNeeded() {
        guard let track = currentTrack else { return }
        localHistory.begin(track)
        if !isTrial { cloudHistoryReporter.begin(track) }
        let report = PlaybackReport(track: track, position: engine.currentPlaybackTime ?? progress,
                                    sourceID: source.sourceID > 0 ? source.sourceID : track.album.id,
                                    quality: servedQuality, bitrate: reportingBitrate)
        for reporter in platformReporters { reporter.begin(report) }
    }

    private func scrobbleIfNeeded(completed: Bool) {
        cloudHistoryReporter.finish()
        localHistory.finish()
        if source.qishuiFeed != nil { qishuiContinuation.record(currentTrack, position: progress) }
        let end = PlaybackEnd(position: engine.currentPlaybackTime ?? progress, progress: progress,
                              duration: duration, completed: completed)
        for reporter in platformReporters { reporter.finish(end) }
    }

    // MARK: - Shuffle helpers

    private func reshuffle(keeping first: Track) {
        var rest = queue
        if let index = rest.firstIndex(where: { $0.id == first.id }) { rest.remove(at: index) }
        rest.shuffle()
        shuffledQueue = [first] + rest
    }

    // MARK: - Persistence

    private static let recentContextsLimit = 6

    private func recordRecent(_ context: PlayContext) {
        recentContexts.removeAll { $0 == context }
        recentContexts.insert(context, at: 0)
        if recentContexts.count > Self.recentContextsLimit {
            recentContexts.removeLast(recentContexts.count - Self.recentContextsLimit)
        }
    }

    /// Reloads a place from the recents list and starts playing it again.
    func play(context: PlayContext) {
        // Personal FM is a stream, not a fixed list — restart it in place.
        guard context.kind != .fm else { return startFM() }
        Task {
            do {
                guard let resolved = try await resolve(context) else { return }
                play(tracks: resolved.tracks, source: resolved.source, context: context)
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    func resolve(_ context: PlayContext) async throws -> (tracks: [Track], source: PlaySource)? {
        try await OfflineContextResolver.resolve(context, offline: usesOfflineQueue) { try await resolveOnline(context) }
    }

    private func resolveOnline(_ context: PlayContext) async throws -> (tracks: [Track], source: PlaySource)? {
        switch context.kind {
        case .fm:
            return nil
        case .album:
            return (try await MusicLibrary.album(id: context.id).songs, .album(context.id))
        case .artist:
            return (try await MusicLibrary.artist(id: context.id).hotSongs, .artist(context.id))
        case .daily:
            return (try await MusicLibrary.dailyRecommendSongs(), .daily)
        case .cloud:
            let songs = try await MusicLibrary.cloudSongs().data?.compactMap(\.simpleSong) ?? []
            return (songs, .cloud)
        case .recents:
            await LocalPlaybackHistory.shared.load()
            let local = LocalPlaybackHistory.shared.tracks
            if !local.isEmpty { return (local, .none) }
            if MusicProviderContext.shared.current == .qishui {
                return (try await MusicLibrary.recentSongs().map(\.song), .none)
            }
            guard let uid = AccountStore.shared.profile?.userId else { return nil }
            return (try await MusicLibrary.playRecords(uid: uid, week: false).map(\.song), .none)
        case .heartbeat:
            // Regenerated from a fresh seed, the same way the Home card does it.
            guard let liked = AccountStore.shared.likedSongsPlaylist,
                  let seed = AccountStore.shared.likedTrackIDs.randomElement() else { return nil }
            let tracks = try await MusicLibrary.intelligenceList(songID: seed, playlistID: liked.id)
            return (tracks, .playlist(liked.id))
        case .playlist:
            let response = try await MusicLibrary.playlistDetail(id: context.id)
            if response.playlist.qishuiFeed != nil {
                return (response.playlist.tracks, response.playlist.playSource)
            }
            var tracks = response.playlist.tracks
            // /v6/playlist/detail only carries the first page of tracks.
            let remaining = response.playlist.trackIds.map(\.id).dropFirst(tracks.count)
            for chunk in stride(from: 0, to: remaining.count, by: 500)
                .map({ Array(remaining.dropFirst($0).prefix(500)) }) {
                guard let more = try? await MusicLibrary.songDetails(ids: chunk) else { break }
                tracks += more.songs
            }
            return (tracks, .playlist(context.id))
        }
    }

    var playbackSession: PlaybackSession? {
        guard let currentTrack else { return nil }
        return PlaybackSession(accountID: playbackAccountID, queue: queue, orderedQueue: activeQueue,
                               currentIndex: currentIndex, currentTrack: currentTrack, playNext: playNextList,
                               source: source, repeatMode: repeatMode.rawValue, shuffled: shuffleEnabled,
                               automaticOrder: false, isFM: isFMMode, progress: progress)
    }

    func resume(_ session: PlaybackSession) throws {
        let accountID = AccountStore.shared.authenticatedAccountID
        try session.validateAccess(accountID: accountID)
        scrobbleIfNeeded(completed: false)
        pause()
        applyPlaybackSession(session)
        startPlaying(session.currentTrack, resumeAt: session.progress)
    }

    private func applyPlaybackSession(_ session: PlaybackSession) {
        // Older Mac builds could reorder the queue for AutoMix; keep that order as listed.
        queue = session.automaticOrder ? session.orderedQueue : session.queue
        shuffledQueue = session.shuffled ? session.orderedQueue : []
        shuffleEnabled = session.shuffled
        currentIndex = session.currentIndex
        currentTrack = session.currentTrack
        playbackAccountID = session.accountID
        playNextList = session.playNext
        qishuiContinuation.reset()
        qishuiFeedDrained = false
        source = PlatformCatalogStore.shared.restoredPlaySource(session.source)
        if let mode = RepeatMode(rawValue: session.repeatMode) { repeatMode = mode }
        isFMMode = session.isFM
        fmUpcoming = []
        progress = session.progress
        duration = session.currentTrack.duration
        for reporter in platformReporters { reporter.skipCurrent() }
    }

    func checkpointPlayback() { samplePlaybackReporting(); localHistory.checkpoint(); persistState() }

    func finishPlaybackReporting() async {
        pause()
        for reporter in platformReporters { reporter.flush(position: engine.currentPlaybackTime ?? progress) }
        for reporter in platformReporters { await reporter.waitForPendingSubmissions(timeout: 3) }
    }

    func suspendForAccountChange() {
        cloudHistoryReporter.finish()
        localHistory.finish()
        resolveGeneration += 1
        trackResolution?.task.cancel()
        trackResolution = nil
        cancelQishuiPrefetch()
        for reporter in platformReporters { reporter.skipCurrent() }
        pause()
        clearEngine()
        releaseCurrentPlaybackResources()
    }

    func resetForMusicAccountChange() {
        suspendForAccountChange()
        qishuiContinuation.reset()
        qishuiFeedDrained = false
        queue = []; shuffledQueue = []; playNextList = []
        currentTrack = nil; currentIndex = -1
        recentContexts = []; source = .none; fmUpcoming = []
        progress = 0; duration = 0
        isPlaying = false; isBuffering = false; isFMMode = false
        showNowPlaying = false
        audioQualityBadgeState = nil
        lyricsLoad?.task.cancel(); lyricsLoad = nil
        lyricsRequestID = UUID(); lyrics = nil
        lyricsSourcesWithoutLyrics = []
        lyricsSourceLoading = false
        persistState()
        NowPlayingManager.shared.clear()
    }

    private func persistState() {
        lastPlaybackCheckpoint = .now
        let state = PlaybackState(session: playbackSession, recentContexts: recentContexts, audioQualityBadge: audioQualityBadgeState)
        PlaybackStateStorage.save(state, to: Self.stateFileURL)
    }

    private func restoreState() {
        guard let data = try? Data(contentsOf: Self.stateFileURL),
              let state = try? JSONDecoder().decode(PlaybackState.self, from: data)
        else { return }
        // Recents outlive the queue: restore them before bailing out on an
        // empty queue, or the next played track persists an empty list over
        // them and the Dock menu loses its history for good.
        recentContexts = Array((state.recentContexts ?? []).prefix(Self.recentContextsLimit))
        if let session = state.session {
            do {
                try session.validate()
                applyPlaybackSession(session)
                audioQualityBadgeState = state.audioQualityBadge
                NowPlayingManager.shared.updateMetadata(for: session.currentTrack, duration: duration)
                let savedQueue = session.queue
                Task { @MainActor in
                    await PlatformCatalogStore.shared.prepareCatalog()
                    savedQueue.forEach { PlatformCatalogStore.shared.restore($0) }
                }
            } catch { ToastCenter.shared.show(error.localizedDescription) }
            return
        }
        guard MusicProviderContext.shared.current == .netease, let legacy = state.legacy, !legacy.queue.isEmpty else { return }
        queue = legacy.queue
        shuffleEnabled = legacy.shuffle
        if shuffleEnabled {
            shuffledQueue = queue.shuffled()
        }
        if let id = legacy.currentID,
           let idx = activeQueue.firstIndex(where: { $0.id == id }) {
            currentIndex = idx
            currentTrack = activeQueue[idx]
            duration = activeQueue[idx].duration
            NowPlayingManager.shared.updateMetadata(for: activeQueue[idx], duration: duration)
        }
    }

    private static var stateFileURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Coda", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return support.appendingPathComponent("player-state.json")
    }
}

import os
private let zzLog = Logger(subsystem: "wow.caicai.coda.zz", category: "seek")
func zzTrace(_ m: String) { zzLog.notice("ZZ \(m, privacy: .public)") }

#if os(iOS)
/// Holds the app awake in the background while playback is wanted but no
/// song is producing sound: between songs the engine is torn down while the
/// next source resolves and opens, and iOS suspends an app whose audio has
/// stopped for a few seconds — freezing the very requests that would bring
/// the sound back. A looping, muted, silent clip keeps the session playing
/// until real audio starts. It must start before the app is suspended, so the
/// player starts it the moment the gap opens.
@MainActor
final class BackgroundPlaybackKeepAlive {
    /// Long enough for every source to time out more than once; past this the
    /// stall watchdog has already recovered or stopped playback.
    private static let limit: Duration = .seconds(240)
    private var player: AVAudioPlayer?
    private var startedAt: ContinuousClock.Instant?

    var isActive: Bool { player?.isPlaying == true }

    func update(needed: Bool) {
        guard needed else { stop(); return }
        if let startedAt {
            if startedAt.duration(to: .now) > Self.limit { stop(keepsExpiry: true) }
            return
        }
        start()
    }

    private func start() {
        if player == nil {
            player = try? AVAudioPlayer(data: Self.silence)
            player?.numberOfLoops = -1
            player?.volume = 0
        }
        startedAt = .now
        if player?.play() == true {
            PlaybackDiagnostics.note("keep-alive on")
        } else {
            PlaybackDiagnostics.note("keep-alive failed to start")
        }
    }

    /// - Parameter keepsExpiry: an expired keep-alive stays off until the gap
    ///   closes, so it is not restarted on the next tick.
    private func stop(keepsExpiry: Bool = false) {
        if player?.isPlaying == true {
            player?.stop()
            PlaybackDiagnostics.note(keepsExpiry ? "keep-alive expired" : "keep-alive off")
        }
        if !keepsExpiry { startedAt = nil }
    }

    /// Half a second of 8 kHz, 16-bit mono silence as a WAV file.
    private static let silence: Data = {
        let sampleRate: UInt32 = 8000
        let samples = Data(count: Int(sampleRate / 2) * 2)
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + samples.count))
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(sampleRate); append(sampleRate * 2); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(samples.count))
        data.append(samples)
        return data
    }()
}
#endif

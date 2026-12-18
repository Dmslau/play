import Combine
import Foundation
import MediaPlayer

/// System Now Playing integration: media keys, Control Center, lock-screen metadata.
@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    private weak var player: PlayerService?
    private var artworkTask: Task<Void, Never>?
    #if os(iOS)
    /// 已加载的当前歌曲静态封面（方形），用来在开关切换时立刻重建锁屏全屏封面。
    private var loadedCover: PlatformImage?
    #endif
    private var playbackStateCancellables: Set<AnyCancellable> = []
    private var info: [String: Any] = [:]

    private init() {}

    func attach(to player: PlayerService) {
        self.player = player
        playbackStateCancellables.removeAll()
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote play playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if !player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.pauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote pause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote togglePlayPause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            player.togglePlayPause()
            return .success
        }
        center.nextTrackCommand.addTarget { [weak player] _ in
            player?.next()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak player] _ in
            player?.previous()
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak player] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            player?.seek(to: event.positionTime)
            return .success
        }

        // Like feedback (Control Center long-press / CarPlay; isActive = hearted)
        center.likeCommand.isEnabled = true
        center.likeCommand.localizedTitle = String(localized: "喜欢")
        center.likeCommand.localizedShortTitle = String(localized: "喜欢")
        center.likeCommand.addTarget { [weak player] _ in
            guard let track = player?.currentTrack else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                await AccountStore.shared.toggleLike(trackID: track.id)
                NowPlayingManager.shared.refreshLikeState()
            }
            return .success
        }

        // NB: we deliberately do NOT register skipForward/skipBackward (±15s).
        // Enabling those commands makes iOS show "back 15s / forward 15s" on the
        // lock screen and Dynamic Island *instead of* previous/next track — a
        // podcast-style layout that's wrong for a music player and hid the
        // skip-track buttons (#83, #87). Previous/next above stay the system
        // media buttons everywhere, including CarPlay.

        // Shuffle / Repeat — backs the shuffle and repeat buttons on the CarPlay Now Playing screen.
        center.changeShuffleModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            let wantOn = event.shuffleType != .off
            if player.shuffleEnabled != wantOn { player.toggleShuffle() }
            return .success
        }
        center.changeRepeatModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            // MPRepeatType: .off / .one / .all → RepeatMode: .off / .one / .all
            let target: RepeatMode? = switch event.repeatType {
                case .off:  .off
                case .one:  .one
                case .all:  .all
                default:    nil
            }
            if let target, player.repeatMode != target { player.repeatMode = target }
            return .success
        }

        #if os(macOS)
        // Shuffle is one of the queue orders on macOS (`shuffleEnabled` is
        // derived), so observe the order and map it back to on/off.
        player.$queueOrder
            .map { $0 == .shuffled }
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #else
        player.$shuffleEnabled
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #endif

        player.$repeatMode
            .removeDuplicates()
            .sink { mode in
                center.changeRepeatModeCommand.currentRepeatType = switch mode {
                case .off: .off
                case .one: .one
                case .all: .all
                }
            }
            .store(in: &playbackStateCancellables)

        #if os(iOS)
        // 切换「强制锁屏全屏封面」开关后立刻生效，不用等换歌。
        SettingsManager.shared.$forceFullScreenLockArtworkEnabled
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                Task { @MainActor in self?.refreshLockScreenArtwork() }
            }
            .store(in: &playbackStateCancellables)
        #endif
    }

    /// Reflects the current track's hearted state on the like command.
    func refreshLikeState() {
        guard let track = player?.currentTrack else {
            MPRemoteCommandCenter.shared().likeCommand.isActive = false
            return
        }
        MPRemoteCommandCenter.shared().likeCommand.isActive =
            AccountStore.shared.isLiked(track.id)
    }

    func updateMetadata(for track: Track, duration: TimeInterval) {
        info = [
            MPMediaItemPropertyTitle: track.name,
            MPMediaItemPropertyArtist: track.artistNames,
            MPMediaItemPropertyAlbumTitle: track.album.name,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0.0,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
            // Declare the session as audio so system surfaces treat it as a
            // complete now-playing app (best-effort hardening for #36/#40).
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = .playing
        refreshLikeState()

        artworkTask?.cancel()
        #if os(iOS)
        loadedCover = nil
        #endif
        // 1024px: the lock screen's tap-to-fullscreen artwork presentation
        // needs high-resolution art to engage.
        guard let url = track.album.picUrl?.resizedImageURL(1024) else { return }
        artworkTask = Task { [weak self] in
            let apply: ImageCache.CachedImageHandler = { [weak self] image in
                guard let self, !Task.isCancelled else { return }
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                self.info[MPMediaItemPropertyArtwork] = artwork
                #if os(iOS)
                self.loadedCover = image
                self.applyLockScreenArtwork(for: track, cover: image)
                #endif
                MPNowPlayingInfoCenter.default().nowPlayingInfo = self.info
            }
            if let image = await ImageCache.shared.image(for: url, onCachedImage: apply) {
                apply(image)
            }
        }
    }

    #if os(iOS)
    /// 开关切换后重建当前歌曲的锁屏全屏封面。
    private func refreshLockScreenArtwork() {
        guard let track = player?.currentTrack else { return }
        RunLog.info(.playback, "锁屏全屏封面：开关切换 开启=\(SettingsManager.shared.forceFullScreenLockArtworkEnabled) 已加载封面=\(loadedCover != nil)")
        applyLockScreenArtwork(for: track, cover: loadedCover)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// 强制锁屏全屏封面（iOS 26+）：把方形静态封面上下补成 3:4 竖图，作为
    /// `MPMediaItemAnimatedArtwork` 的预览图挂到 nowPlayingInfo。
    /// 不提供视频，系统显示的就是这张静态图，所以「减弱动态效果」开或关都一样。
    private func applyLockScreenArtwork(for track: Track, cover: PlatformImage?) {
        guard #available(iOS 26.0, *) else { return }
        let enabled = SettingsManager.shared.forceFullScreenLockArtworkEnabled
        guard enabled, let cover else {
            if info[MPNowPlayingInfoProperty3x4AnimatedArtwork] != nil {
                info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = nil
                RunLog.info(.playback, "锁屏全屏封面：已移除（开关=\(enabled) 封面=\(cover != nil)）")
            }
            return
        }
        guard MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork) else {
            RunLog.info(.playback, "锁屏全屏封面：当前设备不支持 3:4 封面键")
            return
        }
        let key = track.album.picUrl?.resizedImageURL(1024)?.absoluteString ?? track.album.name
        let image = FullScreenLockArtwork.image(for: cover, key: key)
        let artworkID = "fullscreen-\(key)-\(Int(image.size.width))x\(Int(image.size.height))"
        RunLog.info(.playback, "锁屏全屏封面：挂载 3:4 静态图 \(Int(image.size.width))x\(Int(image.size.height)) 曲目=\(track.id)")
        let artwork = MPMediaItemAnimatedArtwork(
            artworkID: artworkID,
            previewImageRequestHandler: { requested, completion in
                RunLog.info(.playback, "锁屏全屏封面：系统请求预览图 \(Int(requested.width))x\(Int(requested.height))")
                completion(image)
            },
            videoAssetFileURLRequestHandler: { requested, completion in
                // 静态封面：不提供视频，系统会一直显示预览图。
                RunLog.info(.playback, "锁屏全屏封面：系统请求视频 \(Int(requested.width))x\(Int(requested.height))（静态封面，无视频）")
                completion(nil)
            }
        )
        info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = artwork
    }
    #endif

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
    }

    func clear() {
        artworkTask?.cancel()
        artworkTask = nil
        #if os(iOS)
        loadedCover = nil
        #endif
        info = [:]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
    }
}

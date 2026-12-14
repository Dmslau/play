#if os(iOS)
import AVFoundation
import CoreImage
import SwiftUI

/// A motion cover on disk and the colour the page continues in below it.
struct MotionCover: Equatable {
    let url: URL
    let base: Color

    /// The video's bottom edge, darkened until white text reads on it.
    static func load(_ url: URL) async -> MotionCover? {
        let asset = AVURLAsset(url: url)
        guard let frame = await firstFrame(of: asset) else {
            RunLog.warning(.playback, "动态封面首帧解析失败：\(url.lastPathComponent)")
            return nil
        }
        let strip = CGRect(x: 0, y: frame.height * 9 / 10, width: frame.width, height: max(1, frame.height / 10))
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let edge = frame.cropping(to: strip),
              let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(edge, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return MotionCover(url: url, base: readable(pixel.prefix(3).map { Double($0) / 255 }))
    }

    /// The still frame the page paints under the playing video. Apple's exports
    /// do not always let the image generator read time zero, so walk forward
    /// and finally decode the first frame straight from the video track.
    private static func firstFrame(of asset: AVURLAsset) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 240, height: 320)
        generator.appliesPreferredTrackTransform = true
        for time in [CMTime.zero, CMTime(value: 200, timescale: 1000), CMTime(value: 1000, timescale: 1000)] {
            if let image = try? await generator.image(at: time).image { return image }
        }
        guard let track = try? await asset.loadTracks(withMediaType: .video).first else { return nil }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let reader = try? AVAssetReader(asset: asset) else {
                    continuation.resume(returning: nil)
                    return
                }
                let settings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
                output.alwaysCopiesSampleData = false
                guard reader.canAdd(output) else {
                    continuation.resume(returning: nil)
                    return
                }
                reader.add(output)
                guard reader.startReading() else {
                    continuation.resume(returning: nil)
                    return
                }
                var image: CGImage?
                if let sample = output.copyNextSampleBuffer(),
                   let buffer = CMSampleBufferGetImageBuffer(sample) {
                    let source = CIImage(cvPixelBuffer: buffer)
                    image = CIContext(options: nil).createCGImage(source, from: source.extent)
                }
                reader.cancelReading()
                continuation.resume(returning: image)
            }
        }
    }

    /// Scales the colour down to a relative luminance of 0.16, where white
    /// text keeps a contrast of 5:1. Darker colours stay as they are.
    static func readable(_ rgb: [Double]) -> Color {
        let linear = rgb.map { pow($0, 2.2) }
        let luminance = 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        let scale = luminance > 0.16 ? pow(0.16 / luminance, 1 / 2.2) : 1
        return Color(red: rgb[0] * scale, green: rgb[1] * scale, blue: rgb[2] * scale)
    }
}

/// The motion cover of the song that is playing: nil until it is matched and
/// saved, so the page starts with the still cover.
@MainActor
final class MotionCoverModel: ObservableObject {
    @Published private(set) var cover: MotionCover?
    @Published private var isReady = false
    private var album: AlbumRef?
    private let store: MotionCoverStore

    init() { store = .shared }

    /// Runs inside the view's task; a track change cancels the wait, not the
    /// lookup itself.
    func load(_ track: Track?) async {
        guard let track else {
            album = nil
            RunLog.info(.playback, "动态封面：未传入曲目")
            return show(nil)
        }
        let saved = store.cached(for: track)
        album = track.album
        // The next song of the album keeps the video running.
        if let saved, saved == cover?.url { return objectWillChange.send() }
        show(nil)
        if saved == nil {
            // Skipping through songs should not search for each of them.
            do { try await Task.sleep(for: .milliseconds(600)) } catch {
                RunLog.info(.playback, "动态封面：等待被取消")
                return
            }
        }
        guard let url = await store.video(for: track) else {
            RunLog.info(.playback, "动态封面：没有可用视频（曲目 \(track.id)）")
            return
        }
        guard !Task.isCancelled else {
            RunLog.info(.playback, "动态封面：查找完成后任务被取消")
            return
        }
        let loaded = await MotionCover.load(url)
        guard !Task.isCancelled else { return }
        RunLog.info(.playback, "动态封面：装载\(loaded == nil ? "失败" : "成功") \(url.lastPathComponent)")
        show(loaded)
    }

    /// Whether the video can stand in for this song's cover right now; false
    /// for the moment between a track change and the lookup it starts.
    func isReady(for track: Track?) -> Bool {
        isReady && cover != nil && album != nil && album == track?.album
    }

    func markReady(_ cover: MotionCover) {
        if self.cover == cover { isReady = true }
    }

    private func show(_ cover: MotionCover?) {
        guard self.cover != cover else { return }
        isReady = false
        self.cover = cover
    }
}

/// Motion artwork across the top of the page, dissolving into its own colour
/// behind the song title and the controls.
struct NowPlayingMotionCover: View {
    let cover: MotionCover
    let playing: Bool
    let onReady: () -> Void

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            // Apple's phone cut is 3:4; a square video is cropped to it.
            let height = min(width * 4 / 3, geometry.size.height)
            ZStack(alignment: .top) {
                cover.base
                LoopingVideo(url: cover.url, playing: playing, onReady: onReady)
                    .frame(width: width, height: height)
                    .mask {
                        LinearGradient(stops: [.init(color: .black, location: 0.58),
                                               .init(color: .black.opacity(0.82), location: 0.70),
                                               .init(color: .black.opacity(0.28), location: 0.85),
                                               .init(color: .clear, location: 0.97)],
                                       startPoint: .top, endPoint: .bottom)
                    }
                // Status bar and grabber stay visible on a bright video.
                LinearGradient(colors: [.black.opacity(0.28), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 110)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct LoopingVideo: UIViewRepresentable {
    let url: URL
    let playing: Bool
    let onReady: () -> Void

    func makeUIView(context: Context) -> LoopingVideoView { LoopingVideoView(url: url) }

    func updateUIView(_ view: LoopingVideoView, context: Context) {
        view.onReady = onReady
        view.playing = playing
        view.prepare()
    }

    static func dismantleUIView(_ view: LoopingVideoView, coordinator: ()) { view.stop() }
}

/// A silent looping video that keeps out of the app's own playback: no sound,
/// no AirPlay video, and no hold on the screen's auto-lock.
final class LoopingVideoView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }

    var onReady: () -> Void = {}
    var playing = false { didSet { if playing != oldValue { apply() } } }

    private let player = AVQueuePlayer()
    private var looper: AVPlayerLooper?
    private var readiness: NSKeyValueObservation?
    private var activation: NSObjectProtocol?
    private var prepared = false

    init(url: URL) {
        super.init(frame: .zero)
        player.isMuted = true
        player.allowsExternalPlayback = false
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.audiovisualBackgroundPlaybackPolicy = .pauses
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        let layer = layer as! AVPlayerLayer
        layer.videoGravity = .resizeAspectFill
        layer.player = player
        readiness = layer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async { self?.onReady() }
        }
        // The system pauses video players in the background and leaves them so.
        activation = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.apply()
        }
        RunLog.info(.playback, "动态封面：视频视图已创建 \(url.lastPathComponent)")
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    deinit { if let activation { NotificationCenter.default.removeObserver(activation) } }

    /// The page only shows the video once the layer reports a displayable
    /// frame, but the player stays paused until it does — and a paused player
    /// does not always draw one. Run a short silent burst to force a frame out,
    /// then fall back to the item's own readiness so a device that never posts
    /// that callback still switches over.
    func prepare() {
        guard !prepared else { return }
        prepared = true
        RunLog.info(.playback, "动态封面：视频视图进入准备")
        if !playing {
            player.playImmediately(atRate: 1)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                guard let self, !self.playing else { return }
                self.player.pause()
            }
        }
        for delay in [0.5, 1.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.player.currentItem?.status == .readyToPlay else { return }
                RunLog.info(.playback, "动态封面兜底就绪（item ready）")
                self.onReady()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self else { return }
            let item = self.player.currentItem
            let status = item.map { "\($0.status.rawValue)" } ?? "nil"
            var failure = "-"
            if let item, let error = item.error { failure = error.localizedDescription }
            let layerReady = (self.layer as? AVPlayerLayer)?.isReadyForDisplay ?? false
            let size = "\(Int(self.bounds.width))x\(Int(self.bounds.height))"
            RunLog.info(.playback, "动态封面诊断：item=\(status) error=\(failure) layerReady=\(layerReady) playing=\(self.playing) size=\(size)")
        }
    }

    private func apply() { playing ? player.play() : player.pause() }

    func stop() {
        looper?.disableLooping()
        player.pause()
        player.removeAllItems()
        (layer as? AVPlayerLayer)?.player = nil
    }
}
#endif

#if os(iOS)
import AVFoundation
import MediaPlayer
import UIKit

/// 锁屏全屏动态封面：把 `MotionCoverStore` 已经下载好的 3:4 视频挂到
/// `MPNowPlayingInfoCenter`，交给 iOS 26 的 `MPMediaItemAnimatedArtwork`
/// 在锁屏上渲染全屏动效与播放控件。
///
/// 素材完全复用播放页的「动态封面」：同一条 mp4、同一份缓存，
/// 因此播放页能看到动效，锁屏就会一并出现，不需要再下载一次。
@available(iOS 26.0, *)
@MainActor
enum MotionCoverLockScreen {
    /// 把缓存中的动态封面写进 `info`。
    /// 没有缓存视频、或所在平台不认 3:4 这种比例时返回 false，`info` 保持原样。
    @discardableResult
    static func apply(to info: inout [String: Any], track: Track, preview: UIImage?) -> Bool {
        guard let videoURL = MotionCoverStore.shared.cached(for: track),
              FileManager.default.fileExists(atPath: videoURL.path) else { return false }

        // artworkID 必须覆盖预览帧与视频的身份，换歌换视频时才会被系统重新取用。
        let artwork = MPMediaItemAnimatedArtwork(
            artworkID: videoURL.lastPathComponent,
            previewImageRequestHandler: { _, completion in
                // 预览帧尽量同步返回，视频解码完成前由它顶着。
                completion(preview.map { Self.threeByFour($0) })
            },
            videoAssetFileURLRequestHandler: { _, completion in
                // 必须是本地文件 URL，且在整个实例生命周期内保持有效。
                // 缓存被系统清理后回退静态封面，而不是交一个失效地址。
                completion(FileManager.default.fileExists(atPath: videoURL.path) ? videoURL : nil)
            }
        )
        info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = artwork
        return true
    }

    /// 方形封面按中心裁成 3:4，和动效视频的宽高比一致；
    /// 比例差太多的图会被系统拒绝，所以在交出去之前先裁好。
    private static func threeByFour(_ image: UIImage) -> UIImage {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }
        let target = CGSize(width: size.width, height: size.width * 4 / 3)
        guard target.height <= size.height else { return image }
        let originY = (size.height - target.height) / 2
        let scaled = CGRect(x: 0,
                            y: originY * image.scale,
                            width: target.width * image.scale,
                            height: target.height * image.scale)
        guard let cropped = image.cgImage?.cropping(to: scaled) else { return image }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: image.imageOrientation)
    }
}
#endif

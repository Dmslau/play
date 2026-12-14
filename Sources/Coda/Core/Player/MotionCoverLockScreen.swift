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
        let keys = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        guard let videoURL = MotionCoverStore.shared.cached(for: track),
              FileManager.default.fileExists(atPath: videoURL.path) else {
            RunLog.info(.playback, "锁屏动态封面：没有缓存视频")
            return false
        }
        // The system asks for the preview before it asks for the video; a nil
        // preview can leave it showing the still cover for that artworkID, so
        // wait for the image instead of publishing a placeholder.
        guard let preview else {
            RunLog.info(.playback, "锁屏动态封面：等待预览图 \(videoURL.lastPathComponent)")
            return false
        }
        let previewImage = Self.threeByFour(preview)
        RunLog.info(.playback, "锁屏动态封面：准备 \(videoURL.lastPathComponent) 视频=\(videoSize(of: videoURL)) 预览=\(Int(previewImage.size.width))x\(Int(previewImage.size.height)) 支持键=\(keys)")

        // artworkID must cover the preview and the video's identity, so a new
        // instance with a new preview makes the system request again.
        let artwork = MPMediaItemAnimatedArtwork(
            artworkID: "\(videoURL.lastPathComponent)-\(Int(previewImage.size.width))x\(Int(previewImage.size.height))",
            previewImageRequestHandler: { requested, completion in
                RunLog.info(.playback, "锁屏动态封面：系统请求预览图 \(Int(requested.width))x\(Int(requested.height))")
                // 预览帧尽量同步返回，视频解码完成前由它顶着。
                completion(previewImage)
            },
            videoAssetFileURLRequestHandler: { requested, completion in
                // 必须是本地文件 URL，且在整个实例生命周期内保持有效。
                // 缓存被系统清理后回退静态封面，而不是交一个失效地址。
                let available = FileManager.default.fileExists(atPath: videoURL.path)
                RunLog.info(.playback, "锁屏动态封面：系统请求视频 \(Int(requested.width))x\(Int(requested.height)) 可用=\(available)")
                if available {
                    completion(videoURL)
                } else {
                    completion(nil)
                }
            }
        )
        info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = artwork
        if !keys.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork) {
            RunLog.info(.playback, "锁屏动态封面：当前平台不支持 3:4 键，系统会忽略")
        }
        return true
    }

    /// The video's pixel size, so a wrong aspect ratio is visible in the log;
    /// the system ignores animated artwork that does not match its key.
    private static func videoSize(of url: URL) -> String {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .video).first else { return "无视频轨" }
        let size = track.naturalSize.applying(track.preferredTransform)
        return "\(Int(abs(size.width)))x\(Int(abs(size.height)))"
    }

    /// 封面按中心裁成 3:4，和动效视频的宽高比一致；
    /// 比例差太多的图会被系统拒绝，所以在交出去之前先裁好。
    /// 正方形封面（多数情况）要按高度保留、横向裁窄，原来的实现只处理了
    /// 「图比 3:4 更高」这一种，正方形会被原样交出去而被系统丢弃。
    private static func threeByFour(_ image: UIImage) -> UIImage {
        guard let cg = image.cgImage, cg.width > 0, cg.height > 0 else { return image }
        let width = CGFloat(cg.width)
        let height = CGFloat(cg.height)
        let ratio: CGFloat = 3.0 / 4.0
        let rect: CGRect
        if width / height > ratio {
            // Too wide: keep the full height, crop the sides.
            let targetWidth = height * ratio
            rect = CGRect(x: (width - targetWidth) / 2, y: 0, width: targetWidth, height: height)
        } else {
            // Too tall: keep the full width, crop top and bottom.
            let targetHeight = width / ratio
            rect = CGRect(x: 0, y: (height - targetHeight) / 2, width: width, height: targetHeight)
        }
        guard let cropped = cg.cropping(to: rect) else { return image }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: image.imageOrientation)
    }
}
#endif

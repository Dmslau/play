#if os(iOS)
import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit

/// 强制锁屏全屏封面（iOS 26+）：把方形的静态专辑封面上下补成 3:4 竖图。
/// 中间保留完整方图，上下用放大高斯模糊的封面做延伸，方图上下边缘渐隐，
/// 和模糊背景自然衔接。
///
/// 这张图作为 `MPMediaItemAnimatedArtwork` 的预览图交给锁屏；不提供视频，
/// 所以系统显示的就是这张静态图，系统「减弱动态效果」开或关都不影响。
@available(iOS 26.0, *)
@MainActor
enum FullScreenLockArtwork {
    /// 锁屏请求预览图时的尺寸，正好 3:4。
    static let canvasSize = CGSize(width: 1179, height: 1572)

    private static var cachedKey: String?
    private static var cachedImage: UIImage?

    /// 取（或生成）某张封面对应的 3:4 全屏图；只缓存最近一张，避免占内存。
    static func image(for cover: UIImage, key: String) -> UIImage {
        if key == cachedKey, let cachedImage { return cachedImage }
        let rendered = render(cover)
        cachedKey = key
        cachedImage = rendered
        return rendered
    }

    /// 生成 3:4 全屏封面：背景是放大模糊的封面，中间是原方图。
    static func render(_ cover: UIImage) -> UIImage {
        let size = canvasSize
        let full = CGRect(origin: .zero, size: size)

        // 1. 背景：封面等比铺满整张画布后做大半径高斯模糊。
        let filled = opaqueRenderer(size: size).image { _ in
            drawAspectFill(cover, in: full)
        }
        let background = blurred(filled, radius: size.width * 0.07) ?? filled

        // 2. 中间方图：宽铺满画布，上下边缘渐隐进模糊背景。
        let side = size.width
        let square = CGRect(x: 0, y: (size.height - side) / 2, width: side, height: side)
        let fadeRatio: CGFloat = 0.08
        let squareLayer = transparentRenderer(size: square.size).image { ctx in
            drawAspectFill(cover, in: CGRect(origin: .zero, size: square.size))
            let colors = [UIColor.clear.cgColor, UIColor.black.cgColor,
                          UIColor.black.cgColor, UIColor.clear.cgColor] as CFArray
            let locations: [CGFloat] = [0, fadeRatio, 1 - fadeRatio, 1]
            guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                            colors: colors, locations: locations) else { return }
            ctx.cgContext.setBlendMode(.destinationIn)
            ctx.cgContext.drawLinearGradient(gradient, start: .zero,
                                             end: CGPoint(x: 0, y: square.height), options: [])
        }

        // 3. 合成。
        return opaqueRenderer(size: size).image { _ in
            background.draw(in: full)
            squareLayer.draw(in: square)
        }
    }

    // MARK: - 绘制

    private static func opaqueRenderer(size: CGSize) -> UIGraphicsImageRenderer {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format)
    }

    private static func transparentRenderer(size: CGSize) -> UIGraphicsImageRenderer {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format)
    }

    /// 等比缩放铺满 `rect` 并居中裁剪。
    private static func drawAspectFill(_ image: UIImage, in rect: CGRect) {
        let imageSize = image.size
        guard imageSize.width > 0, imageSize.height > 0 else { return }
        let scale = max(rect.width / imageSize.width, rect.height / imageSize.height)
        let drawSize = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let drawRect = CGRect(x: rect.midX - drawSize.width / 2, y: rect.midY - drawSize.height / 2,
                              width: drawSize.width, height: drawSize.height)
        image.draw(in: drawRect)
    }

    /// 高斯模糊；先把边缘夹住，避免模糊把画布四周变透明。
    private static func blurred(_ image: UIImage, radius: CGFloat) -> UIImage? {
        guard let cg = image.cgImage else { return nil }
        let extent = CGRect(x: 0, y: 0, width: CGFloat(cg.width), height: CGFloat(cg.height))
        let filter = CIFilter.gaussianBlur()
        filter.inputImage = CIImage(cgImage: cg).clampedToExtent()
        filter.radius = Float(radius)
        guard let output = filter.outputImage?.cropped(to: extent),
              let blurred = CIContext().createCGImage(output, from: extent) else { return nil }
        return UIImage(cgImage: blurred)
    }
}
#endif
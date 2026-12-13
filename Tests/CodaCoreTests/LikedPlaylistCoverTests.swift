import AppKit
import Foundation
import Testing
@testable import CodaCore

@Suite("Liked playlist cover")
struct LikedPlaylistCoverTests {
    @Test("The heart marker survives CDN resizing and is never sent to the CDN", arguments: [
        "https://imge.kugou.com/stdmusic/150/20240101/abc.jpg",
        "https://y.gtimg.cn/music/photo_new/T002R300x300M000abc.jpg",
        "https://p3-luna.douyinpic.com/img/tos-cn-v-2774c002/abc~c5_375x375.jpg?x-expires=1&x-signature=a%3D",
    ])
    func markerRoundTrip(cover: String) throws {
        let marked = try #require(URL(string: cover)?.markedAsLikedPlaylistCover)
        #expect(marked.isLikedPlaylistCover)
        let resized = try #require(marked.absoluteString.resizedImageURL(384))
        #expect(resized.isLikedPlaylistCover)
        #expect(resized.removingLikedPlaylistCoverMarker == cover.resizedImageURL(384))
        #expect(resized.imageSourceURL == cover.resizedImageURL(384)?.imageSourceURL)
        #expect(resized.imageSourceURL.fragment == nil)
    }

    @Test("A white heart is drawn in the middle of the cover")
    func heartIsDrawn() throws {
        let side = 64
        let context = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let image = PlatformImage(cgImage: try #require(context.makeImage()), size: NSSize(width: side, height: side))
        let composed = try #require(ImageCache.likedPlaylistCover(image)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(composed.width == side)
        let pixels = try #require(composed.dataProvider?.data as Data?)
        func green(_ x: Int, _ y: Int) -> UInt8 { pixels[y * composed.bytesPerRow + x * 4 + 1] }
        #expect(green(side / 2, side / 2) > 200)
        #expect(green(1, 1) < 60, "the cover stays visible around the heart")
    }
}

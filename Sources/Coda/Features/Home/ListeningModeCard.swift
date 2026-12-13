import SwiftUI
#if os(macOS)
import AppKit
import ImageIO
#else
import UIKit
#endif

/// A listening mode as a square card, drawn like the featured row in the colors
/// of its mood: its icon above, its name on the shaded lower edge.
struct ListeningModeCard: View, Equatable {
    enum Status: Equatable { case idle, loading, current(isPlaying: Bool) }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.title == rhs.title && lhs.mode == rhs.mode && lhs.icon == rhs.icon && lhs.status == rhs.status
    }

    static let side: CGFloat = 104
    static let cornerRadius: CGFloat = 18

    let title: String
    let mode: String
    let icon: Image
    let status: Status
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .subheadline) private var scale: CGFloat = 1

    private var isCurrent: Bool { if case .current = status { return true } else { return false } }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        let side = Self.side * scale

        Button(action: action) {
            face(side: side, shape: shape)
                // Outside the flattened face: the spinner is a UIKit view,
                // which a drawing group cannot draw.
                .overlay(alignment: .topTrailing) { indicator.padding(13 * scale) }
                .contentShape(shape)
        }
        #if os(macOS)
        .buttonStyle(InteractiveCardStyle(hoverScale: reduceMotion ? 1 : 1.03,
                                         pressScale: reduceMotion ? 1 : 0.97))
        #else
        .buttonStyle(PressableButtonStyle(pressScale: reduceMotion ? 1 : 0.97))
        .contentShape(.hoverEffect, shape)
        .hoverEffect(reduceMotion ? .highlight : .lift)
        #endif
        .animation(reduceMotion ? nil : AppAnimation.snappy, value: status)
        .accessibilityLabel(title)
        .accessibilityHint("播放此场景的推荐歌曲")
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    /// Everything but the playing indicator, drawn as one bitmap. Each card
    /// otherwise needs three offscreen passes on every frame it moves: the
    /// rounded clip and the shadows of its icon and name. Dozens of cards
    /// scrolling at once, many of them under the iPad's blurred sidebar, made
    /// the shelf drop frames.
    private func face(side: CGFloat, shape: RoundedRectangle) -> some View {
        ZStack(alignment: .bottomLeading) {
            ListeningModeBackdrop.image(of: mode)
                .resizable()
                .interpolation(.high)
                .frame(width: side, height: side)
            icon
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 34 * scale, height: 34 * scale)
                .shadow(color: .black.opacity(0.18), radius: 3, y: 1)
                .padding(11 * scale)
                .frame(width: side, height: side, alignment: .topLeading)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 14 * scale, weight: .semibold))
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .multilineTextAlignment(.leading)
                .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                .padding(.horizontal, 12 * scale)
                .padding(.bottom, 11 * scale)
        }
        .foregroundStyle(.white)
        .frame(width: side, height: side)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
            // Inset, so the ring also reads against a light page.
            if isCurrent {
                RoundedRectangle(cornerRadius: Self.cornerRadius - 3, style: .continuous)
                    .strokeBorder(.white.opacity(0.9), lineWidth: 1.5)
                    .padding(3)
            }
        }
        .drawingGroup()
    }

    @ViewBuilder
    private var indicator: some View {
        switch status {
        case .idle:
            EmptyView()
        case .loading:
            ProgressView().controlSize(.small).tint(.white)
                #if os(macOS)
                .colorScheme(.dark)
                #endif
        case .current(let isPlaying):
            PlayingIndicator(animating: isPlaying, color: .white)
        }
    }
}

/// Stills of the featured card's color clouds, in each mode's mood. Drawn once
/// directly into tiny CoreGraphics bitmaps (microseconds each, no SwiftUI
/// ImageRenderer or per-card Gaussian blur on the main thread).
@MainActor
private enum ListeningModeBackdrop {
    private struct Key: Hashable {
        let palette: [UInt32]
        let turn: Int
    }

    private static var images: [Key: Image] = [:]

    static func image(of mode: String) -> Image {
        let mood = ListeningModeMood(mode: mode)
        let key = Key(palette: mood.colorValues, turn: Int(mood.turn))
        if let image = images[key] { return image }
        let image = render(mood) ?? Image(systemName: "square.fill")
        images[key] = image
        return image
    }

    private static func render(_ mood: ListeningModeMood) -> Image? {
        let side = ListeningModeCard.side
        let scale: CGFloat = 0.75
        let pixels = Int((side * scale).rounded())
        let space = CGColorSpaceCreateDeviceRGB()
        guard pixels > 0,
              let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(pixels))
        ctx.scaleBy(x: scale, y: -scale)

        let colors = mood.colorValues.map(rgba)
        if let base = CGGradient(colorsSpace: space, colors: [colors[0], colors[3]] as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(base, start: .zero, end: CGPoint(x: side, y: side),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }

        ctx.saveGState()
        ctx.translateBy(x: side / 2, y: side / 2)
        ctx.rotate(by: CGFloat(mood.turn * .pi / 180))
        drawCloud(in: ctx, space: space, color: colors[1], width: 0.75, height: 0.4, x: 0.28, y: -0.24, degrees: 28, side: side)
        drawCloud(in: ctx, space: space, color: colors[3], width: 0.8, height: 0.44, x: 0.2, y: 0.22, degrees: -18, side: side)
        drawCloud(in: ctx, space: space, color: colors[2], width: 0.6, height: 0.17, x: -0.1, y: 0.04, degrees: -24, side: side)
        drawCloud(in: ctx, space: space, color: colors[0], width: 0.9, height: 0.3, x: -0.2, y: -0.26, degrees: -30, side: side)
        ctx.restoreGState()

        // Behind the icon, then behind the name.
        if let corner = CGGradient(colorsSpace: space,
                                   colors: [colors[2].copy(alpha: 0.35)!, colors[2].copy(alpha: 0)!] as CFArray,
                                   locations: [0, 1]) {
            ctx.drawRadialGradient(corner, startCenter: .zero, startRadius: 0,
                                   endCenter: .zero, endRadius: side * 0.7, options: [])
        }
        if let bottom = CGGradient(colorsSpace: space,
                                   colors: [colors[2].copy(alpha: 0)!, colors[2].copy(alpha: 0.7)!] as CFArray,
                                   locations: [0, 1]) {
            ctx.drawLinearGradient(bottom, start: CGPoint(x: 0, y: side * 0.4),
                                   end: CGPoint(x: 0, y: side), options: [.drawsAfterEndLocation])
        }
        return ctx.makeImage().map { Image(decorative: $0, scale: scale) }
    }

    private static func drawCloud(in ctx: CGContext, space: CGColorSpace, color: CGColor,
                                  width: CGFloat, height: CGFloat, x: CGFloat, y: CGFloat,
                                  degrees: Double, side: CGFloat) {
        let feather: CGFloat = 18
        let rx = side * width * 0.5 + feather
        let ry = side * height * 0.5 + feather
        guard let gradient = CGGradient(
            colorsSpace: space,
            colors: [color, color.copy(alpha: 0.85)!, color.copy(alpha: 0.32)!, color.copy(alpha: 0)!] as CFArray,
            locations: [0, 0.42, 0.74, 1]
        ) else { return }
        ctx.saveGState()
        ctx.translateBy(x: side * x, y: side * y)
        ctx.rotate(by: CGFloat(degrees * .pi / 180))
        ctx.scaleBy(x: rx, y: ry)
        ctx.drawRadialGradient(gradient, startCenter: .zero, startRadius: 0,
                               endCenter: .zero, endRadius: 1, options: [])
        ctx.restoreGState()
    }

    private static func rgba(_ hex: UInt32) -> CGColor {
        CGColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255,
                green: CGFloat(hex >> 8 & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// The colors a mode feels like: main, light, deep and second tone, in the order
/// of the platforms' palettes.
struct ListeningModeMood: Equatable {
    let colorValues: [UInt32]
    let palette: [Color]
    /// Modes of one mood turn the same clouds differently.
    let turn: Double

    private static let moods: [(colors: [UInt32], modes: [String])] = [
        // Easy
        ([0x18A83A, 0x9AD03A, 0x0B5A2C, 0x22B3A0], ["default", "chill", "lying_flat"]),
        // Clear and healing
        ([0x00B596, 0x7FE8C8, 0x045E5C, 0x2FB9DE], ["fresh", "calm", "heal", "clean_up"]),
        // Open water
        ([0x0A8BFF, 0x5FD6FF, 0x00409E, 0x1FC9C0], ["beach", "travel", "bath", "fish"]),
        // On the way
        ([0x2B6BFF, 0x85B8FF, 0x0B2A94, 0x6A63FF], ["commute", "car_mode", "english"]),
        // Night
        ([0x3B3FD8, 0x8F7BFF, 0x140F5E, 0x6A35D0], ["night_time", "bedtime", "slow_motion"]),
        // Concentration
        ([0x12799C, 0x55C2D6, 0x07324F, 0x2A5FB8], ["focus", "library", "non_vocal"]),
        // Sorrow
        ([0x3A5FC0, 0x8FA3E8, 0x14204F, 0x6A4FB0], ["emo", "breakup", "rain"]),
        // Electric
        ([0x8A2BFF, 0xFF4FD8, 0x2A0A7A, 0x2296FF], ["electronic", "game", "dj", "douyin_roam"]),
        // Nightlife
        ([0xC81F9E, 0xFF7AB8, 0x4A0A6B, 0x7A2BE0], ["ktv", "drunk", "rnb"]),
        // Sweet
        ([0xFF3F7F, 0xFF9EB8, 0xA0104F, 0xFF6F61], ["familiar", "love_song", "sweet_girl", "kpop", "jpop"]),
        // Energy
        ([0xFF3B1F, 0xFF9A3D, 0x9A0A14, 0xF0386B], ["sport", "rock", "rap"]),
        // Joy
        ([0xFF8A00, 0xFFCB3A, 0xB83A00, 0xFF5F3A], ["happy", "get_up", "lucky", "child"]),
        // Warm memories
        ([0xC8662B, 0xF2B26A, 0x66280F, 0xB8452F], ["folk", "country", "nostalgic", "classic"]),
        // Vermilion and gold
        ([0xD6283A, 0xF2A65A, 0x6E0F1E, 0xC8502B], ["chinese_style", "cantonese"])
    ]

    private static let moodIndex: [String: Int] = Dictionary(
        moods.enumerated().flatMap { index, mood in mood.modes.map { ($0, index) } },
        uniquingKeysWith: { first, _ in first }
    )

    init(mode: String) {
        let prefix = "scene_mode_"
        let name = mode.hasPrefix(prefix) ? String(mode.dropFirst(prefix.count)) : mode
        // Stable between launches, also for modes added later.
        let hash = name.utf8.reduce(0) { ($0 &* 31 &+ Int($1)) & 0xFFFF }
        let raw = Self.moods[Self.moodIndex[name] ?? hash % Self.moods.count].colors
        colorValues = raw
        palette = raw.map { value in
            Color(red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255,
                  blue: Double(value & 0xFF) / 255)
        }
        turn = Double(hash % 8) * 45
    }
}

/// Mode icons bundled from Qishui.
enum ListeningModeIcons {
    private static var resourceURLs: [URL] {
        // The macOS packaging script embeds SwiftPM bundles in Contents/Resources.
        let bundle = Bundle.main.url(forResource: "Coda_CodaCore", withExtension: "bundle")
            .flatMap(Bundle.init(url:)) ?? .module
        return bundle.urls(forResourcesWithExtension: "png", subdirectory: "QishuiModeIcons") ?? []
    }

    #if os(macOS)
    @MainActor static var cachedThumbnails: [String: CGImage]?

    static let thumbnails = Task.detached(priority: .userInitiated) {
        var images: [String: CGImage] = [:]
        for url in resourceURLs {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let bitmap = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceThumbnailMaxPixelSize: 128,
                      kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary) else { continue }
            images[url.deletingPathExtension().lastPathComponent] = bitmap
        }
        return images
    }

    @MainActor
    static func loadThumbnails() async -> [String: CGImage] {
        if let cachedThumbnails { return cachedThumbnails }
        let images = await thumbnails.value
        cachedThumbnails = images
        return images
    }

    static func image(for mode: String, in bitmaps: [String: CGImage]) -> Image {
        if let bitmap = bitmaps[mode] ?? bitmaps["scene_mode_\(mode)"] ?? bitmaps["default"] {
            return Image(decorative: bitmap, scale: 2)
        }
        return Image(systemName: "music.note")
    }
    #else
    static func image(for mode: String) -> Image {
        images[mode] ?? images["scene_mode_\(mode)"] ?? images["default"] ?? Image(systemName: "music.note")
    }

    private static let images: [String: Image] = {
        var images: [String: Image] = [:]
        for url in resourceURLs {
            guard let file = UIImage(contentsOfFile: url.path) else { continue }
            let image = Image(uiImage: file.preparingForDisplay() ?? file)
            images[url.deletingPathExtension().lastPathComponent] = image
        }
        return images
    }()
    #endif
}

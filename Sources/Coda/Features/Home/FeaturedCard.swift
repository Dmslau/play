import SwiftUI

/// A tall editorial card: a cover whose lower edge melts into a text area.
struct FeaturedCard: View {
    static let width: CGFloat = 250
    static let height: CGFloat = 334

    let provider: MusicProvider
    let coverURL: URL?
    let headline: String
    let caption: String
    let detail: String
    /// The hover play button takes the mark's corner.
    var hidesMark = false

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            FeaturedCoverArtwork(url: coverURL, fallbackColor: provider.palette[2])
            labels
        }
        .frame(width: Self.width, height: Self.height)
        .modifier(FeaturedCardSurface())
        // Kept outside the flattened card surface so hover fade never re-rasterizes the card bitmap.
        .overlay(alignment: .topTrailing) {
            mark
                .foregroundStyle(.white)
                .opacity(hidesMark ? 0 : 1)
                .animation(AppAnimation.spring, value: hidesMark)
        }
        .background {
            if let shadow = FeaturedCardShadow.image {
                shadow
                    .frame(width: Self.width + FeaturedCardShadow.margin * 2,
                           height: Self.height + FeaturedCardShadow.margin * 2)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.cover, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(provider.name)，\(headline)，\(detail)")
    }

    private var labels: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
            Text(caption)
                .font(.system(size: 13))
                .opacity(0.9)
                .lineLimit(1)
            Text(headline)
                .font(.system(size: 17, weight: .semibold))
                .lineLimit(1)
            Text(detail)
                .font(.system(size: 14))
                .opacity(0.95)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.Spacing.component)
        .padding(.bottom, Theme.Spacing.component)
        .foregroundStyle(.white)
    }

    private var mark: some View {
        HStack(spacing: 6) {
            PlatformMark(provider: provider, size: 20)
            Text(provider.shortName).font(.system(size: 14, weight: .bold, design: .rounded))
        }
        .shadow(color: .black.opacity(0.45), radius: 4)
        .padding(.top, 17)
        .padding(.trailing, Theme.Spacing.component)
    }

}

/// Loads the featured cover once and shares the decoded image between the
/// sharp upper square and the blurred mirrored reflection underneath.
private struct FeaturedCoverArtwork: View {
    let url: URL?
    let fallbackColor: Color
    @State private var imageState: CachedImageState

    init(url: URL?, fallbackColor: Color) {
        self.url = url
        self.fallbackColor = fallbackColor
        let seeded = url.flatMap { ImageCache.shared.cachedImage(for: $0) }
        _imageState = State(initialValue: CachedImageState(url: url, image: seeded))
    }

    var body: some View {
        let side = FeaturedCard.width
        let image = imageState.image(for: url) ?? url.flatMap { ImageCache.shared.cachedImage(for: $0) }
        ZStack(alignment: .top) {
            fallbackColor
            if let image {
                // The mirrored cover continues the artwork's own colors below its edge.
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: side / 2, height: side / 2)
                    .clipped()
                    .blur(radius: 10, opaque: true)
                    .drawingGroup()
                    .scaleEffect(x: 2.3, y: -2.3)
                    .frame(width: side, height: side)
                    // Starts under the still opaque part of the cover, so its edge never shows.
                    .offset(y: side * 0.66)
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: side, height: side)
                    .clipped()
                    .mask {
                        LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.78),
                                               .init(color: .clear, location: 1)],
                                       startPoint: .top, endPoint: .bottom)
                    }
            } else {
                DefaultCachedImagePlaceholder()
                    .frame(width: side, height: side)
                    .mask {
                        LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.78),
                                               .init(color: .clear, location: 1)],
                                       startPoint: .top, endPoint: .bottom)
                    }
            }
            LinearGradient(stops: [.init(color: .clear, location: 0.55), .init(color: .black.opacity(0.42), location: 1)],
                           startPoint: .top, endPoint: .bottom)
        }
        .frame(width: FeaturedCard.width, height: FeaturedCard.height, alignment: .top)
        .task(id: url) {
            guard let url else {
                imageState = CachedImageState()
                return
            }
            let memoryHit = ImageCache.shared.cachedImage(for: url)
            if imageState.url != url || memoryHit != nil {
                imageState = CachedImageState(url: url, image: memoryHit)
            }
            guard memoryHit == nil else { return }
            let cached = await ImageCache.shared.image(for: url) { preview in
                guard !Task.isCancelled else { return }
                imageState.finish(preview, for: url)
            }
            guard !Task.isCancelled, let cached else { return }
            imageState.finish(cached, for: url)
        }
    }
}

/// One pre-rendered drop shadow shared by every featured card. All featured
/// cards have identical geometry, so a single cached bitmap replaces dozens
/// of live Core Animation shadow passes during scrolling.
@MainActor
private enum FeaturedCardShadow {
    static let margin: CGFloat = 26
    static let image: Image? = {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.cover, style: .continuous)
        let renderer = ImageRenderer(content:
            ZStack {
                shape.fill(.black)
                    .padding(1)
                    .frame(width: FeaturedCard.width, height: FeaturedCard.height)
                    .shadow(color: .black.opacity(0.14), radius: 10, y: 5)
                shape.fill(.black)
                    .padding(1)
                    .frame(width: FeaturedCard.width, height: FeaturedCard.height)
                    .blendMode(.destinationOut)
            }
            .compositingGroup()
            .padding(margin)
        )
        renderer.scale = 1
        return renderer.cgImage.map { Image(decorative: $0, scale: 1) }
    }()
}

/// Appears in a featured card's top trailing corner under a pointer or Apple Pencil.
struct FeaturedCardPlayButton: View {
    let provider: MusicProvider
    let visible: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "play.fill")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(provider.palette[2])
                .offset(x: 1)
                .frame(width: 36, height: 36)
                .background(.white, in: Circle())
                .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
                .contentShape(Circle())
        }
        .buttonStyle(.pressable)
        .opacity(visible ? 1 : 0)
        .scaleEffect(visible ? 1 : 0.7)
        .animation(AppAnimation.spring, value: visible)
        // Opacity alone leaves it clickable while invisible.
        .allowsHitTesting(visible)
        .help("播放")
        // The card itself offers playing as an accessibility action.
        .accessibilityHidden(true)
        .padding(9)
    }
}

/// Rounds the card and draws its hairline edge.
///
/// A clipped stack is a masked offscreen pass the compositor repeats on every
/// frame the card moves, so the whole card is flattened into one bitmap.
private struct FeaturedCardSurface: ViewModifier {
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Theme.Radius.cover, style: .continuous)
    }

    func body(content: Content) -> some View {
        content.clipShape(shape)
            .overlay { shape.strokeBorder(.primary.opacity(0.08), lineWidth: 0.5) }
            .drawingGroup()
    }
}

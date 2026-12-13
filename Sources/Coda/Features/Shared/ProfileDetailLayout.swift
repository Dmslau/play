import SwiftUI

/// Shared page geometry for artist and account profiles.
struct ProfileDetailLayout: DynamicProperty {
    @Environment(\.horizontalSizeClass) private var sizeClass

    var phoneLayout = PhonePageLayout()
    var isCompact: Bool { phoneLayout.isEnabled }

    var contentInset: CGFloat { phoneLayout.contentInset }
    var sectionSpacing: CGFloat { Theme.Spacing.section }
}

struct ProfileDetailPage<Content: View>: View {
    var artworkBackdropURL: String?
    var usesArtworkBackdrop: Bool
    @ViewBuilder var content: () -> Content
    private var layout = ProfileDetailLayout()
    @Environment(\.colorScheme) private var colorScheme

    init(artworkBackdropURL: String? = nil, usesArtworkBackdrop: Bool = false,
         @ViewBuilder content: @escaping () -> Content) {
        self.artworkBackdropURL = artworkBackdropURL
        self.usesArtworkBackdrop = usesArtworkBackdrop
        self.content = content
    }

    var body: some View {
        ScenePreservingScrollView() {
            VStack(alignment: .leading, spacing: layout.sectionSpacing) {
                content()
            }
        }
        .modifier(DetailArtworkBackground(artworkURL: artworkBackdropURL,
                                         enabled: usesArtworkBackdrop))
    }
}

struct ProfileDetailCoverShelf<Content: View>: View {
    let itemCount: Int
    var resetKey: AnyHashable = 0
    var loading = HorizontalPageLoading()
    var artistCards = false
    @ViewBuilder var content: (Int) -> Content
    private var layout = ProfileDetailLayout()

    init(itemCount: Int, resetKey: AnyHashable = 0,
         loading: HorizontalPageLoading = .init(), artistCards: Bool = false,
         @ViewBuilder content: @escaping (Int) -> Content) {
        self.itemCount = itemCount
        self.resetKey = resetKey
        self.loading = loading
        self.artistCards = artistCards
        self.content = content
    }

    var body: some View {
        // An eager HStack so the shelf is as tall as its tallest card: a LazyHStack
        // only measures the first cards, and later two-line titles overflowed onto
        // the next section header. Local windowing keeps long lists cheap.
        HorizontalPagingScrollView(itemCount: itemCount, resetKey: resetKey,
                                   loading: loading) { visibleCount in
            HStack(alignment: .top, spacing: Theme.Spacing.component) {
                content(visibleCount)
            }
        } placeholder: {
            HorizontalCardLoadingColumn(width: artistCards ? (layout.isCompact ? 80 : 100) : Theme.Layout.cardSize,
                                        cornerRadius: artistCards ? Theme.Radius.artist : Theme.Radius.cover)
        }
    }
}

/// The square artist card used by profile shelves.
struct ProfileDetailArtistCardBody: View {
    let artist: ArtistSummary
    private var layout = ProfileDetailLayout()

    init(artist: ArtistSummary) {
        self.artist = artist
    }

    var body: some View {
        VStack(spacing: Theme.Spacing.small) {
            CachedAsyncImage(url: artist.picUrl?.resizedImageURL(256), animated: false)
                .frame(width: layout.isCompact ? 80 : 100, height: layout.isCompact ? 80 : 100)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.artist, style: .continuous))
            Text(artist.name)
                .font(Theme.Typography.cardTitle)
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(width: layout.isCompact ? 80 : 100)
        .contentShape(Rectangle())
    }
}

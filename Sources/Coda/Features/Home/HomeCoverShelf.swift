import SwiftUI

/// Stable columns keep cards in place when another page is appended.
struct HomeCoverShelf<Item: Identifiable, Card: View>: View {
    let items: [Item]
    var loading = HorizontalPageLoading()
    var cardWidth: CGFloat = Theme.Layout.cardSize
    /// Cards stacked in each column.
    var rows = 2
    @ViewBuilder let card: (Item) -> Card

    var body: some View {
        HorizontalPagingScrollView(itemCount: items.count, resetKey: items.first?.id,
                                   loading: loading, paginatesLocally: false) { visibleCount in
            LazyHStack(alignment: .top, spacing: Theme.Spacing.component) {
                ForEach(0..<((visibleCount + rows - 1) / rows), id: \.self) { column in
                    VStack(alignment: .leading, spacing: Theme.Spacing.group) {
                        ForEach(column * rows..<min(column * rows + rows, visibleCount), id: \.self) { card(items[$0]) }
                    }
                }
            }
        } placeholder: {
            HorizontalCardLoadingColumn(rows: rows, width: cardWidth, cornerRadius: HomeLayout.coverCornerRadius)
        }
        .compatScrollClipDisabled()
    }
}

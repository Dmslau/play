import SwiftUI

/// Every aggregated platform's charts, one two-row cover shelf per platform.
struct ToplistsView: View {
    @EnvironmentObject private var account: AccountStore
    @Environment(\.openDestination) private var openDestination
    @ObservedObject private var aggregate = AggregateMode.shared
    @ObservedObject private var model = HomeViewModel.aggregateToplists

    var body: some View {
        let providers = aggregate.browsingProviders
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: HomeLayout.sectionSpacing) {
                ForEach(providers.filter { $0.supports(.toplists) }) { provider in
                    VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
                        AggregateSectionHeader(provider: provider, title: provider.name) {
                            openDestination(.providerToplists(provider))
                        }
                        content(of: provider, providers: providers)
                    }
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, Theme.Layout.contentInset)
        }
        .navigationTitle("排行榜")
        .panelRefresh(key: "aggregate-toplists:\(providers.map(\.rawValue).joined(separator: "|"))") { force in
            await model.loadToplists(of: providers, force: force)
        }
    }

    @ViewBuilder
    private func content(of provider: MusicProvider, providers: [MusicProvider]) -> some View {
        if let charts = model.toplistsByProvider[provider], !charts.isEmpty {
            HomeCoverShelf(items: charts, cardWidth: HomeLayout.coverSize) { toplist in
                NavigationLink(value: Destination.playlist(toplist.id)) {
                    ToplistCoverCard(toplist: toplist, size: HomeLayout.coverSize,
                                     cornerRadius: HomeLayout.coverCornerRadius)
                }
                .buttonStyle(.interactiveCard)
            }
        } else if model.failedToplistProviders.contains(provider) {
            ErrorStateView(message: String(localized: "网络连接失败")) {
                Task { await model.loadToplists(of: providers, force: true) }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        } else if model.toplistsByProvider[provider] == nil {
            ProgressView().frame(maxWidth: .infinity, minHeight: 120)
        } else {
            Text("暂无内容").foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 120)
        }
    }
}

/// A chart as a cover card, titled by its name and update schedule.
struct ToplistCoverCard: View {
    let toplist: ToplistItem
    var size: CGFloat = Theme.Layout.cardSize
    var cornerRadius: CGFloat = Theme.Radius.cover

    var body: some View {
        CoverCardBody(coverURL: toplist.coverImgUrl?.resizedImageURL(384), playlistID: toplist.id,
                      title: toplist.name, subtitle: toplist.updateFrequency,
                      size: size, cornerRadius: cornerRadius, reservesTitleSpace: true)
    }
}

/// All charts of one platform, opened from its shelf header on the charts page.
struct ProviderToplistsView: View {
    let provider: MusicProvider
    @ObservedObject private var aggregate = AggregateMode.shared
    @ObservedObject private var model = HomeViewModel.aggregateToplists

    var body: some View {
        let providers = aggregate.browsingProviders
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.component) {
                HStack(spacing: Theme.Spacing.control) {
                    PlatformMark(provider: provider, size: 32)
                    Text(provider.name).font(Theme.Typography.detailTitle).lineLimit(1)
                }
                if let charts = model.toplistsByProvider[provider], !charts.isEmpty {
                    CardGrid {
                        ForEach(charts) { toplist in
                            NavigationLink(value: Destination.playlist(toplist.id)) {
                                ToplistCoverCard(toplist: toplist)
                            }
                            .buttonStyle(.cardPress)
                        }
                    }
                } else if model.failedToplistProviders.contains(provider) {
                    ErrorStateView(message: String(localized: "网络连接失败")) {
                        Task { await model.loadToplists(of: providers, force: true) }
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 120)
                }
                PlayerClearanceSpacer()
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.top, Theme.Layout.contentInset)
        }
        .navigationTitle(provider.name)
        .panelRefresh(key: "aggregate-toplists:\(providers.map(\.rawValue).joined(separator: "|"))") { force in
            await model.loadToplists(of: providers, force: force)
        }
    }
}

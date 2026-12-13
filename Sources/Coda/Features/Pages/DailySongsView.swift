import SwiftUI

struct DailySongsView: View {
    @ObservedObject private var resource = SidebarResources.daily
    @State private var filter = ""
    @State private var sort: MusicLibrarySort = .original
    private var trackLayout = MusicLibraryTrackLayout()
    @State private var replacements: [Int: Track] = [:]
    private var tracks: [Track] { resource.value.map { replacements[$0.id] ?? $0 } }
    private var pageTitle: String { account.provider.dailySongsTitle }
    private var isLoading: Bool { resource.isLoading && resource.value.isEmpty }
    private var errorMessage: String? { resource.value.isEmpty ? resource.error : nil }

    @State private var searchFocused = false

    var phoneLayout = PhonePageLayout()
    private var usesPhoneHeader: Bool { phoneLayout.isEnabled }

    private let player = PlayerService.shared
    @EnvironmentObject private var account: AccountStore

    var body: some View {
        let displayed = isLoading || errorMessage != nil ? [] : sort.tracks(tracks, matching: filter)
        SongCollectionSplitPage {
            if isLoading {
                MusicLibraryHeaderSkeleton(showsSaveButton: false)
            } else {
                dailyHeader(displayed: displayed)
            }
        } content: {
            if isLoading {
                MusicLibraryLoadingView()
            } else if let errorMessage {
                ErrorStateView(message: errorMessage) { Task { await load() } }
                    .frame(minHeight: 300)
            } else if tracks.isEmpty {
                EmptyStateView(icon: "calendar.badge.clock", title: "暂无推荐歌曲",
                               subtitle: LocalizedStringKey(account.provider.descriptor.dailySongsRefreshNote
                                   .map { String(localized: "多听几首歌培养口味，\($0)") } ?? String(localized: "稍后刷新重试")))
                    .frame(minHeight: 300)
            } else if displayed.isEmpty {
                EmptyStateView(icon: "magnifyingglass", title: "没有匹配的歌曲",
                               subtitle: "试试其他歌名、歌手或专辑")
                    .frame(minHeight: 180)
            } else {
                MusicTrackPanel(
                    tracks: displayed,
                    source: .daily,
                    context: .daily,
                    recommendationContext: account.provider.supports(.recommendationFeedback) ? .daily : nil,
                    onRecommendationReduced: { rejected, replacement in
                        replacements[rejected.id] = replacement
                    }
                )
            }
        }
        .loadingCrossfade(isLoading)
        .phoneCoverFlow(title: pageTitle, tracks: errorMessage == nil ? tracks : [], isLoading: isLoading && errorMessage == nil,
                        cover: nil, source: .daily, context: .daily)
        // Applied to the content (not inside `.background`) so the artwork's
        // light/dark verdict also drives the foreground color scheme.
        .modifier(DetailArtworkBackground(artworkURL: tracks.first?.album.picUrl))
        .musicLibraryNavigationTitle(pageTitle,
                                     enabled: trackLayout.usesPanel)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        #endif
        .panelRefresh(key: "daily") { await load(force: $0, afresh: $0) }
        .safeAreaInset(edge: .top) {
            PanelRefreshFailure(message: tracks.isEmpty ? nil : resource.error) { Task { await load() } }
        }
        .onChange(of: account.offlineScope) { _ in replacements = [:] }
    }

    private func dailyHeader(displayed: [Track]) -> some View {
        PlaylistHeader(
            artworkURL: tracks.first?.album.picUrl,
            title: pageTitle,
            subtitle: account.provider.name,
            avatarURL: nil,
            metadataText: [String(localized: "\(tracks.count) 首歌曲"), account.provider.descriptor.dailySongsRefreshNote]
                .compactMap { $0 }.joined(separator: " · "),
            filter: $filter, searchFocused: $searchFocused,
            searchPlaceholder: String(localized: "在推荐中搜索")
        ) {
            PlaylistPrimaryActions(
                isSaved: false, canSave: false, canPlay: !displayed.isEmpty,
                isSaving: false, onToggleSaved: {},
                onPlayAll: { player.play(tracks: displayed, source: .daily, context: .daily) },
                showsSaveButton: false
            ) {
                Menu {
                    Menu {
                        Picker("排序方式", selection: $sort) {
                            ForEach(MusicLibrarySort.allCases, id: \.self) { order in
                                Text(LocalizedStringKey(order.rawValue)).tag(order)
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    } label: { Label("排序方式", systemImage: "arrow.up.arrow.down") }
                    DownloadCollectionButton(tracks: tracks, owner: "daily:\(SidebarResources.dailyPeriod())",
                                             name: pageTitle,
                                             enabled: !tracks.isEmpty && !isLoading,
                                             menuPresentation: true)
                } label: { PlaylistMoreLabel() }
                .accessibilityLabel("更多操作")
                .accessibilityIdentifier("dailyMoreActions")
            }
        }
    }

    private func load(force: Bool = true, afresh: Bool = false) async {
        let binding = MusicProviderContext.shared.authenticationKey
        await resource.load(lifetime: 86_400, key: SidebarResources.dailyPeriod(), force: force) {
            guard account.isLoggedIn else { throw ProviderRequestError.needLogin }
            return try await MusicLibrary.dailyRecommendSongs(afresh: afresh)
        }
        if afresh, !Task.isCancelled, resource.error == nil,
           binding == MusicProviderContext.shared.authenticationKey { replacements = [:] }
    }
}

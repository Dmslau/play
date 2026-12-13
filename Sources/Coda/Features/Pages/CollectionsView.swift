import SwiftUI

/// What the album wall and its Cover Flow share, so turning the phone keeps the place.
@MainActor
final class CollectionsPage: ObservableObject {
    static let shared = CollectionsPage()

    enum Tab: String, CaseIterable, Identifiable {
        case albums = "专辑"
        case artists = "歌手"

        var id: String { rawValue }
    }

    @Published var tab: Tab = .albums
    @Published var platform: MusicProvider?
    /// Not observed: it changes with every cover that passes.
    var focusedAlbum: String?

    /// A platform shows its own version of a merged result.
    func filtered<Item>(_ items: [CollectedItem<Item>]) -> [CollectedItem<Item>] {
        guard let platform else { return items }
        return items.filter { $0.providers.contains(platform) }
    }

    func version<Item>(of item: CollectedItem<Item>) -> Item {
        item.hits.first { $0.provider == platform }?.item ?? item.shown
    }

    func flowItems(_ albums: [CollectedItem<AlbumSummary>]) -> [CoverFlowItem] {
        filtered(albums).map { album in
            let item = version(of: album)
            let cover = item.picUrl?.isEmpty == false ? item.picUrl : album.shown.picUrl
            let count = item.size > 0 ? String(localized: "\(item.size) 首歌") : nil
            return CoverFlowItem(id: album.id, cover: cover, title: item.name,
                                 subtitle: [item.artistName, count].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "),
                                 providers: album.providers,
                                 target: .album([item.id] + album.hits.map(\.item.id).filter { $0 != item.id }, name: item.name))
        }
    }
}

/// 我的收藏 — the saved albums and followed artists of every platform.
struct CollectionsView: View {
    private var trackLayout = MusicLibraryTrackLayout()
    private var phoneLayout = PhonePageLayout()
    @State private var hasLoaded = false
    @ObservedObject private var page = CollectionsPage.shared
    @ObservedObject private var collections = AggregateCollections.shared
    @ObservedObject private var mode = AggregateMode.shared
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.openDestination) private var openDestination
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif

    private var isPhone: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }

    private var isLandscapePhone: Bool {
        #if os(iOS)
        isPhone && verticalSizeClass == .compact
        #else
        false
        #endif
    }

    private var albums: [CollectedItem<AlbumSummary>] { page.filtered(collections.albums) }
    private var artists: [CollectedItem<ArtistSummary>] { page.filtered(collections.artists) }
    private var isEmpty: Bool { collections.albums.isEmpty && collections.artists.isEmpty }
    private var isLoading: Bool { isEmpty && (!hasLoaded || !collections.loadingProviders.isEmpty) }

    var body: some View {
        wall
        .background(trackLayout.background)
        .musicLibraryNavigationTitle(String(localized: "我的收藏"), enabled: false)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear { dropMissingPlatform() }
        .onChange(of: mode.providers) { _ in dropMissingPlatform() }
        .panelRefresh(key: "collections:\(mode.providers.map { "\($0.rawValue)-\(mode.userID(of: $0) ?? "")" }.joined(separator: ","))") { force in
            await collections.refresh(force: force)
            hasLoaded = true
        }
    }

    private func dropMissingPlatform() {
        if let platform = page.platform, !mode.providers.contains(platform) { page.platform = nil }
    }

    // MARK: - Wall

    private var wall: some View {
        ScrollViewReader { scroll in
            ScenePreservingScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                    controls
                    content
                    failures
                    PlayerClearanceSpacer()
                }
                .padding(.top, Theme.Spacing.component)
            }
            .loadingCrossfade(isLoading)
            .contentCrossfade(on: page.tab)
            .onChange(of: isLandscapePhone) { landscape in
                if !landscape { reveal(scroll) }
            }
            .onChange(of: settings.wideCoverFlowEnabled) { enabled in
                if !enabled { reveal(scroll) }
            }
            .onAppear {
                if !isPhone { reveal(scroll) }
            }
        }
    }

    /// Back on the wall, the album the row stopped at is in sight.
    private func reveal(_ scroll: ScrollViewProxy) {
        guard page.tab == .albums, let id = page.focusedAlbum else { return }
        DispatchQueue.main.async { scroll.scrollTo(id, anchor: .center) }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.control) {
            HStack(spacing: Theme.Spacing.control) {
                Picker("收藏类型", selection: $page.tab) {
                    ForEach(CollectionsPage.Tab.allCases) { tab in
                        Text(LocalizedStringKey(tab.rawValue)).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 220)
                Spacer(minLength: 0)
                Text(page.tab == .albums ? "\(albums.count) 张专辑" : "\(artists.count) 位歌手")
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            if mode.providers.count > 1 { platformFilter }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private var platformFilter: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Spacing.small) {
                platformChip(nil)
                ForEach(mode.providers) { platformChip($0) }
            }
        }
        .compatScrollClipDisabled()
    }

    private func platformChip(_ provider: MusicProvider?) -> some View {
        let isSelected = page.platform == provider
        return Button { page.platform = provider } label: {
            HStack(spacing: 6) {
                if let provider { PlatformMark(provider: provider, size: 16).accessibilityHidden(true) }
                Text(provider.map { LocalizedStringKey($0.shortName) } ?? "全部")
            }
            .font(Theme.Typography.secondary.weight(isSelected ? .semibold : .regular))
            .foregroundStyle(isSelected ? Theme.accent : Color.primary)
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(Capsule().fill(isSelected ? Theme.accent.opacity(0.14) : Color.primary.opacity(0.06)))
            .contentShape(Capsule())
        }
        .buttonStyle(PressableButtonStyle(pressScale: 0.94))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private var content: some View {
        if isLoading {
            MusicLibraryCardLoadingView()
        } else {
            switch page.tab {
            case .albums:
                if albums.isEmpty {
                    if collections.failures.isEmpty {
                        EmptyStateView(icon: "square.stack", title: "还没有收藏专辑")
                            .frame(maxWidth: .infinity, minHeight: 300)
                    }
                } else {
                    albumWall
                }
            case .artists:
                if artists.isEmpty {
                    if collections.failures.isEmpty {
                        EmptyStateView(icon: "music.microphone", title: "还没有关注歌手")
                            .frame(maxWidth: .infinity, minHeight: 300)
                    }
                } else {
                    artistWall
                }
            }
        }
    }

    private var albumColumns: [GridItem] {
        phoneLayout.isEnabled
            ? [GridItem(.adaptive(minimum: 100), spacing: Theme.Spacing.control, alignment: .top)]
            : [GridItem(.adaptive(minimum: Theme.Layout.cardSize, maximum: Theme.Layout.cardSize),
                        spacing: Theme.Spacing.component, alignment: .top)]
    }

    private var albumWall: some View {
        LazyVGrid(columns: albumColumns, alignment: .leading, spacing: Theme.Spacing.component) {
            ForEach(albums) { album in
                let item = page.version(of: album)
                Button { open(album.id) } label: {
                    AlbumWallCard(album: item, fallbackCover: album.shown.picUrl, providers: album.providers,
                                  cornerRadius: phoneLayout.isEnabled ? 16 : Theme.Radius.cover)
                }
                .buttonStyle(.interactiveCard)
                .contextMenu {
                    versionMenu(album) { hit in
                        page.focusedAlbum = album.id
                        openDestination(.album(hit.item.id))
                    }
                }
                .accessibilityIdentifier("collectionAlbum-\(item.id)")
            }
        }
        .environment(\.flexibleCardWidth, phoneLayout.isEnabled)
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private var artistWall: some View {
        CardGrid(minWidth: 140, fixedColumnWidth: false) {
            ForEach(artists) { artist in
                let item = page.version(of: artist)
                Button { openDestination(.artist(item.id)) } label: {
                    VStack(spacing: Theme.Spacing.tight) {
                        ProfileDetailArtistCardBody(artist: item)
                        PlatformMarkRow(providers: artist.providers, size: 14)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.interactiveCard)
                .contextMenu { versionMenu(artist) { openDestination(.artist($0.item.id)) } }
                .accessibilityIdentifier("collectionArtist-\(item.id)")
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    @ViewBuilder
    private func versionMenu<Item>(_ item: CollectedItem<Item>,
                                   open: @escaping (AggregateSearch.Hit<Item>) -> Void) -> some View {
        if item.hits.count > 1 {
            ForEach(item.hits, id: \.provider) { hit in
                Button("在\(hit.provider.name)中查看") { open(hit) }
            }
        }
    }

    private var failures: some View {
        ForEach(collections.failures, id: \.provider) { failure in
            HStack(spacing: Theme.Spacing.small) {
                PlatformMark(provider: failure.provider, size: 20).foregroundStyle(.secondary)
                Text(failure.message).lineLimit(2).foregroundStyle(.secondary)
                Button("重试") { Task { await collections.load(failure.provider, force: true) } }
            }
            .font(Theme.Typography.secondary)
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    private func open(_ id: String) {
        guard let album = collections.albums.first(where: { $0.id == id }) else { return }
        page.focusedAlbum = id
        openDestination(.album(page.version(of: album).id))
    }
}

/// An album on the wall or on a shelf, marked with the platforms it is saved on.
struct AlbumWallCard: View {
    let album: AlbumSummary
    var fallbackCover: String?
    let providers: [MusicProvider]
    var cornerRadius: CGFloat = Theme.Radius.cover

    private var cover: String? { album.picUrl?.isEmpty == false ? album.picUrl : fallbackCover }

    var body: some View {
        CoverCardBody(coverURL: cover?.resizedImageURL(384), title: album.name, subtitle: album.artistName,
                      cornerRadius: cornerRadius)
            .overlay(alignment: .topLeading) { CoverPlatformMarks(providers: providers) }
    }
}

enum LibrarySection: Hashable {
    case createdPlaylists, subscribedPlaylists, albums, artists

    var title: String {
        switch self {
        case .createdPlaylists: return String(localized: "创建的歌单")
        case .subscribedPlaylists: return String(localized: "收藏的歌单")
        case .albums: return String(localized: "收藏的专辑")
        case .artists: return String(localized: "收藏的歌手")
        }
    }
}

struct LibrarySectionView: View {
    let section: LibrarySection
    @EnvironmentObject private var account: AccountStore
    @State private var isLoading = true

    private var playlists: [PlaylistSummary] {
        if section == .subscribedPlaylists { return account.subscribedPlaylists }
        guard let liked = account.likedSongsPlaylist else { return account.createdPlaylists }
        return [liked] + account.createdPlaylists.filter { $0.id != liked.id }
    }

    private var isEmpty: Bool {
        switch section {
        case .createdPlaylists, .subscribedPlaylists: return playlists.isEmpty
        case .albums: return account.likedAlbums.isEmpty
        case .artists: return account.likedArtists.isEmpty
        }
    }

    var body: some View {
        ScenePreservingScrollView {
            VStack(spacing: Theme.Spacing.section) {
                if isLoading && isEmpty {
                    MusicLibraryCardLoadingView()
                } else if let error = account.sublistsError, isEmpty,
                          section == .albums || section == .artists {
                    ErrorStateView(message: error) { Task { await refresh(force: true) } }
                } else if isEmpty {
                    EmptyStateView(icon: "square.stack", title: "暂无内容")
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else {
                    CardGrid {
                        switch section {
                        case .createdPlaylists, .subscribedPlaylists:
                            ForEach(playlists) { playlist in
                                NavigationLink(value: Destination.playlist(playlist.id)) {
                                    PlaylistCoverCard(playlist: playlist, badge: account.provider,
                                                      badgeLabel: String(localized: "\(playlist.trackCount) 首"))
                                }.buttonStyle(.interactiveCard)
                            }
                        case .albums:
                            ForEach(account.likedAlbums) { album in
                                NavigationLink(value: Destination.album(album.id)) {
                                    CoverCardBody(coverURL: album.picUrl?.resizedImageURL(384),
                                                  title: album.name, subtitle: album.artistName)
                                }.buttonStyle(.interactiveCard)
                            }
                        case .artists:
                            ForEach(account.likedArtists) { artist in
                                NavigationLink(value: Destination.artist(artist.id)) {
                                    ProfileDetailArtistCardBody(artist: artist)
                                }.buttonStyle(.interactiveCard)
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
                PlayerClearanceSpacer()
            }.padding(.top, Theme.Spacing.component)
        }
        .loadingCrossfade(isLoading && isEmpty)
        .navigationTitle(section == .createdPlaylists ? account.provider.playlistSectionTitle : section.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .panelRefresh(key: "library-section:\(section):\(account.authenticatedAccountID.map(String.init) ?? "guest")") {
            await refresh(force: $0)
        }
    }

    private func refresh(force: Bool) async {
        isLoading = true
        defer { isLoading = false }
        switch section {
        case .createdPlaylists, .subscribedPlaylists: await account.refreshLibrary(force: force)
        case .albums, .artists: await account.refreshSublists(force: force)
        }
    }
}

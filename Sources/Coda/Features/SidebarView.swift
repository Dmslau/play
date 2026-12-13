import SwiftUI

enum SidebarLayout {
    static let outerInset: CGFloat = 8
    static let rowInset: CGFloat = 16
    static let rowPadding: CGFloat = 12
    static let contentInset = rowInset + rowPadding
    static let hitSize: CGFloat = 44
}

struct SidebarView: View {
    @Binding var selection: SidebarItem
    var onSearchSelected: () -> Void = {}

    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var accountManager = MusicAccountManager.shared
    @ObservedObject private var aggregateMode = AggregateMode.shared
    @ScaledMetric(relativeTo: .headline) private var identityTextSize: CGFloat = 14
    @ScaledMetric(relativeTo: .title2) private var sectionTextSize: CGFloat = 20
    @State private var newPlaylistProvider: MusicProvider?
    @State private var newPlaylistName = ""
    @State private var showAccountSwitcher = false
    @State private var isHoveringIdentity = false
    @State private var gearTurns: Double = 0
    @Namespace private var selectionHighlight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    private var sections: some View {
        Group {
            SidebarSection {
                row(.home, title: "推荐", icon: "house.fill")
                // One 探索 entry, as in the tab bar: search with the 精选 shelves under it.
                row(.search, title: "探索", icon: "safari.fill")
                row(.account, title: "音乐库", icon: NavigationSymbol.library)
            } header: {
                sectionTitle("音乐")
            }

            if !aggregateMode.hasLibrary {
                SidebarSection {
                    row(.downloaded, title: "我的下载", icon: NavigationSymbol.downloads)
                    row(.recents, title: "最近播放", icon: "clock.fill")
                    if aggregateMode.hasCloud {
                        row(.cloud, title: "音乐云盘", icon: "icloud.fill")
                    }
                } header: {
                    sectionTitle("我的")
                }
            }
            if aggregateMode.hasLibrary {
                SidebarSection {
                    // Every platform's liked songs together; each list stays in its platform below.
                    if aggregateMode.providers.contains(where: { $0.descriptor.likedSongsAlwaysAvailable || aggregateMode.likedPlaylist(of: $0) != nil }) {
                        row(.likedSongs, title: "我喜欢的音乐", icon: "heart.fill")
                    }
                    row(.recents, title: "最近播放", icon: "clock.fill")
                    if aggregateMode.providers.contains(where: { $0.supports(.collectionAlbums) || $0.supports(.collectionArtists) }) {
                        row(.collections, title: "我的收藏", icon: "star.fill")
                    }
                    if aggregateMode.hasCloud {
                        row(.cloud, title: "音乐云盘", icon: "icloud.fill")
                    }
                    row(.downloaded, title: "我的下载", icon: NavigationSymbol.downloads)
                } header: {
                    sectionTitle("我的")
                }

                ForEach(aggregateMode.providers) { provider in
                    let playlists = sidebarPlaylists(of: provider)
                    if !playlists.isEmpty || provider.supports(.playlistCreation) {
                        SidebarSection {
                            ForEach(playlists) { entry in
                                playlistRow(entry).transition(playlistTransition)
                            }
                        } header: {
                            platformHeader(provider)
                        }
                        .modifier(PlaylistEditAnimation(ids: playlists.map(\.id), owner: libraryOwner))
                    }
                }
            }
        }
    }

    private struct PlaylistEntry: Identifiable {
        let playlist: PlaylistSummary
        let provider: MusicProvider
        var id: String { "\(provider.rawValue):\(playlist.id)" }
    }

    /// One platform's playlists in the library page's order, its 「我喜欢」 first.
    private func sidebarPlaylists(of provider: MusicProvider) -> [PlaylistEntry] {
        let likedID = provider == account.provider ? account.likedSongsPlaylist?.id : nil
        return aggregateMode.orderedPlaylists(of: provider, likedID: likedID)
            .map { PlaylistEntry(playlist: $0, provider: provider) }
    }

    private func platformHeader(_ provider: MusicProvider) -> some View {
        HStack(spacing: 8) {
            PlatformMark(provider: provider, size: 20)
            Text(provider.name)
                .font(.system(size: sectionTextSize, weight: .bold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 4)
            if provider.supports(.playlistCreation) {
                Button {
                    newPlaylistProvider = provider
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: SidebarLayout.hitSize, height: SidebarLayout.hitSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("新建歌单")
                .accessibilityLabel("新建歌单")
            }
        }
        .frame(minHeight: SidebarLayout.hitSize)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isHeader)
    }

    /// Whose library the sidebar shows; playlist edits animate only within one owner.
    private var libraryOwner: String { "\(aggregateMode.providers.map(\.rawValue).joined(separator: ","))|\(accountManager.currentID ?? "guest")" }

    private var playlistTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                platformMenu
                Spacer(minLength: 0)
                settingsButton
            }
            .padding(.leading, SidebarLayout.contentInset)
            .padding(.trailing, SidebarLayout.rowInset)
            .frame(minHeight: 56)
            .padding(.top, 8)

            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 24) {
                    sections
                }
                // The selection highlight slides between rows (matchedGeometryEffect in SidebarRowStyle).
                .animation(reduceMotion ? nil : AppAnimation.snappy, value: selection)
                .padding(.horizontal, SidebarLayout.rowInset)
                .padding(.top, 4)
                .padding(.bottom, 16)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(maxHeight: .infinity)
        .tint(Theme.accent)
#if os(macOS)
        // Unlike .hidden, .never also applies when a mouse is connected.
        .scrollIndicators(.never)
#endif
        .panelRefresh(key: "sidebar-library") { await account.refreshLibrary(force: $0) }
        .alert("新建歌单", isPresented: Binding(get: { newPlaylistProvider != nil },
                                             set: { if !$0 { newPlaylistProvider = nil } }),
               presenting: newPlaylistProvider) { provider in
            TextField("歌单名称", text: $newPlaylistName)
            Button("创建") {
                let name = newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
                newPlaylistName = ""
                guard !name.isEmpty else { return }
                Task {
                    do {
                        try await MusicProviderContext.scope(provider) {
                            try await MusicLibrary.createPlaylist(name: name, isPrivate: false)
                        }
                        ToastCenter.shared.show(String(localized: "歌单已创建"))
                        // The current platform's lists live on the account; the others on the aggregate.
                        if provider == account.provider {
                            await account.refreshLibrary(force: true)
                        } else {
                            await aggregateMode.refresh(force: true)
                        }
                    } catch is CancellationError {
                    } catch {
                        ToastCenter.shared.show(error.localizedDescription)
                    }
                }
            }
            Button("取消", role: .cancel) { newPlaylistName = "" }
        } message: { provider in
            Text(provider.name)
        }
    }

    /// Opens the list of accounts to enable or disable.
    /// A popover rather than a Menu, so entries can show avatars and status dots.
    private var platformMenu: some View {
        Button { showAccountSwitcher = true } label: {
            ZStack(alignment: .leading) {
                identityRow
            }
                .frame(minHeight: SidebarLayout.hitSize)
                .contentShape(Rectangle())
                .accessibilityElement(children: .ignore)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(reduceMotion ? nil : AppAnimation.quick) { isHoveringIdentity = hovering }
        }
        .disabled(accountManager.isSwitching)
        .accessibilityLabel("管理启用的账号")
        .accessibilityValue(Text("Coda，\(platformCount)"))
        .accessibilityIdentifier("sidebarPlatformMenu")
        .popover(isPresented: $showAccountSwitcher, arrowEdge: .bottom) { accountSwitcher }
        .task(id: "\(accountManager.currentID ?? "guest")|\(currentAccount?.credentials.hashValue ?? 0)") {
            try? accountManager.rememberCurrent()
            if let current = currentAccount { await accountManager.refreshStatus(of: current) }
        }
    }

    private var accountSwitcher: some View {
        AccountSwitcherPopover()
    }

    private func toggle(_ item: MusicAccount) {
        Task {
            do { try await aggregateMode.toggle(item) } catch { ToastCenter.shared.show(error.localizedDescription) }
        }
    }

    private var currentAccount: MusicAccount? {
        guard let id = accountManager.currentID else { return nil }
        return accountManager.accounts.first { $0.id == id }
    }

    private var platformCount: String {
        let count = aggregateMode.browsingProviders.count
        return count == 0 ? String(localized: "未启用平台") : String(localized: "\(count) 个平台")
    }

    /// The app's icon and name, then how many platforms are enabled.
    private var identityRow: some View {
        HStack(spacing: 10) {
            AppIconImage(cornerRadius: 9)
                .frame(width: 40, height: 40)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: "Coda")
                        .font(.system(size: identityTextSize, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if accountManager.isSwitching { ProgressView().controlSize(.mini).frame(height: 12) }
                    // Same arrow and hover nudge as the main content's section headers.
                    DisclosureChevron()
                        .rotationEffect(.degrees(showAccountSwitcher ? 90 : 0))
                        .offset(x: isHoveringIdentity && !showAccountSwitcher ? 2 : 0)
                        .animation(reduceMotion ? nil : AppAnimation.snappy, value: showAccountSwitcher)
                }
                Text(platformCount)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var settingsButton: some View {
        Button {
            selection = .settings
            if !reduceMotion { gearTurns += 1 }
        } label: { settingsIcon }
        .buttonStyle(SidebarSettingsButtonStyle())
        .tint(Theme.accent)
        .accessibilityLabel("设置")
        .accessibilityIdentifier("sidebarSettingsButton")
    }

    private var settingsIcon: some View {
        Image(systemName: "gearshape")
            .font(.system(size: 16))
            // Half a turn lands the symmetric gear back on its resting outline.
            .rotationEffect(.degrees(gearTurns * 180))
            .animation(.spring(response: 0.55, dampingFraction: 0.8), value: gearTurns)
            .frame(width: SidebarLayout.hitSize, height: 56)
            .contentShape(Rectangle())
    }

    private func sectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.system(size: sectionTextSize, weight: .bold))
            .foregroundStyle(.primary)
            .accessibilityAddTraits(.isHeader)
    }

    private func row(_ item: SidebarItem, title: LocalizedStringKey, icon: String) -> some View {
        SidebarRow(title: Text(title), iconSize: 22, isSelected: selection == item, highlight: selectionHighlight) {
            selection = item
            if item == .search { onSearchSelected() }
        } icon: {
            // Matches the phone tab bar: monochrome at rest, accent when selected.
            NavigationIcon(name: icon)
                .foregroundStyle(selection == item ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.primary))
        }
    }

    private func playlistRow(_ entry: PlaylistEntry) -> some View {
        let playlist = entry.playlist
        let provider = entry.provider
        let iconSize: CGFloat = 24
        return SidebarRow(title: Text(playlist.name), iconSize: iconSize, isSelected: selection == .playlist(playlist.id), highlight: selectionHighlight) {
            selection = .playlist(playlist.id)
        } icon: {
            PlaylistArtwork(playlist: playlist, pixelSize: 64, animated: false)
                .frame(width: iconSize, height: iconSize)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .contextMenu {
            Button("播放") {
                Task {
                    if let detail = try? await MusicLibrary.playlistDetail(id: playlist.id) {
                        await playPlaylist(detail)
                    }
                }
            }
            Divider()
            if aggregateMode.isCreated(playlist, on: provider), provider.supports(.playlistDeletion), !playlist.isLikedSongsList {
                Button("删除歌单", role: .destructive) {
                    Task {
                        do {
                            try await MusicLibrary.deletePlaylist(id: playlist.id)
                            if selection == .playlist(playlist.id) { selection = .home }
                            await account.refreshLibrary()
                        } catch { ToastCenter.shared.show("删除失败：\(error.localizedDescription)") }
                    }
                }
            } else if !aggregateMode.isCreated(playlist, on: provider), provider.supports(.playlistSubscriptions) {
                Button("取消收藏") {
                    Task {
                        do {
                            try await MusicLibrary.subscribePlaylist(id: playlist.id, subscribe: false)
                            await account.refreshLibrary()
                        } catch { ToastCenter.shared.show("取消收藏失败：\(error.localizedDescription)") }
                    }
                }
            }
        }
    }

    private func playPlaylist(_ detail: PlaylistDetailPage) async {
        var tracks = detail.playlist.tracks
        if tracks.count < detail.playlist.trackCount {
            let ids = detail.playlist.trackIds.map(\.id)
            if let full = try? await MusicLibrary.songDetails(ids: Array(ids.prefix(1000))) {
                tracks = full.songs
            }
        }
        PlayerService.shared.play(tracks: tracks, source: .playlist(detail.playlist.id))
    }

}

private struct SidebarSettingsButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.tint)
            .background {
                Circle()
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.08 : 0))
                    .frame(width: SidebarLayout.hitSize, height: SidebarLayout.hitSize)
            }
    }
}

private struct SidebarSection<Content: View, Header: View>: View {
    @ViewBuilder var content: () -> Content
    @ViewBuilder var header: () -> Header

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header()
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .padding(.horizontal, SidebarLayout.rowPadding)
            VStack(spacing: 2, content: content)
        }
    }
}

private struct SidebarRow<Icon: View>: View {
    let title: Text
    let iconSize: CGFloat
    let isSelected: Bool
    let highlight: Namespace.ID
    let action: () -> Void
    @ViewBuilder var icon: () -> Icon

    @ScaledMetric(relativeTo: .body) private var textSize: CGFloat = 16
    @ScaledMetric(relativeTo: .body) private var iconScale: CGFloat = 1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var iconBounce: CGFloat = 1
    @State private var bounceTask: Task<Void, Never>?

    var body: some View {
        Button {
            bounceIcon()
            action()
        } label: {
            HStack(spacing: SidebarLayout.rowPadding) {
                icon()
                    .frame(width: iconSize * iconScale, height: iconSize * iconScale)
                    .scaleEffect(iconBounce)
                    .accessibilityHidden(true)
                title
                    .font(.system(size: textSize))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, SidebarLayout.rowPadding)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: SidebarLayout.hitSize, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(SidebarRowStyle(isSelected: isSelected, isHovered: isHovered, highlight: highlight, reduceMotion: reduceMotion))
        // Pointer hover on Mac and on iPad with a trackpad or mouse.
        .onHover { hovering in
            withAnimation(reduceMotion ? nil : AppAnimation.quick) { isHovered = hovering }
        }
        .onDisappear { bounceTask?.cancel(); iconBounce = 1 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// One pop on tap only; selection changes from elsewhere never bounce.
    private func bounceIcon() {
        guard !reduceMotion else { return }
        bounceTask?.cancel()
        bounceTask = Task { @MainActor in
            withAnimation(.easeOut(duration: 0.1)) { iconBounce = 1.15 }
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { iconBounce = 1; return }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.5)) { iconBounce = 1 }
        }
    }
}

private struct SidebarRowStyle: ButtonStyle {
    let isSelected: Bool
    let isHovered: Bool
    let highlight: Namespace.ID
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        configuration.label
            .background {
                ZStack {
                    if isSelected {
                        // One highlight shared by all rows, so it slides to the new selection.
                        shape.fill(Color.primary.opacity(0.10))
                            .matchedGeometryEffect(id: "sidebarSelection", in: highlight)
                    }
                    shape.fill(Color.primary.opacity(configuration.isPressed ? 0.08 : isHovered && !isSelected ? 0.05 : 0))
                }
            }
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(reduceMotion ? nil : AppAnimation.snappy, value: configuration.isPressed)
    }
}

/// Animates small playlist edits (create, delete, unsubscribe) only, so a first
/// load or an account switch does not slide every row in.
private struct PlaylistEditAnimation<ID: Hashable>: ViewModifier {
    let ids: [ID]
    let owner: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var previous: (owner: String, ids: [ID])?

    func body(content: Content) -> some View {
        content
            .animation(isEdit ? (reduceMotion ? AppAnimation.quick : AppAnimation.standard) : nil, value: ids)
            .onAppear { previous = (owner, ids) }
            .onChange(of: ids) { previous = (owner, $0) }
    }

    private var isEdit: Bool {
        guard let previous, previous.owner == owner else { return false }
        return (1...2).contains(Set(previous.ids).symmetricDifference(ids).count)
    }
}

struct AccountDetailsView: View {
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var aggregate = AggregateMode.shared
    @Environment(\.openLogin) private var openLogin
    @Environment(\.openDestination) private var openDestination
    private var layout = ProfileDetailLayout()
    @State private var detailRefresh = PanelRefreshGate()
    @State private var recordsRefresh = PanelRefreshGate()
    @State private var displayedAccount: String?
    @State private var displayedRecordsKey = ""
    @State private var statisticsRevision = 0
    @State private var week = true
    /// The period of a platform with its own ranking periods (`PlatformRankingPeriods`).
    @State private var rankPeriod = 2
    @State private var records: [PlayRecordItem] = []
    @State private var isLoadingRecords = false
    @State private var recordError: String?
    @State private var detail: ProfileStatistics?
    @State private var detailFailed = false

    private let rankingOnly: Bool

    init(rankingOnly: Bool = false) { self.rankingOnly = rankingOnly }

    var body: some View {
        Group {
            if rankingOnly ? account.profile != nil : aggregate.hasLibrary {
                ProfileDetailPage(artworkBackdropURL: rankingOnly ? account.profile?.avatarUrl : libraryEntries.first?.avatarURL,
                                  usesArtworkBackdrop: true) {
                    if !rankingOnly {
                        libraryHeader
                            .padding(.horizontal, layout.contentInset)
                            .padding(.top, Theme.Spacing.component)
                            .accessibilityIdentifier("accountPageHeader")
                    }
                    if rankingOnly, account.provider.supports(.playRanking) {
                        rankingHeader.padding(.horizontal, layout.contentInset)
                        rankingSongs
                    }
                    if !rankingOnly {
                        AggregateLibrarySections(sectionSpacing: layout.sectionSpacing)
                    }
                    PlayerClearanceSpacer()
                }
                .id(rankingOnly ? account.profile.map { String($0.userId) } : libraryEntries.map(\.provider.rawValue).joined())
                .accessibilityIdentifier("accountProfileScroll")
            } else {
                #if os(iOS)
                ProfileDetailPage(usesArtworkBackdrop: true) {
                    PlaylistDetailHero(artworkURL: nil, title: String(localized: "音乐库"),
                                           subtitle: String(localized: "登录 Coda"), avatarURL: nil,
                                           metadataText: String(localized: "同步我喜欢的音乐、歌单与收藏"),
                                           circularArtwork: true, showsAvatar: false) {
                        profileActions
                    }
                    PlayerClearanceSpacer()
                }
                #else
                VStack(spacing: Theme.Spacing.section) {
                    Label(account.hasAuthCookie ? "启用账号后查看账户信息" : "登录后查看账户信息", systemImage: "person.crop.circle")
                        .foregroundStyle(.secondary)
                    if account.hasAuthCookie {
                        Button("前往设置启用账号") { openDestination(.sidebar(.settings)) }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button("登录 Coda", action: openLogin.callAsFunction)
                            .buttonStyle(.borderedProminent)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                #endif
            }
        }
        #if os(macOS)
        .navigationTitle("音乐库")
        #else
        .navigationTitle(rankingOnly ? "播放排行" : "")
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onReceive(NotificationCenter.default.publisher(for: .panelDataChanged)) { _ in
            // Playback reports invalidate statistics even inside their normal cache lifetime.
            statisticsRevision += 1
        }
        .panelRefresh(key: "account:\(week):\(rankPeriod):\(account.libraryRevision):\(statisticsRevision)") { force in
            if displayedAccount != MusicProviderContext.shared.authenticationKey {
                displayedAccount = MusicProviderContext.shared.authenticationKey
                detail = nil; records = []; detailFailed = false
                detailRefresh.invalidate(); recordsRefresh.invalidate()
            }
            async let profile: Void = loadDetail(force: force)
            async let ranking: Void = loadRecords(force: force)
            await account.refreshLibrary(force: force)
            await account.refreshSublists(force: force)
            _ = await (profile, ranking)
        }
    }

    private var libraryEntries: [LibraryAccountEntry] { LibraryAccountEntry.enabled }

    /// Every enabled account side by side, in the user's platform order.
    private var libraryHeader: some View {
        LibraryAccountHeader(
            entries: libraryEntries,
            hasCloud: aggregate.hasCloud,
            onLogin: openLogin.callAsFunction,
            onCloud: { openDestination(.cloud) },
            onRecents: { openDestination(.recents) },
            onDownloads: { openDestination(.downloaded) },
            extras: libraryExtras
        )
    }

    private var libraryExtras: [LibraryShortcut] {
        var extras: [LibraryShortcut] = []
        if aggregate.providers.contains(where: { $0.supports(.collectionAlbums) || $0.supports(.collectionArtists) }) {
            extras.append(LibraryShortcut(title: String(localized: "我的收藏"), icon: "star") { openDestination(.collections) })
        }
        if aggregate.providers.contains(where: { $0.supports(.playRanking) }) {
            extras.append(LibraryShortcut(title: String(localized: "播放排行"), icon: "chart.bar") { openDestination(.playRanking) })
        }
        extras.append(LibraryShortcut(title: String(localized: "听歌报告"), icon: "chart.pie") { openDestination(.listeningReport) })
        return extras
    }

    private var profileActions: some View {
        let hasProfile = account.profile != nil
        return PlaylistPrimaryActions(
            isSaved: false, canSave: hasProfile && aggregate.hasCloud,
            canPlay: !hasProfile || (account.provider.supports(.playRanking) ? !records.isEmpty && !isLoadingRecords : account.likedSongsPlaylist != nil),
            isSaving: false,
            onToggleSaved: { openDestination(.cloud) },
            onPlayAll: {
                if !hasProfile { openLogin() }
                else if account.provider.supports(.playRanking) { playRecords() }
                else if let liked = account.likedSongsPlaylist { openDestination(.playlist(liked.id)) }
            },
            leadingIcon: "icloud.fill",
            primaryTitle: hasProfile ? (account.provider.supports(.playRanking) ? "播放排行" : "我喜欢的音乐") : "登录",
            primaryIcon: hasProfile ? "play.fill" : "person.crop.circle",
            showsSaveButton: hasProfile && aggregate.hasCloud,
            saveAccessibilityLabel: String(localized: "云盘"),
            saveAccessibilityIdentifier: "accountCloud"
        ) {
            Menu {
                Button { openDestination(.recents) } label: {
                    Label("最近播放", systemImage: "clock")
                }
                if hasProfile && (account.provider.supports(.collectionAlbums) || account.provider.supports(.collectionArtists)) {
                    Button { openDestination(.collections) } label: {
                        Label("我的收藏", systemImage: "star")
                    }
                }
                Button { openDestination(.downloaded) } label: { Label("下载", systemImage: "arrow.down.circle") }
                Button { openDestination(.listeningReport) } label: { Label("听歌报告", systemImage: "chart.pie") }
            } label: { PlaylistMoreLabel() }
            .accessibilityLabel("账户选项")
            .accessibilityIdentifier("accountMoreActions")
        }
    }

    private var usesVerticalRanking: Bool {
        #if os(iOS)
        rankingOnly || UIDevice.current.userInterfaceIdiom == .phone
        #else
        rankingOnly
        #endif
    }

    private func accountModuleAction(_ destination: Destination) -> (() -> Void)? {
        #if os(iOS)
        guard UIDevice.current.userInterfaceIdiom == .pad, !rankingOnly else { return nil }
        return { openDestination(destination) }
        #else
        return nil
        #endif
    }

    private var rankingHeader: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Spacing.component) {
                SectionHeader(title: "听歌排行", action: accountModuleAction(.playRanking))
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                rankingPeriodPicker
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.control) {
                SectionHeader(title: "听歌排行", action: accountModuleAction(.playRanking))
                rankingPeriodPicker
            }
        }
    }

    /// A platform's own ranking periods; a plugin platform without any has none.
    private var ownRankingPeriods: (any PlatformRankingPeriods)? {
        (account.provider.platform as? any PlatformRankingPeriods).flatMap { $0.rankingPeriods.isEmpty ? nil : $0 }
    }

    @ViewBuilder
    private var rankingPeriodPicker: some View {
        if let ranking = ownRankingPeriods {
            Picker("排行时间", selection: $rankPeriod) {
                ForEach(ranking.rankingPeriods, id: \.value) { period in
                    Text(period.title).tag(period.value)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 180)
        } else {
            Picker("排行时间", selection: $week) {
                Text("最近一周").tag(true)
                Text("全部时间").tag(false)
            }
            .pickerStyle(.segmented)
            .frame(width: 180)
        }
    }

    /// Fades between periods and between the spinner and the loaded ranking.
    private var rankingSongs: some View {
        rankingSongsContent
            .contentCrossfade(on: "\(week)|\(rankPeriod)|\(isLoadingRecords)|\(recordError != nil)|\(records.isEmpty)")
    }

    @ViewBuilder
    private var rankingSongsContent: some View {
        if isLoadingRecords {
            ProgressView("正在加载排行")
                .frame(maxWidth: .infinity, minHeight: 220)
        } else if let recordError {
            ErrorStateView(message: recordError) { Task { await loadRecords() } }
                .frame(maxWidth: .infinity, minHeight: 220)
        } else if records.isEmpty {
            EmptyStateView(icon: "chart.bar.xaxis", title: "暂无听歌排行")
                .frame(maxWidth: .infinity, minHeight: 220)
        } else {
            let playCounts = Dictionary(records.map { ($0.song.id, $0.playCount) },
                                        uniquingKeysWith: { first, _ in first })
            MusicTrackPanel(tracks: records.map(\.song), scrollsHorizontally: !usesVerticalRanking,
                            context: .recents, showsRowSeparators: false, trailingText: { track in
                playCounts[track.id].map { String(localized: "\($0) 次") }
            })
            .accessibilityIdentifier("accountRankingScroll")
        }
    }

    @MainActor
    private func loadDetail(force: Bool = true) async {
        guard account.provider.supports(.profileStatistics), let uid = account.authenticatedAccountID else { return }
        guard let ticket = detailRefresh.begin(key: "\(uid):\(SidebarResources.playbackRevision):\(statisticsRevision)", lifetime: 60, force: force) else { return }
        var success = false
        defer { detailRefresh.finish(ticket, success: success) }
        do {
            let fetched = try await MusicLibrary.profileStatistics(uid: uid)
            guard detailRefresh.accepts(ticket), account.authenticatedAccountID == uid else { return }
            detail = fetched
            detailFailed = false
            success = true
        } catch {
            guard detailRefresh.accepts(ticket), account.authenticatedAccountID == uid else { return }
            detailFailed = true
        }
    }

    private func playRecords(startAt track: Track? = nil) {
        PlayerService.shared.play(tracks: records.map(\.song), source: .none,
                                  startAt: track, context: .recents)
    }

    @MainActor
    private func loadRecords(force: Bool = true) async {
        guard account.provider.supports(.playRanking), account.isLoggedIn, let uid = account.profile?.userId else {
            isLoadingRecords = false
            return
        }
        let requestedWeek = week
        let period = rankPeriod
        let binding = MusicProviderContext.shared.authenticationKey
        let key = "\(binding ?? "guest"):\(uid):\(week):\(period)"
        guard let ticket = recordsRefresh.begin(key: "\(key):\(SidebarResources.playbackRevision):\(statisticsRevision)", lifetime: 300, force: force) else { return }
        if displayedRecordsKey != key { records = []; displayedRecordsKey = key }
        recordError = nil
        isLoadingRecords = records.isEmpty
        var success = false
        defer {
            if recordsRefresh.isCurrent(ticket) { isLoadingRecords = false }
            recordsRefresh.finish(ticket, success: success)
        }
        do {
            let ranking = ownRankingPeriods
            let fetched = try await (ranking != nil ? ranking!.listeningRank(period: period)
                : MusicLibrary.playRecords(uid: uid, week: requestedWeek))
            guard recordsRefresh.accepts(ticket), MusicProviderContext.shared.authenticationKey == binding, week == requestedWeek, rankPeriod == period else { return }
            records = fetched
            success = true
            isLoadingRecords = false
        } catch {
            guard recordsRefresh.accepts(ticket), MusicProviderContext.shared.authenticationKey == binding, week == requestedWeek, rankPeriod == period else { return }
            recordError = "听歌排行加载失败，请重试"
            isLoadingRecords = false
        }
    }
}

/// Shared account/platform toggle list presented from the floating switcher pill (or sidebar).
struct AccountSwitcherPopover: View {
    @ObservedObject private var accountManager = MusicAccountManager.shared
    @ObservedObject private var aggregateMode = AggregateMode.shared

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                // In the order set in account management; platforms without an
                // account are browsed as a guest, and signing in lives in settings.
                ForEach(AccountCardEntry.all) { entry in
                    switch entry {
                    case .account(let item):
                        switcherRow(AccountCardIdentity(item), isOn: aggregateMode.isUsing(item)) { toggle(item) }
                    case .guest(let provider):
                        switcherRow(.guest(provider), isOn: aggregateMode.isUsingGuest(provider)) {
                            aggregateMode.toggleGuest(provider)
                        }
                    }
                }
            }
            .padding(12)
        }
        .frame(width: 300)
        .frame(maxHeight: 460)
        .fixedSize(horizontal: false, vertical: true)
        .tint(Theme.accent)
        .task { await accountManager.refreshMemberships() }
        .modifier(PopoverOnCompact())
    }

    private func switcherRow(_ identity: AccountCardIdentity, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            SwitcherCard(identity: identity, isOn: isOn)
        }
        .buttonStyle(SwitcherCardButtonStyle())
        .disabled(accountManager.isSwitching)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(identity.accessibilityText)
        .accessibilityAddTraits(isOn ? [.isSelected] : [])
    }

    private func toggle(_ item: MusicAccount) {
        Task {
            do { try await aggregateMode.toggle(item) } catch { ToastCenter.shared.show(error.localizedDescription) }
        }
    }
}

/// Compact floating glass capsule in the top-left of Mac/iPad wide windows for switching platforms.
struct AccountSwitcherGlassPill: View {
    @ObservedObject private var accountManager = MusicAccountManager.shared
    @ObservedObject private var aggregateMode = AggregateMode.shared
    @State private var showPopover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var height: CGFloat { FloatingGlassCircleButton.defaultDiameter }

    private var currentAccount: MusicAccount? {
        guard let id = accountManager.currentID else { return nil }
        return accountManager.accounts.first { $0.id == id }
    }

    private var platformCount: String {
        let count = aggregateMode.browsingProviders.count
        return count == 0 ? String(localized: "未启用平台") : String(localized: "\(count) 个平台")
    }

    var body: some View {
        Button { showPopover = true } label: {
            HStack(spacing: 8) {
                AppIconImage(cornerRadius: 6)
                    .frame(width: height - 14, height: height - 14)
                    .accessibilityHidden(true)
                Text(platformCount)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if accountManager.isSwitching {
                    ProgressView().controlSize(.mini).frame(width: 12, height: 12)
                } else {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(showPopover ? 180 : 0))
                        .animation(reduceMotion ? nil : AppAnimation.snappy, value: showPopover)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 12)
            .frame(height: height)
            .modifier(FloatingGlassSurface(shape: Capsule(), interactive: true))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .blocksTouchPassThrough(in: Capsule())
        .disabled(accountManager.isSwitching)
        .accessibilityLabel("管理启用的账号")
        .accessibilityValue(Text("Coda，\(platformCount)"))
        .accessibilityIdentifier("sidebarPlatformMenu")
        .popover(isPresented: $showPopover, arrowEdge: .bottom) { AccountSwitcherPopover() }
        .task(id: "\(accountManager.currentID ?? "guest")|\(currentAccount?.credentials.hashValue ?? 0)") {
            try? accountManager.rememberCurrent()
            if let current = currentAccount { await accountManager.refreshStatus(of: current) }
        }
    }
}

/// Keeps the account switcher a popover in compact widths (iPad Slide Over/Split View).
private struct PopoverOnCompact: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 16.4, *) { content.presentationCompactAdaptation(.popover) } else { content }
        #else
        content
        #endif
    }
}

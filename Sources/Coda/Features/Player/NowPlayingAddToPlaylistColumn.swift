import SwiftUI

/// Uses the same right-hand viewport as comments and the playback queue.
struct NowPlayingAddToPlaylistColumn: View {
    let track: Track
    let onClose: () -> Void

    var body: some View {
        AddToPlaylistContent(track: track, isPlayerPanel: true, onClose: onClose)
            .accessibilityIdentifier("nowPlayingAddToPlaylist")
    }
}

/// Shared by detail-page sheets and the player's responsive side panel.
struct AddToPlaylistContent: View {
    let track: Track
    var isPlayerPanel = false
    let onClose: () -> Void
    @EnvironmentObject private var account: AccountStore
    @Environment(\.nowPlayingFlushPanelEdges) private var flushPanelEdges
    @State private var query = ""
    @State private var newName = ""
    /// The platform a new playlist is being named for, chosen from the plus menu.
    @State private var createPlatform: MusicProvider?
    #if os(macOS)
    @State private var showsCreateMenu = false
    #endif
    @FocusState private var isNameFocused: Bool
    @State private var isSaving = false
    @State private var included: Set<Int> = []
    /// The same recording on each other platform, found by a strict search.
    @State private var matches: [MusicProvider: Track] = [:]
    /// Platforms whose search found no acceptable match.
    @State private var unmatched: Set<MusicProvider> = []
    @ObservedObject private var mode = AggregateMode.shared

    private var foreground: Color { isPlayerPanel ? .white : .primary }
    private var secondaryForeground: Color { isPlayerPanel ? .white.opacity(0.6) : .secondary }
    private var separator: Color { isPlayerPanel ? .white.opacity(0.08) : .primary.opacity(0.08) }

    /// The song's own platform. Other platforms receive their own copy of
    /// the song, matched by title, artist and duration.
    private var provider: MusicProvider { account.provider(for: track) }

    /// Every signed-in platform that can save songs, the song's own first.
    private var platforms: [MusicProvider] {
        let all = mode.providers.filter { $0.supportsFavoriteChanges || $0.supports(.playlistTrackAddition) }
        return all.filter { $0 == provider } + all.filter { $0 != provider }
    }

    private var showsPlatformHeaders: Bool { platforms.count > 1 || platforms.first != provider }

    private func playlists(on platform: MusicProvider) -> [PlaylistSummary] {
        guard platform.supports(.playlistTrackAddition) else { return [] }
        return account.createdPlaylists(on: platform).filter {
            query.isEmpty || $0.name.localizedStandardContains(query)
        }
    }

    private func likedPlaylist(on platform: MusicProvider) -> PlaylistSummary? {
        mode.likedPlaylist(of: platform)
    }

    private func likedName(on platform: MusicProvider) -> String {
        likedPlaylist(on: platform)?.name ?? String(localized: "我喜欢的音乐")
    }

    private func showsLikedRow(on platform: MusicProvider) -> Bool {
        platform.supportsFavoriteChanges
            && (query.isEmpty || likedName(on: platform).localizedStandardContains(query))
    }

    /// Signed-in platforms that can create a playlist and add the song to it.
    private var creationPlatforms: [MusicProvider] {
        platforms.filter { $0.supports(.playlistCreation) && $0.supports(.playlistTrackAddition) }
    }

    /// Reloads membership when an account or another platform's library arrives.
    private var membershipKey: String {
        let lists = platforms.map { "\($0.rawValue):\(account.createdPlaylists(on: $0).count)" }
        return "\(String(describing: account.authenticatedAccountID))|" + lists.joined(separator: ",")
    }

    /// The song's ID on a platform, once known.
    private func targetID(on platform: MusicProvider) -> Int? {
        platform == provider ? track.id : matches[platform]?.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
            HStack {
                Text("收藏到歌单")
                    .font(Theme.Typography.sectionTitle.weight(.bold))
                Spacer()
                createMenu
                Button {
                    isNameFocused = false
                    onClose()
                } label: {
                    actionIcon("PlaylistClose", size: 22)
                        .frame(width: 36, height: 36)
                        .modifier(PlaylistControlSurface(isPlayerPanel: isPlayerPanel,
                            playerFill: .white.opacity(0.08), shape: Circle(), interactive: true))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PlaylistCreationButtonStyle())
                .accessibilityLabel("关闭收藏到歌单")
                .disabled(isSaving)
            }

            HStack(spacing: Theme.Spacing.control) {
                Image(systemName: "magnifyingglass")
                TextField("搜索歌单", text: $query)
                    .textFieldStyle(.plain)
                    #if os(iOS)
                    .submitLabel(.search)
                    #endif
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("清除搜索")
                }
            }
            .foregroundStyle(secondaryForeground)
            .padding(Theme.Spacing.control)
            .modifier(PlaylistControlSurface(isPlayerPanel: isPlayerPanel,
                playerFill: .black.opacity(0.18), shape: Capsule()))

            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let createPlatform {
                        creationEditor(on: createPlatform)
                        Divider().overlay(separator)
                    }
                    if platforms.isEmpty {
                        Text("登录音乐平台后即可收藏歌曲")
                            .foregroundStyle(secondaryForeground)
                            .frame(maxWidth: .infinity, minHeight: 100)
                    }
                    ForEach(platforms, id: \.self) { platform in
                        platformSection(platform)
                    }
                }
            }
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
        }
        .buttonStyle(.plain)
        .foregroundStyle(foreground)
        .padding(.horizontal, isPlayerPanel && flushPanelEdges ? 0 : Theme.Layout.contentInset)
        .padding(.top, isPlayerPanel && flushPanelEdges ? 0 : Theme.Spacing.component)
        .padding(.bottom, isPlayerPanel && flushPanelEdges ? 0 : Theme.Spacing.small)
        #if os(iOS)
        .modifier(PlayerPanelKeyboardInset(enabled: isPlayerPanel))
        #endif
        .disabled(isSaving)
        .overlay { if isSaving { ProgressView().tint(foreground) } }
        .task(id: membershipKey) { await loadMembership() }
        .onDisappear { isNameFocused = false }
    }

    @ViewBuilder
    private func platformSection(_ platform: MusicProvider) -> some View {
        let lists = playlists(on: platform)
        let showsLiked = showsLikedRow(on: platform)
        if showsPlatformHeaders && (query.isEmpty || showsLiked || !lists.isEmpty) {
            platformHeader(platform)
        }
        if showsLiked {
            likedRow(on: platform)
            Divider().overlay(separator)
        }
        ForEach(lists) { playlist in
            playlistRow(playlist, on: platform)
            Divider().overlay(separator)
        }
        if query.isEmpty && lists.isEmpty && platform.supports(.playlistTrackAddition) && !showsPlatformHeaders {
            Text("还没有创建歌单")
                .foregroundStyle(secondaryForeground)
                .frame(maxWidth: .infinity, minHeight: 100)
        }
    }

    private func platformHeader(_ platform: MusicProvider) -> some View {
        HStack(spacing: Theme.Spacing.tight) {
            Text(platform.name)
                .font(Theme.Typography.secondary.weight(.semibold))
                .foregroundStyle(foreground)
            if platform != provider {
                Text(unmatched.contains(platform) ? "未找到这首歌"
                     : matches[platform] == nil ? "正在匹配这首歌…" : "已匹配到同一首歌")
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(secondaryForeground)
            }
        }
        .padding(.top, Theme.Spacing.component)
        .padding(.bottom, Theme.Spacing.tight)
        .accessibilityAddTraits(.isHeader)
    }

    /// The plus beside close: pick a signed-in platform, then name the playlist.
    /// The plus beside close: pick a signed-in platform, then name the playlist.
    @ViewBuilder
    private var createMenu: some View {
        #if os(macOS)
        // A borderless Menu drops the label's circle; a button with a popover
        // keeps the same look as close.
        Button { showsCreateMenu.toggle() } label: { createMenuLabel }
            .buttonStyle(PlaylistCreationButtonStyle())
            .popover(isPresented: $showsCreateMenu, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(creationPlatforms, id: \.self) { platform in
                        Button(platform.name) {
                            showsCreateMenu = false
                            beginCreating(on: platform)
                        }
                    }
                }
                .padding(8)
                .frame(minWidth: 160)
                .buttonStyle(LyricsMoreMenuRowStyle())
            }
            .disabled(isSaving || creationPlatforms.isEmpty)
            .accessibilityLabel("新建歌单并收藏")
            .accessibilityIdentifier("createPlaylistMenu")
        #else
        Menu {
            ForEach(creationPlatforms, id: \.self) { platform in
                Button(platform.name) { beginCreating(on: platform) }
            }
        } label: { createMenuLabel }
            .disabled(isSaving || creationPlatforms.isEmpty)
            .accessibilityLabel("新建歌单并收藏")
            .accessibilityIdentifier("createPlaylistMenu")
        #endif
    }

    private var createMenuLabel: some View {
        Image(systemName: "plus")
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(foreground)
            .frame(width: 36, height: 36)
            .modifier(PlaylistControlSurface(isPlayerPanel: isPlayerPanel,
                playerFill: .white.opacity(0.08), shape: Circle(), interactive: true))
            .frame(width: 44, height: 44)
            // Legacy glass ignores hits; keep the whole circle tappable by finger.
            .contentShape(Rectangle())
    }

    private func beginCreating(on platform: MusicProvider) {
        newName = ""
        createPlatform = platform
        isNameFocused = true
    }

    private func creationEditor(on platform: MusicProvider) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
            Text("在\(platform.name)新建歌单")
                .font(Theme.Typography.secondary.weight(.semibold))
                .foregroundStyle(secondaryForeground)
            HStack(spacing: Theme.Spacing.component) {
                TextField("歌单名称", text: $newName)
                    .foregroundStyle(foreground)
                    .tint(foreground)
                    .font(Theme.Typography.body.weight(.semibold))
                    .textFieldStyle(.plain)
                    .focused($isNameFocused)
                    #if os(iOS)
                    .submitLabel(.done)
                    #endif
                    .onSubmit { save() }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .accessibilityIdentifier("newPlaylistName")
                    .onAppear { isNameFocused = true }
                Button {
                    isNameFocused = false
                    createPlatform = nil
                    newName = ""
                } label: {
                    actionIcon("PlaylistClose", size: 24)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("取消新建歌单")
                Button { save() } label: {
                    actionIcon("PlaylistConfirm", size: 24)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("创建并收藏")
                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .buttonStyle(PlaylistCreationButtonStyle())
        }
        .padding(.vertical, Theme.Spacing.control)
    }

    // PlainButtonStyle fades disabled labels on iPadOS 16. Keep all creation
    // actions on the same accent while the empty-name guard disables submission.
    private struct PlaylistCreationButtonStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .foregroundStyle(Theme.accent)
                .opacity(configuration.isPressed ? 0.65 : 1)
        }
    }

    private func actionIcon(_ name: String, size: CGFloat) -> some View {
        Image(name)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .foregroundStyle(foreground)
    }

    /// Tapping toggles 「我喜欢」, the same as the old heart button did.
    private func likedRow(on platform: MusicProvider) -> some View {
        let contains = targetID(on: platform).map { account.isLiked($0) } ?? false
        let liked = likedPlaylist(on: platform)
        return Button { toggleLiked(on: platform) } label: {
            row(name: likedName(on: platform),
                detail: liked.map { "\($0.trackCount) 首" } ?? String(localized: "红心歌曲"),
                contains: contains) {
                if let liked {
                    PlaylistArtwork(playlist: liked, pixelSize: 120, animated: false)
                } else {
                    Image(systemName: "heart.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Theme.accent)
                }
            }
        }
        .accessibilityIdentifier("collectLikedPlaylist-\(platform.rawValue)")
        .accessibilityValue(contains ? "已包含这首歌" : "未收藏")
    }

    private func playlistRow(_ playlist: PlaylistSummary, on platform: MusicProvider) -> some View {
        let contains = included.contains(playlist.id)
        return Button {
            if contains {
                remove(from: playlist, on: platform)
            } else {
                save(to: playlist, on: platform)
            }
        } label: {
            row(name: playlist.name, detail: "\(playlist.trackCount) 首", contains: contains) {
                PlaylistArtwork(playlist: playlist, pixelSize: 120, animated: false)
            }
        }
        .accessibilityValue(contains ? "已包含这首歌" : "未收藏")
    }

    private func row<Artwork: View>(name: String, detail: String, contains: Bool,
                                    @ViewBuilder artwork: () -> Artwork) -> some View {
        HStack(spacing: Theme.Spacing.component) {
            artwork()
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                Text(name).font(Theme.Typography.body.weight(.semibold))
                Text(detail + (contains ? " · 已包含这首歌" : ""))
                    .font(Theme.Typography.secondary).foregroundStyle(secondaryForeground)
            }
            .lineLimit(1)
            Spacer(minLength: 4)
            if contains {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 25, weight: .regular))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 44, height: 44)
            }
        }
        .padding(.vertical, Theme.Spacing.control)
        .contentShape(Rectangle())
    }

    /// The song as the platform knows it; searches that platform once.
    private func target(on platform: MusicProvider) async -> Track? {
        if platform == provider { return track }
        if let match = matches[platform] { return match }
        let query = AudioSourceQuery(track: track)
        let songs = try? await MusicProviderContext.scope(platform) {
            try await MusicLibrary.search(query.keyword, type: .songs,
                                        limit: AudioSourceTrackMatcher.candidateLimit).songs
        }
        guard !Task.isCancelled else { return nil }
        let match = AudioSourceTrackMatcher.best(query, in: (songs ?? []).map {
            AudioSourceCandidate(title: $0.name, artist: $0.artistNames, album: $0.album.name,
                             durationMS: $0.durationMS, payload: $0)
        })
        if let match {
            matches[platform] = match
            unmatched.remove(platform)
        } else if songs != nil {
            unmatched.insert(platform)
        }
        return match
    }

    /// Runs a change against the platform's copy of the song.
    private func perform(on platform: MusicProvider, _ change: @escaping @MainActor (Track) async -> Void) {
        guard !isSaving else { return }
        guard account.isLoggedIn(on: platform) else {
            ToastCenter.shared.show("登录后即可收藏歌曲")
            return
        }
        isNameFocused = false
        isSaving = true
        Task { @MainActor in
            defer { isSaving = false }
            guard let target = await target(on: platform) else {
                ToastCenter.shared.show("未在\(platform.name)找到这首歌")
                return
            }
            await change(target)
        }
    }

    private func toggleLiked(on platform: MusicProvider) {
        let name = likedName(on: platform)
        perform(on: platform) { target in
            let wasLiked = account.isLiked(target.id)
            await account.toggleLike(trackID: target.id)
            // toggleLike reports its own failures; only confirm a real change.
            guard account.isLiked(target.id) != wasLiked else { return }
            ToastCenter.shared.show(wasLiked ? "已从「\(name)」中移除" : "已收藏到「\(name)」")
            onClose()
        }
    }

    private func remove(from playlist: PlaylistSummary, on platform: MusicProvider) {
        guard platform.supports(.playlistChanges) else {
            ToastCenter.shared.show("歌单已包含这首歌")
            onClose()
            return
        }
        perform(on: platform) { target in
            do {
                try await MusicLibrary.playlistTracks(op: "del", playlistID: playlist.id, trackIDs: [target.id])
                included.remove(playlist.id)
                ToastCenter.shared.show("已从「\(playlist.name)」中移除")
                onClose()
                await account.refreshLibrary()
            } catch {
                ToastCenter.shared.show("移除失败：\(error.localizedDescription)")
            }
        }
    }

    /// Checks each platform's playlists for the song, its own platform first.
    private func loadMembership() async {
        included = []
        let scope = account.offlineScope
        for platform in platforms {
            guard !Task.isCancelled, account.offlineScope == scope else { return }
            let lists = account.createdPlaylists(on: platform)
            guard platform == provider || platform.supportsFavoriteChanges || !lists.isEmpty,
                  let target = await target(on: platform) else { continue }
            guard platform.supports(.playlistTrackAddition) else { continue }
            for playlist in lists {
                guard !Task.isCancelled, account.offlineScope == scope else { return }
                if let scope, let snapshot = await PlaylistSnapshotStore.shared.load(id: playlist.id, scope: scope),
                   snapshot.detail.trackIds.contains(where: { $0.id == target.id }) {
                    included.insert(playlist.id)
                }
                if let detail = try? await MusicLibrary.playlistDetail(id: playlist.id).playlist {
                    guard !Task.isCancelled, account.offlineScope == scope else { return }
                    if detail.trackIds.contains(where: { $0.id == target.id }) { included.insert(playlist.id) }
                    else { included.remove(playlist.id) }
                }
            }
        }
    }

    private func save(to playlist: PlaylistSummary? = nil, on platform: MusicProvider? = nil) {
        guard let platform = platform ?? createPlatform else { return }
        let name = playlist?.name ?? newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            ToastCenter.shared.show("请输入歌单名称")
            return
        }
        perform(on: platform) { target in
            do {
                let id: Int
                if let playlist { id = playlist.id }
                else {
                    guard let created = try await MusicProviderContext.scope(platform, {
                        try await MusicLibrary.createPlaylist(name: name, isPrivate: false)
                    }) else {
                        ToastCenter.shared.show("收藏失败：未能创建歌单")
                        return
                    }
                    id = created
                }
                try await MusicLibrary.playlistTracks(op: "add", playlistID: id, trackIDs: [target.id])
                ToastCenter.shared.show("已收藏到「\(name)」")
                onClose()
                await account.refreshLibrary()
            } catch {
                ToastCenter.shared.show("收藏失败：\(error.localizedDescription)")
                await account.refreshLibrary()
            }
        }
    }
}


/// Player controls retain their original fills over the artwork backdrop.
/// Standalone sheets use the app's shared glass surfaces.
private struct PlaylistControlSurface<S: Shape>: ViewModifier {
    let isPlayerPanel: Bool
    let playerFill: Color
    let shape: S
    var interactive = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if isPlayerPanel {
            content.background(playerFill, in: shape)
        } else {
            content.compatGlass(interactive: interactive, in: shape)
        }
    }
}

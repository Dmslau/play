import Combine
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 最近播放

/// What this device played on every platform, beside each platform's own history.
struct RecentsView: View {
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var mode = AggregateMode.shared
    @State private var selection: MusicProvider?

    private var providers: [MusicProvider] { mode.providers.filter { $0.supports(.recentPlays) } }

    var body: some View {
        // A platform switched off meanwhile falls back to this device's history.
        let provider = selection.flatMap { providers.contains($0) ? $0 : nil }
        let userID = provider.flatMap { mode.userID(of: $0) } ?? ""
        RecentsList(provider: provider, userID: userID, providers: providers, selection: $selection,
                    resource: SidebarResources.recents(provider ?? account.provider, userID: userID))
    }
}

private struct RecentsList: View {
    /// Nil for the songs played on this device.
    let provider: MusicProvider?
    let userID: String
    let providers: [MusicProvider]
    @Binding var selection: MusicProvider?
    @ObservedObject var resource: PanelResource<[RecentSongPlayRecord]>
    @ObservedObject private var local = LocalPlaybackHistory.shared
    @State private var filter = ""
    @State private var sort: MusicLibrarySort = .original
    @State private var confirmsClear = false
    private var trackLayout = MusicLibraryTrackLayout()
    private let player = PlayerService.shared

    init(provider: MusicProvider?, userID: String, providers: [MusicProvider], selection: Binding<MusicProvider?>,
         resource: PanelResource<[RecentSongPlayRecord]>) {
        self.provider = provider
        self.userID = userID
        self.providers = providers
        _selection = selection
        self.resource = resource
    }

    private var records: [RecentSongPlayRecord] { provider == nil ? local.records : resource.value }
    private var isLoading: Bool { provider == nil ? !local.isLoaded : resource.isLoading }
    private var error: String? { provider == nil ? nil : resource.error }

    private var displayedRecords: [RecentSongPlayRecord] {
        let ids = Dictionary(sort.tracks(records.map(\.song), matching: filter).enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        return records.filter { ids[$0.song.id] != nil }.sorted { ids[$0.song.id]! < ids[$1.song.id]! }
    }

    /// Marks each song with its platform where several are listed together.
    private var platforms: [Int: [AggregateSearch.Hit<Track>]] {
        guard provider == nil else { return [:] }
        return Dictionary(records.map { ($0.song.id, [.init(provider: $0.song.provider, item: $0.song)]) },
                          uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        let displayed = displayedRecords
        SongCollectionSplitPage {
            // A platform still loading keeps its header, so another can be chosen.
            if provider == nil && isLoading && records.isEmpty {
                MusicLibraryHeaderSkeleton(showsSaveButton: false)
            } else {
                MusicLibraryHeader(title: String(localized: "最近播放"), icon: "clock.fill",
                                   tracks: records.map(\.song),
                                   subtitle: provider?.name ?? String(localized: "本地"),
                                   filter: $filter, sort: $sort,
                                   historySource: $selection, historyProviders: providers,
                                   clear: provider == nil && !records.isEmpty ? { confirmsClear = true } : nil) {
                    player.play(tracks: displayed.map(\.song), source: .none, context: .recents)
                }
            }
        } content: {
            if isLoading && records.isEmpty {
                MusicLibraryLoadingView()
            } else if error != nil && records.isEmpty {
                VStack(spacing: Theme.Spacing.control) {
                    EmptyStateView(icon: "wifi.exclamationmark", title: "最近播放加载失败")
                    Button("重试") { Task { await load() } }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, minHeight: 300)
            } else if records.isEmpty {
                EmptyStateView(icon: "clock", title: "暂无播放记录")
                    .frame(minHeight: 300)
            } else if displayed.isEmpty {
                EmptyStateView(icon: "magnifyingglass", title: "没有匹配的歌曲",
                               subtitle: "试试其他歌名、歌手或专辑")
                    .frame(minHeight: 180)
            } else {
                MusicTrackPanel(
                    tracks: displayed.map(\.song),
                    rowIDs: displayed.map(\.id),
                    context: .recents,
                    showsLikeButton: false
                )
            }
        }
        .environment(\.trackVersions, platforms)
        .phoneCoverFlow(title: String(localized: "最近播放"), tracks: displayed.map(\.song), isLoading: isLoading && error == nil, cover: nil,
                        source: .none, context: .recents)
        .loadingCrossfade(isLoading && records.isEmpty)
        .musicLibraryArtworkBackground(records.first?.song.album.picUrl)
        .musicLibraryNavigationTitle(String(localized: "最近播放"), enabled: trackLayout.usesPanel)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .panelRefresh(key: "recents:\(provider?.rawValue ?? "local"):\(userID)") { await load(force: $0) }
        .alert("清空本地播放记录？", isPresented: $confirmsClear) {
            Button("清空", role: .destructive) { local.clear() }
            Button("取消", role: .cancel) {}
        } message: { Text("各音乐平台账号中的播放记录不受影响。") }
        .safeAreaInset(edge: .top) {
            PanelRefreshFailure(message: records.isEmpty ? nil : error) { Task { await load() } }
        }
    }

    private func load(force: Bool = true) async {
        guard let provider else { return await local.load() }
        await resource.load(lifetime: 60, force: force) {
            try await MusicProviderContext.scope(provider) {
                try await MusicLibrary.recentSongs(limit: provider.descriptor.recentPlaysLimit)
            }
        }
    }
}

// MARK: - 音乐云盘

/// Each platform's cloud drive, or every drive listed together.
struct CloudView: View {
    @ObservedObject private var mode = AggregateMode.shared
    /// Nil lists every platform's cloud.
    @State private var selection: MusicProvider?

    private var providers: [MusicProvider] { mode.providers.filter { $0.supports(.cloud) } }

    var body: some View {
        // A platform switched off meanwhile falls back to every cloud.
        let provider = selection.flatMap { providers.contains($0) ? $0 : nil }
        let drives = (provider.map { [$0] } ?? providers).map { provider in
            let userID = mode.userID(of: provider) ?? ""
            return CloudDrive(provider: provider, userID: userID,
                              resource: SidebarResources.cloud(provider, userID: userID))
        }
        CloudList(provider: provider, providers: providers, selection: $selection, drives: drives)
    }
}

@MainActor
private struct CloudDrive {
    let provider: MusicProvider
    let userID: String
    let resource: PanelResource<CloudPage?>
    var items: [CloudSongItem] { resource.value?.data ?? [] }
}

private struct CloudList: View {
    /// Nil when every drive is listed.
    let provider: MusicProvider?
    let providers: [MusicProvider]
    @Binding var selection: MusicProvider?
    let drives: [CloudDrive]

    @State private var revision = 0
    @StateObject private var filePicker = FilePicker()
    @State private var uploadingProvider: MusicProvider?
    @State private var pendingDeletion: Track?
    @State private var showsDeleteConfirmation = false
    @State private var deletingIDs: Set<Int> = []
    @State private var operationError: String?
    @State private var filter = ""
    @State private var sort: MusicLibrarySort = .original
    private var trackLayout = MusicLibraryTrackLayout()
    private let player = PlayerService.shared

    init(provider: MusicProvider?, providers: [MusicProvider], selection: Binding<MusicProvider?>, drives: [CloudDrive]) {
        self.provider = provider
        self.providers = providers
        _selection = selection
        self.drives = drives
    }

    private var isUploading: Bool { uploadingProvider != nil }
    private var uploadTargets: [MusicProvider] { drives.map(\.provider).filter { $0.supports(.cloudChanges) } }
    private var tracks: [Track] { drives.flatMap { $0.items.compactMap(\.simpleSong) } }
    private var isEmpty: Bool { drives.allSatisfy { $0.items.isEmpty } }
    private var isLoading: Bool { drives.contains { $0.resource.isLoading } }

    /// Errors of the drives that did load nothing, named by platform when several are listed.
    private var error: String? {
        let failures = drives.compactMap { drive -> String? in
            guard let error = drive.resource.error else { return nil }
            return provider == nil && drives.count > 1 ? "\(drive.provider.name)：\(error)" : error
        }
        return failures.isEmpty ? nil : failures.joined(separator: "\n")
    }

    private var subtitle: String {
        guard let provider else { return String(localized: "全部云盘") }
        guard let response = drives.first?.resource.value, let size = response.size,
              let max = response.maxSize, max > 0 else { return provider.name }
        let used = String(format: "%.1f", Double(size) / 1_073_741_824)
        let total = String(format: "%.0f", Double(max) / 1_073_741_824)
        return "\(provider.name) · " + String(localized: "已使用 \(used) GB / \(total) GB")
    }

    /// Marks each song with its platform where several are listed together.
    private var platforms: [Int: [AggregateSearch.Hit<Track>]] {
        guard provider == nil, drives.count > 1 else { return [:] }
        return Dictionary(tracks.map { ($0.id, [.init(provider: $0.provider, item: $0)]) },
                          uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        let _ = revision
        let tracks = tracks
        let displayed = sort.tracks(tracks, matching: filter)
        SongCollectionSplitPage {
            // A drive still loading keeps its header, so another can be chosen.
            if provider == nil && isLoading && isEmpty {
                MusicLibraryHeaderSkeleton(showsSaveButton: false)
            } else {
                MusicLibraryHeader(title: String(localized: "音乐云盘"), icon: "icloud.fill",
                                   tracks: tracks, subtitle: subtitle, filter: $filter, sort: $sort,
                                   uploadTargets: uploadTargets, upload: { pickUploads(to: $0) },
                                   isUploading: isUploading,
                                   historySource: $selection, historyProviders: providers,
                                   historyAll: (String(localized: "全部云盘"), "icloud.fill",
                                                String(localized: "云盘来源"), "cloudSourceMenu")) {
                    player.play(tracks: displayed, source: .cloud, context: .cloud)
                }
            }
        } content: {
            if drives.isEmpty {
                EmptyStateView(icon: "icloud", title: "暂无可用的云盘",
                               subtitle: "登录网易云音乐、QQ音乐或酷狗音乐后，可在这里查看云盘")
                    .frame(minHeight: 300)
            } else if isLoading && isEmpty {
                MusicLibraryLoadingView()
            } else if let error, isEmpty {
                ErrorStateView(message: error) { Task { await load() } }
            } else if isEmpty {
                EmptyStateView(icon: "icloud", title: "云盘还没有歌曲",
                               subtitle: uploadTargets.isEmpty ? "在音乐平台客户端上传后，可在这里刷新查看" : "在更多操作中上传，将本地音乐添加到云盘")
                    .frame(minHeight: 300)
            } else if displayed.isEmpty && !tracks.isEmpty {
                EmptyStateView(icon: "magnifyingglass", title: "没有匹配的歌曲",
                               subtitle: "试试其他歌名、歌手或专辑")
                    .frame(minHeight: 180)
            } else if !displayed.isEmpty {
                MusicTrackPanel(
                    tracks: displayed,
                    source: .cloud,
                    context: .cloud,
                    showsLikeButton: false,
                    onDeleteFromCloud: uploadTargets.isEmpty ? nil : { track in
                        guard deletingIDs.isEmpty, track.provider.supports(.cloudChanges) else { return }
                        pendingDeletion = track
                        showsDeleteConfirmation = true
                    }
                )
            }
            ForEach(drives.filter { $0.provider.descriptor.listsUnmatchedCloudFiles }, id: \.userID) { drive in
                ForEach(drive.items.filter { $0.simpleSong == nil }) { item in
                    HStack {
                        Label(item.songName ?? String(localized: "云盘文件"), systemImage: "doc")
                        Spacer()
                        Text("未匹配曲库").foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .padding(.vertical, Theme.Spacing.control)
                }
            }
        }
        .environment(\.trackVersions, platforms)
        .onReceive(Publishers.MergeMany(drives.map { $0.resource.objectWillChange })) { _ in revision &+= 1 }
        .phoneCoverFlow(title: String(localized: "音乐云盘"), tracks: displayed, isLoading: isLoading, cover: nil, source: .cloud, context: .cloud)
        .loadingCrossfade(isLoading && isEmpty)
        .musicLibraryArtworkBackground(tracks.first?.album.picUrl)
        .musicLibraryNavigationTitle(String(localized: "音乐云盘"), enabled: trackLayout.usesPanel)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .filePickerHost(filePicker)
        .alert("从云盘中删除？", isPresented: $showsDeleteConfirmation, presenting: pendingDeletion) { track in
            Button("删除", role: .destructive) { Task { await delete(track) } }
            Button("取消", role: .cancel) { pendingDeletion = nil }
        } message: { track in
            Text("将从云盘中删除「\(track.name)」，此操作无法撤销。")
        }
        .alert("云盘操作失败", isPresented: Binding(get: { operationError != nil }, set: { if !$0 { operationError = nil } })) {
            Button("好", role: .cancel) { operationError = nil }
        } message: { Text(operationError ?? "") }
        .overlay(alignment: .bottom) {
            if let uploadingProvider {
                HStack(spacing: Theme.Spacing.control) {
                    ProgressView().controlSize(.small)
                    Text("正在上传音乐到\(uploadingProvider.name)，请保持应用打开…").font(Theme.Typography.caption)
                }
                .padding().background(.regularMaterial, in: Capsule())
                .padding(.bottom, 90)
            }
        }
        .panelRefresh(key: "cloud:" + drives.map { "\($0.provider.rawValue):\($0.userID)" }.joined(separator: ",")) {
            await load(force: $0)
        }
        .safeAreaInset(edge: .top) {
            PanelRefreshFailure(message: isEmpty ? nil : error) { Task { await load() } }
        }
    }

    /// The login a cloud write belongs to; results for another login are dropped.
    private func session(_ provider: MusicProvider) -> String? {
        guard let userID = AggregateMode.shared.userID(of: provider) else { return nil }
        if let fingerprint = provider.descriptor.sessionFingerprint { return fingerprint().map { "\(userID):\($0)" } }
        return "\(provider.rawValue):\(userID)"
    }

    /// Audio stays security-scoped (not copied): uploads can be large and are
    /// read while the upload runs.
    private func pickUploads(to target: MusicProvider) {
        guard !isUploading else { return }
        filePicker.present([.audio], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                guard !urls.isEmpty, !isUploading else { return }
                uploadingProvider = target
                Task { await upload(urls, to: target) }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { operationError = error.localizedDescription }
            }
        }
    }

    private func upload(_ urls: [URL], to target: MusicProvider) async {
        defer { uploadingProvider = nil }
        guard target.supports(.cloudChanges) else { return }
        guard let authentication = session(target) else {
            operationError = ProviderRequestError.needLogin.localizedDescription
            return
        }
        var completed = 0
        var failures: [String] = []
        for url in urls {
            guard authentication == session(target) else { break }
            do {
                try await MusicProviderContext.scope(target) { try await MusicLibrary.uploadToCloud(fileAt: url) }
                completed += 1
            } catch is CancellationError {
                break
            } catch {
                failures.append("\(url.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        guard authentication == session(target) else { return }
        if completed > 0 {
            if let drive = drives.first(where: { $0.provider == target }) { await load(drive) }
            ToastCenter.shared.show(String(localized: "已上传 \(completed) 首歌曲"))
        }
        if !failures.isEmpty { operationError = failures.joined(separator: "\n") }
    }

    private func delete(_ track: Track) async {
        let owner = track.provider
        guard owner.supports(.cloudChanges), let drive = drives.first(where: { $0.provider == owner }) else { return }
        // Cloud songId may differ from the matched catalogue track ID.
        guard let item = drive.items.first(where: { $0.simpleSong?.id == track.id }), item.songId != 0,
              deletingIDs.insert(item.songId).inserted else { return }
        defer { deletingIDs.remove(item.songId); pendingDeletion = nil }
        let authentication = session(owner)
        do {
            try await MusicProviderContext.scope(owner) {
                try await MusicLibrary.deleteFromCloud(track, cloudSongID: item.songId)
            }
            guard authentication == session(owner) else { return }
            await load(drive)
            ToastCenter.shared.show(String(localized: "已从云盘中删除"))
        } catch is CancellationError {
            return
        } catch {
            guard authentication == session(owner) else { return }
            operationError = error.localizedDescription
        }
    }

    private func load(force: Bool = true) async {
        await withTaskGroup(of: Void.self) { group in
            for drive in drives {
                group.addTask { @MainActor in await load(drive, force: force) }
            }
        }
    }

    private func load(_ drive: CloudDrive, force: Bool = true) async {
        await drive.resource.load(lifetime: 300, force: force) {
            try await MusicProviderContext.scope(drive.provider) { try await MusicLibrary.cloudSongs() }
        }
    }
}

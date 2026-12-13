import Combine
import SwiftUI

extension AggregateMode {
    /// A platform's 「我喜欢」 list, if it has loaded.
    func likedPlaylist(of provider: MusicProvider) -> PlaylistSummary? {
        let account = AccountStore.shared
        if provider == account.provider { return account.likedSongsPlaylist }
        return libraries[provider]?.playlists.first(where: \.isLikedSongsList)
    }
}

/// Keeps one loader per 「我喜欢」 list, so switching platforms keeps what loaded.
@MainActor
private final class LikedSongsSources: ObservableObject {
    private var contents: [Int: PlaylistContent] = [:]
    private var subscriptions: [Int: AnyCancellable] = [:]

    func content(for id: Int) -> PlaylistContent {
        if let content = contents[id] { return content }
        let content = PlaylistContent(playlistID: id)
        contents[id] = content
        subscriptions[id] = content.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        return content
    }
}

/// Every platform's liked songs together, or one platform's.
struct LikedSongsView: View {
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var mode = AggregateMode.shared
    @StateObject private var sources = LikedSongsSources()
    /// Nil lists every platform.
    @State private var selection: MusicProvider?
    @State private var filter = ""
    @State private var sort: MusicLibrarySort = .original
    private var trackLayout = MusicLibraryTrackLayout()
    private let player = PlayerService.shared

    private struct Source {
        let provider: MusicProvider
        let summary: PlaylistSummary
        let content: PlaylistContent
    }

    private var lists: [(provider: MusicProvider, summary: PlaylistSummary)] {
        mode.providers.compactMap { provider in mode.likedPlaylist(of: provider).map { (provider, $0) } }
    }

    var body: some View {
        let lists = lists
        // A platform switched off meanwhile falls back to every platform.
        let provider = selection.flatMap { selected in lists.contains { $0.provider == selected } ? selected : nil }
        let shown = lists.filter { provider == nil || $0.provider == provider }
            .map { Source(provider: $0.provider, summary: $0.summary, content: sources.content(for: $0.summary.id)) }
        let tracks = Self.merge(shown.map(\.content.orderedTracks))
        // Search narrows the rows; playback still queues the whole sorted list.
        let queue = sort.tracks(tracks, matching: "")
        let displayed = sort.tracks(tracks, matching: filter)
        let isLoading = shown.contains { $0.content.isLoading } && tracks.isEmpty
        let error = shown.compactMap { source in
            source.content.errorMessage.map { shown.count > 1 ? "\(source.provider.name)：\($0)" : $0 }
        }.joined(separator: "\n")
        let single = provider.flatMap { _ in shown.first }

        SongCollectionSplitPage {
            if isLoading && provider == nil {
                MusicLibraryHeaderSkeleton(showsSaveButton: false)
            } else {
                MusicLibraryHeader(title: String(localized: "我喜欢的音乐"), icon: "heart.fill",
                                   tracks: tracks, subtitle: provider?.name ?? String(localized: "全部平台"),
                                   filter: $filter, sort: $sort,
                                   historySource: $selection, historyProviders: lists.map(\.provider),
                                   historyAll: (String(localized: "全部平台"), "heart.fill",
                                                String(localized: "红心来源"), "likedSourceMenu")) {
                    if let single {
                        player.play(tracks: queue, source: .playlist(single.summary.id),
                                    context: .playlist(id: single.summary.id, name: single.summary.name))
                    } else {
                        player.play(tracks: queue, source: .none)
                    }
                }
            }
        } content: {
            if lists.isEmpty {
                EmptyStateView(icon: "heart", title: "暂无喜欢的音乐", subtitle: "登录音乐平台后，可在这里查看各平台的红心歌曲")
                    .frame(minHeight: 300)
            } else if isLoading {
                MusicLibraryLoadingView()
            } else if !error.isEmpty, tracks.isEmpty {
                ErrorStateView(message: error) { Task { await load(shown) } }
            } else if tracks.isEmpty {
                EmptyStateView(icon: "heart", title: "还没有喜欢的歌曲")
                    .frame(minHeight: 300)
            } else if displayed.isEmpty {
                EmptyStateView(icon: "magnifyingglass", title: "没有匹配的歌曲",
                               subtitle: "试试其他歌名、歌手或专辑")
                    .frame(minHeight: 180)
            } else {
                MusicTrackPanel(
                    tracks: displayed,
                    source: single.map { .playlist($0.summary.id) } ?? .none,
                    context: single.map { .playlist(id: $0.summary.id, name: $0.summary.name) },
                    playbackQueue: queue,
                    showsLikeButton: false
                )
            }
        }
        .environment(\.trackVersions, provider == nil && shown.count > 1 ? Self.platforms(tracks) : [:])
        .loadingCrossfade(isLoading)
        .phoneCoverFlow(title: String(localized: "我喜欢的音乐"), tracks: queue, isLoading: isLoading, cover: nil,
                        source: single.map { .playlist($0.summary.id) } ?? .none,
                        context: single.map { .playlist(id: $0.summary.id, name: $0.summary.name) })
        .musicLibraryArtworkBackground(tracks.first?.album.picUrl)
        .musicLibraryNavigationTitle(String(localized: "我喜欢的音乐"), enabled: trackLayout.usesPanel)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .panelRefresh(key: "liked:\(account.libraryRevision):" + shown.map { "\($0.provider.rawValue):\($0.summary.id)" }.joined(separator: ",")) { _ in
            await load(shown)
        }
        .safeAreaInset(edge: .top) {
            PanelRefreshFailure(message: tracks.isEmpty || error.isEmpty ? nil : error) { Task { await load(shown) } }
        }
    }

    private func load(_ shown: [Source]) async {
        await withTaskGroup(of: Void.self) { group in
            for source in shown {
                group.addTask { @MainActor in await source.content.load(summary: source.summary) }
            }
        }
    }

    /// Each platform lists its latest likes first, so the lists are taken side by side.
    private static func merge(_ lists: [[Track]]) -> [Track] {
        var seen = Set<Int>()
        var merged: [Track] = []
        for rank in 0..<(lists.map(\.count).max() ?? 0) {
            for list in lists where rank < list.count {
                if seen.insert(list[rank].id).inserted { merged.append(list[rank]) }
            }
        }
        return merged
    }

    /// Marks each song with its platform where several are listed together.
    private static func platforms(_ tracks: [Track]) -> [Int: [AggregateSearch.Hit<Track>]] {
        Dictionary(tracks.map { ($0.id, [.init(provider: $0.provider, item: $0)]) }, uniquingKeysWith: { first, _ in first })
    }
}

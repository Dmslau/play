import Combine
import SwiftUI
#if os(macOS)
import CoreGraphics
#endif

/// Qishui's listening modes: four rows of cards that scroll sideways.
struct QishuiScenesModule: View {
    let scenes: [QishuiListeningScene]
    let isLoading: Bool
    #if os(macOS)
    @State private var modeIcons: [String: CGImage] = ListeningModeIcons.cachedThumbnails ?? [:]
    #endif

    var body: some View {
        let shown = scenes.isEmpty ? QishuiListeningScene.preferences : scenes
        #if os(macOS)
        QishuiSceneShelf(scenes: shown, isLoading: isLoading, modeIcons: modeIcons)
            .task {
                guard modeIcons.isEmpty else { return }
                let icons = await ListeningModeIcons.loadThumbnails()
                if !Task.isCancelled { modeIcons = icons }
            }
        #else
        QishuiSceneShelf(scenes: shown, isLoading: isLoading)
        #endif
    }
}

/// The listening-mode cards. Kept apart from the page so playback state
/// changes re-render only this shelf, and only when the shown scene actually
/// changes — not on every PlayerService publish.
private struct QishuiSceneShelf: View {
    private static let rows = 4
    private static let spacing: CGFloat = 10

    let scenes: [QishuiListeningScene]
    let isLoading: Bool
    #if os(macOS)
    let modeIcons: [String: CGImage]
    #endif
    @State private var playback = Playback()
    @ScaledMetric(relativeTo: .subheadline) private var scale: CGFloat = 1
    private let player = PlayerService.shared

    private struct Playback: Equatable {
        var mode: String?
        var isPending = false
        var isPlaying = false
    }

    private var height: CGFloat {
        let rows = CGFloat(isLoading ? Self.rows : min(scenes.count, Self.rows))
        return rows * ListeningModeCard.side * scale + (rows - 1) * Self.spacing
    }

    var body: some View {
        Group {
            // A container of its own: placeholders sharing the lazy stack of the
            // cards were kept in the places of columns that had arrived.
            if isLoading { loadingShelf } else { shelf }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("qishuiListeningModes")
        .onReceive(player.$pendingQishuiScene.combineLatest(player.$source, player.$isPlaying)
            .map { pending, source, isPlaying in Self.playback(pending: pending, source: source, isPlaying: isPlaying) }
            .removeDuplicates()) { playback = $0 }
    }

    private var shelf: some View {
        let columns = (scenes.count + Self.rows - 1) / Self.rows
        return HorizontalPagingScrollView(itemCount: columns, resetKey: scenes.first?.id, pageSize: 10,
                                          horizontalInset: Theme.Layout.contentInset,
                                          spacing: Self.spacing, paginatesLocally: false) { visibleCount in
            LazyHStack(alignment: .top, spacing: Self.spacing) {
                ForEach(0..<visibleCount, id: \.self) { column in
                    VStack(spacing: Self.spacing) {
                        ForEach(scenes.dropFirst(column * Self.rows).prefix(Self.rows)) { scene in card(scene) }
                    }
                }
            }
            .frame(height: height, alignment: .top)
        } placeholder: {
            EmptyView()
        }
        .compatScrollClipDisabled()
    }

    private var loadingShelf: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: Self.spacing) {
                VStack(spacing: Self.spacing) {
                    ForEach(scenes.prefix(Self.rows)) { scene in card(scene) }
                    ForEach(0..<max(0, Self.rows - scenes.count), id: \.self) { _ in skeleton }
                }
                ForEach(0..<9, id: \.self) { _ in
                    VStack(spacing: Self.spacing) {
                        ForEach(0..<Self.rows, id: \.self) { _ in skeleton }
                    }
                }
            }
            .frame(height: height, alignment: .top)
            .padding(.horizontal, Theme.Layout.contentInset)
        }
        .compatScrollClipDisabled()
    }

    private func card(_ scene: QishuiListeningScene) -> some View {
        ListeningModeCard(title: scene.title, mode: scene.mode, icon: modeIcon(for: scene.mode),
                          status: status(of: scene)) {
            player.playQishuiScene(scene)
        }
        .equatable()
    }

    private var skeleton: some View {
        SkeletonView(cornerRadius: ListeningModeCard.cornerRadius)
            .frame(width: ListeningModeCard.side * scale, height: ListeningModeCard.side * scale)
            .accessibilityHidden(true)
    }

    private func status(of scene: QishuiListeningScene) -> ListeningModeCard.Status {
        guard scene.mode == playback.mode else { return .idle }
        return playback.isPending ? .loading : .current(isPlaying: playback.isPlaying)
    }

    private static func playback(pending: QishuiListeningScene?, source: PlaySource, isPlaying: Bool) -> Playback {
        if let pending { return .init(mode: pending.mode, isPending: true) }
        guard let feed = source.qishuiFeed, case .scene(let scene) = feed.kind else { return .init() }
        return .init(mode: scene.mode, isPlaying: isPlaying)
    }

    private func modeIcon(for mode: String) -> Image {
        #if os(macOS)
        ListeningModeIcons.image(for: mode, in: modeIcons)
        #else
        ListeningModeIcons.image(for: mode)
        #endif
    }
}

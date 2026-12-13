import Combine
import SwiftUI

/// What a card plays.
enum CoverFlowTarget: Hashable {
    /// Every platform's version of one album, the one to play first.
    case album([Int], name: String)
    case playlist(Int, name: String)
    case track(Int)

    func isCurrent(source: PlaySource, trackID: Int?) -> Bool {
        guard let trackID else { return false }
        switch (self, source) {
        case (.track(let id), _): return id == trackID
        case (.album(let ids, _), .album(let id)): return ids.contains(id)
        case (.playlist(let id, _), .playlist(let current)): return id == current
        case (.playlist(let id, _), .qishuiFeed(_, let current)): return id == current
        default: return false
        }
    }
}

/// Plays whole albums and playlists from their cards, without opening them.
@MainActor
final class CoverFlowPlayback: ObservableObject {
    static let shared = CoverFlowPlayback()
    @Published private(set) var loading: CoverFlowTarget?
    private var request: Task<Void, Never>?

    func play(_ target: CoverFlowTarget) {
        guard loading != target else { return }
        request?.cancel()
        loading = target
        request = Task {
            do {
                switch target {
                case .album(let ids, let name): try await playAlbum(ids, name: name)
                case .playlist(let id, let name): try await playPlaylist(id, name: name)
                case .track: break
                }
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { ToastCenter.shared.show(error.localizedDescription) }
            }
            if !Task.isCancelled { loading = nil }
        }
    }

    private func playAlbum(_ ids: [Int], name: String) async throws {
        guard let id = ids.first else { return }
        let response = try await MusicLibrary.album(id: id)
        try Task.checkCancellation()
        guard !response.songs.isEmpty else { throw MusicProviderError.missingTrack }
        PlayerService.shared.play(tracks: response.songs, source: .album(id), context: .album(id: id, name: name))
    }

    /// The saved copy, or the first page, is enough to start with.
    private func playPlaylist(_ id: Int, name: String) async throws {
        let content = PlaylistContent(playlistID: id)
        var finished = false
        Task {
            await content.load()
            finished = true
        }
        while content.tracks.isEmpty, !finished { try await Task.sleep(for: .milliseconds(50)) }
        try Task.checkCancellation()
        guard !content.orderedTracks.isEmpty else {
            ToastCenter.shared.show(content.errorMessage ?? String(localized: "歌单暂无歌曲"))
            return
        }
        PlayerService.shared.play(tracks: content.orderedTracks, source: content.detail?.playSource ?? .playlist(id),
                                  context: .playlist(id: id, name: name))
    }
}

/// The play control in the centered card's corner.
struct CoverFlowPlayButton: View {
    let target: CoverFlowTarget
    let side: CGFloat
    let onPlay: () -> Void
    @ObservedObject private var playback = CoverFlowPlayback.shared
    @State private var isPlaying = PlayerService.shared.isPlaying
    @State private var source = PlayerService.shared.source
    @State private var trackID = PlayerService.shared.currentTrack?.id

    private var isCurrent: Bool { target.isCurrent(source: source, trackID: trackID) }
    private var size: CGFloat { max(36, min(48, side * 0.17)) }

    var body: some View {
        let pauses = isCurrent && isPlaying
        Button {
            if isCurrent { PlayerService.shared.togglePlayPause() } else { onPlay() }
        } label: {
            ZStack {
                Circle().fill(.black.opacity(0.45))
                Circle().strokeBorder(.white.opacity(0.25), lineWidth: 0.5)
                if playback.loading == target {
                    ProgressView().tint(.white).controlSize(.small)
                } else {
                    Image(systemName: pauses ? "pause.fill" : "play.fill")
                        .font(.system(size: size * 0.42, weight: .semibold))
                        .foregroundStyle(.white)
                        .offset(x: pauses ? 0 : size * 0.03)
                }
            }
            .frame(width: size, height: size)
            // Easier to hit than it looks.
            .padding(8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(pauses ? "暂停" : "播放")
        .accessibilityIdentifier("coverFlowPlay")
        .onReceive(PlayerService.shared.$isPlaying.removeDuplicates()) { isPlaying = $0 }
        .onReceive(PlayerService.shared.$source.removeDuplicates()) { source = $0 }
        .onReceive(PlayerService.shared.$currentTrack.map { $0?.id }.removeDuplicates()) { trackID = $0 }
    }
}

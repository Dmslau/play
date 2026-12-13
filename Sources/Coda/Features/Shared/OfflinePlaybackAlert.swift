import Combine
import SwiftUI

@MainActor
private final class OfflinePlaybackIssueState: ObservableObject {
    static let shared = OfflinePlaybackIssueState()
    @Published private(set) var issue: OfflinePlaybackIssue?

    private init() {
        let player = PlayerService.shared
        issue = player.offlineIssue
        player.$offlineIssue
            .removeDuplicates { $0?.kind == $1?.kind && $0?.trackName == $1?.trackName }
            .assign(to: &$issue)
    }
}

struct OfflinePlaybackAlert: ViewModifier {
    let player: PlayerService
    @ObservedObject private var state = OfflinePlaybackIssueState.shared
    let onDownloads: () -> Void
    var enabled = true

    func body(content: Content) -> some View {
        content.alert(title, isPresented: Binding(get: { enabled && state.issue != nil }, set: {
            if enabled && !$0 { player.offlineIssue = nil }
        }), presenting: enabled ? state.issue : nil) { issue in
            if issue.kind == .missingTrack {
                Button("播放下一首离线歌曲") { player.playNextAvailableOffline() }
            }
            Button("查看已下载") { player.offlineIssue = nil; onDownloads() }
            Button("取消", role: .cancel) { player.offlineIssue = nil }
        } message: { issue in
            if let name = issue.trackName {
                Text("《\(name)》尚未下载。连接网络后可重试，或播放队列里已下载的歌曲。")
            } else {
                Text("当前队列没有可离线播放的歌曲。连接网络后可继续，或前往已下载查看其他歌曲。")
            }
        }
    }

    private var title: String {
        state.issue?.kind == .emptyQueue ? String(localized: "暂无离线歌曲") : String(localized: "歌曲暂不可离线播放")
    }
}

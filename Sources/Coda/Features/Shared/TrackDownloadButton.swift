import SwiftUI

/// A fixed-width row action: hover reveals it without moving the duration or title.
/// Mounts only a lightweight spacer when hidden so scrolling lists do not create
/// dozens of inactive buttons, alert hosts, context menus and tooltips.
struct TrackDownloadButton: View {
    let track: Track
    var isVisible = true

    @ObservedObject private var state: TrackDownloadState
    @State private var isSubmitting = false
    @State private var confirmRemoval = false
    @State private var isRemoving = false

    init(track: Track, state: TrackDownloadState? = nil, isVisible: Bool = true) {
        self.track = track
        self.isVisible = isVisible
        _state = ObservedObject(wrappedValue: state ?? DownloadManager.shared.trackState(for: track.id))
    }

    private var showsControl: Bool {
        track.platformSong?.kugou?.cloud == nil
            && (isVisible || state.status != nil || state.isDownloaded || isSubmitting || confirmRemoval || isRemoving)
    }

    var body: some View {
        if showsControl {
            TrackDownloadControl(track: track, state: state,
                                 isSubmitting: $isSubmitting, confirmRemoval: $confirmRemoval, isRemoving: $isRemoving)
        } else {
            Color.clear
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
        }
    }
}

private struct TrackDownloadControl: View {
    let track: Track
    @ObservedObject var state: TrackDownloadState
    @Binding var isSubmitting: Bool
    @Binding var confirmRemoval: Bool
    @Binding var isRemoving: Bool

    private var downloads: DownloadManager { .shared }
    private var status: DownloadStatus? { state.status }
    private var isDownloaded: Bool { state.isDownloaded }
    private var canResume: Bool { status.map { $0.canResume && $0 != .waitingNetwork } ?? false }
    private var isActive: Bool { status?.isInProgress == true }
    private var title: String {
        if isActive || isSubmitting { return String(localized: "停止下载") }
        if canResume { return String(localized: "继续下载") }
        if isDownloaded { return String(localized: "移除下载") }
        return String(localized: "下载")
    }

    var body: some View {
        Button(action: activate) {
            TrackDownloadButtonIcon(isActive: isActive || isSubmitting, isComplete: isDownloaded && status == nil,
                                    showsFraction: isActive, progress: state.progress)
                .foregroundStyle(isDownloaded && status == nil && !isSubmitting ? Color.secondary : Theme.accent)
                .frame(width: 24, height: 24)
                .contentShape(Circle())
        }
        .buttonStyle(.pressable)
        .disabled(isSubmitting || isRemoving)
        .accessibilityLabel(title)
        .accessibilityHint(track.name)
        .accessibilityIdentifier("track-download-\(track.id)")
        .help(title)
        .alert("要移除此下载吗？", isPresented: $confirmRemoval) {
            Button("移除下载", role: .destructive) { removeDownload() }
            Button("取消", role: .cancel) {}
        }
        .contextMenu {
            if let jobID = state.jobID, let status {
                if [.queued, .resolving, .downloading, .waitingNetwork].contains(status) {
                    Button("暂停下载") { Task { await downloads.pause(jobID) } }
                } else if canResume {
                    Button("继续下载") {
                        MeteredDownloadCenter.shared.request(bulk: false, count: 1, network: downloads.network) { metered in
                            Task { await downloads.resume(jobID, allowsMetered: metered) }
                        }
                    }
                }
                Button("停止下载") { Task { await downloads.cancel(jobID) } }
            } else if !isDownloaded, !isSubmitting, !isRemoving {
                DownloadQualityMenu { activate(quality: $0) }
            }
        }
    }

    private func activate() { activate(quality: nil) }

    private func activate(quality: AudioQuality?) {
        guard !isSubmitting, !isRemoving else { return }
        if !isActive, !canResume, isDownloaded {
            confirmRemoval = true
            return
        }
        let jobID = state.jobID
        if isActive, let jobID { submit { await downloads.cancel(jobID) }; return }
        if quality == nil, jobID == nil {
            MeteredDownloadCenter.shared.chooseSource(for: track)
            return
        }
        MeteredDownloadCenter.shared.request(bulk: false, count: 1, network: downloads.network) { metered in
            submit {
                if let jobID { await downloads.resume(jobID, allowsMetered: metered) }
                else { await downloads.enqueue(track: track, quality: (quality ?? SettingsManager.shared.preferredDownloadQuality).rawValue,
                                             allowsMetered: metered) }
            }
        }
    }

    private func submit(_ operation: @escaping () async -> Void) {
        isSubmitting = true
        Task {
            defer { isSubmitting = false }
            await operation()
        }
    }

    private func removeDownload() {
        guard !isRemoving else { return }
        isRemoving = true
        Task {
            defer { isRemoving = false }
            let succeeded = await downloads.deleteLocalAudio(trackIDs: [track.id])
            if !succeeded { ToastCenter.shared.show(String(localized: "部分下载未能移除，请重试")) }
        }
    }
}

/// "下载" as a submenu of tiers; the tier the setting picks is marked default.
/// A choice applies to this download only and leaves the setting alone.
struct DownloadQualityMenu: View {
    var title: LocalizedStringKey = "下载"
    var systemImage = "arrow.down.circle"
    var showsIcon = true
    let action: (AudioQuality) -> Void
    @ObservedObject private var settings = SettingsManager.shared

    var body: some View {
        Menu {
            let preferred = settings.preferredDownloadQuality
            ForEach(DownloadQuality.fixedChoices) { choice in
                if let quality = choice.fixedQuality {
                    Button(quality == preferred ? String(localized: "\(choice.displayName)（默认）") : choice.displayName) {
                        action(quality)
                    }
                }
            }
        } label: {
            if showsIcon { Label(title, systemImage: systemImage) } else { Text(title) }
        }
    }
}

/// The ring is the only part that follows the byte counter, so it observes the
/// per-track fraction on its own and leaves the button's body alone.
private struct TrackDownloadButtonIcon: View {
    let isActive: Bool
    let isComplete: Bool
    let showsFraction: Bool
    @ObservedObject var progress: TrackProgressState

    var body: some View {
        DownloadButtonIcon(isActive: isActive, isComplete: isComplete, progress: showsFraction ? progress.fraction : nil,
                           size: 16, symbolSize: 12, completedSymbol: "arrow.down.circle.fill")
    }
}

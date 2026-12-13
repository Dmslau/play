import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Downloads that would run on cellular, a hotspot or Low Data Mode ask once
/// before they start. Menus cannot host an alert, so the request is published
/// here and the window roots present it, the way offline playback issues are.
struct MeteredDownloadPrompt: Identifiable {
    let id = UUID()
    let count: Int
    let constrained: Bool
    let run: (Bool) -> Void
}

/// Shown once, before the first download: audio comes only from the user's
/// own imported custom sources, and the user answers for what they fetch.
struct DownloadNoticePrompt: Identifiable {
    let id = UUID()
    let accept: () -> Void
}

@MainActor
final class MeteredDownloadCenter: ObservableObject {
    static let shared = MeteredDownloadCenter()
    static let noticeAcceptedKey = "downloads.customSourceNoticeAccepted"

    @Published var prompt: MeteredDownloadPrompt?
    @Published var notice: DownloadNoticePrompt?
    @Published var sourceRequest: DownloadSourceRequest?
    /// 音源优选 for the song that is playing; hosted here with the other
    /// presentations menus cannot hold.
    @Published var playbackSourceRequest: DownloadSourceRequest?

    private let defaults: UserDefaults
    private init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var hasAcceptedNotice: Bool { defaults.bool(forKey: Self.noticeAcceptedKey) }

    /// Starts the download right away, or asks first on a metered path. A bulk
    /// download that did not ask was never approved for cellular, so it waits
    /// for Wi-Fi if the device later leaves it; one song never needs approval.
    /// Downloads need an enabled custom source and, once, the user's consent.
    func request(bulk: Bool, count: Int, network: DownloadNetworkState, run: @escaping (Bool) -> Void) {
        guard CustomSourceStore.shared.hasEnabledSources else {
            ToastCenter.shared.show(CustomSourceDownload.Failure.noSource.localizedDescription)
            return
        }
        guard hasAcceptedNotice else {
            notice = DownloadNoticePrompt { [weak self] in
                guard let self else { return }
                self.defaults.set(true, forKey: Self.noticeAcceptedKey)
                self.request(bulk: bulk, count: count, network: network, run: run)
            }
            return
        }
        confirmNetwork(bulk: bulk, count: count, network: network, run: run)
    }

    /// One song: opens the source list, so the user sees what every enabled
    /// source offers before picking. Needs the same source and consent.
    func chooseSource(for track: Track) {
        guard CustomSourceStore.shared.hasEnabledSources else {
            ToastCenter.shared.show(CustomSourceDownload.Failure.noSource.localizedDescription)
            return
        }
        guard hasAcceptedNotice else {
            notice = DownloadNoticePrompt { [weak self] in
                guard let self else { return }
                self.defaults.set(true, forKey: Self.noticeAcceptedKey)
                self.chooseSource(for: track)
            }
            return
        }
        sourceRequest = DownloadSourceRequest(track: track)
    }

    /// The network half of `request`, once a source and consent are in place.
    func confirmNetwork(bulk: Bool, count: Int, network: DownloadNetworkState, run: @escaping (Bool) -> Void) {
        guard network.needsMeteredConfirmation(bulk: bulk) else { run(!bulk); return }
        prompt = MeteredDownloadPrompt(count: count, constrained: network.constrained, run: run)
    }
}

struct MeteredDownloadAlert: ViewModifier {
    @ObservedObject var center = MeteredDownloadCenter.shared
    var enabled = true

    func body(content: Content) -> some View {
        content
            .alert(title, isPresented: Binding(get: { enabled && center.prompt != nil && center.notice == nil }, set: {
                if enabled && !$0 { center.prompt = nil }
            }), presenting: enabled ? center.prompt : nil) { prompt in
                Button("继续下载") { center.prompt = nil; prompt.run(true) }
                Button("等待 Wi-Fi") { center.prompt = nil; prompt.run(false) }
                Button("取消", role: .cancel) { center.prompt = nil }
            } message: { prompt in
                Text("下载 \(prompt.count) 首歌曲可能消耗较多流量")
            }
            // A sibling host, so the two alerts never compete for one view.
            .background(Color.clear.alert("下载说明", isPresented: Binding(get: { enabled && center.notice != nil }, set: {
                if enabled && !$0 { center.notice = nil }
            }), presenting: enabled ? center.notice : nil) { notice in
                Button("同意并下载") {
                    center.notice = nil
                    // Let this alert close before a metered prompt may open.
                    DispatchQueue.main.async { notice.accept() }
                }
                Button("取消", role: .cancel) { center.notice = nil }
            } message: { _ in
                Text(DownloadNotice.text)
            })
            .sheet(item: Binding(get: { enabled ? center.sourceRequest : nil }, set: {
                if enabled, $0 == nil { center.sourceRequest = nil }
            })) { request in
                DownloadSourcePicker(track: request.track)
                    .modifier(FollowsAppAppearance())
            }
            .background(Color.clear.sheet(item: Binding(get: { enabled ? center.playbackSourceRequest : nil }, set: {
                if enabled, $0 == nil { center.playbackSourceRequest = nil }
            })) { request in
                PlaybackSourcePicker(track: request.track)
                    .environmentObject(PlayerService.shared)
                    .modifier(FollowsAppAppearance())
            })
    }

    private var title: String {
        center.prompt?.constrained == true
            ? String(localized: "当前已开启低数据模式")
            : String(localized: "当前正在使用蜂窝网络或个人热点")
    }
}

/// A sheet presented from the player, which is always dark, takes the
/// app's own appearance again: the 主题 setting, else the system's. Sheets
/// inherit the presenter's `colorScheme`, so without this they stay dark
/// whatever the theme.
struct FollowsAppAppearance: ViewModifier {
    @ObservedObject private var settings = SettingsManager.shared
    /// Bumped when the system appearance changes while the sheet is open.
    @State private var systemScheme = Self.currentSystemScheme

    func body(content: Content) -> some View {
        let scheme = settings.appearance.colorScheme ?? systemScheme
        content
            .environment(\.colorScheme, scheme)
            #if os(iOS)
            .preferredColorScheme(scheme)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                systemScheme = Self.currentSystemScheme
            }
            #else
            .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("AppleInterfaceThemeChangedNotification"))) { _ in
                DispatchQueue.main.async { systemScheme = Self.currentSystemScheme }
            }
            #endif
    }

    /// The system's own appearance, which the player's dark override does not reach.
    static var currentSystemScheme: ColorScheme {
        #if os(iOS)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.screen.traitCollection.userInterfaceStyle == .dark ? .dark : .light
        #else
        let name = UserDefaults.standard.string(forKey: "AppleInterfaceStyle")
        return name?.lowercased() == "dark" ? .dark : .light
        #endif
    }
}

enum DownloadNotice {
    /// Also shown on the custom sources settings page.
    static var text: String {
        String(localized: "歌曲版权归权利人所有，下载内容仅供个人学习和欣赏，请勿传播。")
    }
}

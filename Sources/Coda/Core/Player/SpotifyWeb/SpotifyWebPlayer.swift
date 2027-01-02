import Combine
import Foundation
import WebKit

#if os(iOS)
import AVFoundation
import UIKit
#endif

/// Spotify 免费账号在 iOS 上没法把音频接进原生播放器：音频走 FairPlay，插件只能给元数据
/// （`playback.audio@1` 要一条直链，Spotify 给不了），也不能抓 WKWebView 的声音。
/// 所以这一路声音由常驻的 WKWebView 加载 open.spotify.com 网页播放器来出：
///
/// - UA 用 iPhone Safari（默认 WKWebView UA 会被 Spotify 当成站内 WebView，点播放跳
///   `spotify.app.link` 的「打开 App」承接页）；拦掉 app.link / App Store / spotify:// 跳转。
/// - 注入脚本轮询 `navigator.mediaSession` 与 `<audio>`，把播放状态、歌名、歌手、进度和时长
///   发给原生；播放/暂停由 DOM 点击驱动。
/// - 元数据（搜索、歌单、专辑、歌词、收藏）仍由 Spotify 插件走 pathfinder，不在这里重复做。
/// - 声音不经过 Coda 的音频引擎，均衡器、AutoMix、下载对它不生效。
@MainActor
final class SpotifyWebPlayer: NSObject, ObservableObject {
    static let shared = SpotifyWebPlayer()

    struct MediaState: Equatable {
        var playbackState = "none"
        var title = ""
        var artist = ""
        var album = ""
        var art = ""
        var position: TimeInterval = 0
        var duration: TimeInterval = 0
        var paused = true
        var url = ""
    }

    /// 网页版本：桌面版有完整底栏（播放/暂停、上一首/下一首、进度条），手机版只有曲目页的播放键。
    enum UAMode: String, CaseIterable, Identifiable {
        case desktop
        case mobile
        var id: String { rawValue }
        var title: String {
            switch self {
            case .desktop: return "桌面版（带底栏与进度条）"
            case .mobile: return "手机版"
            }
        }
        var userAgent: String {
            switch self {
            case .desktop: return SpotifyWebPlayer.desktopUA
            case .mobile: return SpotifyWebPlayer.safariUA
            }
        }
        var hiddenWidth: CGFloat { self == .desktop ? 1280 : 390 }
        var hiddenHeight: CGFloat { self == .desktop ? 800 : 844 }
    }

    static let uaModeKey = "coda.spotifyWeb.uaMode"

    /// 手机版 Safari UA：默认 WKWebView UA（无 Safari 标记）会被 Spotify 判成站内 WebView 跳
    /// `spotify.app.link` 的「打开 App」承接页；真 Safari 的 UA 才会给网页播放器。
    static let safariUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.7 Mobile/15E148 Safari/604.1"
    /// 桌面版 Safari UA：Spotify 会按桌面布局渲染出完整的播放底栏（播放键、切歌、进度条）。
    static let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Safari/605.1.15"
    private static let messageName = "spotifyWeb"
    private static let homeURL = URL(string: "https://open.spotify.com/")!

    /// webView 已创建：根视图只在为 true 后挂载它，避免启动时就加载网页。
    @Published private(set) var isActive = false
    /// 当前用的网页版本（桌面版/手机版），存在 UserDefaults 里。
    @Published private(set) var uaMode: UAMode
    /// 全屏展示网页（登录或手动操作）；关闭后网页仍在窗口里后台运行。
    @Published var isPresented = false
    @Published private(set) var state = MediaState()
    @Published private(set) var isLoggedIn = false
    @Published private(set) var statusLine = "未启动"
    @Published private(set) var lastAction = ""
    /// 最近的控制/状态事件（设置页「状态」里展示，排查用）。
    @Published private(set) var eventLog: [String] = []

    private(set) var webView: WKWebView?

    /// 播放请求：目标曲目及其标题。确认网页已经切到这一首之前，每秒尝试点一次播放。
    private var requestedTrackID: String?
    private var requestedTitle = ""
    private var desiredPlaying = false
    private var awaitingConfirmation = false
    private var confirmAttempts = 0
    private var driftTicks = 0
    private var driftReportedTitle = ""
    /// 接管时网页实际报的歌名（插件歌名可能带后缀差异）：切歌检测拿它比，避免误判来回重认。
    private var adoptedWebTitle: String?
    /// 从 Coda 发出的「暂停/继续」指令还在等网页确认：期望的状态、下次重试时间、剩余重试次数。
    private var pendingCommand: Bool?
    private var commandRetries = 0
    private var commandDeadline = Date()
    /// 上一首/下一首点过之后还在等网页换歌：到点歌名没变才再点一次。
    private var skipPending = false
    private var skipAttemptsLeft = 0
    private var skipDeadline = Date()
    private var skipScript = "skipForward"
    /// 先试网页内单页跳转（history.pushState）；到点还没换歌再整页加载曲目页。
    private var spaFallback: (trackID: String, deadline: Date)?
    private var tickTask: Task<Void, Never>?

    /// 网页是不是真的在出声：`<audio>` 的 paused 优先，mediaSession 只在读不到音频元素时兜底。
    static func webIsPlaying(_ s: MediaState) -> Bool {
        if s.playbackState == "paused" { return false }
        return !s.paused
    }

    /// 网页 state 变化（每秒或状态改变时）。
    var onStateChange: ((MediaState) -> Void)?
    /// 网页自己切到了别的歌（当前这首播完，Spotify 自动放了下一首）。
    var onTrackDrift: (() -> Void)?

    private override init() {
        uaMode = UAMode(rawValue: UserDefaults.standard.string(forKey: Self.uaModeKey) ?? "") ?? .desktop
        super.init()
    }

    var hiddenWidth: CGFloat { uaMode.hiddenWidth }
    var hiddenHeight: CGFloat { uaMode.hiddenHeight }

    /// 切换网页版本（桌面版/手机版），按新 UA 重新打开当前页面。
    func setUAMode(_ mode: UAMode) {
        guard mode != uaMode else { return }
        uaMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Self.uaModeKey)
        guard let webView else { return }
        webView.customUserAgent = mode.userAgent
        statusLine = mode == .desktop ? "正在以桌面版重新打开…" : "正在以手机版重新打开…"
        log("切换网页版本 \(mode.rawValue)")
        let target = webView.url.flatMap { $0.scheme?.hasPrefix("http") == true ? $0 : nil } ?? Self.homeURL
        webView.load(URLRequest(url: target))
    }

    // MARK: - Lifecycle

    /// 创建并加载网页播放器（只创建一次，之后一直复用这份登录态和网页会话）。
    func ensureWebView() {
        guard webView == nil else { return }
        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(source: Self.hookScript, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true))
        controller.add(self, name: Self.messageName)
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.websiteDataStore = .default()
        #if os(iOS)
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsAirPlayForMediaPlayback = true
        #endif
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: uaMode.hiddenWidth, height: uaMode.hiddenHeight),
                             configuration: configuration)
        view.customUserAgent = uaMode.userAgent
        view.navigationDelegate = self
        view.uiDelegate = self
        #if os(iOS)
        view.allowsBackForwardNavigationGestures = true
        view.scrollView.bouncesZoom = true
        #endif
        webView = view
        isActive = true
        statusLine = "正在打开 open.spotify.com…"
        view.load(URLRequest(url: Self.homeURL))
        tickTask?.cancel()
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.tick()
            }
        }
    }

    func present() {
        ensureWebView()
        isPresented = true
        refreshLogin()
    }

    /// 设置页进入时调用：确保网页已创建并刷新一次登录态。
    func prepare() {
        ensureWebView()
        refreshLogin()
        if webView?.url?.host?.contains("spotify.com") == true {
            evaluate("window.__codaSpotify ? window.__codaSpotify.status() : 'no-hook'", tag: "status")
        }
        if !isPresented, requestedTrackID == nil, webView?.url?.path == "/" {
            statusLine = isLoggedIn ? "网页已就绪" : "未登录：请在网页里登录 Spotify 免费账号"
        }
    }

    func dismiss() { isPresented = false }

    /// 桌面版网页有进度条：按比例点进度条来跳转（免费账号若能拖，网页自己会跟随）。
    func seek(toRatio ratio: Double) {
        let clamped = min(1, max(0, ratio))
        log("跳转 \(Int(clamped * 100))%")
        evaluate("window.__codaSpotify ? window.__codaSpotify.seek(\(clamped)) : 'no-hook'", tag: "seek")
    }

    /// 读一次网页里的播放器 DOM 状态（设置页「刷新网页状态」用）。
    func probe() {
        guard let host = webView?.url?.host, host.contains("spotify.com") else {
            statusLine = "网页还没打开 open.spotify.com"
            return
        }
        evaluate("window.__codaSpotify ? window.__codaSpotify.status() : 'no-hook'", tag: "status")
    }

    func reload() {
        ensureWebView()
        statusLine = "正在重新加载…"
        webView?.load(URLRequest(url: Self.homeURL))
    }

    // MARK: - Playback requests

    /// 打开某一首 Spotify 曲目并开始播放。同一首已经在网页里时只确保它在播。
    func play(trackID: String, title: String, artist: String) {
        ensureWebView()
        activateAudioSession()
        requestedTrackID = trackID
        requestedTitle = title
        desiredPlaying = true
        awaitingConfirmation = true
        confirmAttempts = 0
        driftTicks = 0
        driftReportedTitle = ""
        pendingCommand = nil
        skipPending = false
        adoptedWebTitle = nil
        log("播放请求 \(title)")
        spaFallback = nil
        let onSameTrack = webView?.url?.path.hasSuffix("/track/\(trackID)") == true
        if onSameTrack {
            evaluate("window.__codaSpotify ? window.__codaSpotify.play() : 'no-hook'", tag: "play")
        } else {
            guard let url = URL(string: "https://open.spotify.com/track/\(trackID)") else { return }
            statusLine = "正在打开曲目页…"
            let host = webView?.url?.host ?? ""
            if host.contains("spotify.com") {
                // 已在播放器页面里：先走单页跳转，不整页刷新，网页播放器不用重新初始化。
                spaFallback = (trackID, Date().addingTimeInterval(4))
                evaluate("window.__codaSpotify ? window.__codaSpotify.go('/track/\(trackID)') : 'no-hook'", tag: "go")
            } else {
                webView?.load(URLRequest(url: url))
            }
        }
    }

    func pause() {
        desiredPlaying = false
        awaitingConfirmation = false
        skipPending = false
        pendingCommand = false
        commandRetries = 2
        commandDeadline = Date().addingTimeInterval(1.5)
        log("暂停指令")
        evaluate("window.__codaSpotify ? window.__codaSpotify.pause() : 'no-hook'", tag: "pause")
    }

    func resume() {
        desiredPlaying = true
        awaitingConfirmation = false
        skipPending = false
        pendingCommand = true
        commandRetries = 2
        commandDeadline = Date().addingTimeInterval(1.5)
        activateAudioSession()
        log("继续指令")
        evaluate("window.__codaSpotify ? window.__codaSpotify.play() : 'no-hook'", tag: "play")
    }

    /// 离开 Spotify 这一路（切到原生引擎的其他平台）时停下网页的声音。
    func stop() {
        requestedTrackID = nil
        desiredPlaying = false
        awaitingConfirmation = false
        pendingCommand = nil
        skipPending = false
        adoptedWebTitle = nil
        spaFallback = nil
        evaluate("window.__codaSpotify ? window.__codaSpotify.pause() : 'no-hook'", tag: "stop")
    }

    /// 网页自己开始播的歌（不是从 Coda 曲目点进来的）：不重新加载页面，
    /// 只把它记成当前目标，好让切歌检测和暂停/继续都对上这一首。
    func adopt(trackID: String, title: String, observedTitle: String) {
        requestedTrackID = trackID
        requestedTitle = title
        adoptedWebTitle = observedTitle
        desiredPlaying = true
        awaitingConfirmation = false
        confirmAttempts = 0
        driftTicks = 0
        driftReportedTitle = ""
        pendingCommand = nil
        skipPending = false
        spaFallback = nil
    }

    /// 接管模式下 Coda 的「下一首/上一首」直接点网页播放器自己的切歌按钮。
    func skipForward() {
        desiredPlaying = true
        driftReportedTitle = ""
        pendingCommand = nil
        skipPending = true
        skipAttemptsLeft = 1
        skipDeadline = Date().addingTimeInterval(3)
        skipScript = "skipForward"
        log("下一首指令")
        evaluate("window.__codaSpotify ? window.__codaSpotify.skipForward() : 'no-hook'", tag: "next")
    }

    func skipPrevious() {
        desiredPlaying = true
        driftReportedTitle = ""
        pendingCommand = nil
        skipPending = true
        skipAttemptsLeft = 1
        skipDeadline = Date().addingTimeInterval(3)
        skipScript = "skipPrevious"
        log("上一首指令")
        evaluate("window.__codaSpotify ? window.__codaSpotify.skipPrevious() : 'no-hook'", tag: "prev")
    }

    private func activateAudioSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
    }

    // MARK: - Tick：确认、重试点击、登录态

    private func tick() {
        guard let webView else { return }
        if webView.url?.host?.contains("spotify.com") == true, !isPresented, !isLoggedIn {
            refreshLogin()
        }
        guard requestedTrackID != nil else { return }
        if let fallback = spaFallback {
            if Self.titleMatches(state.title, requestedTitle: requestedTitle) {
                spaFallback = nil
            } else if Date() >= fallback.deadline {
                spaFallback = nil
                if let url = URL(string: "https://open.spotify.com/track/\(fallback.trackID)") {
                    log("单页跳转未生效，整页加载曲目")
                    confirmAttempts = 0
                    webView.load(URLRequest(url: url))
                }
            }
        }
        if awaitingConfirmation {
            if Self.webIsPlaying(state),
               Self.titleMatches(state.title, requestedTitle: requestedTitle) {
                awaitingConfirmation = false
                confirmAttempts = 0
                return
            }
            guard desiredPlaying, confirmAttempts < 25 else { return }
            confirmAttempts += 1
            // 每 3 秒点一次：播放按钮可能要等页面渲染出来，也避免连点把播放又切成暂停。
            if confirmAttempts % 3 == 1 {
                let expected = adoptedWebTitle ?? requestedTitle
                if !state.title.isEmpty, Self.titleMatches(state.title, requestedTitle: expected) {
                    // 网页当前这首就是目标曲（只是被暂停了）：继续它。
                    evaluate("window.__codaSpotify ? window.__codaSpotify.play() : 'no-hook'", tag: "resume")
                } else {
                    // 曲目页的歌还没开始：只点曲目页自己的大播放键，别点底栏的全局切换键
                    // （底栏切换键会继续放网页里上一首，选 A 播出来是 B）。
                    evaluate("window.__codaSpotify ? window.__codaSpotify.playPage() : 'no-hook'", tag: "playPage")
                }
            }
            return
        }
        let playing = Self.webIsPlaying(state)
        let expectedTitle = adoptedWebTitle ?? requestedTitle
        // Coda 发出的暂停/继续还没在网页上生效：隔 2 秒再确认一次，最多重试 2 次。
        // 点到切换键后马上又在网页上翻回去，多半是网页状态回报慢半拍，连续猛点只会来回切。
        if let want = pendingCommand {
            if playing == want {
                pendingCommand = nil
                commandRetries = 0
            } else {
                if Date() >= commandDeadline {
                    if commandRetries > 0 {
                        commandRetries -= 1
                        commandDeadline = Date().addingTimeInterval(2)
                        log("指令未生效，重试")
                        if want {
                            evaluate("window.__codaSpotify ? window.__codaSpotify.play() : 'no-hook'", tag: "play")
                        } else {
                            evaluate("window.__codaSpotify ? window.__codaSpotify.pause() : 'no-hook'", tag: "pause")
                        }
                    } else {
                        pendingCommand = nil
                        log("指令未生效，放弃（网页仍为 \(playing ? "播放" : "暂停")）")
                    }
                }
                return
            }
        }
        // 上一首/下一首点过之后等 3 秒：歌名还没变才再点一次，避免把网页切过头。
        if skipPending {
            if !Self.titleMatches(state.title, requestedTitle: expectedTitle) {
                skipPending = false
            } else if Date() >= skipDeadline {
                if skipAttemptsLeft > 0 {
                    skipAttemptsLeft -= 1
                    skipDeadline = Date().addingTimeInterval(3)
                    log("切歌未生效，重试")
                    evaluate("window.__codaSpotify ? window.__codaSpotify.\(skipScript)() : 'no-hook'", tag: "retry-\(skipScript)")
                } else {
                    skipPending = false
                    log("切歌未生效，放弃")
                }
            }
            return
        }
        // 网页自己切到了别的歌（当前这首播完，Spotify 自动续播）。
        // 明确的短时长（小于 60 秒）多半是广告或插播，不当作切歌；读不到时长（0）时不过滤。
        if playing, !state.title.isEmpty, state.duration == 0 || state.duration >= 60,
           state.title != driftReportedTitle,
           !Self.titleMatches(state.title, requestedTitle: expectedTitle) {
            driftTicks += 1
            if driftTicks >= 2 {
                driftTicks = 0
                driftReportedTitle = state.title
                onTrackDrift?()
            }
        } else {
            driftTicks = 0
        }
    }

    /// 登录态看网页会话的 `sp_dc` Cookie。`showLoginIfNeeded` 只在页面加载完成时传：
    /// 要点歌却没登录时，把网页亮出来让用户登录。
    private func refreshLogin(showLoginIfNeeded: Bool = false) {
        guard let store = webView?.configuration.websiteDataStore.httpCookieStore else { return }
        Task { [weak self] in
            let cookies = await store.allCookies()
            let signedIn = cookies.contains { $0.name == "sp_dc" && !$0.value.isEmpty }
            guard let self else { return }
            if signedIn != self.isLoggedIn { self.isLoggedIn = signedIn }
            if showLoginIfNeeded, !signedIn, !self.isPresented {
                self.statusLine = "请先登录 Spotify 免费账号"
                self.isPresented = true
            }
        }
    }

    private func evaluate(_ script: String, tag: String = "js") {
        webView?.evaluateJavaScript(script) { [weak self] result, error in
            let text: String
            if let error {
                text = "JS 错误：\(error.localizedDescription)"
            } else {
                text = (result as? String) ?? "\(result ?? "nil")"
            }
            Task { @MainActor in
                self?.lastAction = text
                self?.log("\(tag) → \(text)")
            }
        }
    }

    private func log(_ line: String) {
        let formatter = SpotifyWebPlayer.timeFormatter
        eventLog.append("\(formatter.string(from: Date())) \(line)")
        if eventLog.count > 14 { eventLog.removeFirst(eventLog.count - 14) }
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private func handleMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        var next = MediaState()
        next.playbackState = object["playbackState"] as? String ?? "none"
        next.title = object["title"] as? String ?? ""
        next.artist = object["artist"] as? String ?? ""
        next.album = object["album"] as? String ?? ""
        next.art = object["art"] as? String ?? ""
        next.position = (object["t"] as? Double) ?? 0
        next.duration = (object["d"] as? Double) ?? 0
        next.paused = (object["paused"] as? Bool) ?? true
        next.url = object["url"] as? String ?? ""
        guard next != state else { return }
        let prevState = state.playbackState, prevTitle = state.title
        state = next
        updateStatusLine(next)
        if next.playbackState != prevState || next.title != prevTitle {
            log("网页 \(next.playbackState) paused=\(next.paused)「\(next.title)」")
        }
        if awaitingConfirmation, Self.webIsPlaying(next),
           Self.titleMatches(next.title, requestedTitle: requestedTitle) {
            awaitingConfirmation = false
            confirmAttempts = 0
        }
        onStateChange?(next)
    }

    private func updateStatusLine(_ state: MediaState) {
        let mode: String
        switch state.playbackState {
        case "playing": mode = "正在播放"
        case "paused": mode = "已暂停"
        default: mode = "未在播放"
        }
        if state.title.isEmpty {
            statusLine = isLoggedIn ? "网页已就绪（\(mode)）" : "未登录：请在网页里登录 Spotify 免费账号"
        } else {
            statusLine = "\(mode) · \(state.title) — \(state.artist)"
        }
    }

    private func webContentTerminated() {
        log("网页进程被系统回收，重新加载")
        let trackURL = requestedTrackID.flatMap { URL(string: "https://open.spotify.com/track/\($0)") }
        let lastURL = (state.url.hasPrefix("http") ? URL(string: state.url) : nil)
        let target = trackURL ?? lastURL ?? Self.homeURL
        spaFallback = nil
        pendingCommand = nil
        driftReportedTitle = ""
        awaitingConfirmation = requestedTrackID != nil && desiredPlaying
        confirmAttempts = 0
        webView?.load(URLRequest(url: target))
    }

    private func navigationFinished() {
        let wantsTrack = requestedTrackID != nil && desiredPlaying
        refreshLogin(showLoginIfNeeded: wantsTrack)
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        if let path = webView?.url?.path, let id = requestedTrackID, path.contains("/track/\(id)") {
            confirmAttempts = 0
            if !isLoggedIn { statusLine = "请先登录 Spotify 免费账号" }
            else { statusLine = "曲目页已加载，正在开始播放…" }
        } else if webView?.url?.host?.contains("spotify.com") == true, !isPresented, requestedTrackID == nil {
            statusLine = isLoggedIn ? "网页已就绪" : "未登录：请在网页里登录 Spotify 免费账号"
        }
    }

    // MARK: - Title matching

    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
    }

    /// 去掉括号/破折号后缀后的主标题：网页版与插件给的标题常差一个 "(Remastered)" 之类。
    static func baseTitle(_ text: String) -> String {
        let separators = CharacterSet(charactersIn: "([（【-–—")
        let head = text.unicodeScalars.prefix { !separators.contains($0) }
        return normalized(String(String.UnicodeScalarView(head)))
    }

    static func titleMatches(_ webTitle: String, requestedTitle: String) -> Bool {
        let a = normalized(webTitle), b = normalized(requestedTitle)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        let baseA = baseTitle(webTitle), baseB = baseTitle(requestedTitle)
        guard !baseA.isEmpty, !baseB.isEmpty else { return false }
        return baseA == baseB || (baseA.count >= 4 && baseB.count >= 4 && (baseA.contains(baseB) || baseB.contains(baseA)))
    }
}

// MARK: - WKNavigationDelegate / WKUIDelegate / WKScriptMessageHandler

extension SpotifyWebPlayer: WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    nonisolated func userContentController(_ userContentController: WKUserContentController,
                                           didReceive message: WKScriptMessage) {
        guard let text = message.body as? String else { return }
        Task { @MainActor [weak self] in self?.handleMessage(text) }
    }

    nonisolated func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        Self.policy(for: navigationAction.request.url)
    }

    /// 拦掉 spotify.app.link（移动端「打开 App」承接页）、App Store、spotify:// 跳转。
    nonisolated static func policy(for url: URL?) -> WKNavigationActionPolicy {
        let address = (url?.absoluteString ?? "").lowercased()
        let scheme = url?.scheme?.lowercased() ?? ""
        if address.contains("app.link") || scheme == "spotify" || scheme == "itms" || scheme == "itms-apps"
            || address.contains("apps.apple.com") || address.contains("itunes.apple.com") {
            return .cancel
        }
        return .allow
    }

    nonisolated func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        let path = webView.url?.path ?? ""
        Task { @MainActor [weak self] in self?.log("开始加载 \(path)") }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor [weak self] in self?.navigationFinished() }
    }

    /// 后台内存紧张时系统会回收 WKWebView 的网页进程（页面变白、声音停掉）：
    /// 把当前曲目页重新载入，播放中的话接着点播放恢复。
    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor [weak self] in self?.webContentTerminated() }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor [weak self] in self?.statusLine = "加载失败：\(error.localizedDescription)" }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor [weak self] in self?.statusLine = "加载失败：\(error.localizedDescription)" }
    }

    /// target=_blank / window.open：同窗口加载，别把登录流丢了。
    nonisolated func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                             for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
            Task { @MainActor in webView.load(URLRequest(url: url)) }
        }
        return nil
    }
}

// MARK: - 注入脚本

extension SpotifyWebPlayer {
    /// 在页面里：包一层 `window.__codaSpotify`（play / pause / toggle），每秒把
    /// mediaSession 与 <audio> 的状态发给原生。只用 DOM 点击，不碰请求与解密。
    static let hookScript = #"""
    (function(){
      if (window.__codaSpotify) return;
      function post(obj){
        try { window.webkit.messageHandlers.spotifyWeb.postMessage(JSON.stringify(obj)); } catch(e) {}
      }
      // 记下 Spotify 自己注册的 mediaSession 动作（播/暂/上一首/下一首），
      // 网页没有可点的播放按钮时直接调它的处理函数，走系统控制同一条路。
      var msHandlers = {};
      try {
        var msObj = navigator.mediaSession;
        if (msObj && msObj.setActionHandler) {
          var origSetActionHandler = msObj.setActionHandler.bind(msObj);
          msObj.setActionHandler = function(action, handler) {
            msHandlers[action] = handler;
            return origSetActionHandler(action, handler);
          };
        }
      } catch(e) {}
      function callMsHandler(action){
        var h = msHandlers[action];
        if (typeof h !== 'function') return false;
        try { h({ action: action }); return true; } catch(e) { return false; }
      }
      // 同一个动作 1.5 秒内只点一次：网页状态回报慢时，连点会把播放/暂停来回切。
      var gateState = { action: '', at: 0 };
      function gate(action, mark){
        var now = Date.now();
        if (mark) { gateState = { action: action, at: now }; return false; }
        return gateState.action === action && (now - gateState.at) < 1500;
      }
      function labelOf(el){
        if (!el) return '';
        return (el.getAttribute('aria-label') || el.getAttribute('title') || el.innerText || '').trim().slice(0, 60);
      }
      function visible(el){
        if (!el) return false;
        var r = el.getBoundingClientRect();
        if (r.width <= 0 || r.height <= 0) return false;
        var s = window.getComputedStyle(el);
        return s.visibility !== 'hidden' && s.display !== 'none' && s.opacity !== '0';
      }
      function allButtons(){
        var out = [];
        document.querySelectorAll('button, [role="button"]').forEach(function(b){ if (visible(b)) out.push(b); });
        return out;
      }
      function testid(id){ return document.querySelector('[data-testid="' + id + '"]'); }
      function audioEl(){ return document.querySelector('audio') || document.querySelector('video'); }
      // 以 <audio> 的 paused 为准：媒体会话的 playbackState 在 WebKit 里不一定可靠。
      function isPlaying(){
        var a = audioEl();
        if (a) return !a.paused && !a.ended;
        var ms = navigator.mediaSession;
        return !!(ms && ms.playbackState === 'playing');
      }
      function clickEl(el){
        if (!el) return false;
        try { el.click(); return true; } catch(e) { return false; }
      }
      function anyButton(re){
        var list = document.querySelectorAll('button, [role="button"]');
        for (var i = 0; i < list.length; i++) {
          if (re.test(labelOf(list[i]))) return list[i];
        }
        return null;
      }
      // "1:23" / "1:02:03" → 秒；解析不了返回 -1。
      function parseClock(text){
        if (!text) return -1;
        var m = String(text).trim().replace('-', '').match(/^(?:(\d+):)?(\d+):(\d+)$/);
        if (!m) return -1;
        var h = m[1] ? parseInt(m[1], 10) : 0;
        return h * 3600 + parseInt(m[2], 10) * 60 + parseInt(m[3], 10);
      }
      function progressInfo(){
        var a = audioEl();
        if (a && isFinite(a.duration) && a.duration > 0) {
          return { t: a.currentTime, d: a.duration, src: 'audio' };
        }
        // Spotify 网页的音频不在 DOM 里：进度从底栏的「已播 / 总时长」文字和进度条读。
        var t = -1, d = -1, src = 'none';
        var posEl = document.querySelector('[data-testid="playback-position"]');
        var durEl = document.querySelector('[data-testid="playback-duration"]');
        if (posEl) { var pt = parseClock(posEl.textContent); if (pt >= 0) { t = pt; src = 'position-text'; } }
        if (durEl) { var dt = parseClock(durEl.textContent); if (dt >= 0) d = dt; }
        var bar = document.querySelector('[data-testid="progress-bar"]')
          || document.querySelector('[role="slider"][data-testid*="progress" i]')
          || document.querySelector('[role="slider"][aria-label*="seek" i]');
        if (bar) {
          var now = parseFloat(bar.getAttribute('aria-valuenow'));
          var max = parseFloat(bar.getAttribute('aria-valuemax'));
          if (t < 0 && isFinite(now)) {
            if (isFinite(max) && max > 100) {
              t = now;
              if (d <= 0) d = max;
              src = 'bar-seconds';
            } else if (isFinite(max) && max > 0 && d > 0) {
              t = d * now / max;
              src = 'bar-ratio';
            }
          }
          if (d <= 0) {
            var vt = bar.getAttribute('aria-valuetext') || '';
            var parts = vt.split(/\s*(?:of|\/|／|,)\s*/i);
            if (parts.length >= 2) {
              var at = parseClock(parts[0]), ad = parseClock(parts[1]);
              if (d <= 0 && ad >= 0) d = ad;
              if (t < 0 && at >= 0) t = at;
            }
          }
        }
        return { t: t >= 0 ? t : 0, d: d >= 0 ? d : 0, src: src };
      }
      function snapshot(){
        var ms = navigator.mediaSession;
        var m = ms && ms.metadata;
        var a = audioEl();
        var pi = progressInfo();
        return {
          playbackState: (ms && ms.playbackState) || 'none',
          title: (m && m.title) || '',
          artist: (m && m.artist) || '',
          album: (m && m.album) || '',
          art: (m && m.artwork && m.artwork.length) ? m.artwork[m.artwork.length - 1].src : '',
          t: Math.round(pi.t * 10) / 10,
          d: Math.round(pi.d * 10) / 10,
          paused: a ? a.paused : !(ms && ms.playbackState === 'playing'),
          url: location.href
        };
      }
      window.__codaSpotify = {
        status: function(){
          var a = audioEl();
          var ms = navigator.mediaSession;
          var ids = [], seen = {}, all = document.querySelectorAll('[data-testid]');
          for (var i = 0; i < all.length && ids.length < 30; i++) {
            var id = all[i].getAttribute('data-testid');
            if (id && !seen[id]) { seen[id] = 1; ids.push(id); }
          }
          var btns = [], bl = document.querySelectorAll('button, [role="button"]');
          for (var j = 0; j < bl.length && btns.length < 16; j++) {
            btns.push((bl[j].getAttribute('data-testid') || '') + '|' + labelOf(bl[j]));
          }
          return JSON.stringify({
            playing: isPlaying(),
            hasAudio: !!a,
            audioPaused: a ? a.paused : null,
            ms: ms ? ms.playbackState : null,
            handlers: Object.keys(msHandlers).join(','),
            progressBar: !!document.querySelector('[data-testid="progress-bar"], [data-testid*="progressbar" i]'),
            progress: progressInfo(),
            playBtnLabel: labelOf(testid('play-button')),
            toggleLabel: labelOf(testid('control-button-playpause')),
            path: location.pathname,
            testids: ids.join(','),
            buttons: btns.join(' ; ')
          });
        },
        play: function(){
          // 继续网页里当前这首（同曲 resume）。
          if (isPlaying()) return 'already-playing';
          if (gate('play')) return 'throttled';
          // 文案为「播放/继续」的按钮 → 底栏播放/暂停切换键 → mediaSession play 处理函数 → <audio>。
          var cands = [anyButton(/^(resume|继续|play|播放)/i), testid('control-button-playpause')];
          for (var i = 0; i < cands.length; i++) {
            if (cands[i] && clickEl(cands[i])) { gate('play', true); return 'clicked:' + (labelOf(cands[i]) || (cands[i].getAttribute('data-testid') || '')); }
          }
          if (callMsHandler('play')) { gate('play', true); return 'handler:play'; }
          var a = audioEl();
          if (a) { try { var p = a.play(); if (p && p.catch) p.catch(function(){}); gate('play', true); return 'audio.play'; } catch(e) { return 'audio.play 失败：' + e; } }
          return 'no-button';
        },
        playPage: function(){
          // 播放当前曲目页这首歌：只点曲目页自己的大播放键（[data-testid="play-button"]），
          // 不点底栏的全局切换键（那个键会继续放网页里上一首）。
          var pb = testid('play-button');
          if (pb) {
            var lab = labelOf(pb);
            if (/^(pause|暂停)/i.test(lab)) return 'page-already-playing';
            if (gate('playPage')) return 'throttled';
            if (clickEl(pb)) { gate('playPage', true); return 'clicked-playbtn:' + lab; }
          }
          if (gate('playPage')) return 'throttled';
          if (callMsHandler('play')) { gate('playPage', true); return 'handler:play'; }
          var a = audioEl();
          if (a) { try { var p = a.play(); if (p && p.catch) p.catch(function(){}); gate('playPage', true); return 'audio.play'; } catch(e) {} }
          return 'no-button';
        },
        pause: function(){
          if (!isPlaying()) return 'already-paused';
          if (gate('pause')) return 'throttled';
          // 文案为「暂停」的按钮 → mediaSession pause 处理函数（幂等，重试安全）→ 底栏切换键 → <audio>。
          var p = anyButton(/^(pause|暂停)/i);
          if (p && clickEl(p)) { gate('pause', true); return 'clicked:' + labelOf(p); }
          if (callMsHandler('pause')) { gate('pause', true); return 'handler:pause'; }
          var t = testid('control-button-playpause');
          if (t && clickEl(t)) { gate('pause', true); return 'clicked-testid:' + labelOf(t); }
          var a = audioEl();
          if (a) { try { a.pause(); gate('pause', true); return 'audio.paused'; } catch(e) {} }
          return 'no-button';
        },
        go: function(path){
          try {
            window.history.pushState({}, '', path);
            window.dispatchEvent(new PopStateEvent('popstate', { state: {} }));
            return 'pushstate:' + path;
          } catch(e) { return 'go-error:' + e; }
        },
        seek: function(ratio){
          var bar = document.querySelector('[data-testid="progress-bar"]')
            || document.querySelector('[role="slider"][data-testid*="progress" i]')
            || document.querySelector('[data-testid*="progressbar" i]');
          if (!bar) return 'no-progressbar';
          var range = bar.querySelector('input[type="range"]');
          if (range) {
            var min = isFinite(range.min) ? Number(range.min) : 0;
            var max = isFinite(range.max) && Number(range.max) > 0 ? Number(range.max) : 100;
            range.value = String(min + (max - min) * ratio);
            try { range.dispatchEvent(new Event('input', { bubbles: true })); } catch(e) {}
            try { range.dispatchEvent(new Event('change', { bubbles: true })); } catch(e) {}
            return 'seek-range:' + Math.round(ratio * 100) + '%';
          }
          var r = bar.getBoundingClientRect();
          if (r.width <= 0) return 'progressbar-zero';
          var x = r.left + Math.min(1, Math.max(0, ratio)) * r.width;
          var y = r.top + r.height / 2;
          var base = { bubbles: true, cancelable: true, clientX: x, clientY: y, view: window };
          var down = { bubbles: true, cancelable: true, clientX: x, clientY: y, button: 0, buttons: 1 };
          var up = { bubbles: true, cancelable: true, clientX: x, clientY: y, button: 0, buttons: 0 };
          try {
            if (window.PointerEvent) {
              bar.dispatchEvent(new PointerEvent('pointerdown', Object.assign({ pointerId: 1, pointerType: 'mouse', isPrimary: true }, down)));
            }
            bar.dispatchEvent(new MouseEvent('mousedown', down));
            if (window.PointerEvent) {
              bar.dispatchEvent(new PointerEvent('pointerup', Object.assign({ pointerId: 1, pointerType: 'mouse', isPrimary: true }, up)));
            }
            bar.dispatchEvent(new MouseEvent('mouseup', up));
            bar.dispatchEvent(new MouseEvent('click', up));
            return 'seek-click:' + Math.round(ratio * 100) + '%';
          } catch(e) { return 'seek-error:' + e; }
        },
        skipForward: function(){
          var el = testid('control-button-skip-forward') || anyButton(/^(next|skip|下一首|跳到下一首)/i);
          if (el && clickEl(el)) return 'clicked:' + (labelOf(el) || 'testid');
          if (callMsHandler('nexttrack')) return 'handler:nexttrack';
          return 'no-button';
        },
        skipPrevious: function(){
          var el = testid('control-button-skip-back') || anyButton(/^(previous|上一首|跳到上一首)/i);
          if (el && clickEl(el)) return 'clicked:' + (labelOf(el) || 'testid');
          if (callMsHandler('previoustrack')) return 'handler:previoustrack';
          return 'no-button';
        },
        buttons: function(){
          var list = document.querySelectorAll('button, [role="button"]');
          var out = [];
          for (var i = 0; i < list.length && out.length < 40; i++) {
            out.push((list[i].getAttribute('data-testid') || '') + '|' + labelOf(list[i]));
          }
          return JSON.stringify(out);
        }
      };
      var lastKey = '';
      function tick(){
        try {
          var s = snapshot();
          var key = [s.playbackState, s.title, s.artist, s.album, s.d, s.t, s.paused, s.url].join('|');
          if (key !== lastKey) { lastKey = key; post(s); }
        } catch(e) {}
      }
      setInterval(tick, 500);
      tick();
    })();
    """#
}

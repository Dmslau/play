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

    /// 默认移动 WebView UA（Mobile/15E148，无 Safari 标记）会被 Spotify 判成站内 WebView；
    /// 真 Safari 的 UA 才会给完整的移动网页播放器。
    static let safariUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.7 Mobile/15E148 Safari/604.1"
    private static let messageName = "spotifyWeb"
    private static let homeURL = URL(string: "https://open.spotify.com/")!

    /// webView 已创建：根视图只在为 true 后挂载它，避免启动时就加载网页。
    @Published private(set) var isActive = false
    /// 全屏展示网页（登录或手动操作）；关闭后网页仍在窗口里后台运行。
    @Published var isPresented = false
    @Published private(set) var state = MediaState()
    @Published private(set) var isLoggedIn = false
    @Published private(set) var statusLine = "未启动"
    @Published private(set) var lastAction = ""

    private(set) var webView: WKWebView?

    /// 播放请求：目标曲目及其标题。确认网页已经切到这一首之前，每秒尝试点一次播放。
    private var requestedTrackID: String?
    private var requestedTitle = ""
    private var desiredPlaying = false
    private var awaitingConfirmation = false
    private var confirmAttempts = 0
    private var driftTicks = 0
    private var driftReportedTitle = ""
    private var tickTask: Task<Void, Never>?

    /// 网页 state 变化（每秒或状态改变时）。
    var onStateChange: ((MediaState) -> Void)?
    /// 网页自己切到了别的歌（当前这首播完，Spotify 自动放了下一首）。
    var onTrackDrift: (() -> Void)?

    private override init() { super.init() }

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
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: configuration)
        view.customUserAgent = Self.safariUA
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
        if !isPresented, requestedTrackID == nil, webView?.url?.path == "/" {
            statusLine = isLoggedIn ? "网页已就绪" : "未登录：请在网页里登录 Spotify 免费账号"
        }
    }

    func dismiss() { isPresented = false }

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
        let onSameTrack = webView?.url?.path.hasSuffix("/track/\(trackID)") == true
        if onSameTrack {
            evaluate("window.__codaSpotify ? window.__codaSpotify.play() : 'no-hook'")
        } else {
            guard let url = URL(string: "https://open.spotify.com/track/\(trackID)") else { return }
            statusLine = "正在打开曲目页…"
            webView?.load(URLRequest(url: url))
        }
    }

    func pause() {
        desiredPlaying = false
        awaitingConfirmation = false
        evaluate("window.__codaSpotify ? window.__codaSpotify.pause() : 'no-hook'")
    }

    func resume() {
        desiredPlaying = true
        awaitingConfirmation = false
        activateAudioSession()
        evaluate("window.__codaSpotify ? window.__codaSpotify.play() : 'no-hook'")
    }

    /// 离开 Spotify 这一路（切到原生引擎的其他平台）时停下网页的声音。
    func stop() {
        requestedTrackID = nil
        desiredPlaying = false
        awaitingConfirmation = false
        evaluate("window.__codaSpotify ? window.__codaSpotify.pause() : 'no-hook'")
    }

    /// 网页自己开始播的歌（不是从 Coda 曲目点进来的）：不重新加载页面，
    /// 只把它记成当前目标，好让切歌检测和暂停/继续都对上这一首。
    func adopt(trackID: String, title: String) {
        requestedTrackID = trackID
        requestedTitle = title
        desiredPlaying = true
        awaitingConfirmation = false
        confirmAttempts = 0
        driftTicks = 0
        driftReportedTitle = ""
    }

    /// 接管模式下 Coda 的「下一首/上一首」直接点网页播放器自己的切歌按钮。
    func skipForward() {
        desiredPlaying = true
        driftReportedTitle = ""
        evaluate("window.__codaSpotify ? window.__codaSpotify.skipForward() : 'no-hook'")
    }

    func skipPrevious() {
        desiredPlaying = true
        driftReportedTitle = ""
        evaluate("window.__codaSpotify ? window.__codaSpotify.skipPrevious() : 'no-hook'")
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
        if awaitingConfirmation {
            if state.playbackState == "playing",
               Self.titleMatches(state.title, requestedTitle: requestedTitle) {
                awaitingConfirmation = false
                confirmAttempts = 0
                return
            }
            guard desiredPlaying, confirmAttempts < 25 else { return }
            confirmAttempts += 1
            // 每 3 秒点一次：播放按钮可能要等页面渲染出来，也避免连点把播放又切成暂停。
            if confirmAttempts % 3 == 1 {
                evaluate("window.__codaSpotify ? window.__codaSpotify.play() : 'no-hook'")
            }
            return
        }
        // 网页自己切到了别的歌（当前这首播完，Spotify 自动续播）。
        // 明确的短时长（小于 60 秒）多半是广告或插播，不当作切歌；读不到时长（0）时不过滤。
        let playing = state.playbackState == "playing" && !state.paused
        if playing, !state.title.isEmpty, state.duration == 0 || state.duration >= 60,
           state.title != driftReportedTitle,
           !Self.titleMatches(state.title, requestedTitle: requestedTitle) {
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

    private func evaluate(_ script: String) {
        webView?.evaluateJavaScript(script) { [weak self] result, error in
            let text: String
            if let error {
                text = "JS 错误：\(error.localizedDescription)"
            } else {
                text = (result as? String) ?? "\(result ?? "nil")"
            }
            Task { @MainActor in self?.lastAction = text }
        }
    }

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
        state = next
        updateStatusLine(next)
        if awaitingConfirmation, next.playbackState == "playing",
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

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor [weak self] in self?.navigationFinished() }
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
      function findToggle(wantPause){
        var t = document.querySelector('[data-testid="control-button-playpause"]');
        if (visible(t)) return t;
        var re = wantPause ? /^(pause|暂停)/i : /^(play|resume|播放|继续)/i;
        var list = allButtons();
        for (var i = 0; i < list.length; i++) {
          if (re.test(labelOf(list[i]))) return list[i];
        }
        return null;
      }
      function findPlayButton(){
        var list = allButtons();
        for (var i = 0; i < list.length; i++) {
          var id = list[i].getAttribute('data-testid') || '';
          if ((id === 'play-button' || id === 'control-button-playpause') && !/pause|暂停/i.test(labelOf(list[i]))) return list[i];
        }
        for (var j = 0; j < list.length; j++) {
          if (/^(play|播放|resume|继续)/i.test(labelOf(list[j]))) return list[j];
        }
        return null;
      }
      function snapshot(){
        var ms = navigator.mediaSession;
        var m = ms && ms.metadata;
        var a = document.querySelector('audio') || document.querySelector('video');
        return {
          playbackState: (ms && ms.playbackState) || 'none',
          title: (m && m.title) || '',
          artist: (m && m.artist) || '',
          album: (m && m.album) || '',
          art: (m && m.artwork && m.artwork.length) ? m.artwork[m.artwork.length - 1].src : '',
          t: (a && isFinite(a.currentTime)) ? Math.round(a.currentTime * 10) / 10 : 0,
          d: (a && isFinite(a.duration)) ? Math.round(a.duration * 10) / 10 : 0,
          paused: a ? a.paused : true,
          url: location.href
        };
      }
      window.__codaSpotify = {
        play: function(){
          var ms = navigator.mediaSession;
          if (ms && ms.playbackState === 'playing') return 'already-playing';
          var b = findPlayButton() || findToggle(false);
          if (b) { try { b.click(); } catch(e) {} return 'clicked:' + labelOf(b); }
          return 'no-button';
        },
        pause: function(){
          var ms = navigator.mediaSession;
          if (ms && ms.playbackState !== 'playing') return 'not-playing';
          var b = findToggle(true);
          if (b) { try { b.click(); } catch(e) {} return 'clicked:' + labelOf(b); }
          var t = document.querySelector('[data-testid="control-button-playpause"]');
          if (t) { try { t.click(); } catch(e) {} return 'clicked-testid'; }
          return 'no-button';
        },
        skipForward: function(){
          var b = document.querySelector('[data-testid="control-button-skip-forward"]');
          if (visible(b)) { try { b.click(); } catch(e) {} return 'clicked-forward'; }
          var list = allButtons();
          for (var i = 0; i < list.length; i++) {
            if (/^(next|skip|下一首|跳到下一首)/i.test(labelOf(list[i]))) { try { list[i].click(); } catch(e) {} return 'clicked:' + labelOf(list[i]); }
          }
          return 'no-button';
        },
        skipPrevious: function(){
          var b = document.querySelector('[data-testid="control-button-skip-back"]');
          if (visible(b)) { try { b.click(); } catch(e) {} return 'clicked-back'; }
          var list = allButtons();
          for (var i = 0; i < list.length; i++) {
            if (/^(previous|上一首|跳到上一首)/i.test(labelOf(list[i]))) { try { list[i].click(); } catch(e) {} return 'clicked:' + labelOf(list[i]); }
          }
          return 'no-button';
        },
        buttons: function(){
          return JSON.stringify(allButtons().map(function(b){
            return (b.getAttribute('data-testid') || '') + '|' + labelOf(b);
          }).slice(0, 40));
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

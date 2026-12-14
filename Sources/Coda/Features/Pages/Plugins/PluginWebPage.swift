import SwiftUI
import WebKit

/// One background web page a plugin runs scripts in (`coda.ui.openPage`), for
/// sign-ins whose requests must come from the platform's own web components.
/// It has its own cookie jar, its main frame stays on the address's origin, and
/// it is only seen while the plugin shows it on the sign-in page.
@MainActor
final class PluginWebPage: NSObject, PluginPage, Identifiable, WKNavigationDelegate {
    static let loadTimeout: TimeInterval = 15
    private static let fetchHandler = "codaFetch"

    let id = UUID()
    let plugin: PluginManifest
    let webView: WKWebView
    private(set) var title = ""
    private let request: PluginPageRequest
    private weak var interface: PluginInterface?
    private var navigation: CheckedContinuation<Void, Error>?
    private var navigationTimeout: Task<Void, Never>?
    private var isLost = false
    private var isClosed = false

    init(request: PluginPageRequest, plugin: PluginManifest, interface: PluginInterface) {
        self.request = request
        self.plugin = plugin
        self.interface = interface
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // Off screen until shown; pages still measure a usual window.
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 900, height: 600), configuration: configuration)
        super.init()
        webView.customUserAgent = request.userAgent
        webView.navigationDelegate = self
        if !request.fetchHosts.isEmpty {
            configuration.userContentController.addScriptMessageHandler(WeakHandler(self), contentWorld: .page, name: Self.fetchHandler)
        }
    }

    // MARK: PluginPage

    /// Loads the address again, keeping the cookies. The root document may be
    /// an error page: only its origin matters.
    func load() async throws {
        guard !isClosed else { throw PluginError.pageClosed }
        finishNavigation(.failure(CancellationError()))
        isLost = false
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            navigation = continuation
            navigationTimeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(Self.loadTimeout)) } catch { return }
                self?.webView.stopLoading()
                self?.finishNavigation(.failure(PluginError.timedOut))
            }
            webView.load(URLRequest(url: request.url))
        }
    }

    func evaluate(_ script: String, arguments: [String: JSONValue]) async throws -> JSONValue {
        try await running {
            let value = try await self.webView.callAsyncJavaScript(script, arguments: arguments.mapValues(\.any), in: nil, contentWorld: .page)
            guard let value else { return JSONValue.null }
            return JSONValue(any: value) ?? .null
        }
    }

    /// Runs a script of the plugin's package as the page's own, which the
    /// page's network policy cannot block.
    func runPackageScript(_ source: String) async throws {
        _ = try await running { _ = try await self.webView.evaluateJavaScript(source + "\n;true") }
    }

    private func running<T>(_ body: () async throws -> T) async throws -> T {
        guard !isClosed else { throw PluginError.pageClosed }
        guard !isLost else { throw PluginError.pageLost }
        do { return try await body() } catch {
            if isClosed { throw PluginError.pageClosed }
            if isLost || (error as? WKError)?.code == .webContentProcessTerminated {
                isLost = true
                throw PluginError.pageLost
            }
            let message = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String
            throw PluginError.host("page-script", message ?? error.localizedDescription)
        }
    }

    func cookies() async -> [[String: String]] {
        await allCookies().map { ["name": $0.name, "value": $0.value, "domain": $0.domain, "path": $0.path] }
    }

    func show(title: String?) throws {
        guard !isClosed else { throw PluginError.pageClosed }
        self.title = title ?? plugin.name.localized
        guard let interface, interface.show(self) else {
            throw PluginError.host("unavailable", String(localized: "只能在登录页打开时显示网页"))
        }
    }

    func hide() { interface?.hide(self) }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        hide()
        finishNavigation(.failure(PluginError.pageClosed))
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
        webView.loadHTMLString("", baseURL: nil)
    }

    /// The user closed the page: the plugin's script learns it from an event.
    func dismiss() {
        hide()
        webView.evaluateJavaScript("window.dispatchEvent(new Event('coda:dismiss'))", completionHandler: nil)
    }

    private func allCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
    }

    // MARK: WKNavigationDelegate

    private func finishNavigation(_ result: Result<Void, Error>) {
        navigationTimeout?.cancel()
        navigationTimeout = nil
        let continuation = navigation
        navigation = nil
        continuation?.resume(with: result)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finishNavigation(.success(())) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishNavigation(.failure(PluginError.host("network", error.localizedDescription)))
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishNavigation(.failure(PluginError.host("network", error.localizedDescription)))
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isLost = true
        hide()
        finishNavigation(.failure(PluginError.pageLost))
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        if action.targetFrame?.isMainFrame == false {
            let allowed = url.scheme == "about" || (url.scheme == "https" && url.host.map(plugin.allows(host:)) == true)
            decisionHandler(allowed ? .allow : .cancel)
        } else {
            decisionHandler(Self.sameOrigin(url, request.url) ? .allow : .cancel)
        }
    }

    static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        a.scheme?.lowercased() == b.scheme?.lowercased() && a.host?.lowercased() == b.host?.lowercased() && a.port == b.port
    }

    // MARK: Requests for the page (`window.webkit.messageHandlers.codaFetch`)

    /// The user content controller keeps its handlers; this one must not keep the page.
    private final class WeakHandler: NSObject, WKScriptMessageHandlerWithReply {
        weak var page: PluginWebPage?
        init(_ page: PluginWebPage) { self.page = page }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
            guard let page else { replyHandler(nil, "closed"); return }
            page.answer(message, replyHandler)
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        return URLSession(configuration: configuration)
    }()

    /// Sends a request CORS would stop, with the page's own cookies: only from
    /// the main frame, only to the hosts named in `openPage`.
    private func answer(_ message: WKScriptMessage, _ replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        let origin = message.frameInfo.securityOrigin
        guard !isClosed, message.frameInfo.isMainFrame, origin.protocol == request.url.scheme, origin.host == request.url.host,
              let outgoing = Self.fetchRequest(message.body, page: request) else { replyHandler(nil, "rejected"); return }
        Task {
            do { replyHandler(try await perform(outgoing), nil) } catch { replyHandler(nil, "network") }
        }
    }

    static func fetchRequest(_ body: Any, page: PluginPageRequest) -> URLRequest? {
        guard let object = body as? [String: Any], let address = object["url"] as? String, let url = URL(string: address),
              url.scheme == "https", url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              let host = url.host?.lowercased(), page.fetchHosts.contains(host) else { return nil }
        let method = (object["method"] as? String ?? "GET").uppercased()
        guard ["GET", "POST"].contains(method) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = method
        let reserved: Set<String> = ["cookie", "cookie2", "host", "origin", "referer", "content-length", "connection", "user-agent"]
        for (name, value) in object["headers"] as? [String: Any] ?? [:]
        where !reserved.contains(name.lowercased()) && !name.lowercased().hasPrefix("sec-") {
            request.setValue("\(value)", forHTTPHeaderField: name)
        }
        if method == "POST", let text = object["body"] as? String { request.httpBody = Data(text.utf8) }
        if let agent = object["userAgent"] as? String, !agent.isEmpty { request.setValue(agent, forHTTPHeaderField: "User-Agent") }
        let origin = "\(page.url.scheme ?? "https")://\(page.url.host ?? "")"
        request.setValue(origin, forHTTPHeaderField: "Origin")
        request.setValue(origin + "/", forHTTPHeaderField: "Referer")
        return request
    }

    static func cookies(_ cookies: [HTTPCookie], matching url: URL) -> [HTTPCookie] {
        guard let host = url.host?.lowercased() else { return [] }
        let path = url.path.isEmpty ? "/" : url.path
        return cookies.filter { cookie in
            let domain = cookie.domain.lowercased()
            let bare = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
            let matches = host == bare || (domain.hasPrefix(".") && host.hasSuffix("." + bare))
            return matches && path.hasPrefix(cookie.path) && (cookie.expiresDate ?? .distantFuture) > Date()
        }
    }

    private func perform(_ outgoing: URLRequest) async throws -> [String: Any] {
        guard let url = outgoing.url else { throw URLError(.badURL) }
        var outgoing = outgoing
        let header = Self.cookies(await allCookies(), matching: url).map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        if !header.isEmpty { outgoing.setValue(header, forHTTPHeaderField: "Cookie") }
        // Never follows redirects: the cookies must not reach another host.
        let (data, response) = try await Self.session.data(for: outgoing, delegate: NoRedirect())
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        let fields = http.allHeaderFields.reduce(into: [String: String]()) { $0["\($1.key)"] = "\($1.value)" }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: http.url ?? url) { await store.setCookie(cookie) }
        return ["status": http.statusCode, "body": String(decoding: data, as: UTF8.self), "url": (http.url ?? url).absoluteString,
                "headers": fields.filter { $0.key.lowercased() != "set-cookie" }]
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }
}

/// A plugin's page over the sign-in page.
struct PluginWebPageView: View {
    let page: PluginWebPage

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.Spacing.component) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(page.title).font(Theme.Typography.sectionTitle)
                    Text("由插件「\(page.plugin.name.localized)」打开")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button("取消") { page.dismiss() }
            }
            .padding(Theme.Layout.contentInset)
            PluginWebBrowser(webView: page.webView)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if os(macOS)
        .frame(minWidth: 760, minHeight: 600)
        #endif
    }
}

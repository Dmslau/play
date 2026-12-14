import SwiftUI
import UniformTypeIdentifiers
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// What plugins may show: a web page for signing in, a file picker, a toast,
/// and an external link (`coda.ui`, `coda.files.pick`). Each is shown with the
/// plugin's name, so the user knows who asked.
@MainActor
final class PluginInterface: ObservableObject, PluginInterfaceServices {
    static let shared = PluginInterface()

    @Published var webSession: PluginWebSession?
    /// The plugin page shown over the sign-in page.
    @Published private(set) var page: PluginWebPage?
    /// Sign-ins in progress, the only places that show a plugin page.
    private let signIns = NSHashTable<ScriptQRLogin>.weakObjects()
    #if os(iOS)
    private let picker = FilePicker()
    #endif

    private init() {}

    func install() { PluginServices.interface = self }

    func openWebSession(_ request: PluginWebSessionRequest, plugin: PluginManifest) async throws -> PluginWebSessionResult {
        // One page at a time; a new request ends the previous one.
        webSession?.finish(.failure(CancellationError()))
        let session = PluginWebSession(request: request, plugin: plugin, isOverSignIn: isSigningIn(plugin))
        webSession = session
        defer { if webSession === session { webSession = nil } }
        return try await withTaskCancellationHandler { try await session.run() } onCancel: { Task { @MainActor in session.cancel() } }
    }

    func openPage(_ request: PluginPageRequest, plugin: PluginManifest) -> any PluginPage {
        PluginWebPage(request: request, plugin: plugin, interface: self)
    }

    func register(_ login: ScriptQRLogin) { signIns.add(login) }

    private func isSigningIn(_ plugin: PluginManifest) -> Bool { signIns.allObjects.contains { $0.pluginID == plugin.id } }

    func show(_ page: PluginWebPage) -> Bool {
        guard isSigningIn(page.plugin) else { return false }
        if self.page !== page { self.page?.dismiss() }
        self.page = page
        return true
    }

    func hide(_ page: PluginWebPage) { if self.page === page { self.page = nil } }

    func openExternal(_ url: URL) {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    func toast(_ text: String, plugin: PluginManifest) {
        ToastCenter.shared.show("\(plugin.name.localized)：\(text.prefix(200))")
    }

    func pickFile(types: [String], plugin: PluginManifest) async throws -> URL? {
        let contentTypes = types.compactMap { UTType(filenameExtension: $0) ?? UTType($0) }
        let allowed = contentTypes.isEmpty ? [UTType.item] : contentTypes
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = allowed
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = String(localized: "「\(plugin.name.localized)」请求选择一个文件")
        return await withCheckedContinuation { continuation in
            panel.begin { response in continuation.resume(returning: response == .OK ? panel.url : nil) }
        }
        #else
        return try await withCheckedThrowingContinuation { continuation in
            picker.present(allowed, asCopy: true) { result in
                switch result {
                case .success(let urls): continuation.resume(returning: urls.first)
                case .failure(let error) where (error as NSError).code == NSUserCancelledError: continuation.resume(returning: nil)
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
        }
        #endif
    }
}

/// One plugin sign-in page: an isolated web view whose cookies go back to the
/// plugin once the page reaches the address or sets the cookie it waits for.
@MainActor
final class PluginWebSession: NSObject, ObservableObject, Identifiable, WKNavigationDelegate, WKUIDelegate {
    let id = UUID()
    let request: PluginWebSessionRequest
    let pluginID: String
    let pluginName: String
    /// Asked for during the plugin's sign-in: the sign-in page shows it, because
    /// the main window cannot present anything while that page is open.
    let isOverSignIn: Bool
    let webView: WKWebView
    @Published private(set) var address = ""
    @Published private(set) var isLoading = false
    private var continuation: CheckedContinuation<PluginWebSessionResult, Error>?
    private var finished = false
    private var cookieWatch: Task<Void, Never>?

    init(request: PluginWebSessionRequest, plugin: PluginManifest, isOverSignIn: Bool) {
        self.request = request
        pluginID = plugin.id
        pluginName = plugin.name.localized
        self.isOverSignIn = isOverSignIn
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.customUserAgent = request.userAgent
        webView.navigationDelegate = self
        webView.uiDelegate = self
    }

    var title: String { request.title ?? String(localized: "\(pluginName) 登录") }

    func run() async throws -> PluginWebSessionResult {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        for cookie in request.cookies {
            guard let name = cookie["name"], let value = cookie["value"] else { continue }
            var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .path: cookie["path"] ?? "/"]
            properties[.domain] = cookie["domain"] ?? request.url.host ?? ""
            if let made = HTTPCookie(properties: properties) { await store.setCookie(made) }
        }
        return try await withCheckedThrowingContinuation { continuation in
            guard !finished else { return continuation.resume(throwing: CancellationError()) }
            self.continuation = continuation
            webView.load(URLRequest(url: request.url))
            watchCookies()
        }
    }

    func cancel() { finish(.failure(CancellationError())) }

    func finish(_ result: Result<PluginWebSessionResult, Error>) {
        guard !finished else { return }
        finished = true
        cookieWatch?.cancel()
        webView.stopLoading()
        continuation?.resume(with: result)
        continuation = nil
    }

    /// `address` is where the page was heading when it matched; that load never starts.
    func complete(at address: String? = nil) {
        guard !finished else { return }
        let url = address ?? webView.url?.absoluteString ?? request.url.absoluteString
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            let list = cookies.map { cookie in
                ["name": cookie.name, "value": cookie.value, "domain": cookie.domain, "path": cookie.path]
            }
            Task { @MainActor in self?.finish(.success(PluginWebSessionResult(url: url, cookies: list))) }
        }
    }

    // MARK: WKNavigationDelegate

    nonisolated func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        let address = navigationAction.request.url?.absoluteString ?? ""
        let reached = await MainActor.run { request.finishURLPrefixes.contains { !$0.isEmpty && address.hasPrefix($0) } }
        if reached {
            await MainActor.run { complete(at: address) }
            return .cancel
        }
        return .allow
    }

    nonisolated func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        Task { @MainActor in
            address = webView.url?.host ?? ""
            isLoading = true
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in isLoading = false }
    }

    // MARK: WKUIDelegate

    /// Sign-in with another service opens a window; there is only this one.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil, action.request.url?.scheme == "https" { webView.load(action.request) }
        return nil
    }

    // MARK: Cookies

    /// Looks for the cookie that ends the sign-in while the page is open. Not a
    /// `WKHTTPCookieStoreObserver`: on NetEase's sign-in page WebKit never
    /// called it although cookies were set, and the page stayed up after the
    /// user had signed in.
    private func watchCookies() {
        guard !request.finishCookies.isEmpty else { return }
        cookieWatch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let store = self?.webView.configuration.websiteDataStore.httpCookieStore else { return }
                let cookies = await store.allCookies()
                guard let self, !self.finished else { return }
                guard cookies.contains(where: { !$0.value.isEmpty && self.request.finishCookies.contains($0.name) }) else { continue }
                // The reply's other cookies arrive one by one.
                try? await Task.sleep(for: .milliseconds(400))
                return self.complete()
            }
        }
    }
}

struct PluginWebSessionView: View {
    @ObservedObject var session: PluginWebSession

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.Spacing.component) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.title).font(Theme.Typography.sectionTitle)
                    Text(session.address.isEmpty ? String(localized: "由插件「\(session.pluginName)」打开") : session.address)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if session.isLoading { ProgressView().controlSize(.small) }
                Button("取消") { session.cancel() }
                if let finish = session.request.finishButton { Button(finish) { session.complete() }.bold() }
            }
            .padding(Theme.Layout.contentInset)
            PluginWebBrowser(webView: session.webView)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if os(macOS)
        .frame(minWidth: 760, minHeight: 600)
        #endif
    }
}

#if os(macOS)
struct PluginWebBrowser: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#else
struct PluginWebBrowser: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#endif

/// Hosts plugin pages on the main window.
struct PluginInterfaceHost: ViewModifier {
    @ObservedObject private var interface = PluginInterface.shared

    func body(content: Content) -> some View {
        content
            .onAppear { interface.install() }
            .sheet(item: Binding(get: { interface.webSession.flatMap { $0.isOverSignIn ? nil : $0 } },
                                 set: { if $0 == nil, interface.webSession?.isOverSignIn == false { interface.webSession?.cancel() } })) { session in
                PluginWebSessionView(session: session)
                    .interactiveDismissDisabled()
            }
    }
}

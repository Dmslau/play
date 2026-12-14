import Foundation
import Testing
import WebKit
@testable import CodaCore

/// `coda.ui.openPage`: a background web page a plugin runs scripts in.
@Suite("Plugin web page", .serialized)
@MainActor
struct PluginWebPageTests {
    private static let request = PluginPageRequest(url: URL(string: "https://example.com/")!, userAgent: nil, fetchHosts: ["api.example.com"])

    @Test func fetchReachesOnlyNamedHosts() throws {
        func make(_ url: String, method: String = "POST") -> URLRequest? {
            PluginWebPage.fetchRequest(["url": url, "method": method, "body": "a=1", "headers": ["Cookie": "x=1", "Sec-Fetch-Mode": "cors", "X-Test": "1"]],
                                       page: Self.request)
        }
        let sent = try #require(make("https://api.example.com/v"))
        #expect(sent.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(sent.value(forHTTPHeaderField: "Sec-Fetch-Mode") == nil)
        #expect(sent.value(forHTTPHeaderField: "X-Test") == "1")
        #expect(sent.value(forHTTPHeaderField: "Origin") == "https://example.com")
        #expect(sent.httpBody == Data("a=1".utf8))
        for url in ["http://api.example.com/", "https://example.com/", "https://api.example.com.evil.com/", "https://u:p@api.example.com/", "https://api.example.com:8443/"] {
            #expect(make(url) == nil, "\(url)")
        }
        #expect(make("https://api.example.com/", method: "DELETE") == nil)
    }

    @Test func cookiesMatchDomainPathAndExpiry() throws {
        func cookie(_ name: String, _ domain: String, path: String = "/", expires: Date? = nil) throws -> HTTPCookie {
            var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: "1", .domain: domain, .path: path]
            properties[.expires] = expires
            return try #require(HTTPCookie(properties: properties))
        }
        let jar = [try cookie("a", ".example.com"), try cookie("b", "example.com"), try cookie("c", ".other.com"),
                   try cookie("d", ".example.com", path: "/private"), try cookie("e", ".example.com", expires: Date(timeIntervalSince1970: 0))]
        #expect(PluginWebPage.cookies(jar, matching: URL(string: "https://api.example.com/v")!).map(\.name) == ["a"])
    }

    /// NetEase's page signs in without leaving its address: only the new cookie tells.
    @Test(.timeLimit(.minutes(1))) func webSessionEndsWhenThePageSetsTheCookie() async throws {
        let request = PluginWebSessionRequest(url: URL(string: "about:blank")!, finishCookies: ["SIGNED_IN"], finishURLPrefixes: [], cookies: [])
        let session = PluginWebSession(request: request, plugin: try PluginRuntimeTests.manifest(permissions: ["ui.web"]), isOverSignIn: true)
        let result = Task { try await session.run() }
        try await Task.sleep(for: .milliseconds(300))
        session.webView.loadHTMLString("<script>setTimeout(() => { document.cookie = 'SIGNED_IN=1; path=/' }, 700)</script>",
                                       baseURL: URL(string: "https://example.com/login"))
        let timeout = Task { try await Task.sleep(for: .seconds(8)); session.cancel() }
        defer { timeout.cancel() }
        let cookies = try await result.value.cookies
        #expect(cookies.contains { $0["name"] == "SIGNED_IN" && $0["value"] == "1" })
    }

    /// The permission, host list and package path are checked before any page opens.
    @Test func openPageIsGated() async throws {
        let script = """
        module.exports.activate = function (coda) {
          const code = (p) => p.then(() => 'ok', (e) => e.code);
          coda.sources.register({ id: 'demo', capabilities: { 'search@1': {
            searchSongs: (url, hosts) => code(coda.ui.openPage({ url: url, fetchHosts: hosts })),
          } } });
        };
        """
        func open(_ url: String, _ hosts: [String] = [], permissions: [String] = ["ui.web"]) async throws -> String? {
            let runtime = try PluginRuntimeTests.runtime(script, manifest: PluginRuntimeTests.manifest(permissions: permissions))
            defer { runtime.stop() }
            try await runtime.start()
            return try await runtime.invoke(source: "demo", capability: "search@1", member: "searchSongs", [.string(url), .array(hosts.map { .string($0) })]).string
        }
        #expect(try await open("https://example.com/", permissions: []) == "permission-denied")
        #expect(try await open("https://evil.com/") == "permission-denied")
        #expect(try await open("https://example.com/", ["evil.com"]) == "permission-denied")
        #expect(try await open("http://example.com/") == "invalid-argument")
    }

    /// A plugin offers the ways to sign in that it implements, and its page goes over the sign-in page.
    @Test func signInOffersWhatThePluginImplements() async throws {
        PluginInterface.shared.install()
        let script = """
        module.exports.activate = function (coda) {
          coda.sources.register({ id: 'demo', capabilities: { 'auth@1': {
            sendSmsCode: (r) => ({ resendSeconds: r.phone === '13800000000' && r.countryCode === '86' ? 30 : 0 }),
            smsLogin: (r) => ({ credentials: { userid: r.code }, nickname: 'N' }),
            webLogin: async () => {
              const r = await coda.ui.openWebSession({ url: 'https://localhost/', finish: { button: 'Done' } });
              return { credentials: { userid: r.url } };
            },
          } } });
        };
        """
        let manifest = PluginRuntimeTests.manifest(id: "login-methods", requires: ["auth@1"], permissions: ["ui.web"])
        let runtime = try PluginRuntimeTests.runtime(script, manifest: manifest)
        try await runtime.start()
        defer { runtime.stop() }
        let platform = ScriptPlatform(runtime: runtime, source: manifest.sources[0], registration: try #require(runtime.sourceRegistrations["demo"]))
        let login = try #require(platform.makeQRLogin())
        #expect(login.methods == [.sms, .web])
        #expect(login.method == .sms)
        #expect(try await login.sendSmsCode(phone: "13800000000") == 30)
        let confirmed = try await login.signIn(phone: "13800000000", smsCode: "123456")
        #expect(confirmed.credentials["userid"] == "123456")
        #expect(confirmed.nickname == "N")

        let signIn = Task { try await login.signInOnWeb() }
        while login.verification == nil { try await Task.sleep(for: .milliseconds(20)) }
        let session = try #require(PluginInterface.shared.webSession)
        #expect(session.isOverSignIn)
        session.complete(at: "https://localhost/back?code=1")
        #expect(try await signIn.value.credentials["userid"] == "https://localhost/back?code=1")
        #expect(login.verification == nil)

        // Leaving the sign-in page closes the platform's page too.
        let left = Task { try await login.signInOnWeb() }
        while login.verification == nil { try await Task.sleep(for: .milliseconds(20)) }
        login.cancel()
        await #expect(throws: (any Error).self) { try await left.value }
        #expect(PluginInterface.shared.webSession == nil)
    }

    private func livePlugin(_ name: String, _ body: (PluginRuntime) async throws -> Void) async throws {
        PluginInterface.shared.install()
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("coda-plugins/\(name)")
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(contentsOf: folder.appendingPathComponent("plugin.json")))
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("coda-live-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: data) }
        let runtime = PluginRuntime(manifest: manifest, directory: folder, dataDirectory: data, legacyKeys: [])
        runtime.onLog = { print("plugin \($0): \($1)") }
        try await runtime.start()
        defer { runtime.stop() }
        try await body(runtime)
    }

    /// Each platform's phone sign-in answers with a refusal of its own for a
    /// number nobody can have, so the request itself is understood. No text
    /// message is sent. Only runs when asked: CODA_LIVE_LOGIN=1.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CODA_LIVE_LOGIN"] != nil), arguments: ["netease", "qq", "kugou", "qishui"])
    func phoneSignInReachesThePlatform(_ name: String) async throws {
        try await livePlugin(name) { runtime in
            let phone: JSONValue = .object(["phone": .string("10000000000"), "countryCode": .string("86"), "code": .string("000000")])
            for member in ["sendSmsCode", "smsLogin"] {
                do {
                    let value = try await runtime.invoke(source: name, capability: "auth@1", member: member, [phone], timeout: 60)
                    print("\(name).\(member): \(value)")
                } catch let error as PluginError {
                    print("\(name).\(member): \(error.code) \(error.message) \(error.details.map { "\($0)" } ?? "")")
                    #expect(error.code == "rejected")
                }
            }
        }
    }

    /// Asks Qishui for a real code through the plugin and polls it unscanned.
    /// Reaches the network, so it only runs when asked: CODA_LIVE_LOGIN=1.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CODA_LIVE_LOGIN"] != nil))
    func qishuiShowsASignedCode() async throws {
        PluginInterface.shared.install()
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("coda-plugins/qishui")
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(contentsOf: folder.appendingPathComponent("plugin.json")))
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("coda-live-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: data) }
        let runtime = PluginRuntime(manifest: manifest, directory: folder, dataDirectory: data, legacyKeys: [])
        runtime.onLog = { print("plugin \($0): \($1)") }
        try await runtime.start()
        defer { runtime.stop() }
        let code = try await runtime.invoke(source: "qishui", capability: "auth@1", member: "createQr")
        let key = try #require(code["key"]?.string)
        #expect(code["url"]?.string?.hasPrefix("https://bff-pc.qishui.com/light/invoke/scan_login?token=") == true)
        for _ in 0..<2 {
            let state = try await runtime.invoke(source: "qishui", capability: "auth@1", member: "checkLogin", [.string(key)])
            #expect(state["status"]?.string == "waiting")
        }
        // The libraries the platform's verification needs load in its page.
        let page = PluginWebPage(request: PluginPageRequest(url: URL(string: "https://api.qishui.com/")!, userAgent: nil, fetchHosts: []),
                                 plugin: manifest, interface: .shared)
        defer { page.close() }
        try await page.load()
        for name in ["react", "react-dom"] {
            try await page.runPackageScript(String(contentsOf: folder.appendingPathComponent("verification/\(name).production.min.js"), encoding: .utf8))
        }
        #expect(try await page.evaluate("return typeof React.createElement + typeof ReactDOM.render;", arguments: [:]).string == "functionfunction")
        #expect(throws: PluginError.self) { try page.show(title: nil) }
        _ = try await runtime.invoke(source: "qishui", capability: "auth@1", member: "cancelQr", [.string(key)])
        let ended = try await runtime.invoke(source: "qishui", capability: "auth@1", member: "checkLogin", [.string(key)])
        #expect(ended["status"]?.string == "expired")
    }
}

import CryptoKit
import Foundation
import Testing
@testable import CodaCore

@Suite("Plugin runtime")
struct PluginRuntimeTests {
    static func manifest(id: String = "demo", sources: [String] = ["demo"], requires: [String] = ["search@1"],
                         permissions: [String] = ["storage", "net"], hosts: [String] = ["example.com"]) -> PluginManifest {
        PluginManifest(coda: 1, id: id, name: .init("Demo"), version: "1.0.0", main: "index.js", permissions: permissions,
                       hosts: hosts, sources: sources.map { .init(id: $0, name: .init($0), requires: requires) })
    }

    static func runtime(_ script: String, manifest: PluginManifest = manifest()) throws -> PluginRuntime {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("coda-plugin-test-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try script.write(to: root.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)
        let data = root.appendingPathComponent("data", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        return PluginRuntime(manifest: manifest, directory: root, dataDirectory: data, legacyKeys: [])
    }

    @Test func manifestValidation() throws {
        try Self.manifest().validate(hostVersion: "1.0.0")
        #expect(throws: PluginManifest.Problem.invalidID("Bad")) { try Self.manifest(id: "Bad").validate(hostVersion: "1.0.0") }
        #expect(throws: PluginManifest.Problem.unknownCapability("teleport@1")) {
            try Self.manifest(requires: ["teleport@1"]).validate(hostVersion: "1.0.0")
        }
        #expect(throws: PluginManifest.Problem.duplicateSource("a")) {
            try Self.manifest(sources: ["a", "a"]).validate(hostVersion: "1.0.0")
        }
        var old = Self.manifest()
        old.host = ">=9.0.0"
        #expect(throws: PluginManifest.Problem.hostTooOld(">=9.0.0")) { try old.validate(hostVersion: "0.2.0") }
        #expect(SemanticVersion.satisfies("0.2.1", range: ">=0.2.0 <1"))
        #expect(!SemanticVersion.satisfies("1.0.0", range: ">=0.2.0 <1"))
        // A bare executable has no version to compare.
        try old.validate(hostVersion: nil)
        #expect(Self.manifest(hosts: ["*.kuwo.cn"]).allows(host: "m.kuwo.cn"))
        #expect(Self.manifest(hosts: ["*.kuwo.cn"]).allows(host: "kuwo.cn"))
        #expect(!Self.manifest(hosts: ["*.kuwo.cn"]).allows(host: "evilkuwo.cn"))
        let decoded = try JSONDecoder().decode(PluginManifest.self, from: Data("""
        {"coda":1,"id":"x","name":{"zh-Hans":"甲","en":"A"},"version":"1.2","main":"index.js",
         "sources":[{"id":"x","name":"X","requires":["search@1"]}]}
        """.utf8))
        #expect(decoded.name.values["en"] == "A")
        try decoded.validate(hostVersion: "1.0.0")
    }

    @Test func activatesAndInvokesCapabilities() async throws {
        let runtime = try Self.runtime("""
        module.exports.activate = function (coda) {
          coda.sources.register({
            id: 'demo',
            capabilities: {
              'search@1': {
                pageSize: 30,
                searchSongs: async function (query, limit) {
                  await new Promise(function (r) { setTimeout(r, 5); });
                  return { items: [{ id: 's1', title: query + '!', limit: limit }] };
                },
                fail: function () { throw coda.sources.error('not-found', 'nope', { id: 1 }); },
              },
            },
          });
        };
        """)
        try await runtime.start()
        let registration = try #require(runtime.sourceRegistrations["demo"])
        #expect(registration.has("search@1", "searchSongs"))
        #expect(registration.value("search@1", "pageSize") == 30)
        let result = try await runtime.invoke(source: "demo", capability: "search@1", member: "searchSongs", ["hi", 5])
        #expect(result["items"]?.array?.first?["title"] == "hi!")
        await #expect(throws: PluginError(code: "not-found", message: "nope", details: ["id": 1])) {
            try await runtime.invoke(source: "demo", capability: "search@1", member: "fail")
        }
        await #expect(throws: PluginError.self) {
            try await runtime.invoke(source: "demo", capability: "lyrics@1", member: "getLyrics")
        }
        runtime.stop()
    }

    @Test func rejectsUndeclaredSourcesAndCapabilities() async throws {
        let undeclared = try Self.runtime("""
        module.exports.activate = function (coda) { coda.sources.register({ id: 'other', capabilities: { 'search@1': {} } }); };
        """)
        await #expect(throws: PluginError.self) { try await undeclared.start() }
        let unlisted = try Self.runtime("""
        module.exports.activate = function (coda) { coda.sources.register({ id: 'demo', capabilities: { 'lyrics@1': {} } }); };
        """)
        await #expect(throws: PluginError.self) { try await unlisted.start() }
    }

    @Test func timesOutSlowCalls() async throws {
        let runtime = try Self.runtime("""
        module.exports.activate = function (coda) {
          coda.sources.register({ id: 'demo', capabilities: { 'search@1': { never: function () { return new Promise(function () {}); } } } });
        };
        """)
        try await runtime.start()
        await #expect(throws: PluginError.timedOut) {
            try await runtime.invoke(source: "demo", capability: "search@1", member: "never", timeout: 0.2)
        }
        runtime.stop()
    }

    @Test func hostAPIs() async throws {
        let runtime = try Self.runtime("""
        module.exports.activate = function (coda) {
          coda.sources.register({ id: 'demo', capabilities: { 'search@1': { run: function () {
            const c = coda.codec, k = coda.crypto;
            const key = c.utf8.encode('0CoJUm6Qyw8W8jud');
            const iv = c.utf8.encode('0102030405060708');
            const encrypted = k.aes.encrypt('hello', key, { iv: iv, output: 'base64' });
            const decrypted = c.utf8.decode(k.aes.decrypt(c.base64.decode(encrypted), key, { iv: iv }));
            const ecb = k.aes.encrypt('0123456789abcdef', key, { mode: 'ecb', padding: false, output: 'hex' });
            const url = new URL('https://example.com/a/b?x=1&y=two words#top');
            url.searchParams.set('z', '3');
            const params = new URLSearchParams({ a: '1 2', b: '*~' });
            coda.storage.set('count', { n: 2 });
            const deflated = c.zlib.deflate('aaaaaaaaaaaaaaaaaaaa');
            return {
              md5: k.md5('abc'), sha256: k.sha256('abc'), hmac: k.hmac('sha256', 'key', 'msg'),
              encrypted: encrypted, decrypted: decrypted, ecb: ecb,
              hex: c.hex.encode(new Uint8Array([1, 2, 255])), b64: c.base64.encode(new Uint8Array([0xfb, 0xff])),
              atob: atob(btoa('hi')), text: new TextDecoder().decode(new TextEncoder().encode('汽水')),
              href: url.href, host: url.host, y: url.searchParams.get('y'), params: params.toString(),
              stored: coda.storage.get('count'), inflated: c.utf8.decode(c.zlib.inflate(deflated)),
              schemes: coda.decrypt.schemes(), concat: c.hex.encode(c.concat(new Uint8Array([1]), 'A')),
              random: k.randomBytes(8).length, uuid: k.uuid().length, device: typeof coda.device.deviceId,
            };
          } } } });
        };
        """)
        try await runtime.start()
        let result = try await runtime.invoke(source: "demo", capability: "search@1", member: "run")
        #expect(result["md5"] == "900150983cd24fb0d6963f7d28e17f72")
        #expect(result["sha256"] == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(result["decrypted"] == "hello")
        #expect(result["ecb"]?.string?.count == 32)
        #expect(result["hex"] == "0102ff")
        #expect(result["b64"] == "+/8=")
        #expect(result["atob"] == "hi")
        #expect(result["text"] == "汽水")
        #expect(result["href"] == "https://example.com/a/b?x=1&y=two+words&z=3#top")
        #expect(result["host"] == "example.com")
        #expect(result["y"] == "two words")
        #expect(result["params"] == "a=1+2&b=*%7E")
        #expect(result["stored"] == ["n": 2])
        #expect(result["inflated"] == "aaaaaaaaaaaaaaaaaaaa")
        #expect(result["schemes"]?["audio"] == ["qmc", "qishui"])
        #expect(result["concat"] == "0141")
        #expect(result["random"] == 8)
        #expect(result["uuid"] == 36)
        #expect(result["device"] == "string")
        runtime.stop()

        let key = SymmetricKey(data: Data("key".utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data("msg".utf8), using: key)
        #expect(result["hmac"]?.string == Data(mac).hexString)
    }

    @Test func networkIsLimitedToDeclaredHosts() async throws {
        let runtime = try Self.runtime("""
        module.exports.activate = function (coda) {
          coda.sources.register({ id: 'demo', capabilities: { 'search@1': {
            go: function () { return coda.net.fetch('https://not-listed.invalid/x').then(function () { return 'ok'; }, function (e) { return e.code; }); },
          } } });
        };
        """)
        try await runtime.start()
        #expect(try await runtime.invoke(source: "demo", capability: "search@1", member: "go") == "permission-denied")
        runtime.stop()
    }

    @Test func permissionsGateStorage() async throws {
        let runtime = try Self.runtime("""
        module.exports.activate = function (coda) {
          coda.sources.register({ id: 'demo', capabilities: { 'search@1': {
            go: function () { try { coda.storage.set('a', 1); return 'stored'; } catch (e) { return e.code; } },
          } } });
        };
        """, manifest: Self.manifest(permissions: []))
        try await runtime.start()
        #expect(try await runtime.invoke(source: "demo", capability: "search@1", member: "go") == "permission-denied")
        runtime.stop()
    }

    private static func run(_ body: String, locales: [String: String] = [:], protocolClasses: [AnyClass]? = nil) async throws -> JSONValue {
        var manifest = manifest()
        manifest.locales = "locales"
        let base = try runtime("""
        module.exports.activate = function (coda) {
          coda.sources.register({ id: 'demo', capabilities: { 'search@1': { run: async function () { \(body) } } } });
        };
        """, manifest: manifest)
        let folder = base.directory.appendingPathComponent("locales", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, text) in locales {
            try #"{"k":"\#(text)"}"#.write(to: folder.appendingPathComponent(name + ".json"), atomically: true, encoding: .utf8)
        }
        let runtime = PluginRuntime(manifest: manifest, directory: base.directory, dataDirectory: base.directory.appendingPathComponent("data"),
                                    legacyKeys: [], protocolClasses: protocolClasses)
        try await runtime.start()
        defer { runtime.stop() }
        return try await runtime.invoke(source: "demo", capability: "search@1", member: "run")
    }

    /// `zh-Hans.json` serves `zh-Hans-CN`: the table nearest the user's language wins, English comes last.
    @Test func stringTablesFollowTheLanguage() async throws {
        let language = try await Self.run("return coda.i18n.language();").string ?? ""
        let parts = language.split(separator: "-").map(String.init)
        try #require(!parts.isEmpty)
        let withoutRegion = parts.count > 1 ? parts.dropLast().joined(separator: "-") : language
        #expect(try await Self.run("return coda.i18n.text('k');", locales: [withoutRegion: "near", "en": "en"]) == "near")
        #expect(try await Self.run("return coda.i18n.text('k');", locales: [parts[0] + "-Zzzz": "related", "fr": "fr"]) == "related")
        #expect(try await Self.run("return coda.i18n.text('k');", locales: ["xx": "other"]) == "k")
    }

    @Test func hmacCoversEveryHash() async throws {
        let mac = HMAC<SHA384>.authenticationCode(for: Data("msg".utf8), using: SymmetricKey(data: Data("key".utf8)))
        #expect(try await Self.run("return coda.crypto.hmac('sha384', 'key', 'msg');").string == Data(mac).hexString)
    }

    /// Plugins get at most a minute for themselves.
    @Test func declaredStreamTimeoutIsCapped() async throws {
        func timeout(_ declared: String) async throws -> TimeInterval {
            let runtime = try Self.runtime("""
            module.exports.activate = function (coda) {
              coda.sources.register({ id: 'demo', capabilities: { 'playback.audio@1': { \(declared) getAudioSource: function () {} } } });
            };
            """, manifest: Self.manifest(requires: ["playback.audio@1"]))
            try await runtime.start()
            defer { runtime.stop() }
            return runtime.streamTimeout(source: "demo")
        }
        #expect(try await timeout("") == 30)
        #expect(try await timeout("timeoutMs: 45000,") == 45)
        #expect(try await timeout("timeoutMs: 600000,") == PluginRuntime.maxTimeout)
    }

    @Test func redirectModes() async throws {
        func fetch(_ mode: String) async throws -> JSONValue {
            try await Self.run("""
            try { const r = await coda.net.fetch('https://example.com/from', { redirect: '\(mode)' }); return [r.status, r.redirected]; }
            catch (e) { return e.code; }
            """, protocolClasses: [RedirectingProtocol.self])
        }
        #expect(try await fetch("follow") == [200, true])
        #expect(try await fetch("manual") == [302, false])
        #expect(try await fetch("error") == "network")
    }
}

/// `/from` redirects to `/to`, which answers 200.
private final class RedirectingProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        if url.path == "/from" {
            let target = URL(string: "https://example.com/to")!
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        } else {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                                cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

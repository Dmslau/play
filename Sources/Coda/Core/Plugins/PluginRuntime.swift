import Foundation
import JavaScriptCore
import os.log

/// A failure a plugin reported (`coda.sources.error(code, …)`) or the host met
/// while running it.
struct PluginError: LocalizedError, Equatable, Sendable {
    var code: String
    var message: String
    var details: JSONValue?

    static func host(_ code: String, _ message: String) -> PluginError { PluginError(code: code, message: message) }

    static let timedOut = PluginError(code: "timeout", message: String(localized: "插件没有在限定时间内响应"))
    /// The page behind `coda.ui.openPage` was closed.
    static let pageClosed = PluginError(code: "cancelled", message: String(localized: "网页已关闭"))
    /// The system ended the page's process; `page.load()` starts it over.
    static let pageLost = PluginError(code: "page-lost", message: String(localized: "网页已被系统中断"))
    static let notRunning = PluginError(code: "not-running", message: String(localized: "插件未运行"))

    var errorDescription: String? { message }

    init(code: String, message: String, details: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.details = details
    }

    init(_ value: JSONValue?) {
        let object = value?.object ?? [:]
        code = object["code"]?.string ?? "script"
        message = object["message"]?.string ?? String(localized: "插件出错")
        details = object["details"].flatMap { $0 == .null ? nil : $0 }
    }
}

/// What a plugin registered for one source: its capabilities, each with the
/// function members it implements and the plain values it carries
/// (`qualities`, `timeoutMs`, `foreignSongs`…).
struct PluginSourceRegistration: Equatable, Sendable {
    struct Capability: Equatable, Sendable {
        var members: Set<String>
        var values: [String: JSONValue]
    }

    var capabilities: [String: Capability]
    var hasAvailability: Bool

    func has(_ capability: String, _ member: String? = nil) -> Bool {
        guard let entry = capabilities[capability] else { return false }
        return member.map(entry.members.contains) ?? true
    }

    func value(_ capability: String, _ name: String) -> JSONValue? { capabilities[capability]?.values[name] }
}

/// Native services a plugin asks for that need the app's interface. The app
/// installs one at launch; without it these calls fail as unsupported.
@MainActor
protocol PluginInterfaceServices: AnyObject {
    func openWebSession(_ request: PluginWebSessionRequest, plugin: PluginManifest) async throws -> PluginWebSessionResult
    func openPage(_ request: PluginPageRequest, plugin: PluginManifest) -> any PluginPage
    func openExternal(_ url: URL)
    func toast(_ text: String, plugin: PluginManifest)
    /// A file the user picks, or nil when cancelled.
    func pickFile(types: [String], plugin: PluginManifest) async throws -> URL?
}

struct PluginWebSessionRequest: Sendable {
    var url: URL
    var userAgent: String?
    var title: String?
    /// Finishes once a cookie with one of these names is set…
    var finishCookies: [String]
    /// …or the page reaches an address starting with one of these.
    var finishURLPrefixes: [String]
    /// Cookies to set before loading (name, value, domain).
    var cookies: [[String: String]]
    /// The title of a button that finishes it, for pages that end without either.
    var finishButton: String?
}

struct PluginWebSessionResult: Sendable {
    var url: String
    var cookies: [[String: String]]
}

/// `coda.ui.openPage`: a background page on one origin.
struct PluginPageRequest: Sendable {
    var url: URL
    var userAgent: String?
    /// Other hosts the page's scripts may reach through `codaFetch`.
    var fetchHosts: Set<String>
}

@MainActor
protocol PluginPage: AnyObject, Sendable {
    func load() async throws
    func evaluate(_ script: String, arguments: [String: JSONValue]) async throws -> JSONValue
    func runPackageScript(_ source: String) async throws
    func cookies() async -> [[String: String]]
    func show(title: String?) throws
    func hide()
    func close()
}

enum PluginServices {
    @MainActor static weak var interface: (any PluginInterfaceServices)?
}

/// Runs one plugin in its own JavaScript context. All JavaScript runs on
/// `queue`; the host calls capabilities with `invoke` and gets Swift values
/// back. See docs/architecture/plugin-system.md §4.
final class PluginRuntime: @unchecked Sendable {
    static let activationTimeout: TimeInterval = 5
    static let callTimeout: TimeInterval = 20
    /// The most a plugin may ask for itself (`timeoutMs`).
    static let maxTimeout: TimeInterval = 60
    /// One cloud upload, which moves a whole file.
    static let uploadTimeout: TimeInterval = 30 * 60
    static let log = Logger(subsystem: "wow.caicai.coda", category: "plugins")
    static let defaultUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    let manifest: PluginManifest
    let directory: URL
    let storage: PluginStorage
    let secrets: PluginSecrets
    let cookies: PluginCookieJar

    /// Called on the runtime's queue when a source registers or reports a change.
    var onRegistration: (@Sendable (String, PluginSourceRegistration) -> Void)?
    /// Called for each line the plugin logs at warning or error level.
    var onLog: (@Sendable (String, String) -> Void)?

    private let queue: DispatchQueue
    private let session: URLSession
    private var context: JSContext?
    private var calls: [Int: (Result<JSONValue, PluginError>) -> Void] = [:]
    private var nextCall = 1
    private let registrationsLock = OSAllocatedUnfairLock<[String: PluginSourceRegistration]>(initialState: [:])
    private var files: [String: URL] = [:]
    private var pages: [String: any PluginPage] = [:]
    private var isClosed = false

    /// `protocolClasses` replaces the network in tests (recorded responses).
    init(manifest: PluginManifest, directory: URL, dataDirectory: URL, legacyKeys: Set<String>,
         protocolClasses: [AnyClass]? = nil) {
        self.manifest = manifest
        self.directory = directory
        storage = PluginStorage(directory: dataDirectory)
        secrets = PluginSecrets(pluginID: manifest.id, slots: manifest.secrets ?? [], legacyKeys: legacyKeys)
        cookies = PluginCookieJar(directory: dataDirectory)
        queue = DispatchQueue(label: "wow.caicai.coda.plugin.\(manifest.id)")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = Self.uploadTimeout
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        session = URLSession(configuration: configuration)
    }

    deinit { session.invalidateAndCancel() }

    var sourceRegistrations: [String: PluginSourceRegistration] { registrationsLock.withLock { $0 } }

    /// A file the app picked, as a `coda.files` handle (cloud uploads).
    func registerFile(_ url: URL) -> String {
        queue.sync {
            let handle = UUID().uuidString
            _ = url.startAccessingSecurityScopedResource()
            files[handle] = url
            return handle
        }
    }

    // MARK: - Lifecycle

    /// Evaluates the plugin and runs its `activate(coda)`.
    func start() async throws {
        let script: String
        do {
            script = try String(contentsOf: directory.appendingPathComponent(manifest.main), encoding: .utf8)
        } catch {
            throw PluginError.host("script", String(localized: "读不到插件脚本：\(error.localizedDescription)"))
        }
        _ = try await run(timeout: Self.activationTimeout) { [self] id in
            guard let context = JSContext(virtualMachine: JSVirtualMachine()) else {
                throw PluginError.host("unavailable", String(localized: "无法创建脚本运行环境"))
            }
            context.name = "Coda plugin: \(manifest.id)"
            context.exceptionHandler = { [weak self] context, exception in
                context?.exception = exception
                self?.record("error", "exception: \(exception?.toString() ?? "")")
            }
            self.context = context
            installNative(in: context)
            context.evaluateScript(PluginHostPreload.script, withSourceURL: URL(string: "coda://host/preload.js"))
            if let error = takeException(context) { throw PluginError.host("script", "preload: \(error)") }
            context.evaluateScript(script, withSourceURL: URL(string: "coda-plugin://\(manifest.id)/\(manifest.main)"))
            if let error = takeException(context) { throw PluginError.host("script", String(localized: "脚本错误：\(error)")) }
            context.objectForKeyedSubscript("__coda_activate__")?.call(withArguments: [id])
            if let error = takeException(context) { throw PluginError.host("script", error) }
        }
        let missing = Set(manifest.sources.map(\.id)).subtracting(sourceRegistrations.keys)
        if !missing.isEmpty {
            Self.log.notice("plugin=\(self.manifest.id, privacy: .public) unregistered=\(missing.sorted().joined(separator: ","), privacy: .public)")
        }
    }

    /// Runs the plugin's clean-up and releases the context.
    func stop() {
        queue.async { [self] in
            guard !isClosed else { return }
            if let context { context.objectForKeyedSubscript("__coda_deactivate__")?.call(withArguments: []) }
            isClosed = true
            let pending = calls
            calls.removeAll()
            for (_, finish) in pending { finish(.failure(.notRunning)) }
            context = nil
            for url in files.values { url.stopAccessingSecurityScopedResource() }
            files.removeAll()
            let open = Array(pages.values)
            pages.removeAll()
            if !open.isEmpty { Task { @MainActor in open.forEach { $0.close() } } }
        }
    }

    // MARK: - Calls into the plugin

    /// Calls `capability.member(...args)` on a registered source; an empty
    /// capability calls a member of the source itself (`getAvailability`).
    /// `timeout` is the host's own choice; a plugin's wish goes through `streamTimeout`.
    func invoke(source: String, capability: String, member: String, _ arguments: [JSONValue] = [],
                timeout: TimeInterval? = nil) async throws -> JSONValue {
        let argumentsJSON = String(decoding: (try? JSONEncoder().encode(arguments)) ?? Data("[]".utf8), as: UTF8.self)
        return try await run(timeout: timeout ?? Self.callTimeout) { [self] id in
            guard let context, !isClosed else { throw PluginError.notRunning }
            context.objectForKeyedSubscript("__coda_invoke__")?.call(withArguments: [id, source, capability, member, argumentsJSON])
            if let error = takeException(context) { throw PluginError.host("script", error) }
        }
    }

    /// The time a source asked for on `playback.audio@1` (`timeoutMs`), at most `maxTimeout`.
    func streamTimeout(source: String) -> TimeInterval {
        let declared = sourceRegistrations[source]?.value("playback.audio@1", "timeoutMs")?.double.map { $0 / 1000 }
        return min(declared ?? 30, Self.maxTimeout)
    }

    /// Starts a call on the queue and waits for the plugin to settle it.
    private func run(timeout: TimeInterval, _ start: @escaping (Int) throws -> Void) async throws -> JSONValue {
        let box = CallBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<JSONValue, Error>) in
                queue.async { [self] in
                    let id = nextCall
                    nextCall += 1
                    box.id = id
                    calls[id] = { result in continuation.resume(with: result.mapError { $0 as Error }) }
                    do { try start(id) } catch {
                        finish(id, .failure(error as? PluginError ?? .host("script", error.localizedDescription)))
                        return
                    }
                    queue.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.finish(id, .failure(.timedOut)) }
                }
            }
        } onCancel: {
            queue.async { [weak self] in
                if let id = box.id { self?.finish(id, .failure(.host("cancelled", "cancelled"))) }
            }
        }
    }

    private final class CallBox: @unchecked Sendable { var id: Int? }

    private func finish(_ id: Int, _ result: Result<JSONValue, PluginError>) {
        calls.removeValue(forKey: id)?(result)
    }

    private func takeException(_ context: JSContext) -> String? {
        guard let exception = context.exception else { return nil }
        context.exception = nil
        let stack = exception.objectForKeyedSubscript("stack")?.toString()
        return exception.toString() + ((stack?.isEmpty == false && stack != "undefined") ? "\n" + stack! : "")
    }

    private func record(_ level: String, _ message: String) {
        let id = manifest.id
        switch level {
        case "error": Self.log.error("plugin=\(id, privacy: .public) \(message, privacy: .public)")
        case "warn": Self.log.warning("plugin=\(id, privacy: .public) \(message, privacy: .public)")
        case "info": Self.log.info("plugin=\(id, privacy: .public) \(message, privacy: .public)")
        default: Self.log.debug("plugin=\(id, privacy: .public) \(message, privacy: .public)")
        }
        if level == "error" || level == "warn" { onLog?(level, message) }
    }

    // MARK: - Native bridge

    private struct HostFailure: Error {
        let error: PluginError
        init(_ code: String, _ message: String) { error = .host(code, message) }
    }

    private func installNative(in context: JSContext) {
        let native = JSValue(newObjectIn: context)!
        native.setObject(setupObject(in: context), forKeyedSubscript: "setup" as NSString)

        let sync: @convention(block) (String, JSValue) -> JSValue = { [weak self] name, arguments in
            let context = JSContext.current()!
            guard let self else { return JSValue(undefinedIn: context) }
            let args = (0..<Int(arguments.objectForKeyedSubscript("length")?.toInt32() ?? 0)).map { arguments.atIndex($0)! }
            do {
                return try self.handleSync(name, args, context)
            } catch let failure as HostFailure {
                context.exception = self.errorValue(failure.error, in: context)
            } catch {
                context.exception = self.errorValue(.host("host", error.localizedDescription), in: context)
            }
            return JSValue(undefinedIn: context)
        }
        let async: @convention(block) (String, Int, JSValue) -> Void = { [weak self] name, id, arguments in
            guard let self, let context = JSContext.current() else { return }
            let args = (0..<Int(arguments.objectForKeyedSubscript("length")?.toInt32() ?? 0)).map { arguments.atIndex($0)! }
            self.handleAsync(name, id, args, context)
        }
        let settle: @convention(block) (Int, Bool, JSValue) -> Void = { [weak self] id, ok, value in
            guard let self else { return }
            if ok {
                let text = value.toString() ?? "null"
                guard let callback = self.calls.removeValue(forKey: id) else { return }
                DispatchQueue.global(qos: .userInitiated).async {
                    let decoded = (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .null
                    callback(.success(decoded))
                }
            } else {
                self.finish(id, .failure(PluginError(JSONValue(any: value.toObject()))))
            }
        }
        native.setObject(sync, forKeyedSubscript: "sync" as NSString)
        native.setObject(async, forKeyedSubscript: "async" as NSString)
        native.setObject(settle, forKeyedSubscript: "settle" as NSString)
        context.setObject(native, forKeyedSubscript: "__coda_native__" as NSString)
    }

    private func errorValue(_ error: PluginError, in context: JSContext) -> JSValue {
        let value = JSValue(newErrorFromMessage: error.message, in: context)!
        value.setObject(error.code, forKeyedSubscript: "code" as NSString)
        return value
    }

    private func setupObject(in context: JSContext) -> JSValue {
        var sources: [String: Any] = [:]
        for source in manifest.sources { sources[source.id] = ["requires": source.requires] }
        let language = Locale.preferredLanguages.first ?? "zh-Hans"
        var locales: [String: Any] = [:]
        if let folder = manifest.locales {
            let url = directory.appendingPathComponent(folder, isDirectory: true)
            for file in (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
            where file.pathExtension == "json" {
                if let data = try? Data(contentsOf: file), let object = try? JSONSerialization.jsonObject(with: data) {
                    locales[file.deletingPathExtension().lastPathComponent] = object
                }
            }
        }
        #if os(macOS)
        let platform = "macos"
        #else
        let platform = "ios"
        #endif
        let deviceID: String
        if let saved = storage.get("__coda.deviceId")?.string { deviceID = saved } else {
            deviceID = UUID().uuidString.lowercased()
            try? storage.set("__coda.deviceId", .string(deviceID))
        }
        let setup: [String: Any] = [
            "pluginID": manifest.id, "pluginVersion": manifest.version, "hostVersion": PluginManifest.appVersion,
            "sources": sources, "language": language, "locales": locales,
            "device": [
                "platform": platform, "osVersion": ProcessInfo.processInfo.operatingSystemVersionString,
                "appVersion": PluginManifest.appVersion, "language": language, "deviceId": deviceID,
            ],
        ]
        return JSValue(object: setup, in: context)
    }

    private func requirePermission(_ name: String) throws {
        guard manifest.allows(permission: name) else {
            throw HostFailure("permission-denied", "Permission \(name) is not declared in plugin.json")
        }
    }

    // MARK: Sync host functions

    private func handleSync(_ name: String, _ args: [JSValue], _ context: JSContext) throws -> JSValue {
        func arg(_ index: Int) -> JSValue? {
            guard index < args.count, !args[index].isUndefined, !args[index].isNull else { return nil }
            return args[index]
        }
        func bytes(_ index: Int, _ label: String = "data") throws -> Data {
            guard let value = arg(index) else { return Data() }
            guard let data = JSBytes.data(value) else { throw HostFailure("invalid-argument", "\(label) must be bytes or a string") }
            return data
        }
        func string(_ index: Int) -> String? { arg(index)?.toString() }
        func out(_ data: Data) -> JSValue { JSBytes.value(data, in: context) }
        func value(_ any: Any?) -> JSValue { any.map { JSValue(object: $0, in: context) } ?? JSValue(nullIn: context) }

        switch name {
        case "log":
            record(string(0) ?? "info", string(1) ?? "")
            return JSValue(undefinedIn: context)
        case "timer":
            let id = Int(arg(0)?.toInt32() ?? 0)
            let delay = max(0, min(arg(1)?.toDouble() ?? 0, 24 * 3600 * 1000))
            queue.asyncAfter(deadline: .now() + .milliseconds(Int(delay))) { [weak self] in
                guard let self, let context = self.context, !self.isClosed else { return }
                context.objectForKeyedSubscript("__coda_timer__")?.call(withArguments: [id])
            }
            return JSValue(undefinedIn: context)
        case "sources.register":
            guard let id = string(0), let object = JSONValue(any: arg(1)?.toObject())?.object else {
                throw HostFailure("invalid-source", "bad registration")
            }
            var capabilities: [String: PluginSourceRegistration.Capability] = [:]
            for (capability, entry) in object["capabilities"]?.object ?? [:] {
                let members = Set(entry["members"]?.array?.compactMap(\.string) ?? [])
                capabilities[capability] = .init(members: members, values: entry.object?["values"]?.object ?? [:])
            }
            let registration = PluginSourceRegistration(capabilities: capabilities,
                                                        hasAvailability: object["hasAvailability"] == .bool(true))
            registrationsLock.withLock { $0[id] = registration }
            onRegistration?(id, registration)
            return JSValue(undefinedIn: context)

        // codec
        case "utf8.encode": return out(Data((string(0) ?? "").utf8))
        case "latin1.encode":
            let text = string(0) ?? ""
            return out(Data(text.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) }))
        case "text.decode":
            let data = try bytes(0)
            let label = (string(1) ?? "utf-8").lowercased()
            return value(Self.decode(data, charset: label))
        case "atob":
            let text = (string(0) ?? "").filter { !$0.isWhitespace }
            guard let data = Data(base64Encoded: Self.padded(text)) else { throw HostFailure("invalid-argument", "atob: invalid base64") }
            return value(String(data.map { Character(Unicode.Scalar($0)) }))
        case "btoa":
            let text = string(0) ?? ""
            guard text.unicodeScalars.allSatisfy({ $0.value < 256 }) else { throw HostFailure("invalid-argument", "btoa: not latin1") }
            return value(Data(text.unicodeScalars.map { UInt8($0.value) }).base64EncodedString())
        case "base64.encode":
            var text = try bytes(0).base64EncodedString()
            if arg(1)?.toBool() == true {
                text = text.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                    .trimmingCharacters(in: CharacterSet(charactersIn: "="))
            }
            return value(text)
        case "base64.decode":
            let text = (string(0) ?? "").filter { !$0.isWhitespace }
                .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            guard let data = Data(base64Encoded: Self.padded(text)) else { throw HostFailure("invalid-argument", "invalid base64") }
            return out(data)
        case "hex.encode": return value(try bytes(0).hexString)
        case "hex.decode":
            guard let data = Data(hex: string(0) ?? "") else { throw HostFailure("invalid-argument", "invalid hex") }
            return out(data)
        case "zlib.inflate":
            do { return out(try PluginCrypto.inflate(try bytes(0), format: string(1) ?? "zlib")) } catch let error as PluginCrypto.Failure {
                throw HostFailure("invalid-argument", error.localizedDescription)
            }
        case "zlib.deflate": return out(try PluginCrypto.deflate(try bytes(0), format: string(1) ?? "zlib"))
        case "bytes.concat":
            var data = Data()
            let list = arg(0)
            let count = Int(list?.objectForKeyedSubscript("length")?.toInt32() ?? 0)
            for index in 0..<count {
                guard let item = list?.atIndex(index), let part = JSBytes.data(item) else { throw HostFailure("invalid-argument", "concat needs bytes") }
                data.append(part)
            }
            return out(data)

        // crypto
        case "hash":
            do { return out(try PluginCrypto.digest(string(0) ?? "", try bytes(1))) } catch let error as PluginCrypto.Failure {
                throw HostFailure("invalid-argument", error.localizedDescription)
            }
        case "hmac":
            do { return out(try PluginCrypto.hmac(string(0) ?? "", key: try bytes(1, "key"), data: try bytes(2))) } catch let error as PluginCrypto.Failure {
                throw HostFailure("invalid-argument", error.localizedDescription)
            }
        case "cipher":
            guard let options = arg(0) else { throw HostFailure("invalid-argument", "cipher options") }
            func field(_ key: String) -> JSValue? {
                let item = options.objectForKeyedSubscript(key)
                return item == nil || item!.isUndefined || item!.isNull ? nil : item
            }
            var settings = PluginCrypto.CipherOptions()
            settings.algorithm = field("algorithm")?.toString() ?? "aes"
            settings.mode = field("mode")?.toString() ?? "cbc"
            settings.encrypt = field("encrypt")?.toBool() ?? true
            settings.padding = field("padding")?.toBool() ?? true
            guard let key = field("key").flatMap(JSBytes.data) else { throw HostFailure("invalid-argument", "key must be bytes") }
            settings.key = key
            settings.iv = field("iv").flatMap(JSBytes.data) ?? Data()
            settings.additionalData = field("aad").flatMap(JSBytes.data) ?? Data()
            settings.tag = field("tag").flatMap(JSBytes.data) ?? Data()
            guard let input = field("data").flatMap(JSBytes.data) else { throw HostFailure("invalid-argument", "data must be bytes") }
            do { return out(try PluginCrypto.cipher(input, settings)) } catch {
                throw HostFailure("crypto", error.localizedDescription)
            }
        case "rsa":
            do { return out(try PluginCrypto.rsa(try bytes(0), publicKey: string(1) ?? "", padding: string(2) ?? "pkcs1")) } catch {
                throw HostFailure("crypto", error.localizedDescription)
            }
        case "random": return out(PluginCrypto.randomBytes(Int(arg(0)?.toInt32() ?? 0)))
        case "uuid": return value(UUID().uuidString.lowercased())

        // decrypt
        case "decrypt.schemes": return value(ContentDecryption.schemes)
        case "decrypt.lyrics":
            do { return value(try ContentDecryption.lyrics(scheme: string(0) ?? "", string(1) ?? "")) } catch {
                throw HostFailure("decrypt", "\(error)")
            }
        case "decrypt.lrcxFactors": return value(ContentDecryption.lrcxFactors(in: string(0) ?? ""))
        case "decrypt.lrcxTiming":
            guard let timing = ContentDecryption.lrcxWordTiming(Int(arg(0)?.toDouble() ?? 0), Int(arg(1)?.toDouble() ?? 0),
                                                                  factors: Int(arg(2)?.toInt32() ?? 11)) else { return JSValue(nullIn: context) }
            return value(["start": timing.start, "duration": timing.duration])

        // url
        case "url.parse":
            return value(Self.parseURL(string(0) ?? "", base: string(1)))

        // net (sync parts)
        case "cookies.list":
            try requirePermission("net")
            return value(cookies.list(domain: string(0)))
        case "cookies.set":
            try requirePermission("net")
            guard let cookie = arg(0)?.toDictionary() as? [String: Any], let name = cookie["name"] as? String,
                  let domain = cookie["domain"] as? String else { throw HostFailure("invalid-argument", "cookie needs name and domain") }
            let expires = (cookie["expires"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
            cookies.set(name: name, value: cookie["value"].map { "\($0)" } ?? "", domain: domain,
                        path: cookie["path"] as? String ?? "/", expires: expires)
            return JSValue(undefinedIn: context)
        case "cookies.remove":
            try requirePermission("net")
            if string(0) == nil, string(1) == nil { cookies.clear() } else { cookies.remove(name: string(0), domain: string(1)) }
            return JSValue(undefinedIn: context)
        case "multipart":
            let (body, type) = try Self.multipart(arg(0))
            return value(["body": out(body), "contentType": type])

        // storage, secrets
        case "storage.get":
            try requirePermission("storage")
            guard let stored = storage.get(string(0) ?? "") else { return JSValue(undefinedIn: context) }
            return value(stored.any)
        case "storage.set":
            try requirePermission("storage")
            let key = string(0) ?? ""
            guard !key.hasPrefix("__coda.") else { throw HostFailure("invalid-argument", "reserved key") }
            let stored = string(1).flatMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
            do { try storage.set(key, stored) } catch { throw HostFailure("storage-full", error.localizedDescription) }
            return JSValue(undefinedIn: context)
        case "storage.keys":
            try requirePermission("storage")
            return value(storage.keys.filter { !$0.hasPrefix("__coda.") })
        case "secrets.get":
            try requirePermission("secrets")
            do { return value(try secrets.get(string(0) ?? "")) } catch { throw HostFailure("secrets", error.localizedDescription) }
        case "secrets.set":
            try requirePermission("secrets")
            do { try secrets.set(string(0) ?? "", string(1)) } catch { throw HostFailure("secrets", error.localizedDescription) }
            return JSValue(undefinedIn: context)
        case "secrets.legacy":
            do { return value(try secrets.legacy(string(0) ?? "")) } catch { throw HostFailure("secrets", error.localizedDescription) }
        case "ui.toast":
            let text = string(0) ?? ""
            let manifest = manifest
            Task { @MainActor in PluginServices.interface?.toast(text, plugin: manifest) }
            return JSValue(undefinedIn: context)
        default:
            throw HostFailure("unsupported", "Unknown host function \(name)")
        }
    }

    // MARK: Async host functions

    private func handleAsync(_ name: String, _ id: Int, _ args: [JSValue], _ context: JSContext) {
        let settle: @Sendable (Result<Any, PluginError>) -> Void = { [weak self] result in
            self?.queue.async { [weak self] in
                guard let self, let context = self.context, !self.isClosed,
                      let function = context.objectForKeyedSubscript("__coda_settle__") else { return }
                switch result {
                case .success(let value):
                    let jsValue: JSValue
                    if let response = value as? NetResponse { jsValue = response.value(in: context) }
                    else { jsValue = JSValue(object: value, in: context) }
                    function.call(withArguments: [id, true, jsValue as Any])
                case .failure(let error):
                    function.call(withArguments: [id, false, ["code": error.code, "message": error.message]])
                }
                _ = self.takeException(context)
            }
        }
        do {
            switch name {
            case "net.fetch":
                try requirePermission("net")
                let request = try netRequest(args.first)
                let body: Data? = args.count > 1 && !args[1].isNull && !args[1].isUndefined ? JSBytes.data(args[1]) : nil
                let options = args.first?.toDictionary() as? [String: Any] ?? [:]
                let redirect = RedirectControl.Mode(rawValue: options["redirect"] as? String ?? "") ?? .follow
                let useCookies = options["cookies"] as? Bool ?? true
                Task { [weak self] in
                    guard let self else { return }
                    settle(await self.perform(request, body: body, redirect: redirect, cookies: useCookies))
                }
            case "net.upload":
                try requirePermission("net")
                var request = try netRequest(args.first)
                let options = args.first?.toDictionary() as? [String: Any] ?? [:]
                guard let handle = options["file"] as? String, let file = files[handle] else {
                    throw HostFailure("invalid-argument", "Unknown file handle")
                }
                let offset = (options["offset"] as? NSNumber)?.uint64Value ?? 0
                let length = (options["length"] as? NSNumber)?.int64Value ?? -1
                if request.httpMethod == "GET" { request.httpMethod = "POST" }
                let useCookies = options["cookies"] as? Bool ?? true
                Task { [weak self] in
                    guard let self else { return }
                    settle(await self.upload(request, file: file, offset: offset, length: length, cookies: useCookies, progressID: id))
                }
            case "files.pick":
                try requirePermission("files.pick")
                let types = (args.first?.toDictionary()?["types"] as? [String]) ?? ["audio"]
                let manifest = manifest
                Task { @MainActor [weak self] in
                    guard let services = PluginServices.interface else { settle(.failure(.host("unsupported", "No file picker"))); return }
                    do {
                        guard let url = try await services.pickFile(types: types, plugin: manifest) else { settle(.success(NSNull())); return }
                        guard let self else { return }
                        let handle = self.queue.sync { () -> String in
                            let handle = UUID().uuidString
                            _ = url.startAccessingSecurityScopedResource()
                            self.files[handle] = url
                            return handle
                        }
                        settle(.success(handle))
                    } catch { settle(.failure(.host("cancelled", error.localizedDescription))) }
                }
            case "files.describe":
                guard let handle = args.first?.toString(), let file = files[handle] else { throw HostFailure("invalid-argument", "Unknown file handle") }
                Task.detached {
                    do { settle(.success(try await PluginFileInfo.describe(file))) } catch {
                        settle(.failure(.host("file", error.localizedDescription)))
                    }
                }
            case "files.read":
                guard let handle = args.first?.toString(), let file = files[handle] else { throw HostFailure("invalid-argument", "Unknown file handle") }
                let offset = UInt64(max(0, args.count > 1 ? args[1].toDouble() : 0))
                let requested = args.count > 2 ? args[2].toDouble() : -1
                let length = requested < 0 ? 4 * 1024 * 1024 : min(Int(requested), 16 * 1024 * 1024)
                Task.detached { [weak self] in
                    do {
                        let handle = try FileHandle(forReadingFrom: file)
                        defer { try? handle.close() }
                        try handle.seek(toOffset: offset)
                        let data = try handle.read(upToCount: length) ?? Data()
                        self?.queue.async { [weak self] in
                            guard let self, let context = self.context else { return }
                            context.objectForKeyedSubscript("__coda_settle__")?.call(withArguments: [id, true, JSBytes.value(data, in: context)])
                        }
                    } catch { settle(.failure(.host("file", error.localizedDescription))) }
                }
            case "ui.webSession":
                try requirePermission("ui.web")
                let options = args.first?.toDictionary() as? [String: Any] ?? [:]
                guard let address = options["url"] as? String, let url = URL(string: address), url.scheme?.hasPrefix("http") == true else {
                    throw HostFailure("invalid-argument", "openWebSession needs an http(s) url")
                }
                let finish = options["finish"] as? [String: Any] ?? options["finishWhen"] as? [String: Any] ?? [:]
                func list(_ value: Any?) -> [String] { (value as? [String]) ?? (value as? String).map { [$0] } ?? [] }
                let request = PluginWebSessionRequest(
                    url: url, userAgent: options["userAgent"] as? String, title: options["title"] as? String,
                    finishCookies: list(finish["cookie"]), finishURLPrefixes: list(finish["urlPrefix"]),
                    cookies: (options["cookies"] as? [[String: Any]] ?? []).map { $0.mapValues { "\($0)" } },
                    finishButton: finish["button"] as? String)
                let manifest = manifest
                Task { @MainActor in
                    guard let services = PluginServices.interface else { settle(.failure(.host("unsupported", "No web view"))); return }
                    do {
                        let result = try await services.openWebSession(request, plugin: manifest)
                        settle(.success(["url": result.url, "cookies": result.cookies]))
                    } catch { settle(.failure(.host("cancelled", error.localizedDescription))) }
                }
            case "ui.openPage":
                try requirePermission("ui.web")
                let options = args.first?.toDictionary() as? [String: Any] ?? [:]
                guard let address = options["url"] as? String, let url = URL(string: address), url.scheme == "https", let host = url.host else {
                    throw HostFailure("invalid-argument", "openPage needs an https url")
                }
                let fetchHosts = Set((options["fetchHosts"] as? [String] ?? []).map { $0.lowercased() })
                for host in fetchHosts.union([host]) where !manifest.allows(host: host) {
                    throw HostFailure("permission-denied", "Host \(host) is not listed in plugin.json hosts")
                }
                let request = PluginPageRequest(url: url, userAgent: options["userAgent"] as? String, fetchHosts: fetchHosts)
                let manifest = manifest
                Task { @MainActor [weak self] in
                    guard let services = PluginServices.interface else { settle(.failure(.host("unsupported", "No web view"))); return }
                    let page = services.openPage(request, plugin: manifest)
                    do {
                        try await page.load()
                        guard let self, let handle = self.register(page) else { page.close(); return }
                        settle(.success(handle))
                    } catch {
                        page.close()
                        settle(.failure(Self.pluginError(error)))
                    }
                }
            case "page.load", "page.evaluate", "page.runScript", "page.cookies", "page.show", "page.hide", "page.close":
                guard let handle = args.first?.toString(), let page = pages[handle] else { throw HostFailure("cancelled", "The page is closed") }
                if name == "page.close" { pages[handle] = nil }
                let text = args.count > 1 && args[1].isString ? args[1].toString() : nil
                var arguments: [String: JSONValue] = [:]
                if name == "page.evaluate", args.count > 2, case .object(let object) = JSONValue(any: args[2].toObject()) { arguments = object }
                var source = text ?? ""
                if name == "page.runScript" { source = try packageScript(source) }
                let (script, values) = (source, arguments)
                Task { @MainActor in
                    do {
                        switch name {
                        case "page.load": try await page.load()
                        case "page.evaluate": settle(.success(try await page.evaluate(script, arguments: values).any)); return
                        case "page.runScript": try await page.runPackageScript(script)
                        case "page.cookies": settle(.success(await page.cookies())); return
                        case "page.show": try page.show(title: text)
                        case "page.hide": page.hide()
                        default: page.close()
                        }
                        settle(.success(NSNull()))
                    } catch { settle(.failure(Self.pluginError(error))) }
                }
            case "ui.openExternal":
                guard let address = args.first?.toString(), let url = URL(string: address),
                      ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw HostFailure("invalid-argument", "bad url") }
                Task { @MainActor in
                    PluginServices.interface?.openExternal(url)
                    settle(.success(NSNull()))
                }
            default:
                throw HostFailure("unsupported", "Unknown host function \(name)")
            }
        } catch let failure as HostFailure {
            settle(.failure(failure.error))
        } catch {
            settle(.failure(.host("host", error.localizedDescription)))
        }
    }

    /// Keeps an opened page for later calls; nil when the plugin has stopped.
    private func register(_ page: any PluginPage) -> String? {
        queue.sync {
            guard !isClosed else { return nil }
            let handle = UUID().uuidString
            pages[handle] = page
            return handle
        }
    }

    /// A JavaScript file of the plugin's own package.
    private func packageScript(_ path: String) throws -> String {
        guard !path.isEmpty, !path.hasPrefix("/"), path.hasSuffix(".js"), !path.split(separator: "/").contains("..") else {
            throw HostFailure("invalid-argument", "Bad script path")
        }
        guard let text = try? String(contentsOf: directory.appendingPathComponent(path), encoding: .utf8) else {
            throw HostFailure("invalid-argument", "No script \(path) in the package")
        }
        return text
    }

    private static func pluginError(_ error: Error) -> PluginError {
        error as? PluginError ?? (error is CancellationError ? .pageClosed : .host("page", error.localizedDescription))
    }

    // MARK: Networking

    private struct NetResponse: @unchecked Sendable {
        var status: Int
        var url: String
        var headers: [String: String]
        var setCookies: [String]
        var body: Data
        var redirected: Bool

        func value(in context: JSContext) -> JSValue {
            let object = JSValue(object: [
                "status": status, "statusText": HTTPURLResponse.localizedString(forStatusCode: status),
                "url": url, "headers": headers, "setCookies": setCookies, "redirected": redirected,
            ], in: context)!
            object.setObject(JSBytes.value(body, in: context), forKeyedSubscript: "body" as NSString)
            return object
        }
    }

    private func netRequest(_ options: JSValue?) throws -> URLRequest {
        let options = options?.toDictionary() as? [String: Any] ?? [:]
        guard let address = options["url"] as? String, let url = LXScriptRuntime.url(address),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), let host = url.host else {
            throw HostFailure("invalid-argument", "Invalid URL")
        }
        guard manifest.allows(host: host) else {
            throw HostFailure("permission-denied", "Host \(host) is not listed in plugin.json hosts")
        }
        var request = URLRequest(url: url)
        request.httpMethod = (options["method"] as? String ?? "GET").uppercased()
        if let timeout = (options["timeout"] as? NSNumber)?.doubleValue, timeout > 0 { request.timeoutInterval = min(timeout / 1000, 120) }
        request.setValue((options["userAgent"] as? String) ?? Self.defaultUserAgent, forHTTPHeaderField: "User-Agent")
        for (field, value) in options["headers"] as? [String: Any] ?? [:] {
            request.setValue("\(value)", forHTTPHeaderField: field)
        }
        return request
    }

    private final class RedirectControl: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        enum Mode: String { case follow, manual, error }
        let mode: Mode
        let allows: (URL) -> Bool
        var redirected = false
        /// A redirect met in `error` mode, which fails the request.
        var refused = false
        init(mode: Mode, allows: @escaping (URL) -> Bool) {
            self.mode = mode
            self.allows = allows
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            if mode == .error { refused = true }
            guard mode == .follow, let url = request.url, allows(url) else { return nil }
            redirected = true
            return request
        }
    }

    private func perform(_ request: URLRequest, body: Data?, redirect: RedirectControl.Mode, cookies useCookies: Bool) async -> Result<Any, PluginError> {
        var request = request
        if let body { request.httpBody = body }
        if useCookies, let url = request.url, request.value(forHTTPHeaderField: "Cookie") == nil, let header = cookies.header(for: url) {
            request.setValue(header, forHTTPHeaderField: "Cookie")
        }
        let manifest = manifest
        let control = RedirectControl(mode: redirect) { url in url.host.map(manifest.allows(host:)) ?? false }
        do {
            let (data, received) = try await session.data(for: request, delegate: control)
            if control.refused { return .failure(.host("network", "Unexpected redirect")) }
            return .success(response(from: received, data: data, request: request, useCookies: useCookies, redirected: control.redirected))
        } catch {
            return .failure(.host("network", error.localizedDescription))
        }
    }

    private func upload(_ request: URLRequest, file: URL, offset: UInt64, length: Int64, cookies useCookies: Bool,
                        progressID: Int) async -> Result<Any, PluginError> {
        var request = request
        if useCookies, let url = request.url, request.value(forHTTPHeaderField: "Cookie") == nil, let header = cookies.header(for: url) {
            request.setValue(header, forHTTPHeaderField: "Cookie")
        }
        do {
            let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let progress = UploadProgress { [weak self] sent, total in
                self?.queue.async { [weak self] in
                    self?.context?.objectForKeyedSubscript("__coda_progress__")?.call(withArguments: [progressID, sent, total])
                }
            }
            let data: Data, response: URLResponse
            if offset == 0, length < 0 {
                (data, response) = try await session.upload(for: request, fromFile: file, delegate: progress)
            } else {
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                try handle.seek(toOffset: offset)
                let count = length < 0 ? size - Int(offset) : Int(length)
                let chunk = try handle.read(upToCount: max(0, count)) ?? Data()
                (data, response) = try await session.upload(for: request, from: chunk, delegate: progress)
            }
            return .success(self.response(from: response, data: data, request: request, useCookies: useCookies, redirected: false))
        } catch {
            return .failure(.host("network", error.localizedDescription))
        }
    }

    private final class UploadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let report: (Int64, Int64) -> Void
        private var last = Date.distantPast
        init(report: @escaping (Int64, Int64) -> Void) { self.report = report }
        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                        totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            guard Date().timeIntervalSince(last) > 0.2 || totalBytesSent == totalBytesExpectedToSend else { return }
            last = Date()
            report(totalBytesSent, totalBytesExpectedToSend)
        }
    }

    private func response(from response: URLResponse, data: Data, request: URLRequest, useCookies: Bool, redirected: Bool) -> NetResponse {
        let http = response as? HTTPURLResponse
        var headers: [String: String] = [:]
        for (key, value) in http?.allHeaderFields ?? [:] { headers[String(describing: key).lowercased()] = String(describing: value) }
        var setCookies: [String] = []
        if let http, let url = http.url ?? request.url {
            if #available(iOS 13.0, macOS 10.15, *), let raw = http.value(forHTTPHeaderField: "Set-Cookie") {
                setCookies = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": raw], for: url).map { "\($0.name)=\($0.value)" }
            }
            if useCookies { cookies.store(from: http, url: url) }
        }
        return NetResponse(status: http?.statusCode ?? 0, url: http?.url?.absoluteString ?? request.url?.absoluteString ?? "",
                           headers: headers, setCookies: setCookies, body: data, redirected: redirected)
    }

    // MARK: Helpers

    private static func padded(_ base64: String) -> String {
        let remainder = base64.count % 4
        return remainder == 0 ? base64 : base64 + String(repeating: "=", count: 4 - remainder)
    }

    static func decode(_ data: Data, charset: String) -> String {
        switch charset {
        case "latin1", "iso-8859-1", "binary":
            return String(data.map { Character(Unicode.Scalar($0)) })
        case "gbk", "gb2312", "gb18030":
            let encoding = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
            return String(data: data, encoding: String.Encoding(rawValue: encoding)) ?? String(decoding: data, as: UTF8.self)
        case "utf-16le": return String(data: data, encoding: .utf16LittleEndian) ?? ""
        default: return String(decoding: data, as: UTF8.self)
        }
    }

    static func parseURL(_ text: String, base: String?) -> [String: Any]? {
        let resolved: URL?
        if let base, let baseURL = URL(string: base) { resolved = URL(string: text, relativeTo: baseURL)?.absoluteURL }
        else { resolved = URL(string: text) ?? LXScriptRuntime.url(text) }
        guard let url = resolved, let scheme = url.scheme, let components = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        let path = components.percentEncodedPath
        return [
            "protocol": scheme.lowercased() + ":",
            "username": components.percentEncodedUser ?? "", "password": components.percentEncodedPassword ?? "",
            "hostname": components.percentEncodedHost ?? "", "port": components.port.map(String.init) ?? "",
            "pathname": path.isEmpty && components.host != nil ? "/" : path,
            "search": components.percentEncodedQuery.map { $0.isEmpty ? "" : "?" + $0 } ?? "",
            "hash": components.percentEncodedFragment.map { $0.isEmpty ? "" : "#" + $0 } ?? "",
        ]
    }

    static func multipart(_ fields: JSValue?) throws -> (Data, String) {
        let boundary = "----CodaBoundary" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        var body = Data()
        let count = Int(fields?.objectForKeyedSubscript("length")?.toInt32() ?? 0)
        for index in 0..<count {
            guard let field = fields?.atIndex(index), let name = field.objectForKeyedSubscript("name")?.toString(),
                  let value = field.objectForKeyedSubscript("value"), let data = JSBytes.data(value) else {
                throw HostFailure("invalid-argument", "multipart field needs name and value")
            }
            body.append(Data("--\(boundary)\r\n".utf8))
            var disposition = "Content-Disposition: form-data; name=\"\(name)\""
            if let filename = field.objectForKeyedSubscript("filename"), !filename.isUndefined, !filename.isNull {
                disposition += "; filename=\"\(filename.toString() ?? "file")\""
            }
            body.append(Data((disposition + "\r\n").utf8))
            if let type = field.objectForKeyedSubscript("contentType"), !type.isUndefined, !type.isNull {
                body.append(Data("Content-Type: \(type.toString() ?? "application/octet-stream")\r\n".utf8))
            }
            body.append(Data("\r\n".utf8))
            body.append(data)
            body.append(Data("\r\n".utf8))
        }
        body.append(Data("--\(boundary)--\r\n".utf8))
        return (body, "multipart/form-data; boundary=\(boundary)")
    }
}

/// Moves bytes between Swift and JavaScript as `Uint8Array`, without JSON.
enum JSBytes {
    /// Bytes from a `Uint8Array` (any typed array), `ArrayBuffer`, string
    /// (UTF-8), `{ base64 }` or `{ hex }`.
    static func data(_ value: JSValue) -> Data? {
        if value.isString { return Data((value.toString() ?? "").utf8) }
        guard value.isObject, let context = value.context else { return nil }
        let ctx = context.jsGlobalContextRef
        let ref = value.jsValueRef
        let type = JSValueGetTypedArrayType(ctx, ref, nil)
        if type == kJSTypedArrayTypeArrayBuffer {
            let object = JSValueToObject(ctx, ref, nil)
            let length = JSObjectGetArrayBufferByteLength(ctx, object, nil)
            guard length > 0, let pointer = JSObjectGetArrayBufferBytesPtr(ctx, object, nil) else { return Data() }
            return Data(bytes: pointer, count: length)
        }
        if type != kJSTypedArrayTypeNone {
            let object = JSValueToObject(ctx, ref, nil)
            let length = JSObjectGetTypedArrayByteLength(ctx, object, nil)
            let offset = JSObjectGetTypedArrayByteOffset(ctx, object, nil)
            guard length > 0, let pointer = JSObjectGetTypedArrayBytesPtr(ctx, object, nil) else { return Data() }
            return Data(bytes: pointer.advanced(by: offset), count: length)
        }
        if let base64 = value.objectForKeyedSubscript("base64"), base64.isString {
            return Data(base64Encoded: base64.toString() ?? "")
        }
        if let hex = value.objectForKeyedSubscript("hex"), hex.isString { return Data(hex: hex.toString() ?? "") }
        if value.isArray, let items = value.toArray() as? [NSNumber] { return Data(items.map { $0.uint8Value }) }
        return nil
    }

    static func value(_ data: Data, in context: JSContext) -> JSValue {
        let ctx = context.jsGlobalContextRef
        guard let object = JSObjectMakeTypedArray(ctx, kJSTypedArrayTypeUint8Array, data.count, nil) else {
            return JSValue(undefinedIn: context)
        }
        if !data.isEmpty, let pointer = JSObjectGetTypedArrayBytesPtr(ctx, object, nil) {
            let offset = JSObjectGetTypedArrayByteOffset(ctx, object, nil)
            data.copyBytes(to: pointer.advanced(by: offset).assumingMemoryBound(to: UInt8.self), count: data.count)
        }
        return JSValue(jsValueRef: object, in: context)
    }
}

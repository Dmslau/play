import Foundation
import Security

/// Where plugins live on disk: `Plugins/<id>/` holds the installed package,
/// `PluginData/<id>/` what the plugin keeps (storage, cookies). Uninstalling
/// removes both; "clear data" only the second.
enum PluginDirectories {
    static var packages: URL { CodaDirectories.applicationSupport("Plugins") }
    static var data: URL { CodaDirectories.applicationSupport("PluginData") }
    static var staging: URL { CodaDirectories.caches("PluginStaging") }

    static func package(_ id: String) -> URL { packages.appendingPathComponent(id, isDirectory: true) }

    static func data(_ id: String) -> URL {
        let url = data.appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// `coda.storage`: a small JSON key-value store per plugin, written through.
final class PluginStorage: @unchecked Sendable {
    static let limit = 4 * 1024 * 1024
    private let file: URL
    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "wow.caicai.coda.plugin.storage.write", qos: .utility)
    private var values: [String: JSONValue]
    private var size: Int
    private var writeGeneration: UInt64 = 0

    init(directory: URL) {
        file = directory.appendingPathComponent("storage.json")
        let data = (try? Data(contentsOf: file)) ?? Data()
        values = (try? JSONDecoder().decode([String: JSONValue].self, from: data)) ?? [:]
        size = data.count
    }

    func get(_ key: String) -> JSONValue? { lock.withLock { values[key] } }

    var keys: [String] { lock.withLock { values.keys.sorted() } }

    func set(_ key: String, _ value: JSONValue?) throws {
        let (data, gen): (Data, UInt64) = try lock.withLock {
            var next = values
            next[key] = value
            let data = try JSONEncoder().encode(next)
            guard data.count <= Self.limit else { throw PluginCrypto.Failure.failed("storage is full (4 MB)") }
            values = next
            size = data.count
            writeGeneration &+= 1
            return (data, writeGeneration)
        }
        let target = file
        writeQueue.async { [weak self] in
            guard let self, self.lock.withLock({ self.writeGeneration == gen }) else { return }
            try? data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    func clear() {
        lock.withLock {
            values = [:]
            size = 0
            writeGeneration &+= 1
        }
        let target = file
        writeQueue.sync {
            try? FileManager.default.removeItem(at: target)
        }
    }
}

/// `coda.secrets`: the keychain slots a plugin declares in `secrets`, 64 KB each,
/// plus read access to the old platform's keychain items the user handed over.
final class PluginSecrets: @unchecked Sendable {
    static let slotLimit = 64 * 1024
    let pluginID: String
    private let slots: Set<String>
    /// Old keychain items this plugin may read, granted at enabling.
    private let legacyKeys: Set<String>
    private var service: String { CodaIdentity.keychainService("plugin." + pluginID) }

    init(pluginID: String, slots: [String], legacyKeys: Set<String>) {
        self.pluginID = pluginID
        self.slots = Set(slots)
        self.legacyKeys = legacyKeys
    }

    enum Failure: LocalizedError {
        case undeclared(String)
        case tooLarge
        case keychain(OSStatus)

        var errorDescription: String? {
            switch self {
            case .undeclared(let slot): "Secret slot \(slot) is not declared in plugin.json"
            case .tooLarge: "Secret is larger than 64 KB"
            case .keychain(let status): "Keychain error \(status)"
            }
        }
    }

    private func query(_ slot: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: slot]
    }

    func get(_ slot: String) throws -> String? {
        guard slots.contains(slot) else { throw Failure.undeclared(slot) }
        var q = query(slot)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure.keychain(status) }
        return (result as? Data).flatMap { String(data: $0, encoding: .utf8) }
    }

    func set(_ slot: String, _ value: String?) throws {
        guard slots.contains(slot) else { throw Failure.undeclared(slot) }
        guard let value else {
            let status = SecItemDelete(query(slot) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychain(status) }
            return
        }
        let data = Data(value.utf8)
        guard data.count <= Self.slotLimit else { throw Failure.tooLarge }
        var status = SecItemUpdate(query(slot) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query(slot)
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure.keychain(status) }
    }

    /// An old platform keychain item, when this plugin was handed it.
    func legacy(_ key: String) throws -> String? {
        guard legacyKeys.contains(key) else { throw Failure.undeclared(key) }
        return ProviderCredentialDefaults.shared.string(forKey: key)
    }

    /// Removes every slot (clear data / uninstall). Old platform items stay.
    func clear() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary)
    }
}

/// `coda.net.cookies`: each plugin's own cookie jar, kept across launches.
final class PluginCookieJar: @unchecked Sendable {
    private let file: URL
    private let lock = NSLock()
    private var cookies: [HTTPCookie]

    init(directory: URL) {
        file = directory.appendingPathComponent("cookies.json")
        let saved = (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
        cookies = saved.compactMap { properties in
            var converted: [HTTPCookiePropertyKey: Any] = [:]
            for (key, value) in properties {
                if key == HTTPCookiePropertyKey.expires.rawValue, let seconds = value as? Double {
                    converted[.expires] = Date(timeIntervalSince1970: seconds)
                } else {
                    converted[HTTPCookiePropertyKey(key)] = value
                }
            }
            return HTTPCookie(properties: converted)
        }.filter { !Self.isExpired($0) }
    }

    private static func isExpired(_ cookie: HTTPCookie) -> Bool {
        (cookie.expiresDate.map { $0 < Date() }) ?? false
    }

    /// The `Cookie` header for a request to `url`.
    func header(for url: URL) -> String? {
        let matching = lock.withLock { cookies.filter { Self.matches($0, url) && !Self.isExpired($0) } }
        guard !matching.isEmpty else { return nil }
        return matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    func store(from response: HTTPURLResponse, url: URL) {
        let fields = response.allHeaderFields.reduce(into: [String: String]()) { $0[String(describing: $1.key)] = String(describing: $1.value) }
        let received = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        guard !received.isEmpty else { return }
        lock.withLock {
            for cookie in received {
                cookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
                if !Self.isExpired(cookie) { cookies.append(cookie) }
            }
        }
        save()
    }

    /// Plain view for `coda.net.cookies.list(domain?)`.
    func list(domain: String?) -> [[String: Any]] {
        lock.withLock {
            cookies.filter { cookie in
                guard let domain = domain?.lowercased() else { return true }
                let own = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                return own == domain || domain.hasSuffix("." + own) || own.hasSuffix("." + domain)
            }.map { cookie in
                var item: [String: Any] = ["name": cookie.name, "value": cookie.value, "domain": cookie.domain, "path": cookie.path]
                if let expires = cookie.expiresDate { item["expires"] = expires.timeIntervalSince1970 * 1000 }
                return item
            }
        }
    }

    func set(name: String, value: String, domain: String, path: String = "/", expires: Date? = nil) {
        var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: path]
        if let expires { properties[.expires] = expires }
        guard let cookie = HTTPCookie(properties: properties) else { return }
        lock.withLock {
            cookies.removeAll { $0.name == name && $0.domain == cookie.domain && $0.path == cookie.path }
            cookies.append(cookie)
        }
        save()
    }

    func remove(name: String?, domain: String?) {
        lock.withLock {
            cookies.removeAll { cookie in
                (name == nil || cookie.name == name) && (domain == nil || cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == domain?.trimmingCharacters(in: CharacterSet(charactersIn: ".")))
            }
        }
        save()
    }

    func clear() {
        lock.withLock {
            cookies = []
            cookieSaveGeneration &+= 1
        }
        let target = file
        cookieWriteQueue.sync {
            try? FileManager.default.removeItem(at: target)
        }
    }

    private let cookieWriteQueue = DispatchQueue(label: "wow.caicai.coda.plugin.cookies.write", qos: .utility)
    private var cookieSaveGeneration: UInt64 = 0

    private static func matches(_ cookie: HTTPCookie, _ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let domain = cookie.domain.lowercased()
        let bare = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
        guard host == bare || host.hasSuffix("." + bare) else { return false }
        if cookie.isSecure, url.scheme?.lowercased() != "https" { return false }
        let path = url.path.isEmpty ? "/" : url.path
        return path.hasPrefix(cookie.path)
    }

    private func save() {
        let gen: UInt64 = lock.withLock {
            cookieSaveGeneration &+= 1
            return cookieSaveGeneration
        }
        let target = file
        cookieWriteQueue.async { [weak self] in
            guard let self else { return }
            let snapshot: [[String: Any]]? = self.lock.withLock {
                guard self.cookieSaveGeneration == gen else { return nil }
                return self.cookies.map { cookie -> [String: Any] in
                    var item: [String: Any] = [:]
                    for (key, value) in cookie.properties ?? [:] {
                        if let date = value as? Date { item[key.rawValue] = date.timeIntervalSince1970 }
                        else if JSONSerialization.isValidJSONObject([value]) { item[key.rawValue] = value }
                    }
                    return item
                }
            }
            if let snapshot, let data = try? JSONSerialization.data(withJSONObject: snapshot) {
                try? data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
        }
    }
}

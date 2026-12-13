import CryptoKit
import Foundation

/// Encrypted audio files (reached through `ContentDecryption`): those a source gives (QQ Music's mflac/mgg, Qishui's
/// encrypted MP4), shared by the Mac and iOS players and the source checks.
/// The key travels with the address in its fragment (`#coda-ekey=…`,
/// `#coda-spade=…`), which is never sent to the server: the script's own
/// `ekey`, an `ekey` in the address, a key at the end of the file, or the one
/// QQ Music gives for the file's name; for Qishui, the script's `spade_a`.
enum EncryptedAudio {
    static let fragmentName = "coda-ekey"
    static let qishuiFragmentName = "coda-spade"

    /// Extensions of Tencent Music's encrypted containers.
    static let encryptedExtensions: Set<String> = ["mflac", "mflac0", "mflac1", "mgg", "mgg0", "mgg1", "mggl", "mmp4"]

    enum Failure: LocalizedError {
        case noKey
        var errorDescription: String? { String(localized: "返回的是加密文件，未能取得解密密钥") }
    }

    static func key(in url: URL) -> String? { fragment(fragmentName, in: url) }

    /// Qishui's `spade_a`, from which its AES key is derived (`QishuiAudio`).
    static func qishuiKey(in url: URL) -> String? { fragment(qishuiFragmentName, in: url) }

    /// Whether the address carries a key, so plays from a decrypted copy.
    static func isEncrypted(_ url: URL) -> Bool { key(in: url) != nil || qishuiKey(in: url) != nil }

    private static func fragment(_ name: String, in url: URL) -> String? {
        guard let fragment = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedFragment,
              fragment.hasPrefix(name + "=") else { return nil }
        return String(fragment.dropFirst(name.count + 1)).removingPercentEncoding
    }

    /// The address the server sees.
    static func remote(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false), components.fragment != nil else { return url }
        components.fragment = nil
        return components.url ?? url
    }

    static func carrying(_ key: String, _ url: URL, fragment name: String = fragmentName) -> URL {
        guard var components = URLComponents(url: remote(url), resolvingAgainstBaseURL: false) else { return url }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        components.percentEncodedFragment = name + "=" + (key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key)
        return components.url ?? url
    }

    static func looksEncrypted(_ url: URL) -> Bool {
        encryptedExtensions.contains(url.pathExtension.lowercased())
    }

    // MARK: - Finding the key

    /// The address with its key, when it is an encrypted file; nil when it is
    /// not one, or when it is Qishui's, whose header is not encrypted (its key
    /// is checked here); throws when it is one whose key cannot be found.
    static func keyed(_ url: URL) async throws -> (url: URL, decryptor: QMCDecryptor)? {
        if let spade = qishuiKey(in: url), !spade.isEmpty {
            _ = try QishuiAudio.key(from: spade)
            return nil
        }
        if let key = key(in: url), !key.isEmpty { return (url, try QMCDecryptor(ekey: key)) }
        let plainURL = remote(url)
        if let key = URLComponents(url: plainURL, resolvingAgainstBaseURL: false)?.queryItems?
            .first(where: { $0.name.lowercased() == "ekey" })?.value, !key.isEmpty {
            return (carrying(key, plainURL), try QMCDecryptor(ekey: key))
        }
        guard key(in: url) != nil || looksEncrypted(plainURL) else { return nil }
        var found = await embeddedKey(plainURL)
        if found == nil { found = await qqKey(for: plainURL) }
        if let key = found {
            return (carrying(key, plainURL), try QMCDecryptor(ekey: key))
        }
        PlaybackDiagnostics.note("    encrypted .\(plainURL.pathExtension) from \(plainURL.host ?? "?"): no key")
        throw Failure.noKey
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 8
        return URLSession(configuration: configuration)
    }()

    private static func embeddedKey(_ url: URL) async -> String? {
        var request = URLRequest(url: url)
        request.setValue("bytes=-1024", forHTTPHeaderField: "Range")
        request.setValue(CustomAudioSource.lxUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 206,
              let total = http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap({ Int($0) })
        else { return nil }
        return QMCDecryptor.embeddedKey(tail: [UInt8](data), fileSize: total)?.ekey
    }

    /// QQ Music hands out the key of a file by its name (`F0M0….mflac`),
    /// without an account, as LX Music scripts ask for it.
    private static func qqKey(for url: URL) async -> String? {
        let name = url.lastPathComponent
        guard name.count > 4, url.host?.contains("qq.com") == true || url.host?.contains("qqmusic") == true else { return nil }
        let mid = String(name.dropFirst(4).split(separator: ".").first ?? "")
        let body: [String: Any] = [
            "comm": ["ct": 19, "cv": 0, "guid": String(Int.random(in: 1_000_000_000...9_999_999_999)), "tmeAppID": "qqmusic"],
            "ekey": ["module": "music.vkey.GetEVkey", "method": "GetEkey", "param": ["finfo": [["filename": name, "mid": mid]]]],
        ]
        var request = URLRequest(url: URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg")!)
        request.httpMethod = "POST"
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        guard let (data, _) = try? await session.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = (json["ekey"] as? [String: Any])?["data"] as? [String: Any],
              let items = payload["ekeyinfo"] as? [[String: Any]],
              let key = items.first?["ekey"] as? String, !key.isEmpty else { return nil }
        return key
    }

    // MARK: - Playing

    private static var directory: URL { CodaDirectories.caches("DecryptedPlayback") }
    private static let kept = 3

    struct QishuiStreamContext: Sendable {
        let decryptor: QishuiAudio.StreamDecryptor
        let initialData: Data
    }

    private final class QishuiStreamCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(key: String, context: QishuiStreamContext)] = []
        private let capacity = 8

        func get(_ key: String) -> QishuiStreamContext? {
            lock.lock()
            defer { lock.unlock() }
            guard let idx = entries.firstIndex(where: { $0.key == key }) else { return nil }
            let item = entries.remove(at: idx)
            entries.append(item)
            return item.context
        }

        func set(_ key: String, context: QishuiStreamContext) {
            lock.lock()
            defer { lock.unlock() }
            entries.removeAll { $0.key == key }
            entries.append((key, context))
            if entries.count > capacity {
                entries.removeFirst(entries.count - capacity)
            }
        }
    }

    private static let qishuiStreamCache = QishuiStreamCache()

    private static func cacheIdentity(remote: URL, key: String) -> String {
        SHA256.hash(data: Data((remote.host ?? "").utf8) + Data(remote.path.utf8) + Data(key.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    /// Synchronously retrieves a prepared Qishui streaming decryptor from the in-memory cache.
    static func cachedQishuiStream(for url: URL) -> QishuiStreamContext? {
        guard let spade = qishuiKey(in: url), !spade.isEmpty else { return nil }
        return qishuiStreamCache.get(cacheIdentity(remote: remote(url), key: spade))
    }

    /// Returns a prepared Qishui streaming decryptor (fetching `ftyp` + `moov` if not yet cached).
    static func resolveQishuiStream(for url: URL) async -> QishuiStreamContext? {
        guard let spade = qishuiKey(in: url), !spade.isEmpty,
              let key = try? QishuiAudio.key(from: spade) else { return nil }
        let plainURL = remote(url)
        let id = cacheIdentity(remote: plainURL, key: spade)
        if let cached = qishuiStreamCache.get(id) { return cached }
        guard let header = await QishuiAudio.fetchStreamHeader(plainURL, session: session, agent: CustomAudioSource.lxUserAgent),
              let decryptor = try? QishuiAudio.StreamDecryptor(header: header, key: key) else { return nil }
        let context = QishuiStreamContext(decryptor: decryptor, initialData: header.data)
        qishuiStreamCache.set(id, context: context)
        return context
    }

    /// Prepares an encrypted stream for playback:
    /// - QMC streams (`.mflac`/`.mgg`) verify the key against the first 4 KB and decrypt on the fly.
    /// - Qishui fast-start MP4 streams fetch only `ftyp` + `moov`, build the AES-CTR sample table,
    ///   and decrypt on the fly in `RemoteAudioSource` (falling back to whole-file download if non-fast-start).
    static func prepareForPlayback(_ url: URL) async throws -> URL {
        if let spade = qishuiKey(in: url), !spade.isEmpty {
            _ = try QishuiAudio.key(from: spade)
            let plainURL = remote(url)
            let identity = cacheIdentity(remote: plainURL, key: spade)
            if let existing = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?
                .first(where: { $0.deletingPathExtension().lastPathComponent == identity }) {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: existing.path)
                return existing
            }
            if await resolveQishuiStream(for: url) != nil {
                PlaybackDiagnostics.note("    streaming qishui mp4 from \(plainURL.host ?? "?")")
                return url
            }
            PlaybackDiagnostics.note("    qishui stream probe fell back to whole-file download (\(plainURL.host ?? "?"))")
            return try await playable(url)
        }
        guard key(in: url) != nil || looksEncrypted(remote(url)) else { return url }
        guard let resolved = try await keyed(url), let ekey = key(in: resolved.url), !ekey.isEmpty else {
            throw Failure.noKey
        }
        let plainURL = remote(resolved.url)
        let identity = cacheIdentity(remote: plainURL, key: ekey)
        if let existing = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?
            .first(where: { $0.deletingPathExtension().lastPathComponent == identity }) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: existing.path)
            return existing
        }
        if let header = await probeQMCStart(plainURL, decryptor: resolved.decryptor) {
            guard AudioContainer.sniff(header) != nil else {
                PlaybackDiagnostics.note("    qmc stream probe \(plainURL.host ?? "?"): decrypted head=\(AudioContainer.hex(header)) not audio")
                throw AudioSourceMiss.noStream(String(localized: "解密后仍不是音频文件，密钥可能不对"))
            }
        }
        PlaybackDiagnostics.note("    streaming .\(plainURL.pathExtension) from \(plainURL.host ?? "?")")
        return resolved.url
    }

    /// Fetches and decrypts the first 4 KB of a QMC stream for container/format inspection.
    static func probeQMCStart(_ url: URL, decryptor: QMCDecryptor) async -> Data? {
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.setValue("bytes=0-4095", forHTTPHeaderField: "Range")
        request.setValue(CustomAudioSource.lxUserAgent, forHTTPHeaderField: "User-Agent")
        for (field, value) in downloadHeaders(for: url) { request.setValue(value, forHTTPHeaderField: field) }
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              !data.isEmpty else { return nil }
        return decryptor.decrypt(data, offset: 0)
    }

    /// A playable address for one a custom source gave: an encrypted file is
    /// downloaded whole and decrypted to a local file (kept for replays);
    /// anything else is returned as it is.
    static func playable(_ url: URL) async throws -> URL {
        let lock: Lock
        let key: String
        if let ekey = self.key(in: url), !ekey.isEmpty {
            (lock, key) = (.qmc(try QMCDecryptor(ekey: ekey)), ekey)
        } else if let spade = qishuiKey(in: url), !spade.isEmpty {
            (lock, key) = (.qishui(try QishuiAudio.key(from: spade)), spade)
        } else if self.key(in: url) != nil || looksEncrypted(remote(url)) {
            guard let resolved = try await keyed(url), let found = self.key(in: resolved.url), !found.isEmpty else {
                throw Failure.noKey
            }
            (lock, key) = (.qmc(resolved.decryptor), found)
        } else {
            return url
        }
        let remote = remote(url)
        let identity = SHA256.hash(data: Data((remote.host ?? "" ) .utf8) + Data(remote.path.utf8) + Data(key.utf8))
            .map { String(format: "%02x", $0) }.joined()
        let manager = FileManager.default
        if let existing = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?
            .first(where: { $0.deletingPathExtension().lastPathComponent == identity }) {
            try? manager.setAttributes([.modificationDate: Date()], ofItemAtPath: existing.path)
            return existing
        }
        PlaybackDiagnostics.note("    decrypting .\(remote.pathExtension) from \(remote.host ?? "?")")
        let download = try await downloadWhole(remote)
        defer { try? manager.removeItem(at: download) }
        try Task.checkCancellation()
        let staging = directory.appendingPathComponent(UUID().uuidString)
        let decrypt = Task.detached(priority: .userInitiated) { try lock.decryptFile(download, to: staging) }
        let container = try await withTaskCancellationHandler { try await decrypt.value } onCancel: { decrypt.cancel() }
        prune()
        let destination = directory.appendingPathComponent(identity).appendingPathExtension(container.fileExtension)
        try? manager.removeItem(at: destination)
        try manager.moveItem(at: staging, to: destination)
        return destination
    }

    enum Lock: Sendable {
        case qmc(QMCDecryptor)
        /// Qishui's AES key; its files are MP4 with encrypted samples.
        case qishui(Data)

        init?(url: URL) throws {
            if let ekey = EncryptedAudio.key(in: url) { self = .qmc(try QMCDecryptor(ekey: ekey)) }
            else if let spade = EncryptedAudio.qishuiKey(in: url) { self = .qishui(try QishuiAudio.key(from: spade)) }
            else { return nil }
        }

        /// - Parameter keepsTrailer: see `EncryptedAudio.decryptFile`.
        func decryptFile(_ source: URL, to destination: URL, keepsTrailer: Bool = false) throws -> AudioContainer {
            switch self {
            case .qmc(let decryptor):
                return try EncryptedAudio.decryptFile(source, to: destination, decryptor: decryptor, keepsTrailer: keepsTrailer)
            case .qishui(let key):
                try QishuiAudio.decryptFile(source, to: destination, key: key)
                return .m4a
            }
        }
    }

    static func downloadHeaders(for url: URL) -> [String: String] {
        guard let host = url.host?.lowercased(), host.contains("qq.com") || host.contains("qqmusic") else { return [:] }
        return ["Referer": "https://y.qq.com/", "Origin": "https://y.qq.com"]
    }

    /// The whole file, in four parts at once when it is large (a master-tier
    /// FLAC runs to 200 MB), else, or when the server refuses ranges, in one.
    private static func downloadWhole(_ url: URL) async throws -> URL {
        let agent = CustomAudioSource.lxUserAgent
        let headers = downloadHeaders(for: url)
        var probe = URLRequest(url: url, timeoutInterval: 8)
        probe.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        probe.setValue(agent, forHTTPHeaderField: "User-Agent")
        for (field, value) in headers { probe.setValue(value, forHTTPHeaderField: field) }
        if let (_, response) = try? await session.data(for: probe), let http = response as? HTTPURLResponse, http.statusCode == 206,
           let size = http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap({ Int($0) }),
           size >= QishuiAudio.parallelDownloadThreshold,
           let file = try await QishuiAudio.parallelDownload(url, size: size, session: .shared, agent: agent,
                                                             followsRedirects: true, headers: headers) {
            return file
        }
        var request = URLRequest(url: url)
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        let (download, response) = try await URLSession.shared.download(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: download)
            throw WholeFileDownload.Failure.status(http.statusCode)
        }
        return download
    }

    /// Decrypts in chunks; a key at the end of the file is left out.
    /// - Parameter keepsTrailer: keeps the file's size, as a download's
    ///   check expects; players ignore bytes after the audio.
    static func decryptFile(_ source: URL, to destination: URL, decryptor: QMCDecryptor,
                            keepsTrailer: Bool = false) throws -> AudioContainer {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let size = Int(try input.seekToEnd())
        try input.seek(toOffset: UInt64(max(0, size - 1024)))
        let tail = [UInt8](try input.readToEnd() ?? Data())
        let audioSize = keepsTrailer ? size : QMCDecryptor.embeddedKey(tail: tail, fileSize: size)?.audioSize ?? size
        try input.seek(toOffset: 0)
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var offset = 0
        var container: AudioContainer?
        while offset < audioSize {
            try Task.checkCancellation()
            let count = min(1 << 20, audioSize - offset)
            guard let chunk = try input.read(upToCount: count), !chunk.isEmpty else { break }
            var bytes = [UInt8](chunk)
            decryptor.decrypt(&bytes, offset: offset)
            if offset == 0 {
                container = AudioContainer.sniff(Data(bytes.prefix(64)))
                guard container != nil else { throw AudioSourceMiss.noStream(String(localized: "解密后仍不是音频文件，密钥可能不对")) }
            }
            try output.write(contentsOf: bytes)
            offset += bytes.count
        }
        guard let container else { throw AudioSourceMiss.noStream(String(localized: "加密文件为空")) }
        return container
    }

    private static func prune() {
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let sorted = files.filter { !$0.pathExtension.isEmpty }.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        for file in sorted.dropFirst(kept - 1) { try? manager.removeItem(at: file) }
    }
}

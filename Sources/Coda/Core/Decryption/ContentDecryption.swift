import Foundation

/// The one entry for decrypting content: encrypted audio files and encrypted
/// lyrics. Playback, downloads, caches, source checks, lyric loading and the
/// plugin host all call it; no other code decrypts audio or lyrics.
///
/// Every scheme is open to any caller (any plugin) and runs on demand: a
/// stream carries its scheme and key with its address (in the fragment, never
/// sent to the server), and is decrypted only when the bytes are needed —
/// playing, saving a download, reading a header. Request signing and API
/// transport encryption are not content and do not belong here.
///
/// See docs/architecture/plugin-system.md §5.4.
enum ContentDecryption {
    /// Encrypted audio Coda can play.
    enum AudioScheme: String, CaseIterable, Sendable {
        /// QQ Music's mflac / mgg / qmc family (`QMCDecryptor`).
        case qmc
        /// Qishui's MP4 with AES-CTR encrypted samples (`QishuiAudio`); the
        /// key is derived from the stream's `play_auth`.
        case qishui
    }

    /// Encrypted lyrics Coda can read.
    enum LyricScheme: String, CaseIterable, Sendable {
        /// QQ Music QRC: hex → modified triple DES → zlib.
        case qrc
        /// KuGou KRC: base64 → `krc1` → XOR → zlib.
        case krc
    }

    enum Failure: LocalizedError, Equatable {
        case unsupportedScheme(String)
        case invalidPayload(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedScheme(let scheme): return String(localized: "不支持的解密方案：\(scheme)")
            case .invalidPayload(let scheme): return String(localized: "无法解密的内容（\(scheme)）")
            }
        }
    }

    /// Decrypts a QMC stream in place, at any byte offset.
    typealias StreamDecryptor = QMCDecryptor
    /// A decryption ready to run over a whole downloaded file.
    typealias FileLock = EncryptedAudio.Lock

    // MARK: - Keys carried with addresses

    /// `url` carrying `key` for `scheme`, for playback and downloads to decrypt later.
    static func carrying(_ scheme: AudioScheme, key: String, _ url: URL) -> URL {
        switch scheme {
        case .qmc: return EncryptedAudio.carrying(key, url)
        case .qishui: return EncryptedAudio.carrying(key, url, fragment: EncryptedAudio.qishuiFragmentName)
        }
    }

    /// The scheme an address carries a key for, if any.
    static func scheme(of url: URL) -> AudioScheme? {
        if EncryptedAudio.key(in: url) != nil { return .qmc }
        if EncryptedAudio.qishuiKey(in: url) != nil { return .qishui }
        return nil
    }

    /// Whether the address carries a key, so needs decryption to play.
    static func isEncrypted(_ url: URL) -> Bool { EncryptedAudio.isEncrypted(url) }

    /// Whether playing this address requires downloading and decrypting the
    /// whole file upfront. Both QMC and fast-start Qishui streams decrypt on
    /// the fly (non-fast-start Qishui falls back inside `prepareForPlayback`).
    static func requiresWholeFileDecryption(_ url: URL) -> Bool { false }

    /// The address the server sees.
    static func remote(_ url: URL) -> URL { EncryptedAudio.remote(url) }

    /// A file name that marks one of QQ Music's encrypted containers.
    static func looksEncrypted(_ url: URL) -> Bool { EncryptedAudio.looksEncrypted(url) }

    // MARK: - Audio

    /// The address with its QMC key when it is a QMC file (found in the
    /// fragment, the query, the file's tail, or asked of QQ Music by name);
    /// nil when it is not one, or when it is Qishui's (whose key is checked);
    /// throws when it is one whose key cannot be found.
    static func findKey(_ url: URL) async throws -> (url: URL, decryptor: StreamDecryptor)? {
        try await EncryptedAudio.keyed(url)
    }

    /// The decryption for an address that carries a key; nil when it carries none.
    static func fileLock(for url: URL) throws -> FileLock? { try FileLock(url: url) }

    /// Prepares an address for playback: QMC and fast-start Qishui streams
    /// verify their key/header and stream-decrypt on the fly (non-fast-start
    /// Qishui falls back to a whole decrypted local copy).
    static func prepareForPlayback(_ url: URL) async throws -> URL {
        try await EncryptedAudio.prepareForPlayback(url)
    }

    /// A playable local copy: an encrypted file is downloaded whole and decrypted
    /// to a local copy (the last few kept for replays); anything else is
    /// returned as it is.
    static func playable(_ url: URL) async throws -> URL { try await EncryptedAudio.playable(url) }

    static func qmcDecryptor(ekey: String) throws -> StreamDecryptor { try QMCDecryptor(ekey: ekey) }

    /// Qishui's 16-byte AES key, from a stream's `play_auth`.
    static func qishuiKey(playAuth: String) throws -> Data { try QishuiAudio.key(from: playAuth) }

    /// Decrypts a whole Qishui file to `destination` (an m4a).
    static func decryptQishuiFile(_ source: URL, to destination: URL, key: Data) throws {
        try QishuiAudio.decryptFile(source, to: destination, key: key)
    }

    /// Where decrypted Qishui files are kept.
    static var qishuiDirectory: URL { QishuiAudio.directory }

    /// The decrypted Qishui file an address names, when it is one of ours.
    static func qishuiLocalFile(_ url: URL) -> URL? { QishuiAudio.localURL(url) }

    /// Length of a Qishui file's clear header (`ftyp` + `moov`), when complete in `data`.
    static func qishuiHeaderLength(_ data: Data) -> Int? { QishuiAudio.headerLength(data) }

    /// The tier a Qishui file's clear header proves.
    static func qishuiHeaderTier(_ header: Data) -> AudioQuality? { QishuiAudio.headerTier(header) }

    static func qishuiChannelCount(_ header: Data) -> Int? { QishuiAudio.channelCount(header) }

    // MARK: - Lyrics

    /// The lyric text of an encrypted payload.
    static func lyrics(_ scheme: LyricScheme, _ payload: String) throws -> String {
        let text: String?
        switch scheme {
        case .qrc: text = QQMusicLyricDecoder.decode(payload)
        case .krc: text = KRCDecryptor.decrypt(payload)
        }
        guard let text else { throw Failure.invalidPayload(scheme.rawValue) }
        return text
    }

    /// `lyrics(scheme, payload)` for a scheme named by a plugin.
    static func lyrics(scheme name: String, _ payload: String) throws -> String {
        guard let scheme = LyricScheme(rawValue: name) else { throw Failure.unsupportedScheme(name) }
        return try lyrics(scheme, payload)
    }

    /// The factors of a Kuwo / Bodian `lrcx` lyric, from its `[kuwo:NN]` tag.
    static func lrcxFactors(in content: String) -> Int { LRCXTiming.factors(in: content) }

    /// A word's real start and duration in a Kuwo / Bodian `lrcx` lyric.
    static func lrcxWordTiming(_ a: Int, _ b: Int, factors: Int) -> (start: Int, duration: Int)? {
        LRCXTiming.decode(a, b, factors: factors)
    }

    /// Every scheme, by kind, for `coda.decrypt.schemes()`.
    static var schemes: [String: [String]] {
        ["audio": AudioScheme.allCases.map(\.rawValue), "lyrics": LyricScheme.allCases.map(\.rawValue) + ["lrcx"]]
    }
}

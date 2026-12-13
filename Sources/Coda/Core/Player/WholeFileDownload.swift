import Foundation

/// Downloads a stream the streaming parser could not read into a local file,
/// named for what its first bytes say it is, so the player can open it as a
/// file. Only the few newest downloads are kept; the one playing is among them.
enum WholeFileDownload {
    private static let kept = 3

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        // A server silent this long will not send the file.
        configuration.timeoutIntervalForRequest = StreamAttempts.noDataTimeout
        return URLSession(configuration: configuration)
    }()

    private static var directory: URL {
        let url = CodaDirectories.caches("WholeFilePlayback")
        return url
    }

    static func fetch(_ url: URL) async throws -> URL {
        if ContentDecryption.isEncrypted(url) {
            return try await ContentDecryption.playable(url)
        }
        var request = URLRequest(url: url)
        request.setValue(CustomAudioSource.lxUserAgent, forHTTPHeaderField: "User-Agent")
        let (temporary, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporary) }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw Failure.status(http.statusCode)
        }
        let header = try audioHeader(of: temporary)
        guard let fileExtension = fileExtension(header: header) ?? knownExtension(url) else {
            throw Failure.unknownFormat(header.prefix(12).map { String(format: "%02x", $0) }.joined(),
                                        (response as? HTTPURLResponse)?.mimeType ?? "?")
        }
        prune()
        let destination = directory.appendingPathComponent("\(UUID().uuidString).\(fileExtension)")
        try FileManager.default.moveItem(at: temporary, to: destination)
        return destination
    }

    enum Failure: LocalizedError {
        case status(Int)
        case unknownFormat(String, String)

        var errorDescription: String? {
            switch self {
            case .status(let code): return String(localized: "下载失败（HTTP \(code)）")
            case .unknownFormat(let header, let type): return String(localized: "无法识别的文件格式（\(header)，\(type)）")
            }
        }
    }

    /// The first bytes of the audio itself: an ID3 tag in front (common on
    /// FLAC and MP3 files from QQ Music) is looked past.
    static func audioHeader(of file: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let start = try handle.read(upToCount: 12) ?? Data()
        guard let tagEnd = AudioContainer.id3End([UInt8](start)) else { return start }
        try handle.seek(toOffset: UInt64(tagEnd))
        let inner = try handle.read(upToCount: 12) ?? Data()
        return AudioContainer.sniff(inner) == nil ? start : inner
    }

    /// The container the first bytes announce.
    static func fileExtension(header: Data) -> String? {
        AudioContainer.sniff(header)?.fileExtension
    }

    private static func knownExtension(_ url: URL) -> String? {
        let value = url.pathExtension.lowercased()
        return ["mp3", "m4a", "mp4", "aac", "flac", "ogg", "wav"].contains(value) ? value : nil
    }

    private static func prune() {
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let sorted = files.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        for file in sorted.dropFirst(kept - 1) { try? manager.removeItem(at: file) }
    }
}

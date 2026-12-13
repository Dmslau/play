import Foundation

/// The average bitrate of the file that is playing, from its size and the
/// song's duration, as the 音源优选 page shows it. Shared by the Mac and iOS
/// players: a local file is measured on disk, a remote one by the size its
/// server reports for a one-byte range.
enum PlaybackBitrate {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 6
        return URLSession(configuration: configuration)
    }()

    /// Bits per second, or nil when the size or duration is unknown.
    static func average(of url: URL, duration: TimeInterval) async -> Int? {
        guard duration > 0, let bytes = await byteCount(of: url), bytes > 0 else { return nil }
        return Int((Double(bytes) * 8 / duration).rounded())
    }

    static func byteCount(of url: URL) async -> Int64? {
        if url.isFileURL {
            return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        }
        var request = URLRequest(url: ContentDecryption.remote(url))
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.setValue(CustomAudioSource.lxUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (bytes, response) = try? await session.bytes(for: request) else { return nil }
        // Only the headers are wanted, even from a server that ignores the range.
        bytes.task.cancel()
        guard let http = response as? HTTPURLResponse else { return nil }
        if http.statusCode == 206, let total = http.value(forHTTPHeaderField: "Content-Range")?
            .split(separator: "/").last.flatMap({ Int64($0) }) {
            return total
        }
        return http.statusCode == 200 && http.expectedContentLength > 0 ? http.expectedContentLength : nil
    }

    /// "1411 kbps".
    static func title(_ bitsPerSecond: Int) -> String {
        "\(Int((Double(bitsPerSecond) / 1000).rounded())) kbps"
    }
}

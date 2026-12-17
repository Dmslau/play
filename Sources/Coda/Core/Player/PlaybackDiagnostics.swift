import Foundation

/// How each song found its stream: every source's answer, each load, timeout,
/// retry and skip. Shared by the iOS and macOS players and written into the
/// run log (`RunLog`, category 播放), so a failure on a device can be read
/// back afterwards from Settings › 运行日志. Titles are kept short; no account
/// data is written.
enum PlaybackDiagnostics {
    private static let prefixLock = NSLock()
    nonisolated(unsafe) private static var storedPrefix = ""

    /// 兜底重搜期间给每条日志加的前缀。播放是串行的，进入重搜前设上、出来就还原。
    static var prefix: String {
        get {
            prefixLock.lock()
            defer { prefixLock.unlock() }
            return storedPrefix
        }
        set {
            prefixLock.lock()
            storedPrefix = newValue
            prefixLock.unlock()
        }
    }

    static func note(_ message: String) {
        // Source answers and retries are indented under their song; failures stand out.
        let lowered = message.lowercased()
        let failed = lowered.contains("failed") || lowered.hasPrefix("unplayable") || lowered.hasPrefix("stall")
        RunLog.write(failed ? .warning : .info, .playback, prefix + message)
    }

    /// The song, as the journal names it.
    static func name(_ track: Track) -> String {
        "\(track.id) 《\(track.name.prefix(24))》"
    }
}

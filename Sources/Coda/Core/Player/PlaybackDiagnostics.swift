import Foundation

/// How each song found its stream: every source's answer, each load, timeout,
/// retry and skip. Shared by the iOS and macOS players and written into the
/// run log (`RunLog`, category 播放), so a failure on a device can be read
/// back afterwards from Settings › 运行日志. Titles are kept short; no account
/// data is written.
enum PlaybackDiagnostics {
    static func note(_ message: String) {
        // Source answers and retries are indented under their song; failures stand out.
        let lowered = message.lowercased()
        let failed = lowered.contains("failed") || lowered.hasPrefix("unplayable") || lowered.hasPrefix("stall")
        RunLog.write(failed ? .warning : .info, .playback, message)
    }

    /// The song, as the journal names it.
    static func name(_ track: Track) -> String {
        "\(track.id) 《\(track.name.prefix(24))》"
    }
}

import Foundation
import os
#if os(iOS)
import UIKit
#endif

/// 运行日志：应用主要操作的一份纯文本记录，在设置中查看、复制或导出，
/// 用户反馈问题时附上即可还原经过。
///
/// 写入 `Application Support/<namespace>/Diagnostics/run.log`，超过上限时
/// 保留较新的一半。写入在串行队列上进行，调用方不等待磁盘。
///
/// 隐私：不记录 Cookie、令牌或搜索词，账号只记平台；歌曲只记 ID 与截短的
/// 歌名，便于定位是哪首歌出的问题。界面提示按原文记录（个别含昵称）。
public enum RunLog {
    enum Category: String, CaseIterable, Identifiable {
        case app = "应用"
        case account = "账号"
        case playback = "播放"
        case library = "音乐库"
        case source = "音源"
        case plugin = "插件"
        case download = "下载"
        case storage = "存储"
        case settings = "设置"
        case sync = "同步"
        case update = "更新"
        case performance = "性能"
        case notice = "提示"

        var id: String { rawValue }
    }

    enum Level: String {
        case info = "信息", warning = "警告", error = "错误"
    }

    private static let queue = DispatchQueue(label: "wow.caicai.coda.run-log")
    private static let maximumBytes = 1024 * 1024
    private static let log = Logger(subsystem: "wow.caicai.coda", category: "run")

    static var fileURL: URL {
        CodaPaths.applicationSupport
            .appendingPathComponent("Diagnostics", isDirectory: true)
            .appendingPathComponent("run.log")
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    // MARK: - Writing

    static func info(_ category: Category, _ message: String) { write(.info, category, message) }
    static func warning(_ category: Category, _ message: String) { write(.warning, category, message) }
    static func error(_ category: Category, _ message: String) { write(.error, category, message) }

    static func write(_ level: Level, _ category: Category, _ message: String) {
        switch level {
        case .info: log.log("[\(category.rawValue, privacy: .public)] \(message, privacy: .public)")
        case .warning: log.warning("[\(category.rawValue, privacy: .public)] \(message, privacy: .public)")
        case .error: log.error("[\(category.rawValue, privacy: .public)] \(message, privacy: .public)")
        }
        let date = Date()
        queue.async {
            let marker = level == .info ? "" : "[\(level.rawValue)]"
            // One record per line, so filtering and trimming stay line-based.
            let body = message.replacingOccurrences(of: "\n", with: " ⏎ ")
            append("\(formatter.string(from: date)) [\(category.rawValue)]\(marker) \(body)\n")
        }
    }

    /// A setting the user changed, as `名称：旧值 → 新值`.
    static func setting<Value: Equatable>(_ name: String, _ old: Value, _ new: Value) {
        guard old != new else { return }
        info(.settings, "\(name)：\(settingValue(old)) → \(settingValue(new))")
    }

    private static func settingValue<Value>(_ value: Value) -> String {
        if let flag = value as? Bool { return flag ? "开" : "关" }
        if let raw = value as? any RawRepresentable { return "\(raw.rawValue)" }
        return "\(value)"
    }

    /// The error, short enough for one line.
    static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        let text = error.localizedDescription
        return "\(text.prefix(160)) (\(nsError.domain) \(nsError.code))"
    }

    /// Called once at launch by each platform's app delegate.
    public static func recordLaunch() {
        let info = AppAboutInfo()
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        #if os(iOS)
        let device = UIDevice.current.model
        #else
        let device = "Mac"
        #endif
        var line = "启动 \(info.name) \(info.version) (\(info.build))"
        if let commit = info.commit { line += " \(commit)" }
        line += " · \(device) \(os) · \(Locale.current.identifier)"
        RunLog.info(.app, line)
        queue.async { removeLegacyPlaybackLog() }
    }

    private static func append(_ line: String) {
        let url = fileURL
        let manager = FileManager.default
        if let size = (try? manager.attributesOfItem(atPath: url.path))?[.size] as? Int, size > maximumBytes,
           let data = try? Data(contentsOf: url) {
            // Keep the newer half, starting at a whole line.
            var kept = data.suffix(maximumBytes / 2)
            if let newline = kept.firstIndex(of: UInt8(ascii: "\n")) { kept = kept[kept.index(after: newline)...] }
            try? Data(kept).write(to: url)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(line.utf8).write(to: url)
        }
    }

    /// Playback diagnostics now go into this log; the separate file is left over from 0.1.5.
    private static func removeLegacyPlaybackLog() {
        try? FileManager.default.removeItem(at: CodaDirectories.caches().appendingPathComponent("playback-diagnostics.log"))
    }

    // MARK: - Reading

    /// Everything recorded so far, after any line still queued.
    static func read() async -> String {
        await withCheckedContinuation { continuation in
            queue.async {
                let data = (try? Data(contentsOf: fileURL)) ?? Data()
                continuation.resume(returning: String(decoding: data, as: UTF8.self))
            }
        }
    }

    static func clear() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                try? FileManager.default.removeItem(at: fileURL)
                continuation.resume()
            }
        }
        info(.app, "已清空运行日志")
    }

    /// The text to hand over: a header naming the app and device, then the log.
    static func exportText(_ body: String) -> String {
        let info = AppAboutInfo()
        #if os(iOS)
        let device = "\(UIDevice.current.model) \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
        #else
        let device = "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"
        #endif
        var header = "# \(info.name) 运行日志\n# 版本 \(info.version) (\(info.build))"
        if let commit = info.commit { header += " · \(commit)" }
        header += "\n# 设备 \(device)\n# 导出于 \(formatter.string(from: Date()))\n\n"
        return header + body
    }

    static var exportFileName: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "Coda-运行日志-\(formatter.string(from: Date()))"
    }
}

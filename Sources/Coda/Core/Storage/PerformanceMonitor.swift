import Darwin
import Foundation
import QuartzCore
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// 性能记录：把发热、耗电与卡顿的线索写进运行日志（分类“性能”）。
///
/// - 每 30 秒采样一次进程 CPU 时间、各线程 CPU、GPU 时间、能耗、唤醒次数与内存；
///   每 5 分钟、前后台切换或温度等级变化时写一行摘要，附上当时的播放、动画、
///   帧率与主线程卡顿情况。单次采样 CPU 明显偏高时立即写一行警告并列出最忙的线程。
/// - 帧率：滚动期间临时挂一个显示链接测量（iOS 为跟踪模式，macOS 为实时滚动），
///   不滚动时不运行；动态背景与逐字歌词在自身已有的显示链接里顺带计数。
/// - 卡顿：主线程 RunLoop 观察者记录每次处理耗时，超过 100 ms 计一次卡顿，
///   超过 500 ms 立即写一行警告。
///
/// 记录器本身只在采样时做少量系统调用，不额外驱动屏幕刷新。
/// 无法测量的部分：渲染服务（系统合成）、蜂窝/Wi-Fi 射频与屏幕亮度的耗电。
@MainActor
public final class PerformanceMonitor {
    public static let shared = PerformanceMonitor()

    private static let sampleInterval: TimeInterval = 30
    private static let summaryInterval: TimeInterval = 300

    private var timer: Timer?
    private var started = false
    private var mainThreadID: UInt64 = 0
    private var previous: Reading?
    private var previousThreadTimes: [UInt64: Double] = [:]
    private var window = Window()
    private var lastCPUAlert: TimeInterval = -.infinity
    private var foreground = true
    private var thermal = ProcessInfo.processInfo.thermalState
    private var observers: [NSObjectProtocol] = []

    private init() {}

    /// 由各平台的应用代理在启动完成时调用一次。
    public func start() {
        guard !started else { return }
        started = true
        pthread_threadid_np(nil, &mainThreadID)
        #if os(iOS)
        UIDevice.current.isBatteryMonitoringEnabled = true
        foreground = UIApplication.shared.applicationState != .background
        #endif
        MainRunLoopWatch.shared.foreground = foreground
        MainRunLoopWatch.shared.install()
        ScrollFrameMeter.shared.install()
        observeStateChanges()
        _ = sample()
        window.begin(at: ProcessInfo.processInfo.systemUptime, battery: Self.batteryLevel())

        var line = "性能记录已开启 · 温度 \(Self.describe(thermal))"
        if ProcessInfo.processInfo.isLowPowerModeEnabled { line += " · 低电量模式" }
        line += " · \(ProcessInfo.processInfo.activeProcessorCount) 核"
        RunLog.write(thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue ? .warning : .info,
                     .performance, line)

        let timer = Timer(timeInterval: Self.sampleInterval, repeats: true) { _ in
            MainActor.assumeIsolated { PerformanceMonitor.shared.tick() }
        }
        // 允许系统把采样与其他唤醒合并，记录器自己不增加额外唤醒。
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    // MARK: - State changes

    private func observeStateChanges() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification,
                                            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PerformanceMonitor.shared.thermalChanged() }
        })
        observers.append(center.addObserver(forName: .NSProcessInfoPowerStateDidChange,
                                            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let on = ProcessInfo.processInfo.isLowPowerModeEnabled
                RunLog.info(.performance, "低电量模式：\(on ? "开" : "关")")
            }
        })
        #if os(iOS)
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PerformanceMonitor.shared.setForeground(false) }
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PerformanceMonitor.shared.setForeground(true) }
        })
        #else
        observers.append(center.addObserver(forName: NSApplication.didHideNotification,
                                            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PerformanceMonitor.shared.setForeground(false) }
        })
        observers.append(center.addObserver(forName: NSApplication.didUnhideNotification,
                                            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PerformanceMonitor.shared.setForeground(true) }
        })
        #endif
    }

    private func setForeground(_ value: Bool) {
        guard value != foreground else { return }
        // 先把上一段（前台或后台）结清，再开始新的一段。
        if let delta = sample() { window.add(delta) }
        flush(reason: value ? "回到前台" : "进入后台")
        foreground = value
        MainRunLoopWatch.shared.foreground = value
    }

    private func thermalChanged() {
        let new = ProcessInfo.processInfo.thermalState
        guard new != thermal else { return }
        let old = thermal
        thermal = new
        if let delta = sample() { window.add(delta) }
        let level: RunLog.Level = new.rawValue >= ProcessInfo.ThermalState.serious.rawValue ? .warning : .info
        RunLog.write(level, .performance, "温度：\(Self.describe(old)) → \(Self.describe(new))")
        flush(reason: "温度变化")
    }

    // MARK: - Sampling

    private func tick() {
        guard let delta = sample() else { return }
        window.add(delta)
        alertIfBusy(delta)
        if delta.end - window.start >= Self.summaryInterval - 1 {
            flush(reason: nil)
        }
    }

    private struct Reading {
        var time: TimeInterval
        var cpu: Double
        var gpuNanoseconds: UInt64
        var energyNanojoules: UInt64
        var wakeups: UInt64
    }

    /// One sampling interval.
    fileprivate struct Delta {
        var end: TimeInterval
        var wall: Double
        var cpu: Double
        var gpu: Double?
        var energy: Double?
        var wakeups: Double
        var memory: UInt64
        var threads: [String: ThreadUsage]
        var playing: Bool
        var spectrum: Bool
        var nowPlaying: Bool
    }

    fileprivate struct ThreadUsage {
        var seconds: Double = 0
        var count = 0
    }

    /// Reads the counters and returns what changed since the last call.
    private func sample() -> Delta? {
        let now = ProcessInfo.processInfo.systemUptime
        let power = Self.powerInfo()
        let reading = Reading(time: now, cpu: Self.processCPUSeconds(),
                              gpuNanoseconds: power?.gpu ?? 0, energyNanojoules: power?.energy ?? 0,
                              wakeups: power?.wakeups ?? 0)
        let threads = Self.threadTimes(mainThreadID: mainThreadID)
        defer {
            previous = reading
            previousThreadTimes = Dictionary(threads.map { ($0.id, $0.seconds) }, uniquingKeysWith: { a, _ in a })
        }
        guard let last = previous else { return nil }
        let wall = now - last.time
        guard wall > 0.5 else { return nil }

        var usage: [String: ThreadUsage] = [:]
        for thread in threads {
            // 上次采样后新建的线程，全部用时都落在这一段里。
            let used = thread.seconds - (previousThreadTimes[thread.id] ?? 0)
            var entry = usage[thread.name, default: ThreadUsage()]
            entry.seconds += max(0, used)
            entry.count += 1
            usage[thread.name] = entry
        }

        let gpu = reading.gpuNanoseconds > last.gpuNanoseconds
            ? Double(reading.gpuNanoseconds - last.gpuNanoseconds) / 1e9 : nil
        let energy = reading.energyNanojoules > last.energyNanojoules
            ? Double(reading.energyNanojoules - last.energyNanojoules) / 1e9 : nil
        let player = PlayerService.shared
        let spectrum = AudioSpectrum.shared
        return Delta(end: now, wall: wall, cpu: max(0, reading.cpu - last.cpu), gpu: gpu, energy: energy,
                     wakeups: Double(reading.wakeups &- last.wakeups), memory: Self.memoryFootprint(),
                     threads: usage, playing: player.isPlaying,
                     spectrum: spectrum.tapState == .tapped && spectrum.isLive,
                     nowPlaying: player.showNowPlaying)
    }

    private func alertIfBusy(_ delta: Delta) {
        let percent = delta.cpu / delta.wall * 100
        let limit: Double = foreground ? 80 : (delta.playing ? 30 : 10)
        guard percent >= limit, delta.end - lastCPUAlert >= 180 else { return }
        lastCPUAlert = delta.end
        var line = "CPU 偏高：近 \(Int(delta.wall.rounded())) 秒平均 \(Self.percent(percent))"
        line += foreground ? "（前台）" : "（后台）"
        line += delta.playing ? " · 播放中" : " · 未播放"
        if delta.nowPlaying { line += " · 播放页打开" }
        line += " · 线程 " + Self.describeThreads(delta.threads, wall: delta.wall, limit: 6)
        let active = RenderActivity.current()
        if !active.isEmpty {
            line += " · 动画 " + active.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: " ")
        }
        RunLog.warning(.performance, line)
    }

    // MARK: - Summary

    private func flush(reason: String?) {
        let now = ProcessInfo.processInfo.systemUptime
        let activity = RenderActivity.take(now: now)
        let frames = FrameMeter.take()
        let hangs = MainRunLoopWatch.shared.take()
        defer { window = Window(); window.begin(at: now, battery: Self.batteryLevel()) }
        guard window.wall >= 5 else { return }

        let duration = now - window.start
        let cpuAverage = window.cpu / window.wall * 100
        var parts: [String] = []
        var head = (foreground ? "前台 " : "后台 ") + Self.duration(duration)
        if let reason { head += "（\(reason)）" }
        parts.append(head)
        parts.append("CPU 平均 \(Self.percent(cpuAverage)) 峰值 \(Self.percent(window.peakCPU))")
        if window.gpu > 0 { parts.append("GPU \(Self.percent(window.gpu / window.wall * 100))") }
        if window.energy > 0 { parts.append(String(format: "功耗 %.0f mW", window.energy / window.wall * 1000)) }
        parts.append(String(format: "唤醒 %.0f/s", window.wakeups / window.wall))
        parts.append("内存 \(window.memory / 1_048_576) MB")
        parts.append("温度 \(Self.describe(ProcessInfo.processInfo.thermalState))")
        if let battery = Self.batteryDescription(start: window.battery) { parts.append(battery) }
        if ProcessInfo.processInfo.isLowPowerModeEnabled { parts.append("低电量模式") }
        #if os(macOS)
        parts.append(MainWindowVisibility.shared.isVisible ? "窗口可见" : "窗口不可见")
        #endif
        parts.append("播放 \(Self.share(window.playing, of: window.wall))")
        if window.nowPlaying > 0 { parts.append("播放页 \(Self.share(window.nowPlaying, of: window.wall))") }
        if window.spectrum > 0 { parts.append("频谱分析 \(Self.share(window.spectrum, of: window.wall))") }
        if !activity.isEmpty {
            let text = activity.sorted { $0.value > $1.value }.map { name, seconds -> String in
                let average = seconds / max(duration, 1)
                return average > 1.05 ? String(format: "%@ 平均×%.1f", name, average)
                                      : "\(name) \(Self.share(seconds, of: duration))"
            }
            parts.append("动画 " + text.joined(separator: " / "))
        }
        if !frames.isEmpty {
            parts.append("帧率 " + frames.sorted { $0.key < $1.key }.map { name, stats in
                stats.describe(name)
            }.joined(separator: " / "))
        }
        if hangs.count > 0 {
            parts.append(String(format: "主线程卡顿 %d 次（≥500ms %d 次）最长 %.0f ms",
                                hangs.count, hangs.severe, hangs.longest * 1000))
        }
        parts.append("线程 " + Self.describeThreads(window.threads, wall: window.wall, limit: 4))

        let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        let busy = cpuAverage >= (foreground ? 60 : 20)
        RunLog.write(hot || busy || hangs.severe > 0 ? .warning : .info, .performance,
                     "摘要 " + parts.joined(separator: " · "))
    }

    fileprivate struct Window {
        var start: TimeInterval = 0
        var battery: Float?
        var wall: Double = 0
        var cpu: Double = 0
        var peakCPU: Double = 0
        var gpu: Double = 0
        var energy: Double = 0
        var wakeups: Double = 0
        var memory: UInt64 = 0
        var playing: Double = 0
        var spectrum: Double = 0
        var nowPlaying: Double = 0
        var threads: [String: ThreadUsage] = [:]

        mutating func begin(at time: TimeInterval, battery: Float?) {
            start = time
            self.battery = battery
        }

        mutating func add(_ delta: Delta) {
            wall += delta.wall
            cpu += delta.cpu
            peakCPU = max(peakCPU, delta.cpu / delta.wall * 100)
            gpu += delta.gpu ?? 0
            energy += delta.energy ?? 0
            wakeups += delta.wakeups
            memory = max(memory, delta.memory)
            if delta.playing { playing += delta.wall }
            if delta.spectrum { spectrum += delta.wall }
            if delta.nowPlaying { nowPlaying += delta.wall }
            for (name, usage) in delta.threads {
                var entry = threads[name, default: ThreadUsage()]
                entry.seconds += usage.seconds
                entry.count = max(entry.count, usage.count)
                threads[name] = entry
            }
        }
    }

    // MARK: - System counters

    private static func processCPUSeconds() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        func seconds(_ value: timeval) -> Double { Double(value.tv_sec) + Double(value.tv_usec) / 1e6 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    private static func powerInfo() -> (gpu: UInt64, energy: UInt64, wakeups: UInt64)? {
        var info = task_power_info_v2()
        var count = mach_msg_type_number_t(MemoryLayout<task_power_info_v2>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_POWER_INFO_V2), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        #if arch(arm64)
        let energy = info.task_energy
        #else
        let energy: UInt64 = 0
        #endif
        return (info.gpu_energy.task_gpu_utilisation, energy,
                info.cpu_energy.task_interrupt_wakeups + info.cpu_energy.task_platform_idle_wakeups)
    }

    private static func memoryFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    private struct ThreadTime {
        var id: UInt64
        var name: String
        var seconds: Double
    }

    private static func threadTimes(mainThreadID: UInt64) -> [ThreadTime] {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return [] }
        defer {
            for index in 0..<Int(count) { mach_port_deallocate(mach_task_self_, list[index]) }
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)),
                          vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride))
        }
        var result: [ThreadTime] = []
        result.reserveCapacity(Int(count))
        for index in 0..<Int(count) {
            let thread = list[index]
            var identifier = thread_identifier_info()
            var identifierCount = mach_msg_type_number_t(
                MemoryLayout<thread_identifier_info>.size / MemoryLayout<natural_t>.size)
            let identified = withUnsafeMutablePointer(to: &identifier) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(identifierCount)) {
                    thread_info(thread, thread_flavor_t(THREAD_IDENTIFIER_INFO), $0, &identifierCount)
                }
            }
            var extended = thread_extended_info()
            var extendedCount = mach_msg_type_number_t(
                MemoryLayout<thread_extended_info>.size / MemoryLayout<natural_t>.size)
            let described = withUnsafeMutablePointer(to: &extended) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(extendedCount)) {
                    thread_info(thread, thread_flavor_t(THREAD_EXTENDED_INFO), $0, &extendedCount)
                }
            }
            guard identified == KERN_SUCCESS, described == KERN_SUCCESS else { continue }
            let seconds = Double(extended.pth_user_time + extended.pth_system_time) / 1e9
            var name: String
            if identifier.thread_id == mainThreadID {
                name = "主线程"
            } else {
                name = withUnsafeBytes(of: extended.pth_name) { bytes in
                    String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
                }
                if name.isEmpty { name = "未命名线程" }
            }
            result.append(ThreadTime(id: identifier.thread_id, name: name, seconds: seconds))
        }
        return result
    }

    private static func batteryLevel() -> Float? {
        #if os(iOS)
        let level = UIDevice.current.batteryLevel
        return level >= 0 ? level : nil
        #else
        return nil
        #endif
    }

    private static func batteryDescription(start: Float?) -> String? {
        #if os(iOS)
        guard let level = batteryLevel() else { return nil }
        var text = "电量 \(Int((level * 100).rounded()))%"
        if let start {
            let change = Int(((level - start) * 100).rounded())
            if change != 0 { text += change > 0 ? "（+\(change)%）" : "（\(change)%）" }
        }
        switch UIDevice.current.batteryState {
        case .charging: text += " 充电中"
        case .full: text += " 已充满"
        default: break
        }
        return text
        #else
        return nil
        #endif
    }

    // MARK: - Formatting

    private static func describe(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "正常"
        case .fair: return "偏热"
        case .serious: return "严重"
        case .critical: return "危急"
        @unknown default: return "未知"
        }
    }

    private static func describeThreads(_ threads: [String: ThreadUsage], wall: Double, limit: Int) -> String {
        let busiest = threads.filter { $0.value.seconds / wall >= 0.005 }
            .sorted { $0.value.seconds > $1.value.seconds }
            .prefix(limit)
        guard !busiest.isEmpty else { return "均空闲" }
        return busiest.map { name, usage in
            let label = usage.count > 1 ? "\(name)×\(usage.count)" : name
            return "\(label) \(percent(usage.seconds / wall * 100))"
        }.joined(separator: " / ")
    }

    nonisolated fileprivate static func percent(_ value: Double) -> String {
        value < 10 ? String(format: "%.1f%%", value) : String(format: "%.0f%%", value)
    }

    private static func share(_ part: Double, of whole: Double) -> String {
        guard whole > 0 else { return "0%" }
        return "\(Int((min(1, part / whole) * 100).rounded()))%"
    }

    private static func duration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return total >= 60 ? "\(total / 60)分\(String(format: "%02d", total % 60))秒" : "\(total)秒"
    }
}

// MARK: - Animation activity

/// 正在运行的逐帧动画（显示链接、无限循环的图层动画），按名称计数。
/// 由各动画在开始、停止时报告；摘要里按时长占比列出，用来判断发热时是哪些画面在动。
enum RenderActivity {
    private static let lock = NSLock()
    private static var counts: [String: Int] = [:]
    private static var accumulated: [String: Double] = [:]
    private static var since: [String: TimeInterval] = [:]

    /// 某个动画从停止变为运行（或反之）时调用；状态未变时不做任何事。
    static func change(_ name: String, from wasRunning: Bool, to isRunning: Bool) {
        guard wasRunning != isRunning else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        settle(name, now: now)
        counts[name, default: 0] += isRunning ? 1 : -1
        if counts[name, default: 0] <= 0 { counts[name] = nil }
    }

    /// Instance-seconds per name since the last call.
    static func take(now: TimeInterval) -> [String: Double] {
        lock.lock()
        defer { lock.unlock() }
        for name in counts.keys { settle(name, now: now) }
        let result = accumulated.filter { $0.value > 0.5 }
        accumulated = [:]
        return result
    }

    static func current() -> [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        return counts
    }

    private static func settle(_ name: String, now: TimeInterval) {
        if let start = since[name] {
            accumulated[name, default: 0] += Double(counts[name] ?? 0) * (now - start)
        }
        since[name] = now
    }
}

// MARK: - Frame rate

/// 帧率统计：在显示链接的回调里调用 `record`，按名称汇总帧数、掉帧与最长间隔。
/// 只在主线程调用。
enum FrameMeter {
    struct Stats {
        var frames = 0
        var time: Double = 0
        var dropped = 0
        var hitches = 0
        var longest: Double = 0
        var expected: Double = 0

        func describe(_ name: String) -> String {
            guard time > 0 else { return name }
            let fps = Double(frames) / time
            let drop = Double(dropped) / Double(max(1, frames + dropped)) * 100
            var text = String(format: "%@ %.0ffps", name, fps)
            if expected > 0 { text += String(format: "（目标 %.0f）", 1 / expected) }
            if dropped > 0 { text += " 掉帧 " + PerformanceMonitor.percent(drop) }
            if hitches > 0 { text += " 卡帧 \(hitches) 次" }
            if longest > 0 { text += String(format: " 最长 %.0fms", longest * 1000) }
            return text
        }
    }

    nonisolated(unsafe) private static var stats: [String: Stats] = [:]
    nonisolated(unsafe) private static var lastTimestamps: [ObjectIdentifier: CFTimeInterval] = [:]

    static func record(_ name: String, link: CADisplayLink) {
        let id = ObjectIdentifier(link)
        let timestamp = link.timestamp
        let expected = link.targetTimestamp - link.timestamp
        defer { lastTimestamps[id] = timestamp }
        guard let last = lastTimestamps[id], expected > 0 else { return }
        let delta = timestamp - last
        // 超过 0.25 秒的间隔视为暂停后恢复，不计入。
        guard delta > 0, delta < 0.25 else { return }
        var entry = stats[name, default: Stats()]
        entry.frames += 1
        entry.time += delta
        entry.expected = expected
        let missed = max(0, Int((delta / expected).rounded()) - 1)
        entry.dropped += missed
        if missed >= 2 { entry.hitches += 1 }
        entry.longest = max(entry.longest, delta)
        stats[name] = entry
    }

    /// 停止计时的显示链接调用，避免下一次开始时把停顿算进间隔。
    static func forget(_ link: CADisplayLink) {
        lastTimestamps[ObjectIdentifier(link)] = nil
    }

    static func take() -> [String: Stats] {
        let result = stats.filter { $0.value.frames >= 10 }
        stats = [:]
        return result
    }
}

/// 滚动帧率：只在滚动期间挂一个显示链接。iOS 用 RunLoop 的跟踪模式进出判断，
/// macOS 用滚动视图的实时滚动通知。
@MainActor
private final class ScrollFrameMeter: NSObject {
    static let shared = ScrollFrameMeter()
    private var link: CADisplayLink?
    #if os(iOS)
    private var observer: CFRunLoopObserver?
    #else
    private var depth = 0
    #endif

    func install() {
        #if os(iOS)
        let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, CFRunLoopActivity.entry.rawValue | CFRunLoopActivity.exit.rawValue,
            true, 0) { _, activity in
            MainActor.assumeIsolated {
                if activity == .entry { ScrollFrameMeter.shared.begin() } else { ScrollFrameMeter.shared.end() }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer,
                             CFRunLoopMode(RunLoop.Mode.tracking.rawValue as CFString))
        self.observer = observer
        #else
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(liveScrollStarted),
                           name: NSScrollView.willStartLiveScrollNotification, object: nil)
        center.addObserver(self, selector: #selector(liveScrollEnded),
                           name: NSScrollView.didEndLiveScrollNotification, object: nil)
        #endif
    }

    #if os(macOS)
    @objc private func liveScrollStarted() {
        depth += 1
        begin()
    }

    @objc private func liveScrollEnded() {
        depth = max(0, depth - 1)
        if depth == 0 { end() }
    }
    #endif

    private func begin() {
        guard link == nil else { return }
        #if os(iOS)
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        #else
        guard let screen = NSScreen.main else { return }
        let link = screen.displayLink(target: self, selector: #selector(step(_:)))
        #endif
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func end() {
        guard let link else { return }
        FrameMeter.forget(link)
        link.invalidate()
        self.link = nil
    }

    @objc private func step(_ link: CADisplayLink) {
        FrameMeter.record("滚动", link: link)
    }
}

// MARK: - Main thread hangs

/// 主线程每次从休眠中醒来到再次休眠之间的处理耗时，超过 100 ms 记为一次卡顿。
private final class MainRunLoopWatch: @unchecked Sendable {
    static let shared = MainRunLoopWatch()

    struct Hangs {
        var count = 0
        var severe = 0
        var longest: Double = 0
    }

    // 以下状态只在主线程读写。
    var foreground = true
    private var observers: [CFRunLoopObserver] = []
    private var awoke: CFTimeInterval?
    private var hangs = Hangs()
    private var lastReport: CFTimeInterval = -.infinity

    func install() {
        guard observers.isEmpty else { return }
        // 醒来时最先计时，休眠前最后计时，把 Core Animation 的提交也算进去。
        for (activity, order) in [(CFRunLoopActivity.afterWaiting, CFIndex.min),
                                  (CFRunLoopActivity.beforeWaiting, CFIndex.max)] {
            let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, activity.rawValue, true,
                                                              order) { [unowned self] _, activity in
                self.handle(activity)
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            observers.append(observer!)
        }
        awoke = CACurrentMediaTime()
    }

    private func handle(_ activity: CFRunLoopActivity) {
        let now = CACurrentMediaTime()
        if activity == .afterWaiting {
            awoke = now
            return
        }
        guard let start = awoke else { return }
        awoke = nil
        let busy = now - start
        // 应用被挂起时一次处理可能跨越很长时间，那不是卡顿。
        guard busy >= 0.1, busy < 30, foreground else { return }
        hangs.count += 1
        hangs.longest = max(hangs.longest, busy)
        guard busy >= 0.5 else { return }
        hangs.severe += 1
        guard now - lastReport >= 10 else { return }
        lastReport = now
        let context = MainActor.assumeIsolated { () -> String in
            let player = PlayerService.shared
            var text = player.isPlaying ? "播放中" : "未播放"
            if player.showNowPlaying { text += " · 播放页打开" }
            let active = RenderActivity.current()
            if !active.isEmpty {
                text += " · 动画 " + active.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }
                    .joined(separator: " ")
            }
            return text
        }
        RunLog.warning(.performance, String(format: "主线程卡顿 %.0f ms · ", busy * 1000) + context)
    }

    func take() -> Hangs {
        defer { hangs = Hangs() }
        return hangs
    }
}

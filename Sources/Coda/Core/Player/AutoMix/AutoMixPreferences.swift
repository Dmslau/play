// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX 8dc11423 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
import Combine
import Foundation

enum AutoMixMode: String, CaseIterable, Identifiable, Sendable {
    case smart
    case fixed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .smart: String(localized: "智能混音")
        case .fixed: String(localized: "固定交叉淡化")
        }
    }

    var description: String {
        switch self {
        case .smart: String(localized: "在设备上分析整曲的节拍、段落变化、能量与频谱，联合选择前后两首的自然衔接位置。")
        case .fixed: String(localized: "不分析歌曲，按固定时长重叠播放前后两首歌曲。")
        }
    }
}

enum AutoMixTransitionBars: Int, CaseIterable, Identifiable, Sendable {
    case four = 4
    case eight = 8
    case sixteen = 16

    var id: Int { rawValue }
    var title: String { String(localized: "\(rawValue) 小节") }
}

enum AutoMixTailCutBars: Int, CaseIterable, Identifiable, Sendable {
    case none = 0
    case two = 2
    case four = 4
    case eight = 8

    var id: Int { rawValue }

    var title: String {
        rawValue == 0 ? String(localized: "播放到结尾") : String(localized: "提前 \(rawValue) 小节")
    }
}

enum AutoMixFadeCurve: String, CaseIterable, Identifiable, Sendable {
    case equalPower
    case smooth
    case linear

    var id: String { rawValue }

    var title: String {
        switch self {
        case .equalPower: String(localized: "等功率")
        case .smooth: String(localized: "平滑")
        case .linear: String(localized: "线性")
        }
    }

    var description: String {
        switch self {
        case .equalPower: String(localized: "让交叉淡化中段保持较稳定的听感响度，适合大多数歌曲。")
        case .smooth: String(localized: "开头和结尾变化更缓和，适合舒缓歌曲。")
        case .linear: String(localized: "音量按固定速度变化，效果直接。")
        }
    }
}

enum AutoMixFallbackBehavior: String, CaseIterable, Identifiable, Sendable {
    case crossfade
    case shortCrossfade
    case normal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .crossfade: String(localized: "固定交叉淡化")
        case .shortCrossfade: String(localized: "短交叉淡化")
        case .normal: String(localized: "普通切歌")
        }
    }

    var description: String {
        switch self {
        case .crossfade: String(localized: "分析失败或置信度不足时，仍按设定时长重叠播放，并遵守上一首的提前结束位置。")
        case .shortCrossfade: String(localized: "分析失败时只进行 3 秒重叠，并遵守上一首的提前结束位置。")
        case .normal: String(localized: "分析失败时等待当前歌曲结束，再开始下一首。")
        }
    }
}

struct AutoMixConfiguration: Equatable, Sendable {
    let mode: AutoMixMode
    let transitionBars: Int
    let tailCutBars: Int
    let fixedDuration: TimeInterval
    let preloadLeadTime: TimeInterval
    let fadeCurve: AutoMixFadeCurve
    let tempoMatchingEnabled: Bool
    let maximumTempoAdjustmentPercent: Double
    let skipsQuietOpening: Bool
    let minimumAnalysisConfidence: Double
    let analyzesStreamingTracks: Bool
    let fallbackBehavior: AutoMixFallbackBehavior
}

/// The AutoMix options, persisted per key as MeloX does. An `ObservableObject`
/// rather than `@Observable` so the settings page keeps working on iOS 16.
/// Whether AutoMix is on at all stays `SettingsManager.automixEnabled`.
@MainActor
final class AutoMixPreferences: ObservableObject {
    static let shared = AutoMixPreferences()

    static let defaultMode: AutoMixMode = .smart
    static let defaultTransitionBars: AutoMixTransitionBars = .eight
    static let defaultTailCutBars: AutoMixTailCutBars = .four
    static let defaultFixedDuration = 8.0
    static let fixedDurationRange = 3.0...20.0
    static let defaultPreloadLeadTime = 90.0
    static let preloadLeadTimeRange = 30.0...180.0
    static let defaultFadeCurve: AutoMixFadeCurve = .equalPower
    static let defaultTempoMatchingEnabled = true
    static let defaultMaximumTempoAdjustmentPercent = 5.0
    static let maximumTempoAdjustmentPercentRange = 1.0...8.0
    static let defaultSkipsQuietOpening = true
    static let defaultMinimumAnalysisConfidence = 0.42
    static let minimumAnalysisConfidenceRange = 0.2...0.8
    static let defaultAnalyzesStreamingTracks = true
    static let defaultFallbackBehavior: AutoMixFallbackBehavior = .crossfade

    private enum Key {
        static let mode = "autoMix.mode"
        static let transitionBars = "autoMix.transitionBars"
        static let tailCutBars = "autoMix.tailCutBars"
        static let fixedDuration = "autoMix.fixedDuration"
        static let preloadLeadTime = "autoMix.preloadLeadTime"
        static let fadeCurve = "autoMix.fadeCurve"
        static let tempoMatchingEnabled = "autoMix.tempoMatchingEnabled"
        static let maximumTempoAdjustmentPercent = "autoMix.maximumTempoAdjustmentPercent"
        static let skipsQuietOpening = "autoMix.skipsQuietOpening"
        static let minimumAnalysisConfidence = "autoMix.minimumAnalysisConfidence"
        static let analyzesStreamingTracks = "autoMix.analyzesStreamingTracks"
        static let fallbackBehavior = "autoMix.fallbackBehavior"
    }

    @Published var mode: AutoMixMode { didSet { defaults.set(mode.rawValue, forKey: Key.mode) } }
    @Published var transitionBars: AutoMixTransitionBars {
        didSet { defaults.set(transitionBars.rawValue, forKey: Key.transitionBars) }
    }
    @Published var tailCutBars: AutoMixTailCutBars {
        didSet { defaults.set(tailCutBars.rawValue, forKey: Key.tailCutBars) }
    }
    @Published var fixedDuration: Double {
        didSet { clamp(\.fixedDuration, to: Self.fixedDurationRange, key: Key.fixedDuration) }
    }
    @Published var preloadLeadTime: Double {
        didSet { clamp(\.preloadLeadTime, to: Self.preloadLeadTimeRange, key: Key.preloadLeadTime) }
    }
    @Published var fadeCurve: AutoMixFadeCurve { didSet { defaults.set(fadeCurve.rawValue, forKey: Key.fadeCurve) } }
    @Published var tempoMatchingEnabled: Bool {
        didSet { defaults.set(tempoMatchingEnabled, forKey: Key.tempoMatchingEnabled) }
    }
    @Published var maximumTempoAdjustmentPercent: Double {
        didSet {
            clamp(\.maximumTempoAdjustmentPercent, to: Self.maximumTempoAdjustmentPercentRange,
                  key: Key.maximumTempoAdjustmentPercent)
        }
    }
    @Published var skipsQuietOpening: Bool {
        didSet { defaults.set(skipsQuietOpening, forKey: Key.skipsQuietOpening) }
    }
    @Published var minimumAnalysisConfidence: Double {
        didSet {
            clamp(\.minimumAnalysisConfidence, to: Self.minimumAnalysisConfidenceRange,
                  key: Key.minimumAnalysisConfidence)
        }
    }
    @Published var analyzesStreamingTracks: Bool {
        didSet { defaults.set(analyzesStreamingTracks, forKey: Key.analyzesStreamingTracks) }
    }
    @Published var fallbackBehavior: AutoMixFallbackBehavior {
        didSet { defaults.set(fallbackBehavior.rawValue, forKey: Key.fallbackBehavior) }
    }

    var configuration: AutoMixConfiguration {
        AutoMixConfiguration(
            mode: mode,
            transitionBars: transitionBars.rawValue,
            tailCutBars: tailCutBars.rawValue,
            fixedDuration: fixedDuration,
            preloadLeadTime: preloadLeadTime,
            fadeCurve: fadeCurve,
            tempoMatchingEnabled: tempoMatchingEnabled,
            maximumTempoAdjustmentPercent: maximumTempoAdjustmentPercent,
            skipsQuietOpening: skipsQuietOpening,
            minimumAnalysisConfidence: minimumAnalysisConfidence,
            analyzesStreamingTracks: analyzesStreamingTracks,
            fallbackBehavior: fallbackBehavior
        )
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        mode = AutoMixMode(rawValue: defaults.string(forKey: Key.mode) ?? "") ?? Self.defaultMode
        transitionBars = AutoMixTransitionBars(rawValue: defaults.integer(forKey: Key.transitionBars))
            ?? Self.defaultTransitionBars
        tailCutBars = defaults.object(forKey: Key.tailCutBars) == nil
            ? Self.defaultTailCutBars
            : AutoMixTailCutBars(rawValue: defaults.integer(forKey: Key.tailCutBars)) ?? Self.defaultTailCutBars
        fixedDuration = Self.fixedDurationRange.clamped(
            defaults.object(forKey: Key.fixedDuration) as? Double ?? Self.defaultFixedDuration)
        preloadLeadTime = Self.preloadLeadTimeRange.clamped(
            defaults.object(forKey: Key.preloadLeadTime) as? Double ?? Self.defaultPreloadLeadTime)
        fadeCurve = AutoMixFadeCurve(rawValue: defaults.string(forKey: Key.fadeCurve) ?? "") ?? Self.defaultFadeCurve
        tempoMatchingEnabled = defaults.object(forKey: Key.tempoMatchingEnabled) as? Bool
            ?? Self.defaultTempoMatchingEnabled
        maximumTempoAdjustmentPercent = Self.maximumTempoAdjustmentPercentRange.clamped(
            defaults.object(forKey: Key.maximumTempoAdjustmentPercent) as? Double
                ?? Self.defaultMaximumTempoAdjustmentPercent)
        skipsQuietOpening = defaults.object(forKey: Key.skipsQuietOpening) as? Bool ?? Self.defaultSkipsQuietOpening
        minimumAnalysisConfidence = Self.minimumAnalysisConfidenceRange.clamped(
            defaults.object(forKey: Key.minimumAnalysisConfidence) as? Double
                ?? Self.defaultMinimumAnalysisConfidence)
        analyzesStreamingTracks = defaults.object(forKey: Key.analyzesStreamingTracks) as? Bool
            ?? Self.defaultAnalyzesStreamingTracks
        fallbackBehavior = AutoMixFallbackBehavior(rawValue: defaults.string(forKey: Key.fallbackBehavior) ?? "")
            ?? Self.defaultFallbackBehavior
    }

    func reset() {
        mode = Self.defaultMode
        transitionBars = Self.defaultTransitionBars
        tailCutBars = Self.defaultTailCutBars
        fixedDuration = Self.defaultFixedDuration
        preloadLeadTime = Self.defaultPreloadLeadTime
        fadeCurve = Self.defaultFadeCurve
        tempoMatchingEnabled = Self.defaultTempoMatchingEnabled
        maximumTempoAdjustmentPercent = Self.defaultMaximumTempoAdjustmentPercent
        skipsQuietOpening = Self.defaultSkipsQuietOpening
        minimumAnalysisConfidence = Self.defaultMinimumAnalysisConfidence
        analyzesStreamingTracks = Self.defaultAnalyzesStreamingTracks
        fallbackBehavior = Self.defaultFallbackBehavior
    }

    private func clamp(_ keyPath: ReferenceWritableKeyPath<AutoMixPreferences, Double>,
                       to range: ClosedRange<Double>, key: String) {
        let value = self[keyPath: keyPath]
        let clamped = range.clamped(value)
        guard clamped == value else { self[keyPath: keyPath] = clamped; return }
        defaults.set(value, forKey: key)
    }
}

private extension ClosedRange where Bound == Double {
    func clamped(_ value: Double) -> Double {
        Swift.min(Swift.max(value, lowerBound), upperBound)
    }
}

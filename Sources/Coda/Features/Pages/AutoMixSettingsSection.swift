import SwiftUI

/// MeloX AutoMix options, shared by the Mac and iOS settings pages. The
/// master switch is `SettingsManager.automixEnabled`; everything else lives in
/// `AutoMixPreferences`.
struct AutoMixSettingsSection: View {
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var preferences = AutoMixPreferences.shared

    var body: some View {
        Section {
            Toggle(isOn: $settings.automixEnabled) {
                caption("AutoMix", detail: String(localized: "在歌曲之间平滑过渡，不再生硬切歌。"))
            }
            .accessibilityIdentifier("autoMixEnabled")
            if settings.automixEnabled {
                Picker("混音方式", selection: $preferences.mode) {
                    ForEach(AutoMixMode.allCases) { Text($0.title).tag($0) }
                }
                if preferences.mode == .smart {
                    smartOptions
                } else {
                    slider("交叉淡化时长", value: $preferences.fixedDuration,
                           in: AutoMixPreferences.fixedDurationRange, step: 1) {
                        String(localized: "\(Int($0)) 秒")
                    }
                }
                Picker("淡化曲线", selection: $preferences.fadeCurve) {
                    ForEach(AutoMixFadeCurve.allCases) { Text($0.title).tag($0) }
                }
                slider("提前准备", value: $preferences.preloadLeadTime,
                       in: AutoMixPreferences.preloadLeadTimeRange, step: 10) {
                    String(localized: "结束前 \(Int($0)) 秒")
                }
                Button("恢复默认设置") { preferences.reset() }
            }
        } header: {
            SettingsPageHeader("AutoMix")
        } footer: {
            if settings.automixEnabled {
                Text(footer)
            }
        }
    }

    @ViewBuilder private var smartOptions: some View {
        Picker("过渡长度", selection: $preferences.transitionBars) {
            ForEach(AutoMixTransitionBars.allCases) { Text($0.title).tag($0) }
        }
        Picker("提前结束", selection: $preferences.tailCutBars) {
            ForEach(AutoMixTailCutBars.allCases) { Text($0.title).tag($0) }
        }
        Toggle(isOn: $preferences.tempoMatchingEnabled) {
            caption(String(localized: "速度匹配"), detail: String(localized: "过渡期间微调速度，让两首歌的节拍对齐。"))
        }
        if preferences.tempoMatchingEnabled {
            slider("最大速度调整", value: $preferences.maximumTempoAdjustmentPercent,
                   in: AutoMixPreferences.maximumTempoAdjustmentPercentRange, step: 0.5) {
                $0.formatted(.number.precision(.fractionLength(0...1))) + "%"
            }
        }
        Toggle("跳过安静的开头", isOn: $preferences.skipsQuietOpening)
        Toggle(isOn: $preferences.analyzesStreamingTracks) {
            caption(String(localized: "分析在线歌曲"),
                    detail: String(localized: "关闭后只分析已缓存或已下载的歌曲，可节省流量。"))
        }
        slider("最低分析置信度", value: $preferences.minimumAnalysisConfidence,
               in: AutoMixPreferences.minimumAnalysisConfidenceRange, step: 0.02) {
            $0.formatted(.percent.precision(.fractionLength(0)))
        }
        Picker("分析失败时", selection: $preferences.fallbackBehavior) {
            ForEach(AutoMixFallbackBehavior.allCases) { Text($0.title).tag($0) }
        }
    }

    private var footer: String {
        switch preferences.mode {
        case .smart:
            "\(preferences.mode.description)\(preferences.fallbackBehavior.description)"
        case .fixed:
            "\(preferences.mode.description)\(preferences.fadeCurve.description)"
        }
    }

    private func caption(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
            Text(title)
            Text(detail)
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func slider(_ title: LocalizedStringKey, value: Binding<Double>, in range: ClosedRange<Double>,
                        step: Double, format: @escaping (Double) -> String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
            HStack {
                Text(title)
                Spacer()
                Text(format(value.wrappedValue))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: value, in: range, step: step)
                .accessibilityValue(format(value.wrappedValue))
        }
    }
}

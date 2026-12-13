import SwiftUI

/// Where playback looks for audio: automatic (the platforms and the custom
/// sources at once), official only, or the custom sources only. Shown only in
/// 音源优选.
struct PlaybackSourceModeSection: View {
    @ObservedObject private var settings = SettingsManager.shared
    @ObservedObject private var customSources = CustomSourceStore.shared

    var body: some View {
        Section {
            Picker("音源", selection: $settings.playbackSourceMode) {
                ForEach(PlaybackSourceMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("playbackSourceMode")
        } header: {
            Text("音源")
        } footer: {
            Text(footer)
        }
    }

    private var footer: String {
        var text = settings.playbackSourceMode.summary
        if settings.playbackSourceMode.usesCustom, !customSources.hasEnabledSources {
            text += settings.playbackSourceMode == .custom
                ? String(localized: "当前没有启用的自定义音源，歌曲将无法播放。")
                : String(localized: "当前没有启用的自定义音源，只会使用官方接口。")
        }
        return text + String(localized: "已下载和已缓存的歌曲优先从本地播放。")
    }
}

/// The expected quality on each kind of network. The slider of the network
/// the device is on is the playback preference; moving it switches the song
/// that is playing.
struct PlaybackQualitySection: View {
    @ObservedObject private var settings = SettingsManager.shared

    var body: some View {
        Section {
            QualitySliderRow(metered: false)
            QualitySliderRow(metered: true)
            Toggle(isOn: $settings.preferSpatialAudio) {
                Label("优先全景声", systemImage: "headphones")
            }
            .accessibilityIdentifier("preferSpatialAudio")
        } header: {
            Text("期望音质")
        } footer: {
            Text("按当前网络使用对应的期望音质：标准 128k、较高 192k、极高 320k、无损 16bit、Hi-Res 24bit；“母带”只在找不到母带时降级，“最高”为音源可提供的最高音质。音源达不到期望音质时，使用能找到的最高音质。开启“优先全景声”后先查找杜比全景声等全景声版本，没有时按期望音质播放，从下一首歌开始生效。")
        }
    }
}

private struct QualitySliderRow: View {
    let metered: Bool
    @ObservedObject private var settings = SettingsManager.shared
    @State private var draft: Double?
    @State private var isEditing = false

    private static let levels = PlaybackQualityLevel.allCases

    private var stored: PlaybackQualityLevel {
        metered ? settings.cellularPlaybackQuality : settings.wifiPlaybackQuality
    }

    private var shown: PlaybackQualityLevel {
        draft.map { Self.levels[Self.index($0)] } ?? stored
    }

    private var isActive: Bool { settings.usesCellularQuality == metered }

    private var title: String {
        #if os(iOS)
        metered ? String(localized: "蜂窝网络") : String(localized: "Wi-Fi")
        #else
        metered ? String(localized: "个人热点与低数据模式") : String(localized: "常规网络")
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Label(title, systemImage: metered ? "antenna.radiowaves.left.and.right" : "wifi")
                if isActive {
                    Text("当前网络")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Theme.accent.opacity(0.12), in: Capsule())
                }
                Spacer(minLength: 8)
                Text(shown.title).foregroundStyle(.secondary).monospacedDigit()
            }
            Slider(value: Binding(
                get: { draft ?? Double(Self.levels.firstIndex(of: stored) ?? 0) },
                set: { value in
                    draft = value
                    // Keyboard and VoiceOver adjust without an editing session.
                    if !isEditing { commit() }
                }
            ), in: 0...Double(Self.levels.count - 1), step: 1) { editing in
                isEditing = editing
                if !editing { commit() }
            }
            .accessibilityLabel(title)
            .accessibilityValue("\(shown.title)，\(shown.detail)")
            HStack(spacing: 0) {
                ForEach(Array(Self.levels.enumerated()), id: \.offset) { index, level in
                    Text(level.title)
                        .font(.caption2)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .foregroundStyle(level == shown ? .primary : .secondary)
                        .frame(maxWidth: .infinity, alignment: alignment(index))
                }
            }
            .accessibilityHidden(true)
        }
        .padding(.vertical, 4)
    }

    private func alignment(_ index: Int) -> Alignment {
        index == 0 ? .leading : index == Self.levels.count - 1 ? .trailing : .center
    }

    private static func index(_ value: Double) -> Int {
        min(max(Int(value.rounded()), 0), levels.count - 1)
    }

    private func commit() {
        guard let draft else { return }
        let level = Self.levels[Self.index(draft)]
        self.draft = nil
        guard level != stored else { return }
        let player = PlayerService.shared
        if isActive, player.currentTrack != nil {
            // Writes the active slider through the preference and moves the
            // song that is playing to it.
            Task { await player.switchAudioQuality(to: level.quality, alwaysHighest: level == .highest) }
        } else if metered {
            settings.cellularPlaybackQuality = level
        } else {
            settings.wifiPlaybackQuality = level
        }
    }
}

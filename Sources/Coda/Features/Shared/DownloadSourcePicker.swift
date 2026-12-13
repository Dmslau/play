import SwiftUI

/// A song waiting for the user to pick where its download comes from.
struct DownloadSourceRequest: Identifiable {
    let id = UUID()
    let track: Track
}

/// The sheet a single-song download opens: every enabled custom source on
/// each platform and tier it supports, with what is already known of each.
/// Opening it asks nothing; the user asks for a row or for the rest.
struct DownloadSourcePicker: View {
    let track: Track
    @StateObject private var search: DownloadSourceSearch
    @ObservedObject private var settings = SettingsManager.shared
    @Environment(\.dismiss) private var dismiss

    init(track: Track) {
        self.track = track
        _search = StateObject(wrappedValue: DownloadSourceSearch(track: track))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.name).font(.headline).lineLimit(2)
                        Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    }
                    .padding(.vertical, 2)
                }
                Section {
                    Button { download(quality: settings.preferredDownloadQuality) } label: {
                        LabeledContent("自动选择音源", value: settings.preferredDownloadQuality.displayName)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    DownloadQualityMenu(title: "按指定音质自动选择", showsIcon: false) { download(quality: $0) }
                } header: {
                    Text("自动")
                } footer: {
                    Text("按音源列表顺序查找，与直接下载相同。")
                }
                CustomSourceSections(search: search, bestPin: search.bestPin) { pin, found in
                    download(pin: pin, quality: found.quality)
                }
            }
            .pageFormRows()
            .pageFormStyle()
            .navigationTitle("选择下载音源")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { search.start() } label: { Label("查询其余", systemImage: "magnifyingglass") }
                        .disabled(search.isSearching || !search.hasUnasked)
                        .help("查询还没有结果的音源，每个平台查到可用音质即停")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 520, idealHeight: 640)
        #endif
        .onDisappear { search.cancel() }
    }

    private var subtitle: String {
        [track.artistNames, track.album.name].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func download(pin: CustomSourcePin? = nil, quality: AudioQuality) {
        let track = track
        dismiss()
        MeteredDownloadCenter.shared.confirmNetwork(bulk: false, count: 1, network: DownloadManager.shared.network) { metered in
            Task { await DownloadManager.shared.enqueue(track: track, quality: quality.rawValue, allowsMetered: metered, pin: pin) }
        }
    }
}

/// One section per enabled custom source, one row per platform and tier.
/// Rows show what is already known; tapping one without an address asks
/// for it (one request), tapping one with an address picks it.
struct CustomSourceSections: View {
    @ObservedObject var search: DownloadSourceSearch
    var bestPin: CustomSourcePin?
    var currentPin: CustomSourcePin?
    let action: (CustomSourcePin, DownloadCandidateResult.Found) -> Void

    var body: some View {
        ForEach(search.sources) { source in
            Section {
                if let failure = source.failure {
                    Text(failure).font(.callout).foregroundStyle(.secondary)
                } else if source.platforms.isEmpty {
                    if source.isLoading {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在加载音源").foregroundStyle(.secondary)
                        }
                    } else {
                        Text("尚未加载，查询时载入").font(.callout).foregroundStyle(.secondary)
                    }
                }
                ForEach(source.platforms) { platform in
                    ForEach(platform.rows) { row in
                        candidateRow(row, platform: platform)
                    }
                }
            } header: {
                HStack(spacing: 6) {
                    Text(source.name)
                    if source.isLoading, source.failure == nil { ProgressView().controlSize(.mini) }
                }
            }
        }
    }

    private func candidateRow(_ row: DownloadSourceSearch.Row, platform: DownloadSourceSearch.Platform) -> some View {
        let requested = CustomSourcePin.quality(token: row.pin.token)
        let found: DownloadCandidateResult.Found? = if case .found(let value)? = row.result { value } else { nil }
        let isCurrent = row.pin == currentPin
        // The row that is playing stays visible as such even when its own
        // check failed (a slow server, say): playback already reached it.
        let detail: String = {
            if row.isQuerying { return String(localized: "正在查询…") }
            if isCurrent, found == nil, row.result != nil {
                return String(localized: "正在播放 · 本次查询：\(Self.detail(row.result, requested: requested))")
            }
            return Self.detail(row.result, requested: requested)
        }()
        let canAsk = found == nil && !row.isQuerying
        return Button {
            if let found { action(row.pin, found) } else if canAsk { search.query(row.pin) }
        } label: {
            SourceOptionLabel(title: "\(platform.name) · \(CustomSourcePin.tokenTitle(row.pin.token))",
                              detail: detail, warning: Self.warning(row.result, requested: requested),
                              isLoading: row.isQuerying, isAvailable: found != nil || isCurrent || canAsk,
                              isBest: row.pin == bestPin, isCurrent: isCurrent)
        }
        .buttonStyle(.plain)
        .disabled(found == nil && !canAsk)
    }

    static func detail(_ result: DownloadCandidateResult?, requested: AudioQuality) -> String {
        switch result {
        case nil:
            return String(localized: "未查询 · 点按查询")
        case .failed(let reason):
            return reason
        case .found(let found):
            var parts = [AudioQualityOption.unifiedTitle(quality: found.quality, bitrate: found.bitrate, estimated: true)]
            if let format = found.format { parts.append(format.rawValue.uppercased()) }
            if let size = found.byteCount { parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
            if found.elapsed > 0 { parts.append(String(format: String(localized: "%.1f 秒"), found.elapsed)) }
            if found.isEncrypted { parts.append(String(localized: "加密流")) }
            // A tier below the one asked for is told apart in red, below.
            if AudioQualityOption.isBelow(found.quality, requested) { parts.removeFirst() }
            return parts.joined(separator: " · ")
        }
    }

    /// The red line for a file below the tier the source names.
    static func warning(_ result: DownloadCandidateResult?, requested: AudioQuality) -> String? {
        guard case .found(let found)? = result, AudioQualityOption.isBelow(found.quality, requested) else { return nil }
        return AudioQualityOption(quality: requested, title: "")
            .served(found.quality, title: AudioQualityOption.unifiedTitle(quality: found.quality, bitrate: found.bitrate, estimated: true))
            .warning
    }
}

/// A source row: title, a detail line, and its state on the trailing edge.
struct SourceOptionLabel: View {
    let title: String
    let detail: String
    /// In red under the detail: no permission, or a tier the file does not hold.
    var warning: String? = nil
    var isLoading = false
    var isAvailable = true
    var isBest = false
    var isCurrent = false

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).foregroundStyle(isAvailable || isLoading ? .primary : .secondary)
                    if isBest {
                        Text("最佳")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Theme.accent.opacity(0.12), in: Capsule())
                    }
                }
                if !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                if let warning, !warning.isEmpty {
                    Text(warning).font(.caption).foregroundStyle(.red).lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            if isLoading {
                ProgressView().controlSize(.small)
            } else if isCurrent {
                Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Theme.accent)
            } else if isAvailable {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}

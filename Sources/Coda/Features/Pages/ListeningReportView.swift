import Charts
import SwiftUI

/// The listening report: how much, what and when this device (or every synced
/// device) listened in a week, month, year or all time, with a shareable card.
struct ListeningReportView: View {
    @ObservedObject private var log: ListeningLog
    @State private var period: ListeningReportPeriod = .month
    @State private var offset = 0
    /// Nil for every device.
    @State private var deviceID: String?
    @State private var palette = ReportGradient.fallback
    @State private var sharing = false
    @State private var confirmsClear = false
    private var phoneLayout = PhonePageLayout()
    private let player = PlayerService.shared

    init(log: ListeningLog? = nil) {
        _log = ObservedObject(wrappedValue: log ?? .shared)
    }

    private var report: ListeningReport {
        let events = deviceID.map { id in log.events.filter { log.eventDevices[$0.id] == id } } ?? log.events
        return ListeningReport(events: events, tracks: log.tracks, period: period, offset: offset)
    }

    /// The first period with listening, so the back arrow stops there.
    private var oldestOffset: Int {
        guard period != .all, let first = log.events.first?.startedAt,
              let current = period.interval(offset: 0)?.start else { return 0 }
        let component: Calendar.Component = period == .week ? .weekOfYear : period == .month ? .month : .year
        let start = Calendar.current.dateInterval(of: component, for: first)?.start ?? first
        let value = Calendar.current.dateComponents([component], from: start, to: current).value(for: component) ?? 0
        return max(0, value)
    }

    var body: some View {
        let report = report
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                header(report)
                if !log.isLoaded {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 320)
                } else if report.isEmpty {
                    EmptyStateView(icon: "chart.bar.xaxis", title: "这段时间还没有听歌记录",
                                   subtitle: "播放歌曲后，这里会生成你的听歌报告")
                        .frame(minHeight: 320)
                } else {
                    ListeningReportHero(report: report, label: periodLabel, palette: palette) { sharing = true }
                    ListeningTrendCard(report: report)
                    ListeningHoursCard(report: report)
                    topSongs(report)
                    topArtists(report)
                    if report.providers.count > 1 { ListeningProvidersCard(report: report) }
                    footer
                }
            }
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, phoneLayout.contentInset)
            .pageHeaderTopPadding(Theme.Spacing.component)
            PlayerClearanceSpacer()
        }
        #if os(iOS)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { await log.load() }
        .task(id: report.songs.first?.track.album.picUrl) { await loadPalette(report.songs.first?.track.album.picUrl) }
        .onChange(of: period) { _ in offset = 0 }
        .sheet(isPresented: $sharing) {
            ListeningReportShareSheet(report: report, label: periodLabel, palette: palette)
        }
        .confirmationDialog("清除全部听歌记录？", isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("清除", role: .destructive) { log.clear() }
        } message: {
            Text("听歌报告的统计会从头开始，此操作无法撤销。最近播放列表不受影响。")
        }
    }

    private var periodLabel: String { period.label(offset: offset) }

    // MARK: Header

    private func header(_ report: ListeningReport) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
            HStack(alignment: .center, spacing: Theme.Spacing.control) {
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text("听歌报告")
                        .font(Theme.Typography.pageTitle)
                    Text(deviceSubtitle)
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button { sharing = true } label: { ReportIconLabel(icon: "square.and.arrow.up") }
                    .buttonStyle(.pressable)
                    .disabled(report.isEmpty)
                    .opacity(report.isEmpty ? 0.4 : 1)
                    .accessibilityLabel("分享听歌报告")
                Menu { moreActions } label: { ReportIconLabel(icon: "ellipsis") }
                    #if os(macOS)
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    #endif
                    .buttonStyle(.plain)
                    .accessibilityLabel("更多操作")
            }
            .foregroundStyle(.primary)

            Picker("时间范围", selection: $period) {
                ForEach(ListeningReportPeriod.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 420)

            if period != .all {
                HStack(spacing: Theme.Spacing.small) {
                    stepButton("chevron.backward", label: "上一个", enabled: offset < oldestOffset) { offset += 1 }
                    Text(periodLabel)
                        .font(.headline)
                        .monospacedDigit()
                        .frame(minWidth: 120)
                        .contentTransition(.numericText())
                    stepButton("chevron.forward", label: "下一个", enabled: offset > 0) { offset -= 1 }
                    Spacer(minLength: 0)
                    if offset > 0 {
                        Button("回到现在") { offset = 0 }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Theme.accent)
                            .buttonStyle(.plain)
                    }
                }
            }
        }
        .aboveHorizontalScroller()
    }

    private var deviceSubtitle: String {
        guard log.devices.count > 1 else { return String(localized: "本机播放统计") }
        if let deviceID, let device = log.devices.first(where: { $0.id == deviceID }) {
            return device.id == log.device.id ? String(localized: "本机播放统计") : device.name
        }
        return String(localized: "\(log.devices.count) 台设备的播放统计")
    }

    @ViewBuilder
    private var moreActions: some View {
        if log.devices.count > 1 {
            Picker("设备", selection: $deviceID) {
                Label("全部设备", systemImage: "rectangle.stack").tag(String?.none)
                ForEach(log.devices) { device in
                    Label(device.id == log.device.id ? String(localized: "本机") : device.name,
                          systemImage: device.icon).tag(Optional(device.id))
                }
            }
        }
        Button(role: .destructive) { confirmsClear = true } label: {
            Label("清除听歌记录", systemImage: "trash")
        }
        .disabled(log.events.isEmpty)
    }

    private func stepButton(_ icon: String, label: LocalizedStringKey, enabled: Bool,
                            action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(AppAnimation.standard) { action() }
        } label: {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .frame(width: 32, height: 32)
                .background(Circle().fill(.quaternary.opacity(0.6)))
                .contentShape(Circle())
        }
        .buttonStyle(.pressable)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(label)
    }

    // MARK: Rankings

    private func topSongs(_ report: ListeningReport) -> some View {
        let songs = Array(report.songs.prefix(10))
        return VStack(alignment: .leading, spacing: Theme.Spacing.control) {
            HStack(alignment: .firstTextBaseline) {
                Text("最常听的歌曲").font(Theme.Typography.sectionTitle)
                Spacer()
                Button {
                    player.play(tracks: songs.map(\.track), source: .none)
                } label: {
                    Label("播放", systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(Capsule().fill(Theme.accent.opacity(0.14)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.pressable)
                .foregroundStyle(Theme.accent)
            }
            .aboveHorizontalScroller()
            ReportCard(padding: 0) {
                VStack(spacing: 0) {
                    ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                        Button {
                            player.play(tracks: songs.map(\.track), source: .none, startAt: song.track)
                        } label: {
                            ReportSongRow(rank: index + 1, song: song, featured: index == 0)
                        }
                        .buttonStyle(.plain)
                        if index < songs.count - 1 {
                            Divider().padding(.leading, index == 0 ? 116 : 96)
                        }
                    }
                }
            }
        }
    }

    private func topArtists(_ report: ListeningReport) -> some View {
        let artists = Array(report.artists.prefix(phoneLayout.isEnabled ? 6 : 8))
        return VStack(alignment: .leading, spacing: Theme.Spacing.control) {
            Text("最常听的歌手").font(Theme.Typography.sectionTitle)
            ReportCard {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: Theme.Spacing.component, alignment: .top)],
                          spacing: Theme.Spacing.component) {
                    ForEach(Array(artists.enumerated()), id: \.element.id) { index, artist in
                        VStack(spacing: Theme.Spacing.small) {
                            CachedAsyncImage(url: artist.coverURL?.resizedImageURL(240))
                                .frame(width: 72, height: 72)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.artist, style: .continuous))
                                .overlay(alignment: .bottomTrailing) {
                                    Text("\(index + 1)")
                                        .font(.caption2.weight(.bold))
                                        .monospacedDigit()
                                        .foregroundStyle(.white)
                                        .frame(width: 22, height: 22)
                                        .background(Circle().fill(index < 3 ? Theme.accent : Color.gray))
                                        .overlay(Circle().stroke(.background, lineWidth: 2))
                                }
                            Text(artist.name)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text("\(artist.plays) 次 · \(ListeningReport.durationText(artist.seconds))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
        }
    }

    private var footer: some View {
        Text(log.devices.count > 1
             ? "统计包含已同步的设备。播放满 30 秒（短歌曲为一半）计为一次播放。"
             : "仅统计在本机播放的歌曲。播放满 30 秒（短歌曲为一半）计为一次播放。")
            .font(.caption)
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .center)
            .multilineTextAlignment(.center)
            .padding(.top, Theme.Spacing.small)
    }

    private func loadPalette(_ cover: String?) async {
        guard let url = cover?.resizedImageURL(240), let image = await ImageCache.shared.image(for: url) else {
            palette = ReportGradient.fallback
            return
        }
        let colors = ArtworkPalette.extract(from: image, cacheKey: url.absoluteString)
        withAnimation(AppAnimation.standard) { palette = colors }
    }
}

// MARK: - Pieces

private struct ReportIconLabel: View {
    let icon: String

    var body: some View {
        Image(systemName: icon)
            .font(.body.weight(.semibold))
            .frame(width: 40, height: 40)
            #if os(macOS)
            .compatGlass(in: Circle())
            .contentShape(Rectangle())
            #else
            .compatGlass(interactive: true, in: Circle())
            // Legacy glass ignores hits: keep the whole circle tappable (iOS 16).
            .contentShape(Circle())
            #endif
    }
}

/// A rounded group on the page background.
struct ReportCard<Content: View>: View {
    var padding: CGFloat = Theme.Spacing.component
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
                    .fill(.quaternary.opacity(0.45))
            )
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous))
    }
}

private struct ListeningReportHero: View {
    let report: ListeningReport
    let label: String
    let palette: ArtworkColors
    let share: () -> Void

    private var dailyMinutes: Int? {
        guard report.activeDays > 0 else { return nil }
        return Int((report.totalSeconds / 60 / Double(report.activeDays)).rounded())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.component) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text(label)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.75))
                    Text("共听歌")
                        .font(.headline)
                        .foregroundStyle(.white.opacity(0.9))
                }
                Spacer()
                if let type = report.listenerType {
                    Label(type.title, systemImage: "sparkles")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(Capsule().fill(.white.opacity(0.18)))
                        .foregroundStyle(.white)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(report.minutes)")
                    .font(.system(size: 64, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                Text("分钟")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
            }
            .foregroundStyle(.white)
            if let dailyMinutes {
                Text("约 \(ListeningReport.durationText(report.totalSeconds)) · 听歌的日子平均每天 \(dailyMinutes) 分钟")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.8))
            }
            HStack(spacing: 0) {
                stat("\(report.plays)", "次播放")
                stat("\(report.songCount)", "首歌曲")
                stat("\(report.artistCount)", "位歌手")
                stat("\(report.activeDays)", "天")
            }
            .padding(.vertical, Theme.Spacing.control)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.white.opacity(0.12)))
            if report.longestStreak > 1 {
                Label("最长连续听歌 \(report.longestStreak) 天", systemImage: "flame.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.9))
            }
            Button(action: share) {
                Label("生成分享卡片", systemImage: "square.and.arrow.up")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(Capsule().fill(.white))
                    .foregroundStyle(palette.secondary)
                    .contentShape(Capsule())
            }
            .buttonStyle(.pressable)
        }
        .padding(22)
        .background { ReportGradient(palette: palette, cover: report.songs.first?.track.album.picUrl) }
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .shadow(color: palette.primary.opacity(0.35), radius: 24, y: 12)
    }

    private func stat(_ value: String, _ title: LocalizedStringKey) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.title3.weight(.bold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(title)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.75))
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity)
    }
}

/// The artwork-tinted background shared by the hero and the share card.
struct ReportGradient: View {
    /// Before artwork is known, or for songs without one: the app's red, deepened.
    static let fallback = ArtworkColors(primary: Theme.accentDeep,
                                        secondary: Color(red: 0.22, green: 0.05, blue: 0.16))

    let palette: ArtworkColors
    var cover: String?
    /// Preloaded artwork for ImageRenderer, which cannot wait for downloads.
    var coverImage: PlatformImage?

    var body: some View {
        ZStack {
            LinearGradient(colors: [palette.primary, palette.secondary], startPoint: .topLeading, endPoint: .bottomTrailing)
            GeometryReader { proxy in
                let side = max(proxy.size.width, proxy.size.height) * 0.75
                Group {
                    if let coverImage {
                        Image(platformImage: coverImage).resizable().aspectRatio(contentMode: .fill)
                    } else if let cover {
                        CachedAsyncImage(url: cover.resizedImageURL(480)) { Color.clear }
                    }
                }
                .frame(width: side, height: side)
                .clipped()
                .opacity(0.35)
                .mask(RadialGradient(colors: [.black, .clear], center: .center, startRadius: side * 0.1, endRadius: side * 0.5))
                .position(x: proxy.size.width - side * 0.2, y: side * 0.2)
            }
            LinearGradient(colors: [.black.opacity(0.05), .black.opacity(0.35)], startPoint: .top, endPoint: .bottom)
        }
    }
}

private struct ReportSongRow: View {
    let rank: Int
    let song: ListeningReport.SongRank
    let featured: Bool

    var body: some View {
        HStack(spacing: Theme.Spacing.control) {
            Text("\(rank)")
                .font(.system(size: featured ? 22 : 16, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(rank <= 3 ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.secondary))
                .frame(width: 28)
            CachedAsyncImage(url: song.track.album.picUrl?.resizedImageURL(featured ? 240 : 128))
                .frame(width: featured ? 64 : 44, height: featured ? 64 : 44)
                .clipShape(RoundedRectangle(cornerRadius: featured ? 12 : Theme.Radius.standard, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                if featured {
                    Text("最爱单曲")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Theme.accent)
                }
                Text(song.track.name)
                    .font(featured ? .headline : Theme.Typography.trackTitle)
                    .lineLimit(1)
                Text(song.track.artistNames)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Theme.Spacing.small)
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(song.plays) 次")
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                Text(ListeningReport.durationText(song.seconds))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, Theme.Spacing.component)
        .padding(.vertical, featured ? 14 : 10)
        .contentShape(Rectangle())
    }
}

private struct ListeningTrendCard: View {
    let report: ListeningReport

    private var unit: Calendar.Component {
        switch report.bucketUnit {
        case .day: return .day
        case .month: return .month
        case .year: return .year
        }
    }

    private var peak: ListeningReport.Bucket? { report.buckets.max { $0.seconds < $1.seconds } }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.control) {
            Text("听歌趋势").font(Theme.Typography.sectionTitle)
            ReportCard {
                VStack(alignment: .leading, spacing: Theme.Spacing.control) {
                    if let peak = report.peakDay {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("听得最多的一天")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Text(peak.date.formatted(.dateTime.month().day()))
                                .font(.subheadline.weight(.semibold))
                            Text(ListeningReport.durationText(peak.seconds))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    Chart(report.buckets) { bucket in
                        BarMark(x: .value("时间", bucket.start, unit: unit),
                                y: .value("分钟", bucket.seconds / 60))
                            .foregroundStyle(bucket.id == peak?.id
                                             ? AnyShapeStyle(Theme.accentGradient)
                                             : AnyShapeStyle(Theme.accent.opacity(0.4)))
                            .cornerRadius(4)
                    }
                    .chartYAxis {
                        AxisMarks(position: .leading) { value in
                            AxisGridLine().foregroundStyle(.quaternary)
                            AxisValueLabel { if let minutes = value.as(Double.self) { Text("\(Int(minutes))") } }
                        }
                    }
                    .chartXAxis {
                        AxisMarks(values: axisValues) { _ in
                            AxisValueLabel(format: format)
                        }
                    }
                    .frame(height: 180)
                    Text("单位：分钟")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private var axisValues: AxisMarkValues {
        switch (report.period, report.bucketUnit) {
        case (.week, _): return .stride(by: .day)
        case (_, .day): return .stride(by: .day, count: 7)
        case (_, .month): return .stride(by: .month, count: report.buckets.count > 12 ? 3 : 2)
        case (_, .year): return .stride(by: .year)
        }
    }

    private var format: Date.FormatStyle {
        switch report.bucketUnit {
        case .day: return report.period == .week ? .dateTime.weekday(.abbreviated) : .dateTime.day()
        case .month: return .dateTime.month(.abbreviated)
        case .year: return .dateTime.year()
        }
    }
}

private struct ListeningHoursCard: View {
    let report: ListeningReport

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.control) {
            Text("听歌时段").font(Theme.Typography.sectionTitle)
            ReportCard {
                VStack(alignment: .leading, spacing: Theme.Spacing.control) {
                    if let type = report.listenerType {
                        HStack(spacing: Theme.Spacing.control) {
                            Image(systemName: icon)
                                .font(.title2)
                                .foregroundStyle(Theme.accent)
                                .frame(width: 44, height: 44)
                                .background(Circle().fill(Theme.accent.opacity(0.12)))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(type.title).font(.headline)
                                Text(type.detail).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                    HourBars(hours: report.hours, highlighted: report.busiestHour)
                        .frame(height: 110)
                }
            }
        }
    }

    private var icon: String {
        switch report.busiestHour ?? 12 {
        case 5..<9: return "sunrise.fill"
        case 9..<18: return "sun.max.fill"
        case 18..<22: return "sunset.fill"
        default: return "moon.stars.fill"
        }
    }
}

/// 24 bars for the hours of the day, with a few hour labels under them.
private struct HourBars: View {
    let hours: [TimeInterval]
    let highlighted: Int?

    var body: some View {
        let peak = max(hours.max() ?? 0, 1)
        VStack(spacing: 6) {
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(hours.indices, id: \.self) { hour in
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(hour == highlighted ? AnyShapeStyle(Theme.accentGradient)
                                                  : AnyShapeStyle(Theme.accent.opacity(hours[hour] > 0 ? 0.4 : 0.12)))
                        .frame(height: max(4, CGFloat(hours[hour] / peak) * 84))
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
            HStack(spacing: 0) {
                ForEach([0, 6, 12, 18], id: \.self) { hour in
                    Text("\(hour)时").frame(maxWidth: .infinity, alignment: .leading)
                }
                Text("24时")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(highlighted.map { "最常在 \($0) 点听歌" } ?? "")
    }
}

private struct ListeningProvidersCard: View {
    let report: ListeningReport

    var body: some View {
        let total = max(report.providers.reduce(0) { $0 + $1.seconds }, 1)
        VStack(alignment: .leading, spacing: Theme.Spacing.control) {
            Text("平台分布").font(Theme.Typography.sectionTitle)
            ReportCard {
                VStack(alignment: .leading, spacing: Theme.Spacing.component) {
                    GeometryReader { proxy in
                        HStack(spacing: 3) {
                            ForEach(report.providers) { share in
                                Rectangle()
                                    .fill(share.provider.palette[0])
                                    .frame(width: max(4, (proxy.size.width - CGFloat(report.providers.count - 1) * 3)
                                                      * share.seconds / total))
                            }
                        }
                    }
                    .frame(height: 14)
                    .clipShape(Capsule())
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)], alignment: .leading,
                              spacing: Theme.Spacing.small) {
                        ForEach(report.providers) { share in
                            HStack(spacing: Theme.Spacing.small) {
                                Circle().fill(share.provider.palette[0]).frame(width: 10, height: 10)
                                Text(share.provider.shortName).font(.subheadline.weight(.medium))
                                Text("\(Int((share.seconds / total * 100).rounded()))%")
                                    .font(.subheadline)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }
}

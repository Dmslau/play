import SwiftUI
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#endif

/// Renders the report as a portrait card image and offers it to share or save.
struct ListeningReportShareSheet: View {
    let report: ListeningReport
    let label: String
    let palette: ArtworkColors
    @Environment(\.dismiss) private var dismiss
    @State private var rendered: PlatformImage?

    var body: some View {
        NavigationStack {
            VStack(spacing: Theme.Spacing.group) {
                Group {
                    if let rendered {
                        Image(platformImage: rendered)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                            .shadow(color: .black.opacity(0.25), radius: 20, y: 10)
                    } else {
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .fill(.quaternary.opacity(0.5))
                            .aspectRatio(ListeningReportShareCard.size.width / ListeningReportShareCard.size.height,
                                         contentMode: .fit)
                            .overlay(ProgressView())
                    }
                }
                .frame(maxWidth: 340, maxHeight: .infinity)

                if let rendered {
                    actions(for: rendered)
                }
            }
            .padding(Theme.Spacing.group)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("分享听歌报告")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(width: 460, height: 760)
        #endif
        .task { rendered = await render() }
    }

    @ViewBuilder
    private func actions(for image: PlatformImage) -> some View {
        let picture = Image(platformImage: image)
        HStack(spacing: Theme.Spacing.control) {
            ShareLink(item: picture, preview: SharePreview(String(localized: "我的听歌报告 · \(label)"), image: picture)) {
                Label("分享图片", systemImage: "square.and.arrow.up")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .background(Capsule().fill(Theme.accent))
                    .foregroundStyle(.white)
                    .contentShape(Capsule())
            }
            .buttonStyle(.pressable)
            #if os(macOS)
            Button { save(image) } label: {
                Label("存储…", systemImage: "square.and.arrow.down")
                    .font(.headline)
                    .padding(.horizontal, 20)
                    .frame(height: 50)
                    .background(Capsule().fill(.quaternary))
                    .contentShape(Capsule())
            }
            .buttonStyle(.pressable)
            #endif
        }
        .frame(maxWidth: 340)
    }

    /// Artwork is fetched first: ImageRenderer draws a single frame and cannot wait for it.
    private func render() async -> PlatformImage? {
        var urls = report.songs.prefix(5).compactMap { $0.track.album.picUrl?.resizedImageURL(240) }
        urls += report.artists.prefix(3).compactMap { $0.coverURL?.resizedImageURL(240) }
        var images: [URL: PlatformImage] = [:]
        await withTaskGroup(of: (URL, PlatformImage?).self) { group in
            for url in Set(urls) { group.addTask { (url, await ImageCache.shared.image(for: url)) } }
            for await (url, image) in group { images[url] = image }
        }
        let card = ListeningReportShareCard(report: report, label: label, palette: palette, images: images)
            .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: card)
        renderer.scale = 3
        #if os(macOS)
        return renderer.nsImage
        #else
        return renderer.uiImage
        #endif
    }

    #if os(macOS)
    private func save(_ image: NSImage) {
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "Coda 听歌报告 \(label).png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try png.write(to: url, options: .atomic) }
        catch { ToastCenter.shared.show(error.localizedDescription) }
    }
    #endif
}

/// The fixed-size card that becomes the shared picture. Everything it draws must
/// be ready up front: no materials, no async images.
struct ListeningReportShareCard: View {
    static let size = CGSize(width: 360, height: 640)

    let report: ListeningReport
    let label: String
    let palette: ArtworkColors
    let images: [URL: PlatformImage]

    private func image(_ string: String?) -> PlatformImage? {
        string?.resizedImageURL(240).flatMap { images[$0] }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("CODA")
                    .font(.system(size: 13, weight: .black, design: .rounded))
                    .tracking(3)
                Spacer()
                Text(label)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("我的听歌报告")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.8))
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(report.minutes)")
                        .font(.system(size: 60, weight: .heavy, design: .rounded))
                        .minimumScaleFactor(0.5)
                        .lineLimit(1)
                    Text("分钟")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(.white.opacity(0.85))
                }
                HStack(spacing: 14) {
                    stat(report.plays, "次播放")
                    stat(report.songCount, "首歌")
                    stat(report.artistCount, "位歌手")
                    stat(report.activeDays, "天")
                }
            }

            if let top = report.songs.first {
                HStack(spacing: 14) {
                    cover(image(top.track.album.picUrl), size: 84, radius: 14)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("最爱单曲")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white.opacity(0.7))
                        Text(top.track.name)
                            .font(.system(size: 19, weight: .bold))
                            .lineLimit(2)
                        Text(top.track.artistNames)
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                        Text("听了 \(top.plays) 次")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.9))
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("TOP 歌曲")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(1)
                    .foregroundStyle(.white.opacity(0.6))
                ForEach(Array(report.songs.dropFirst().prefix(4).enumerated()), id: \.element.id) { index, song in
                    HStack(spacing: 10) {
                        Text("\(index + 2)")
                            .font(.system(size: 14, weight: .bold, design: .rounded))
                            .frame(width: 18)
                            .foregroundStyle(.white.opacity(0.7))
                        cover(image(song.track.album.picUrl), size: 34, radius: 7)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(song.track.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                            Text(song.track.artistNames).font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.65)).lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Text("\(song.plays) 次")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
            }

            if !report.artists.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("最爱歌手")
                        .font(.system(size: 11, weight: .bold))
                        .tracking(1)
                        .foregroundStyle(.white.opacity(0.6))
                    HStack(spacing: 12) {
                        ForEach(report.artists.prefix(3)) { artist in
                            HStack(spacing: 6) {
                                cover(image(artist.coverURL), size: 26, radius: 13)
                                Text(artist.name)
                                    .font(.system(size: 12, weight: .semibold))
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }

            Spacer(minLength: 0)

            HStack(alignment: .bottom) {
                if let type = report.listenerType {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(type.title).font(.system(size: 15, weight: .bold))
                        Text(type.detail).font(.system(size: 11)).foregroundStyle(.white.opacity(0.7))
                    }
                }
                Spacer()
                Text("由 Coda 生成")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
            }
        }
        .foregroundStyle(.white)
        .padding(26)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        // Square corners: chat apps fill transparent corners with black.
        .background {
            ReportGradient(palette: palette, coverImage: image(report.songs.first?.track.album.picUrl))
        }
        .clipped()
    }

    private func stat(_ value: Int, _ title: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text("\(value)").font(.system(size: 15, weight: .bold, design: .rounded))
            Text(title).font(.system(size: 11)).foregroundStyle(.white.opacity(0.7))
        }
    }

    private func cover(_ image: PlatformImage?, size: CGFloat, radius: CGFloat) -> some View {
        ZStack {
            Rectangle().fill(.white.opacity(0.15))
            if let image {
                Image(platformImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "music.note").font(.system(size: size * 0.4)).foregroundStyle(.white.opacity(0.6))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

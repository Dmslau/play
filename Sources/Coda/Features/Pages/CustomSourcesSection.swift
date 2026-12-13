import SwiftUI
import UniformTypeIdentifiers

/// Pickers and alerts for the custom-source section, hosted on the settings
/// Form (iOS dismisses presentations hosted on a Section when the List re-renders).
@MainActor
final class CustomSourcesPresentation: ObservableObject {
    @Published var showsLinkPrompt = false
    @Published var link = ""
    /// GitHub 音源仓库订阅的输入框与提示。
    @Published var showsRepoPrompt = false
    @Published var repoLink = ""
    @Published var isImporting = false
    @Published var importError: String? {
        didSet { if let importError { RunLog.error(.source, "音源导入失败：\(importError)") } }
    }
    @Published var pendingDeletion: CustomSource?

    /// Every file stays pickable (`.item`): scripts arrive with any extension
    /// or type the providing app gave them, and the store checks the content.
    static let scriptContentTypes: [UTType] = [.item, .data, .javaScript, .plainText]

    func importFiles(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls) where urls.count == 1:
            importFile(urls[0])
        case .success(let urls):
            importFiles(urls)
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError { importError = error.localizedDescription }
        }
    }

    private func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard !isImporting else {
            ToastCenter.shared.show(String(localized: "正在导入音源，请稍候"))
            return
        }
        let files: [(data: Data?, url: URL)] = urls.map { url in
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            return (try? Data(contentsOf: url), url)
        }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            var imported = 0
            var failures: [String] = []
            for file in files {
                do {
                    guard let data = file.data else { throw CocoaError(.fileReadUnknown) }
                    _ = try await CustomSourceStore.shared.importScript(data, fileName: file.url.lastPathComponent)
                    imported += 1
                } catch {
                    failures.append("\(file.url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            if failures.isEmpty {
                ToastCenter.shared.show(String(localized: "已导入 \(imported) 个音源"))
            } else {
                importError = String(localized: "已导入 \(imported) 个音源，\(failures.count) 个失败：") + "\n" + failures.joined(separator: "\n")
            }
        }
    }

    func importFile(_ url: URL) {
        guard !isImporting else {
            ToastCenter.shared.show(String(localized: "正在导入音源，请稍候"))
            return
        }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            run { try await CustomSourceStore.shared.importScript(data, fileName: url.lastPathComponent) }
        } catch {
            importError = error.localizedDescription
        }
    }

    func importLink(_ address: String) {
        run { try await CustomSourceStore.shared.importOnline(address) }
    }

    /// 添加 GitHub 音源仓库订阅：这里只保存链接，不下载脚本。
    /// 脚本在「立即更新音源」或每日自动更新时才会导入。
    func importGitHubRepo(_ address: String) {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !CustomSourceStore.shared.isRepoSubscribed(trimmed) else {
            ToastCenter.shared.show(String(localized: "这个仓库已经订阅了"))
            return
        }
        CustomSourceStore.shared.toggleRepoSubscription(trimmed)
        ToastCenter.shared.show(String(localized: "已添加 GitHub 音源仓库订阅"))
    }

    private func run(_ operation: @escaping @MainActor () async throws -> CustomSource) {
        guard !isImporting else {
            ToastCenter.shared.show(String(localized: "正在导入音源，请稍候"))
            return
        }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            do {
                let source = try await operation()
                if case .failed(let message) = CustomSourceStore.shared.statuses[source.id] {
                    importError = String(localized: "已导入「\(source.name)」，但加载失败：\(message)")
                } else {
                    ToastCenter.shared.show(String(localized: "已导入「\(source.name)」"))
                }
            } catch {
                importError = error.localizedDescription
            }
        }
    }
}

/// Settings → 自定义源管理: scripts the user imports in the LX Music custom-source
/// format. Coda ships none. Enabled scripts are listed first, disabled ones
/// after them; the order is kept automatically and cannot be changed by hand.
struct CustomSourcesSection: View {
    @ObservedObject private var store = CustomSourceStore.shared
    @ObservedObject var presentation: CustomSourcesPresentation
    @EnvironmentObject private var fileImporter: FilePicker
    @Environment(\.openURL) private var openURL
    @State private var showingClearAllConfirm = false

    var body: some View {
        Section {
            ForEach(store.sources) { source in
                row(source)
            }
            .onDelete { offsets in
                offsets.map { store.sources[$0] }.forEach { store.remove($0.id) }
            }

            if store.hasEnabledSources {
                Button { store.measureLatencies() } label: {
                    actionLabel(store.isMeasuringLatency ? "正在检测延迟…" : "检测延迟", systemImage: "speedometer")
                }
                .modifier(AccountActionStyle())
                .disabled(store.isMeasuringLatency)
            }
            Button {
                fileImporter.present(CustomSourcesPresentation.scriptContentTypes, asCopy: true,
                                     allowsMultipleSelection: true) { [presentation] in
                    presentation.importFiles($0)
                }
            } label: {
                actionLabel("本地导入", systemImage: "doc.badge.plus")
            }
            .modifier(AccountActionStyle())
            Button {
                presentation.link = ""
                presentation.showsLinkPrompt = true
            } label: {
                actionLabel("在线导入", systemImage: "link.badge.plus")
            }
            .modifier(AccountActionStyle())
            if presentation.isImporting { ProgressView("正在导入音源…") }

            // 一键清空，只在确实有音源时出现。
            if !store.sources.isEmpty {
                Button(role: .destructive) {
                    showingClearAllConfirm = true
                } label: {
                    actionLabel("清空所有音源", systemImage: "trash")
                }
                .modifier(AccountActionStyle())
                .disabled(presentation.isImporting)
            }
        } header: {
            SettingsPageHeader("自定义源管理")
        }
        .disabled(presentation.isImporting)
        .task { await store.loadEnabled() }
        .alert("清空所有音源？", isPresented: $showingClearAllConfirm) {
            Button("清空", role: .destructive) { CustomSourceStore.shared.removeAll() }
            Button("取消", role: .cancel) {}
        } message: {
            if store.subscribedGitHubRepoURLs.isEmpty {
                Text("将删除全部已导入的第三方音源，此操作不可撤销。")
            } else {
                Text("将删除全部已导入的第三方音源，此操作不可撤销。已订阅的 GitHub 仓库会在下次更新时重新导入。")
            }
        }
    }

    private func actionLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private func row(_ source: CustomSource) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: Binding(get: { source.isEnabled }, set: { enabled in
                    withAnimation { store.setEnabled(source.id, enabled) }
                })) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            availabilityDot(source)
                            Text(source.name)
                            latency(source)
                        }
                        if let detail = Self.detail(source) {
                            Text(detail)
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                        status(source)
                    }
                }
                if let notice = store.updateNotices[source.id] {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(notice.log)
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(3)
                        if let url = notice.url {
                            Button("查看更新") { openURL(url) }
                                .font(Theme.Typography.caption)
                                .buttonStyle(.borderless)
                        }
                    }
                }
            }
        }
        .contextMenu {
            Button {
                Task { await store.reload(source.id) }
            } label: {
                Label("重新加载", systemImage: "arrow.clockwise")
            }
            if source.isEnabled {
                Button {
                    store.measureLatency(source.id)
                } label: {
                    Label("检测延迟", systemImage: "speedometer")
                }
            }
            if let address = source.sourceURL {
                Button {
                    presentation.importLink(address)
                } label: {
                    Label("重新下载", systemImage: "arrow.down.circle")
                }
            }
            Divider()
            Button(role: .destructive) {
                presentation.pendingDeletion = source
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    /// Green when the script loaded and declared platforms, red when it failed,
    /// gray (breathing while loading) when it is off or not loaded yet.
    private func availabilityDot(_ source: CustomSource) -> some View {
        let status = store.statuses[source.id] ?? .idle
        let (color, label): (Color, String) = {
            guard source.isEnabled else { return (.gray, String(localized: "已停用")) }
            switch status {
            case .ready: return (.green, String(localized: "可用"))
            case .failed: return (.red, String(localized: "不可用"))
            case .loading: return (.gray, String(localized: "加载中…"))
            case .idle: return (.gray, String(localized: "未加载"))
            }
        }()
        return StatusDot(color: color, isChecking: source.isEnabled && status == .loading, help: label,
                         accessibilityLabel: String(localized: "音源状态：\(label)"))
    }

    /// "320 ms" beside the name, colored by how long a song would take to start.
    @ViewBuilder
    private func latency(_ source: CustomSource) -> some View {
        switch store.latencies[source.id] {
        case .measuring:
            ProgressView()
                .controlSize(.mini)
                .accessibilityLabel("正在检测延迟…")
        case .measured(let milliseconds):
            Text(verbatim: "\(milliseconds) ms")
                .font(Theme.Typography.caption.monospacedDigit())
                .foregroundStyle(Self.latencyColor(milliseconds))
                .fixedSize()
                .help("从请求播放地址到收到音频数据的时间")
                .accessibilityLabel("延迟 \(milliseconds) 毫秒")
        case .failed:
            Text("检测失败")
                .font(Theme.Typography.caption)
                .foregroundStyle(.red)
                .fixedSize()
        case nil:
            EmptyView()
        }
    }

    static func latencyColor(_ milliseconds: Int) -> Color {
        switch milliseconds {
        case ..<1000: return .green
        case ..<3000: return .orange
        default: return .red
        }
    }

    /// Why the latency check failed; shown only when the script itself loaded.
    private func latencyFailure(_ source: CustomSource) -> String? {
        if case .failed(let message) = store.latencies[source.id] { return message }
        return nil
    }

    @ViewBuilder
    private func status(_ source: CustomSource) -> some View {
        switch store.statuses[source.id] ?? .idle {
        case .loading:
            Text("正在加载…")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
        case .failed(let message):
            Text(message)
                .font(Theme.Typography.caption)
                .foregroundStyle(.red)
                .lineLimit(3)
        case .idle, .ready:
            if let summary = Self.capabilitySummary(source.capabilities) {
                Text(summary)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            if let message = latencyFailure(source) {
                Text(message)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }
        }
    }

    /// "v1.2 · 作者"; versions already spelled with a leading v keep it once.
    static func detail(_ source: CustomSource) -> String? {
        let version = source.version.trimmingCharacters(in: .whitespaces)
        let versionText = version.isEmpty ? nil
            : (version.first.map { $0 == "v" || $0 == "V" } == true ? version : "v\(version)")
        let parts = [versionText, source.author.isEmpty ? nil : source.author].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static let platformNames = ["wy": "网易云", "tx": "QQ 音乐", "kg": "酷狗", "kw": "酷我", "mg": "咪咕", "qs": "汽水"]

    /// "网易云、QQ 音乐 · 最高 无损": the best tier by the name the source list uses.
    static func capabilitySummary(_ capabilities: [String: [String]]?) -> String? {
        guard let capabilities, !capabilities.isEmpty else { return nil }
        let names = CustomAudioSource.searchablePlatforms.filter { capabilities[$0] != nil }.compactMap { platformNames[$0] }
        let listed = capabilities.values.map(LXQualityToken.effective)
        let best = CustomAudioSource.tokenOrder.last { token in listed.contains { $0.contains(token) } }
        return names.joined(separator: "、") + (best.map { " · 最高 \(CustomSourcePin.tokenTitle($0))" } ?? "")
    }
}

struct CustomSourcesPresenter: ViewModifier {
    @ObservedObject var presentation: CustomSourcesPresentation

    func body(content: Content) -> some View {
        content
            .alert("在线导入", isPresented: $presentation.showsLinkPrompt) {
                TextField("https://", text: $presentation.link)
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                Button("导入") { presentation.importLink(presentation.link) }
                Button("取消", role: .cancel) {}
            } message: {
                Text("输入音源脚本的下载地址")
            }
            .alert("从 GitHub 仓库导入", isPresented: $presentation.showsRepoPrompt) {
                TextField("https://github.com/owner/repo", text: $presentation.repoLink)
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                Button("导入") { presentation.importGitHubRepo(presentation.repoLink) }
                Button("取消", role: .cancel) {}
            } message: {
                Text("输入 GitHub 音源仓库链接，更新时会把仓库里全部 .js 音源文件导入")
            }
            .alert("导入失败", isPresented: Binding(get: { presentation.importError != nil },
                                                set: { if !$0 { presentation.importError = nil } })) {
                Button("好", role: .cancel) { presentation.importError = nil }
            } message: {
                Text(presentation.importError ?? "")
            }
            .alert("删除音源？", isPresented: Binding(get: { presentation.pendingDeletion != nil },
                                                 set: { if !$0 { presentation.pendingDeletion = nil } }),
                   presenting: presentation.pendingDeletion) { source in
                Button("删除", role: .destructive) { CustomSourceStore.shared.remove(source.id) }
                Button("取消", role: .cancel) {}
            } message: { source in
                Text("将删除「\(source.name)」，之后需要重新导入才能使用。")
            }
    }
}

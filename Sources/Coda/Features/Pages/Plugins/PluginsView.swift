import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// A `.codaplugin` package (a zip archive), declared in Info.plist as
    /// `wow.caicai.coda.plugin`. Looked up by extension: until Launch Services
    /// registers the declaration this is the same dynamic type the system gives
    /// the file, so the picker accepts it either way. (A type made with
    /// `conformingTo:` is a different dynamic type and greys the file out.)
    static var codaPlugin: UTType {
        UTType("wow.caicai.coda.plugin") ?? UTType(filenameExtension: "codaplugin") ?? .zip
    }
}

/// Installs from file, link or plugin index, and holds the confirmation sheet.
@MainActor
final class PluginInstallFlow: ObservableObject {
    private struct PendingFile {
        let fileName: String
        let payload: Result<Data, Error>
    }

    @Published var staged: StagedPlugin?
    @Published var isWorking = false
    @Published var error: String?
    @Published var showsLinkPrompt = false
    @Published var link = ""
    private var pendingFiles: [PendingFile] = []

    /// Every file stays pickable (`.item`): packages arrive with any extension
    /// or type the providing app gave them, and `PluginArchive` checks the content.
    static let packageContentTypes: [UTType] = [.item, .data, .codaPlugin, .zip]

    func stage(_ operation: @escaping @MainActor () async throws -> StagedPlugin) {
        guard !isWorking else { return }
        isWorking = true
        Task { @MainActor in
            defer { isWorking = false }
            do { staged = try await operation() } catch {
                pendingFiles.removeAll()
                self.error = error.localizedDescription
                RunLog.warning(.plugin, "插件安装失败：\(error.localizedDescription)")
            }
        }
    }

    func importFiles(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            importFiles(urls)
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError { self.error = error.localizedDescription }
        }
    }

    private func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard !isWorking, staged == nil else {
            ToastCenter.shared.show(String(localized: "正在读取插件，请稍候"))
            return
        }
        pendingFiles = urls.map { url in
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            let payload = Result<Data, Error> {
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
                guard values.isDirectory != true else { throw PluginArchive.Failure.notZip }
                guard (values.fileSize ?? 0) <= PluginArchive.sizeLimit else { throw PluginArchive.Failure.tooLarge }
                return try Data(contentsOf: url)
            }
            return PendingFile(fileName: url.lastPathComponent, payload: payload)
        }
        stageNextPendingFile()
    }

    private func stageNextPendingFile() {
        guard !pendingFiles.isEmpty else { return }
        let next = pendingFiles.removeFirst()
        stage {
            let data = try next.payload.get()
            return try await PluginManager.shared.stage(data, origin: .file(next.fileName))
        }
    }

    private func advancePendingFiles() {
        guard !pendingFiles.isEmpty else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            stageNextPendingFile()
        }
    }

    func importLink() {
        let address = link
        stage { try await PluginManager.shared.stage(remote: address) }
    }

    func install(_ entry: PluginIndex.Entry, from index: PluginIndex?) {
        stage { try await PluginManager.shared.stage(remote: entry.url, expectedSHA256: entry.sha256, index: index?.name) }
    }

    func finish(_ staged: StagedPlugin, enabling: Bool, legacy: [String]) {
        self.staged = nil
        do {
            let installed = try PluginManager.shared.install(staged)
            if enabling { PluginManager.shared.approve(installed.id, legacy: legacy) }
            RunLog.info(.plugin, "已安装插件 \(installed.manifest.name.localized) \(installed.manifest.version)")
            ToastCenter.shared.show(String(localized: "已安装「\(installed.manifest.name.localized)」"))
            advancePendingFiles()
        } catch {
            PluginManager.shared.discard(staged)
            pendingFiles.removeAll()
            self.error = error.localizedDescription
        }
    }

    func cancel(_ staged: StagedPlugin) {
        self.staged = nil
        PluginManager.shared.discard(staged)
        advancePendingFiles()
    }
}

/// Settings → 插件. Coda ships no plugin: everything here was added by the user.
struct PluginsView: View {
    @ObservedObject private var manager = PluginManager.shared
    @StateObject private var flow = PluginInstallFlow()
    @StateObject private var fileImporter = FilePicker()

    var body: some View {
        Form {
            Group {
                if !manager.crashedPlugins.isEmpty {
                    Section {
                        Label("上次启动插件时应用意外退出，以下插件已暂停：\(manager.crashedPlugins.compactMap { manager.plugin($0)?.manifest.name.localized }.joined(separator: "、"))",
                              systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                }

                Section("已安装") {
                    if manager.plugins.isEmpty {
                        Text("尚未安装插件")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(manager.plugins) { plugin in
                        NavigationLink {
                            PluginDetailView(pluginID: plugin.id, flow: flow)
                        } label: {
                            PluginRow(plugin: plugin)
                        }
                    }
                }

                Section("安装插件") {
                    Button {
                        fileImporter.present(PluginInstallFlow.packageContentTypes, asCopy: true,
                                             allowsMultipleSelection: true) { [flow] in flow.importFiles($0) }
                    } label: {
                        Label("从文件安装…", systemImage: "doc.badge.plus")
                    }
                    Button {
                        flow.link = ""
                        flow.showsLinkPrompt = true
                    } label: {
                        Label("从网址安装…", systemImage: "link.badge.plus")
                    }
                    NavigationLink {
                        PluginIndexesView(flow: flow)
                    } label: {
                        Label("插件源", systemImage: "tray.full")
                    }
                    if flow.isWorking { ProgressView("正在读取插件…") }
                }
                .disabled(flow.isWorking)

                if !manager.updates.isEmpty {
                    Section("可更新") {
                        ForEach(manager.updates.values.sorted { $0.id < $1.id }) { entry in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.name)
                                    Text("\(manager.plugin(entry.id)?.manifest.version ?? "") → \(entry.version)")
                                        .font(Theme.Typography.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("更新") { flow.install(entry, from: nil) }
                                    .buttonStyle(.borderless)
                            }
                        }
                    }
                }
            }
            .pageFormRows()
        }
        .pageFormStyle()
        .navigationTitle("插件")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .filePickerHost(fileImporter)
        .modifier(PluginInstallPresenter(flow: flow))
        .task {
            await PluginManager.shared.bootstrap()
            await manager.refreshIndexes()
            await manager.checkUpdateURLs()
        }
    }
}

/// The link prompt, the confirmation sheet and errors of one install flow.
struct PluginInstallPresenter: ViewModifier {
    @ObservedObject var flow: PluginInstallFlow

    func body(content: Content) -> some View {
        content
            .alert("从网址安装插件", isPresented: $flow.showsLinkPrompt) {
                TextField("https://…/plugin.codaplugin", text: $flow.link)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                    .autocorrectionDisabled()
                Button("取消", role: .cancel) {}
                Button("读取") { flow.importLink() }
            } message: {
                Text("输入 .codaplugin 文件的 https 地址")
            }
            .alert("无法安装插件", isPresented: Binding(get: { flow.error != nil }, set: { if !$0 { flow.error = nil } })) {
                Button("好", role: .cancel) {}
            } message: {
                Text(flow.error ?? "")
            }
            .sheet(item: $flow.staged) { staged in
                PluginApprovalView(manifest: staged.manifest, digest: staged.digest, signature: staged.signature?.publicKey,
                                   pinnedKey: staged.replacing?.pinnedKey, replacing: staged.replacing,
                                   mode: .install(staged.origin)) { decision in
                    switch decision {
                    case .cancel: flow.cancel(staged)
                    case .install: flow.finish(staged, enabling: false, legacy: [])
                    case .enable(let legacy): flow.finish(staged, enabling: true, legacy: legacy)
                    }
                }
            }
    }
}

struct PluginRow: View {
    let plugin: InstalledPlugin
    @ObservedObject private var manager = PluginManager.shared

    var body: some View {
        HStack(spacing: Theme.Spacing.control) {
            PluginStatusDot(plugin: plugin)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(plugin.manifest.name.localized)
                    Text(plugin.manifest.version)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                    if plugin.isDevelopment {
                        Text("开发").font(Theme.Typography.caption).foregroundStyle(.orange)
                    }
                }
                Text(summary)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    private var summary: String {
        if !plugin.isApproved { return String(localized: "未启用 · 需确认权限") }
        if case .failed(let message) = manager.status(of: plugin.id) { return String(localized: "加载失败：\(message)") }
        return plugin.manifest.sources.map { "\($0.name.localized) · \(manager.state(of: $0.id).title)" }.joined(separator: "，")
    }
}

struct PluginStatusDot: View {
    let plugin: InstalledPlugin
    @ObservedObject private var manager = PluginManager.shared

    var body: some View {
        let (color, label): (Color, String) = switch manager.status(of: plugin.id) {
        case .running: (.green, String(localized: "运行中"))
        case .starting: (.yellow, String(localized: "启动中"))
        case .failed: (.red, String(localized: "加载失败"))
        case .stopped: (.gray, String(localized: "未运行"))
        }
        Circle().fill(color).frame(width: 8, height: 8).accessibilityLabel(label)
    }
}

// MARK: - Confirmation

/// Shows what a plugin asks for before it may run: its platforms, network
/// hosts, permissions and signature. Confirming binds to this exact package.
struct PluginApprovalView: View {
    enum Mode { case install(InstalledPlugin.Origin), enable }
    enum Decision { case cancel, install, enable(legacy: [String]) }

    let manifest: PluginManifest
    let digest: String
    let signature: String?
    let pinnedKey: String?
    let replacing: InstalledPlugin?
    let mode: Mode
    let decide: (Decision) -> Void
    @State private var legacy: Set<String> = []

    private var isUpdate: Bool { replacing != nil }
    private var keepsApproval: Bool { replacing?.approvedDigest != nil }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(manifest.name.localized).font(Theme.Typography.sectionTitle)
                            Text([manifest.version, manifest.author].compactMap { $0 }.joined(separator: " · "))
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                            if let description = manifest.description?.localized, !description.isEmpty {
                                Text(description).font(Theme.Typography.caption)
                            }
                        }
                        if let replacing {
                            LabeledContent("更新", value: "\(replacing.manifest.version) → \(manifest.version)")
                        }
                        if case .install(let origin) = mode {
                            Text(origin.title).font(Theme.Typography.caption).foregroundStyle(.secondary)
                        }
                    }

                    Section("提供") {
                        ForEach(manifest.sources, id: \.id) { source in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(source.name.localized)（\(source.id)）")
                                Text(PluginDescriptions.capabilities(source.requires))
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(.secondary)
                                if let notice = source.enableNotice?.localized {
                                    Text(notice).font(Theme.Typography.caption).foregroundStyle(.orange)
                                }
                            }
                        }
                    }

                    Section {
                        ForEach(manifest.permissions ?? [], id: \.self) { permission in
                            Label(PluginDescriptions.permission(permission), systemImage: PluginDescriptions.permissionIcon(permission))
                        }
                        if manifest.allows(permission: "net") {
                            Text(PluginDescriptions.hosts(manifest.hosts ?? []))
                                .font(Theme.Typography.caption)
                                .foregroundStyle((manifest.hosts ?? []).contains("*") ? .orange : .secondary)
                        }
                    } header: {
                        Text("权限")
                    }

                    if let legacyPlatforms = manifest.legacy, !legacyPlatforms.isEmpty {
                        Section {
                            ForEach(legacyPlatforms.keys.sorted(), id: \.self) { platform in
                                Toggle(isOn: Binding(get: { legacy.contains(platform) },
                                                     set: { if $0 { legacy.insert(platform) } else { legacy.remove(platform) } })) {
                                    Text("交给它 \(MusicProvider(rawValue: platform)?.name ?? platform) 已保存的登录")
                                }
                            }
                        } header: {
                            Text("承接旧平台")
                        } footer: {
                            Text("打开后，插件可以读取 Coda 之前保存的该平台登录凭证，免去重新登录。凭证会交给插件的作者编写的代码处理。")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Section {
                        LabeledContent("签名", value: signatureText)
                        Text("SHA-256 \(digest)")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    } footer: {
                        Text("Coda 只确认插件内容与作者首次安装时一致，不代表插件安全或合法。")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .pageFormRows()
            }
            .pageFormStyle()
            .navigationTitle(isUpdate ? "更新插件" : "安装插件")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { decide(.cancel) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(primaryTitle) { decide(.enable(legacy: legacy.sorted())) }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if case .install = mode, !keepsApproval {
                    Button("仅安装，暂不启用") { decide(.install) }
                        .buttonStyle(.borderless)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, Theme.Spacing.component)
                        // A bar of its own: without it the button floats over the list.
                        .background(.bar)
                }
            }
            .onAppear { legacy = Set(replacing?.legacyGrants ?? []) }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 560)
        #endif
    }

    private var primaryTitle: String {
        switch mode {
        case .enable: String(localized: "启用")
        case .install: isUpdate ? String(localized: "更新并启用") : String(localized: "安装并启用")
        }
    }

    private var signatureText: String {
        guard let signature else {
            return pinnedKey == nil ? String(localized: "未签名") : String(localized: "签名缺失")
        }
        let short = String(signature.prefix(12))
        if let pinnedKey { return pinnedKey == signature ? String(localized: "与已安装版本同一作者（\(short)…）") : String(localized: "作者密钥已变化") }
        return String(localized: "已签名，首次记录作者密钥（\(short)…）")
    }
}

enum PluginDescriptions {
    static func permission(_ name: String) -> String {
        switch name {
        case "net": String(localized: "访问网络")
        case "storage": String(localized: "在本机保存数据")
        case "secrets": String(localized: "在钥匙串保存登录凭证")
        case "ui.web": String(localized: "打开网页登录窗口")
        case "files.pick": String(localized: "读取你选择的文件")
        default: name
        }
    }

    static func permissionIcon(_ name: String) -> String {
        switch name {
        case "net": "network"
        case "storage": "internaldrive"
        case "secrets": "key"
        case "ui.web": "globe"
        case "files.pick": "doc"
        default: "questionmark.circle"
        }
    }

    static func hosts(_ hosts: [String]) -> String {
        if hosts.contains("*") { return String(localized: "可访问任意网站") }
        if hosts.isEmpty { return String(localized: "未声明可访问的网站") }
        return String(localized: "可访问：") + hosts.joined(separator: "、")
    }

    static func capabilities(_ ids: [String]) -> String {
        let names: [String: String] = [
            "search@1": String(localized: "搜索"), "songs@1": String(localized: "歌曲信息"),
            "playback.audio@1": String(localized: "播放音源"), "reports@1": String(localized: "听歌上报"),
            "lyrics@1": String(localized: "歌词"), "auth@1": String(localized: "登录"), "library@1": String(localized: "我的音乐"),
            "catalog@1": String(localized: "歌单、专辑与歌手"), "recommendations@1": String(localized: "推荐"),
            "explore@1": String(localized: "发现"), "mutations@1": String(localized: "收藏与编辑"), "covers@1": String(localized: "封面"),
            "coda.home@1": String(localized: "首页"), "coda.charts@1": String(localized: "排行榜"), "coda.browse@1": String(localized: "浏览"),
            "coda.comments@1": String(localized: "评论"), "coda.cloud@1": String(localized: "云盘"), "coda.stats@1": String(localized: "听歌统计"),
            "coda.settingsSync@1": String(localized: "设置同步"),
        ]
        return ids.map { names[$0] ?? $0 }.joined(separator: "、")
    }
}

// MARK: - Detail

struct PluginDetailView: View {
    let pluginID: String
    @ObservedObject var flow: PluginInstallFlow
    @ObservedObject private var manager = PluginManager.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var approving = false
    @State private var confirmsUninstall = false
    @State private var confirmsClear = false

    var body: some View {
        Group {
            if let plugin = manager.plugin(pluginID) {
                form(plugin)
            } else {
                Text("插件已卸载").foregroundStyle(.secondary)
            }
        }
        .navigationTitle(manager.plugin(pluginID)?.manifest.name.localized ?? String(localized: "插件"))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private func form(_ plugin: InstalledPlugin) -> some View {
        Form {
            Group {
                Section {
                    LabeledContent("版本", value: plugin.manifest.version)
                    if let author = plugin.manifest.author { LabeledContent("作者", value: author) }
                    if let description = plugin.manifest.description?.localized, !description.isEmpty {
                        Text(description).font(Theme.Typography.caption)
                    }
                    HStack {
                        PluginStatusDot(plugin: plugin)
                        Text(statusText(plugin))
                        Spacer()
                        if plugin.isApproved {
                            Button("重新启动") { manager.restart(plugin.id) }.buttonStyle(.borderless)
                        }
                    }
                    if !plugin.isApproved {
                        Button {
                            approving = true
                        } label: {
                            Label(plugin.approvedDigest == nil ? "确认权限并启用…" : "插件内容已变化，重新确认…", systemImage: "checkmark.shield")
                        }
                    }
                    if let update = manager.updates[plugin.id] {
                        Button {
                            flow.install(update, from: nil)
                        } label: {
                            Label("更新到 \(update.version)", systemImage: "arrow.down.circle")
                        }
                    }
                }

                Section {
                    ForEach(plugin.manifest.sources, id: \.id) { source in
                        Picker(selection: Binding(get: { manager.state(of: source.id) },
                                                  set: { manager.setState($0, for: source.id) })) {
                            ForEach(PluginSourceState.allCases, id: \.self) { Text($0.title).tag($0) }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(source.name.localized)
                                Text(PluginDescriptions.capabilities(source.requires))
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .disabled(!plugin.isApproved)
                    }
                } header: {
                    Text("平台与音源")
                } footer: {
                    Text("「只用于匹配」：不作为平台显示，只在播放其他平台的歌曲时提供音源和歌词。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }

                Section("权限") {
                    ForEach(plugin.manifest.permissions ?? [], id: \.self) { permission in
                        Label(PluginDescriptions.permission(permission), systemImage: PluginDescriptions.permissionIcon(permission))
                    }
                    if plugin.manifest.allows(permission: "net") {
                        Text(PluginDescriptions.hosts(plugin.manifest.hosts ?? []))
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                    if !plugin.legacyGrants.isEmpty {
                        Text("已承接旧平台登录：\(plugin.legacyGrants.map { MusicProvider(rawValue: $0)?.name ?? $0 }.joined(separator: "、"))")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("来源") {
                    Text(plugin.origin.title).font(Theme.Typography.caption)
                    LabeledContent("签名", value: signatureText(plugin))
                    Text("SHA-256 \(plugin.digest)")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    if let repository = plugin.manifest.repository, let url = URL(string: repository) {
                        Button("项目主页") { openURL(url) }
                    }
                    if let bugs = plugin.manifest.bugs, let url = URL(string: bugs) {
                        Button("反馈问题") { openURL(url) }
                    }
                }

                PluginLogSection(pluginID: plugin.id)

                Section {
                    Button("清除插件数据") { confirmsClear = true }
                    if !plugin.isDevelopment {
                        Button("卸载插件", role: .destructive) { confirmsUninstall = true }
                            .foregroundStyle(.red)
                    }
                } footer: {
                    Text("清除数据会删除插件保存的设置、Cookie 和钥匙串凭证，不影响 Coda 之前保存的平台登录。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .pageFormRows()
        }
        .pageFormStyle()
        .sheet(isPresented: $approving) {
            PluginApprovalView(manifest: plugin.manifest, digest: plugin.digest, signature: plugin.signedBy,
                               pinnedKey: plugin.pinnedKey, replacing: nil, mode: .enable) { decision in
                approving = false
                if case .enable(let legacy) = decision { manager.approve(plugin.id, legacy: legacy) }
            }
        }
        .confirmationDialog("卸载「\(plugin.manifest.name.localized)」？", isPresented: $confirmsUninstall, titleVisibility: .visible) {
            Button("卸载", role: .destructive) {
                manager.uninstall(plugin.id)
                RunLog.info(.plugin, "已卸载插件 \(plugin.manifest.name.localized)")
                dismiss()
            }
        } message: {
            Text("插件提供的平台将不再可用，已保存的账号和歌单记录会保留，重新安装后可继续使用。")
        }
        .confirmationDialog("清除「\(plugin.manifest.name.localized)」的数据？", isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("清除", role: .destructive) { manager.clearData(plugin.id) }
        }
    }

    private func statusText(_ plugin: InstalledPlugin) -> String {
        guard plugin.isApproved else { return String(localized: "未启用") }
        return switch manager.status(of: plugin.id) {
        case .running: String(localized: "运行中")
        case .starting: String(localized: "启动中…")
        case .stopped: String(localized: "未运行")
        case .failed(let message): String(localized: "加载失败：\(message)")
        }
    }

    private func signatureText(_ plugin: InstalledPlugin) -> String {
        switch plugin.signatureState {
        case .unsigned: String(localized: "未签名")
        case .pinned: String(localized: "已签名（\(String((plugin.signedBy ?? "").prefix(12)))…）")
        case .mismatch: String(localized: "签名与首次安装不符")
        }
    }
}

// MARK: - Indexes

/// User-added plugin indexes: JSON lists of plugins at an https address.
struct PluginIndexesView: View {
    @ObservedObject var flow: PluginInstallFlow
    @ObservedObject private var manager = PluginManager.shared
    @State private var showsAdd = false
    @State private var address = ""
    @State private var error: String?
    @State private var isAdding = false

    var body: some View {
        Form {
            Group {
                if manager.indexes.isEmpty {
                    Section {
                        Text("尚未添加插件源").foregroundStyle(.secondary)
                    }
                }
                ForEach(manager.indexes) { index in
                    Section {
                        ForEach(index.entries) { entry in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(entry.name) \(entry.version)")
                                    if let description = entry.description {
                                        Text(description).font(Theme.Typography.caption).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                }
                                Spacer()
                                Button(buttonTitle(entry)) { flow.install(entry, from: index) }
                                    .buttonStyle(.borderless)
                                    .disabled(flow.isWorking || manager.plugin(entry.id)?.manifest.version == entry.version)
                            }
                        }
                    } header: {
                        HStack {
                            Text(index.name)
                            Spacer()
                            Button("移除") { manager.removeIndex(index.url) }
                                .buttonStyle(.borderless)
                                .font(Theme.Typography.caption)
                        }
                    } footer: {
                        Text(index.url).font(Theme.Typography.caption).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Button {
                        address = ""
                        showsAdd = true
                    } label: {
                        Label("添加插件源…", systemImage: "plus")
                    }
                    if isAdding { ProgressView() }
                }
            }
            .pageFormRows()
        }
        .pageFormStyle()
        .navigationTitle("插件源")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .refreshable { await manager.refreshIndexes() }
        .alert("添加插件源", isPresented: $showsAdd) {
            TextField("https://…/index.json", text: $address)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
                .autocorrectionDisabled()
            Button("取消", role: .cancel) {}
            Button("添加") {
                let value = address
                isAdding = true
                Task {
                    defer { isAdding = false }
                    do { try await manager.addIndex(value) } catch { self.error = error.localizedDescription }
                }
            }
        }
        .alert("无法添加插件源", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
        .modifier(PluginInstallPresenter(flow: flow))
    }

    private func buttonTitle(_ entry: PluginIndex.Entry) -> String {
        guard let installed = manager.plugin(entry.id) else { return String(localized: "安装") }
        return installed.manifest.version == entry.version ? String(localized: "已安装") : String(localized: "更新")
    }
}

/// The Settings row that opens the plugin page.
struct PluginsSettingsLink: View {
    @ObservedObject private var manager = PluginManager.shared

    var body: some View {
        SettingsPageLink(page: .plugins, title: "插件", systemImage: "puzzlepiece.extension") {
            if !manager.plugins.isEmpty {
                Text("\(manager.plugins.count)")
            }
            if !manager.updates.isEmpty {
                Circle().fill(.red).frame(width: 8, height: 8)
            }
        }
    }
}

private struct PluginLogSection: View {
    let pluginID: String
    @ObservedObject private var logStore = PluginManager.LogStore.shared

    var body: some View {
        Section("日志") {
            let entries = logStore.entriesByPlugin[pluginID] ?? []
            if entries.isEmpty {
                Text("暂无记录").foregroundStyle(.secondary)
            }
            ForEach(entries.suffix(30).reversed()) { entry in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(entry.date.formatted(date: .omitted, time: .standard)) \(entry.level)")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(entry.level == "error" ? .red : entry.level == "warn" ? .orange : .secondary)
                    Text(entry.message)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(6)
                }
            }
        }
    }
}

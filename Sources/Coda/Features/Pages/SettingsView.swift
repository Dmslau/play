import SwiftUI

/// A second-level settings page. Pushed as `Destination.settings(_:)` on every
/// platform: the main column's stack on Mac and iPad, the sheet's own on iPhone.
enum SettingsPage: Hashable {
    /// Theme and device behavior on iOS; theme and desktop lyrics on Mac.
    case general
    #if os(macOS)
    case shortcuts
    #endif
    case autoMix
    case customSources
    case plugins
    case spotifyWeb
    case storage
    case sync
    case runLog
    case about
    case licenses
}

/// The settings root: account management in place, everything else one level down.
struct SettingsView: View {
    @StateObject private var accountsPresentation = MusicAccountsPresentation()
    #if os(iOS)
    /// Edit mode for the Form, read by the account cards.
    @State private var editMode: EditMode = .inactive
    #endif

    var body: some View {
        // The login sheet hangs off this plain container, not the Form: a sheet on
        // the Form is rebuilt when iOS snapshots the app on the way to the
        // background, which reset a QR login the user was scanning elsewhere.
        VStack(spacing: 0) {
            settingsForm
                .accessibilityIdentifier("settingsForm")
        }
        .modifier(MusicAccountsPresenter(presentation: accountsPresentation))
    }

    private var settingsForm: some View {
        SettingsPageForm {
            MusicAccountsSection(presentation: accountsPresentation)

            Section {
                #if os(macOS)
                SettingsPageLink(page: .general, title: "外观", systemImage: "paintbrush")
                SettingsPageLink(page: .shortcuts, title: "快捷键", systemImage: "keyboard")
                #else
                SettingsPageLink(page: .general, title: "通用", systemImage: "gearshape")
                #endif
                AutoMixSettingsLink()
            }

            Section {
                SettingsPageLink(page: .customSources, title: "自定义源管理", systemImage: "waveform.badge.plus")
                PluginsSettingsLink()
                SettingsPageLink(page: .spotifyWeb, title: "Spotify 网页播放", systemImage: "music.note")
            }

            Section {
                SettingsPageLink(page: .storage, title: "存储空间", systemImage: "internaldrive")
                SyncSettingsLink()
            }

            Section {
                SettingsPageLink(page: .runLog, title: "运行日志", systemImage: "list.bullet.rectangle")
                SettingsPageLink(page: .about, title: "关于", systemImage: "info.circle")
            }
        }
        #if os(iOS)
        .environment(\.editMode, $editMode)
        #endif
        // Leaving settings ends any reordering.
        .onDisappear { SettingsReordering.shared.target = nil }
    }
}

/// The page behind `Destination.settings(_:)`.
struct SettingsPageView: View {
    let page: SettingsPage

    var body: some View {
        switch page {
        case .general: GeneralSettingsPage()
        #if os(macOS)
        case .shortcuts: ShortcutSettingsView()
        #endif
        case .autoMix: AutoMixSettingsPage()
        case .customSources: CustomSourcesSettingsPage()
        case .plugins: PluginsView()
        case .spotifyWeb: SpotifyWebSettingsPage()
        case .storage: StorageSettingsPage()
        case .sync: SyncSettingsPage()
        case .runLog: RunLogView()
        case .about: AboutSettingsPage()
        case .licenses: OpenSourceLicensesView()
        }
    }
}

// MARK: - Spotify 网页播放

/// Spotify 免费账号的音频走 FairPlay，插件只给元数据；这一路的声音由内置网页播放器出，
/// 这里负责登录和查看状态。
private struct SpotifyWebSettingsPage: View {
    @ObservedObject private var spotify = SpotifyWebPlayer.shared
    @ObservedObject private var playback = PlayerService.shared

    var body: some View {
        SettingsPageForm {
            Section {
                LabeledContent("网页登录") {
                    Text(spotify.isLoggedIn ? "已登录" : "未登录")
                }
                if playback.isSpotifyWebPlayback, let track = playback.currentTrack {
                    LabeledContent("正在播放") {
                        Text("\(track.name) — \(track.artistNames)")
                            .lineLimit(2)
                    }
                }
                if !spotify.state.title.isEmpty {
                    LabeledContent("网页曲目") {
                        Text("\(spotify.state.title) — \(spotify.state.artist)")
                            .lineLimit(2)
                    }
                }
            } header: {
                Text("Spotify")
            } footer: {
                Text("Spotify 免费账号的音频受 FairPlay 保护，没法交给原生播放器：Spotify 平台里的歌由内置网页播放器（open.spotify.com）出声，搜索、歌单、歌词仍由 Spotify 插件提供。首次使用先点「打开 Spotify 网页」登录，登录一次后一直有效。网页的声音不经过均衡器、AutoMix 和下载。桌面版网页有完整底栏（播放/暂停、切歌、进度条），手机版只有曲目页的播放键。")
            }

            Section {
                Picker("网页版本", selection: Binding(
                    get: { spotify.uaMode },
                    set: { spotify.setUAMode($0) }
                )) {
                    ForEach(SpotifyWebPlayer.UAMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                Button {
                    spotify.present()
                } label: {
                    Label("打开 Spotify 网页", systemImage: "safari")
                }
                Button {
                    spotify.reload()
                } label: {
                    Label("重新加载网页", systemImage: "arrow.clockwise")
                }
            }

            Section("状态") {
                Text(spotify.statusLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(spotify.lastAction.isEmpty ? "—" : spotify.lastAction)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                Button {
                    spotify.probe()
                } label: {
                    Label("刷新网页状态", systemImage: "info.circle")
                }
            }

            Section("最近记录") {
                if spotify.eventLog.isEmpty {
                    Text("—")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(spotify.eventLog.indices, id: \.self) { index in
                        Text(spotify.eventLog[index])
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .settingsPageTitle("Spotify 网页播放")
        .onAppear { spotify.prepare() }
    }
}

// MARK: - Root rows

/// A root row that opens a settings page, with an optional state on the trailing side.
struct SettingsPageLink<Status: View>: View {
    let page: SettingsPage
    let title: LocalizedStringKey
    let systemImage: String
    @ViewBuilder var status: Status

    var body: some View {
        NavigationLink(value: Destination.settings(page)) {
            HStack {
                Label(title, systemImage: systemImage)
                Spacer()
                status.foregroundStyle(.secondary)
            }
        }
        .pageFormNavigationRow()
    }
}

extension SettingsPageLink where Status == EmptyView {
    init(page: SettingsPage, title: LocalizedStringKey, systemImage: String) {
        self.init(page: page, title: title, systemImage: systemImage) { EmptyView() }
    }
}

private struct AutoMixSettingsLink: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        SettingsPageLink(page: .autoMix, title: "AutoMix", systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
            Text(settings.automixEnabled ? "已开启" : "已关闭")
        }
    }
}

/// Flags a sync problem, or plugins waiting for approval, that only the page itself can resolve.
private struct SyncSettingsLink: View {
    @ObservedObject private var sync = SyncService.shared
    @ObservedObject private var plugins = PluginManager.shared

    var body: some View {
        SettingsPageLink(page: .sync, title: "iCloud 同步", systemImage: "icloud") {
            if sync.errorMessage != nil || (sync.connected && !plugins.pluginsAwaitingApproval.isEmpty) {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityLabel("需要处理")
            }
            Text(sync.enabled ? "已开启" : "已关闭")
        }
    }
}

// MARK: - Pages

/// The grouped form shared by the settings root and its pages.
private struct SettingsPageForm<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        Form {
            Group { content }
                .pageFormRows()
        }
        .pageFormStyle()
        .nativeTabBarScrolling()
    }
}

/// Names a page above its first section on Mac, where the window hides the
/// navigation title; iOS already shows it in the navigation bar.
struct SettingsPageHeader: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) { self.title = title }

    var body: some View {
        #if os(macOS)
        Text(title)
        #endif
    }
}

private extension View {
    func settingsPageTitle(_ title: LocalizedStringKey) -> some View {
        navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
    }
}

private struct GeneralSettingsPage: View {
    @EnvironmentObject private var settings: SettingsManager

    var body: some View {
        #if os(macOS)
        SettingsPageForm {
            Section("外观") {
                themePicker
            }
            Section {
                Toggle("桌面歌词", isOn: $settings.showDesktopLyrics)
                if settings.showDesktopLyrics {
                    Toggle("桌面歌词水平居中", isOn: $settings.desktopLyricsCentered)
                }
            } footer: {
                Text("在屏幕上悬浮显示当前歌词，可拖动调整位置")
            }
        }
        .settingsPageTitle("外观")
        #else
        SettingsPageForm {
            Section { themePicker }
            Section {
                toggle("播放页常亮", detail: "停留在播放页时屏幕不会自动锁定", isOn: $settings.keepNowPlayingAwake)
                toggle("允许与其他应用同时播放", detail: "锁屏、控制中心与车载将不显示播放的歌曲", isOn: $settings.mixWithOtherApps)
                if UIDevice.current.userInterfaceIdiom == .phone {
                    toggle("摇一摇切换横竖屏", detail: "开启系统竖排方向锁定时也可切换", isOn: $settings.shakeToRotate)
                }
            }
            if UIDevice.current.userInterfaceIdiom == .phone {
                Section {
                    toggle("动态封面", detail: "用歌名、歌手与专辑名在 Apple Music 网页匹配动态封面，在播放页大封面中全屏显示", isOn: $settings.motionCoverEnabled)
                    toggle("强制锁屏全屏封面", detail: "把当前歌曲的方形封面上下用模糊渐变补成竖图，在锁屏上全屏显示；不看系统「减弱动态效果」", isOn: $settings.forceFullScreenLockArtworkEnabled)
                } header: {
                    Text("实验性功能")
                } footer: {
                    Text("每张专辑的视频约 10 MB，仅下载一次，低数据模式下不下载。匹配不到时显示静态封面。「强制锁屏全屏封面」不下载视频，只取歌曲现有的封面图上下模糊延伸，需要 iOS 26 及以上。")
                }
            }
            Section {
                toggle("关闭歌词页无操作3s后隐藏UI", detail: "开启后播放控件常显，点击歌词空白也不再切换显示", isOn: $settings.disablesLyricsUIAutoHide)
            } footer: {
                Text("关掉这个开关即恢复默认：停留在歌词页且正在播放时，3 秒无操作自动隐藏播放控件")
            }
        }
        .settingsPageTitle("通用")
        #endif
    }

    private var themePicker: some View {
        Picker("主题", selection: $settings.appearance) {
            ForEach(AppAppearance.allCases) { appearance in
                Text(appearance.displayName).tag(appearance)
            }
        }
    }

    #if os(iOS)
    private func toggle(_ title: LocalizedStringKey, detail: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                Text(title)
                Text(detail)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel(title)
        .accessibilityHint(detail)
    }
    #endif
}

private struct AutoMixSettingsPage: View {
    var body: some View {
        SettingsPageForm { AutoMixSettingsSection() }
            .settingsPageTitle("AutoMix")
    }
}

private struct CustomSourcesSettingsPage: View {
    @StateObject private var presentation = CustomSourcesPresentation()
    @StateObject private var fileImporter = FilePicker()

    var body: some View {
        // Alerts hang off the container, not the Form, so they survive List updates.
        VStack(spacing: 0) {
            SettingsPageForm {
                CustomSourcesSection(presentation: presentation)
                GitHubRepoSubscriptionSection(presentation: presentation)
            }
            .filePickerHost(fileImporter)
        }
        .modifier(CustomSourcesPresenter(presentation: presentation))
        .settingsPageTitle("自定义源管理")
    }
}

/// 已订阅的 GitHub 音源仓库：更新时把每个仓库里全部 `.js` 文件作为音源导入。
private struct GitHubRepoSubscriptionSection: View {
    @ObservedObject private var store = CustomSourceStore.shared
    @ObservedObject var presentation: CustomSourcesPresentation
    @State private var isUpdating = false
    @State private var isEditingToken = false
    @State private var tokenDraft = ""

    var body: some View {
        Section {
            ForEach(store.subscribedGitHubRepoURLs, id: \.self) { address in
                row(address)
            }
            .onDelete { offsets in
                offsets.map { store.subscribedGitHubRepoURLs[$0] }.forEach { store.toggleRepoSubscription($0) }
            }

            Button {
                presentation.repoLink = ""
                presentation.showsRepoPrompt = true
            } label: {
                Label("添加 GitHub 仓库", systemImage: "link.badge.plus")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .modifier(AccountActionStyle())
            .disabled(isUpdating)

            Button {
                guard !isUpdating else { return }
                isUpdating = true
                Task {
                    await store.updateNow()
                    isUpdating = false
                }
            } label: {
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text(isUpdating ? "正在更新音源…" : "立即更新音源")
                    Text("从所有已订阅的 GitHub 仓库重新拉取最新脚本")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .modifier(AccountActionStyle())
            .disabled(isUpdating || store.subscribedGitHubRepoURLs.isEmpty)

            if let lastUpdateDate = store.lastUpdateDate {
                HStack {
                    Text("上次更新")
                    Spacer()
                    Text(lastUpdateDate.formatted(date: .abbreviated, time: .shortened))
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let lastUpdateResult = store.lastUpdateResult {
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text("上次更新结果")
                    Text(lastUpdateResult)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }

            // 开启后每次更新都会先清空本机全部音源，再只按已启用的仓库重新导入。
            Toggle("更新时清空并覆盖全部音源", isOn: Binding(
                get: { store.forceReplaceOnRepoUpdate },
                set: { store.forceReplaceOnRepoUpdate = $0 }
            ))

            // 默认走匿名请求；开启后才需要填令牌。
            Toggle("使用 GitHub 访问令牌", isOn: Binding(
                get: { store.gitHubTokenEnabled },
                set: { enabled in
                    store.setGitHubTokenEnabled(enabled)
                    if !enabled { isEditingToken = false; tokenDraft = "" }
                }
            ))

            if store.gitHubTokenEnabled {
                if store.hasGitHubToken && !isEditingToken {
                    HStack {
                        Text("令牌")
                        Spacer()
                        Text(store.maskedGitHubToken)
                            .font(Theme.Typography.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Button("更换令牌") {
                        tokenDraft = ""
                        isEditingToken = true
                    }
                    .modifier(AccountActionStyle())
                    Button("清除令牌", role: .destructive) {
                        store.saveGitHubToken("")
                        tokenDraft = ""
                        isEditingToken = false
                    }
                } else {
                    SecureField("粘贴 GitHub 访问令牌（ghp_…）", text: $tokenDraft)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                    Button("保存令牌") {
                        store.saveGitHubToken(tokenDraft)
                        tokenDraft = ""
                        isEditingToken = false
                    }
                    .modifier(AccountActionStyle())
                    .disabled(tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if store.hasGitHubToken {
                        Button("取消") {
                            tokenDraft = ""
                            isEditingToken = false
                        }
                        .modifier(AccountActionStyle())
                    }
                }
            }
        } header: {
            SettingsPageHeader("GitHub 音源仓库订阅")
        } footer: {
            Text("输入一个公开的 GitHub 仓库链接进行订阅。订阅后只保存链接，不会立刻导入；点「立即更新音源」时才会把仓库里全部 .js 音源文件拉取并导入，之后每天启动时自动更新一次。默认使用匿名请求，GitHub 按出口 IP 每小时只允许 60 次，多人共用网络时很容易被限流；更新被限流时可以先切换网络节点重试，或者开启并使用访问令牌（按账号每小时 5000 次）。令牌只保存在本机钥匙串里。开启「更新时清空并覆盖全部音源」后，每次更新（含启动时的自动更新）会先删除本机全部音源（包括手动添加的），再只按已启用的仓库重新导入；只要有任一仓库取不到文件列表，本次就不会删除任何音源。")
        }
    }

    /// 仓库名作标题、完整链接作副标题，右侧开关控制这个仓库是否参与自动更新。
    private func row(_ address: String) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            VStack(alignment: .leading, spacing: 2) {
                Text(URL(string: address)?.lastPathComponent ?? address)
                Text(address)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Toggle(isOn: Binding(get: { store.isRepoEnabled(address) },
                                 set: { store.setRepoEnabled(address, enabled: $0) })) {}
                .labelsHidden()
                .accessibilityLabel("自动更新 \(URL(string: address)?.lastPathComponent ?? address)")
        }
        .contextMenu {
            Button(role: .destructive) {
                store.toggleRepoSubscription(address)
            } label: {
                Label("取消订阅", systemImage: "trash")
            }
        }
    }
}

private struct StorageSettingsPage: View {
    @StateObject private var model = StorageSpaceModel()
    @State private var pendingDeletion: StorageItem?
    @State private var automaticLimitMB: Int?
    @Environment(\.openDestination) private var openDestination

    var body: some View {
        SettingsPageForm {
            // On iPhone the sheet's openDestination closes settings first.
            StorageSpaceSections(model: model, pendingDeletion: $pendingDeletion,
                                 automaticLimitMB: automaticLimitMB) {
                openDestination(.downloaded)
            }
        }
        .storageSpaceHost(model: model, pendingDeletion: $pendingDeletion, automaticLimitMB: $automaticLimitMB)
        .settingsPageTitle("存储空间")
    }
}

private struct SyncSettingsPage: View {
    @StateObject private var fileImporter = FilePicker()

    var body: some View {
        SettingsPageForm { SyncSettingsSection() }
            .filePickerHost(fileImporter)
            .settingsPageTitle("iCloud 同步")
    }
}

private struct AboutSettingsPage: View {
    @State private var showsDisclaimer = false

    var body: some View {
        SettingsPageForm { AboutSections(showsDisclaimer: $showsDisclaimer) }
            .sheet(isPresented: $showsDisclaimer) { DisclaimerView() }
            .settingsPageTitle("关于")
    }
}

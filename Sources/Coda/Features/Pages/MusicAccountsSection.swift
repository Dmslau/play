import SwiftUI

/// Presentation state for the account section. Sheets, alerts and dialogs are
/// hosted on the settings Form (see `MusicAccountsPresenter`): on iOS a
/// presentation attached to a Section/row is torn down when the List re-renders.
@MainActor
final class MusicAccountsPresentation: ObservableObject {
    @Published var addingProvider: MusicProvider?
    @Published var errorMessage: String? {
        didSet { if let errorMessage { RunLog.error(.account, "账号操作失败：\(errorMessage)") } }
    }
    @Published var pendingRemoval: MusicAccount?
}

/// Which settings section is being reordered (only the accounts now; custom
/// sources sort themselves, enabled first).
@MainActor
final class SettingsReordering: ObservableObject {
    enum Target { case accounts }
    static let shared = SettingsReordering()
    @Published var target: Target?
}

struct MusicAccountsSection: View {
    @ObservedObject private var manager = MusicAccountManager.shared
    @ObservedObject private var aggregate = AggregateMode.shared
    @ObservedObject var presentation: MusicAccountsPresentation
    @ObservedObject private var reordering = SettingsReordering.shared
    #if os(iOS)
    /// The settings Form's edit mode: while active, List shows its native reorder grips.
    @Environment(\.editMode) private var editMode
    private var isReordering: Bool { editMode?.wrappedValue.isEditing == true && reordering.target == .accounts }
    /// iOS reorders in place: holding a card lifts it (and shows its menu), dragging moves it.
    /// Only while another section owns the edit mode are the cards held still.
    private var canMoveCards: Bool { editMode?.wrappedValue.isEditing != true }
    #else
    private var isReordering: Bool { reordering.target == .accounts }
    private var canMoveCards: Bool { isReordering }
    #endif
    @State private var dragging: String?
    /// The card's index when the current drag began.
    @State private var dragStart: Int?

    /// One card plus the gap below it: how far a drag moves a card one place.
    private static let rowStep: CGFloat = 70

    var body: some View {
        cardsSection
        // The actions get their own grouped block, so it has rounded corners on
        // every side instead of starting flush under the last card.
        if !isReordering || manager.isSwitching { actionsSection }
    }

    /// Cards fill the row's width so their edges line up with the action rows below.
    private static var cardInsets: EdgeInsets {
        #if os(iOS)
        EdgeInsets(top: 5, leading: 0, bottom: 5, trailing: 0)
        #else
        EdgeInsets(top: 5, leading: 12, bottom: 5, trailing: 12)
        #endif
    }

    private var cardsSection: some View {
        Section {
            // One row per card, so each card has its own menu and reorder grip.
            ForEach(AccountCardEntry.all) { entry in
                card(entry)
                    .listRowInsets(Self.cardInsets)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .moveDisabled(!canMoveCards)
                    .deleteDisabled(true)
                    .disabled(manager.isSwitching)
            }
            #if os(iOS)
            .onMove { offsets, destination in
                var entries = AccountCardEntry.all
                entries.move(fromOffsets: offsets, toOffset: destination)
                aggregate.setOrder(Self.platformOrder(of: entries))
                Task { await aggregate.adoptBase() }
            }
            #endif
        } header: {
            HStack {
                Text("账号管理")
                Spacer()
                #if os(macOS)
                Button(isReordering ? "完成" : "排序") { setReordering(!isReordering) }
                    .font(Theme.Typography.caption.weight(.semibold))
                    .textCase(nil)
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("musicAccountsReorder")
                #endif
            }
        } footer: {
            if isReordering { Text("拖动调整平台顺序，同一平台的账号一起移动。") }
        }
        .task(id: "\(manager.currentID ?? "guest")|\(manager.accounts.map { "\($0.id):\($0.credentials.hashValue)" }.sorted().joined(separator: "|"))") {
            do { try manager.rememberCurrent() } catch { presentation.errorMessage = error.localizedDescription }
            await manager.refreshMemberships()
        }
    }

    private var actionsSection: some View {
        Section {
            if !isReordering {
                Button {
                    // Scanning adds the account to the list; the enabled ones stay as they are.
                    // The sheet switches platforms itself; start on the first one not signed in yet.
                    let signedIn = Set(manager.accounts.map(\.provider))
                    presentation.addingProvider = aggregate.order.first { !signedIn.contains($0) } ?? aggregate.order.first ?? .netease
                } label: {
                    actionLabel("登录账号", systemImage: "person.badge.plus")
                }
                .modifier(AccountActionStyle())
                .disabled(manager.isSwitching)
                Button {
                    do {
                        Platform.copyToPasteboard(string: try manager.exportLoginData())
                        ToastCenter.shared.show("登录数据已复制到剪贴板")
                    } catch { presentation.errorMessage = error.localizedDescription }
                } label: {
                    actionLabel("导出登录数据到剪贴板", systemImage: "square.and.arrow.up")
                }
                .modifier(AccountActionStyle())
                .disabled(manager.isSwitching)
                Button {
                    do {
                        let count = try manager.importLoginData(Platform.pasteboardString ?? "")
                        Task {
                            if !AccountStore.shared.hasAuthCookie { await aggregate.adoptBase() }
                            await aggregate.refresh(force: true)
                        }
                        ToastCenter.shared.show(count > 0 ? "已导入 \(count) 个账号，可在列表中启用" : "当前账号已登录，无需重复导入")
                    } catch { presentation.errorMessage = error.localizedDescription }
                } label: {
                    actionLabel("从剪贴板导入登录数据", systemImage: "square.and.arrow.down")
                }
                .modifier(AccountActionStyle())
                .disabled(manager.isSwitching)
            }
            if manager.isSwitching { ProgressView("正在更新账号…") }
        }
    }

    private func setReordering(_ on: Bool) {
        withAnimation {
            reordering.target = on ? .accounts : nil
            #if os(iOS)
            editMode?.wrappedValue = on ? .active : .inactive
            #endif
        }
        if !on { Task { await aggregate.adoptBase() } }
    }

    /// A platform's accounts move together: each platform takes the place of its first card.
    static func platformOrder(of entries: [AccountCardEntry]) -> [MusicProvider] {
        var order: [MusicProvider] = []
        for provider in entries.map(\.provider) where !order.contains(provider) { order.append(provider) }
        return order
    }

    @ViewBuilder
    private func card(_ entry: AccountCardEntry) -> some View {
        switch entry {
        case .account(let item): accountCard(item, entry: entry)
        case .guest(let provider): guestCard(provider, entry: entry)
        }
    }

    private func accountCard(_ item: MusicAccount, entry: AccountCardEntry) -> some View {
        let isOn = aggregate.isUsing(item)
        let identity = AccountCardIdentity(item)
        return cardButton(identity, isOn: isOn, entry: entry) { toggle(item) }
            .contextMenu(isReordering ? nil : ContextMenu {
                Button(isOn ? "关闭账号" : "启用账号", systemImage: isOn ? "minus" : "checkmark") { toggle(item) }
                moveButtons(item.provider)
                Button("移除账号", systemImage: "minus.circle", role: .destructive) { presentation.pendingRemoval = item }
            })
            .accessibilityValue(isOn ? "已启用" : "已关闭")
            .accessibilityHint(isReordering ? "使用操作调整顺序" : isOn ? "轻点关闭此账号" : "轻点启用此账号")
            .accessibilityAction(named: "移除账号") { presentation.pendingRemoval = item }
    }

    /// A card for a platform with no account: tapping it switches guest browsing on or off.
    private func guestCard(_ provider: MusicProvider, entry: AccountCardEntry) -> some View {
        let isOn = aggregate.isUsingGuest(provider)
        return cardButton(.guest(provider), isOn: isOn, entry: entry) { aggregate.toggleGuest(provider) }
            .contextMenu(isReordering ? nil : ContextMenu {
                Button(isOn ? "关闭平台" : "启用平台", systemImage: isOn ? "minus" : "checkmark") { aggregate.toggleGuest(provider) }
                Button("登录\(provider.name)", systemImage: "person.badge.plus") { presentation.addingProvider = provider }
                moveButtons(provider)
            })
            .accessibilityValue(isOn ? "已启用" : "已关闭")
            .accessibilityHint(isReordering ? "使用操作调整顺序" : isOn ? "轻点关闭此平台" : "轻点以游客身份启用此平台")
            .accessibilityAction(named: "登录\(provider.name)") { presentation.addingProvider = provider }
    }

    /// While reordering, a tap does nothing and a drag anywhere on the card moves it.
    private func cardButton(_ identity: AccountCardIdentity, isOn: Bool, entry: AccountCardEntry,
                            action: @escaping () -> Void) -> some View {
        Button { if !isReordering { action() } } label: {
            SwitcherCard(identity: identity, isOn: isOn, isReordering: showsOwnGrip)
        }
        .buttonStyle(SwitcherCardButtonStyle())
        .opacity(dragging == entry.id ? 0.8 : 1)
        .scaleEffect(dragging == entry.id ? 1.02 : 1)
        .zIndex(dragging == entry.id ? 1 : 0)
        #if os(macOS)
        .highPriorityGesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { value in reorder(entry, by: value.translation.height) }
                .onEnded { _ in
                    dragging = nil
                    dragStart = nil
                },
            including: isReordering ? .all : .subviews
        )
        #endif
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(identity.accessibilityText)
        .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : [.isButton])
        .accessibilityAction(named: "上移") { move(entry.provider, by: -1) }
        .accessibilityAction(named: "下移") { move(entry.provider, by: 1) }
    }

    @ViewBuilder
    private func moveButtons(_ provider: MusicProvider) -> some View {
        if let index = aggregate.order.firstIndex(of: provider) {
            if index > 0 {
                Button("上移", systemImage: "arrow.up") { move(provider, by: -1) }
            }
            if index < aggregate.order.count - 1 {
                Button("下移", systemImage: "arrow.down") { move(provider, by: 1) }
            }
        }
    }

    private func move(_ provider: MusicProvider, by offset: Int) {
        guard let index = aggregate.order.firstIndex(of: provider) else { return }
        let target = min(max(index + offset, 0), aggregate.order.count - 1)
        guard target != index else { return }
        var order = aggregate.order
        order.swapAt(index, target)
        withAnimation(.easeInOut(duration: 0.2)) { aggregate.setOrder(order) }
        if !isReordering { Task { await aggregate.adoptBase() } }
    }

    /// Moves the card one place per card height dragged, counted from where
    /// the drag began; a platform's accounts move together.
    private func reorder(_ entry: AccountCardEntry, by translation: CGFloat) {
        var entries = AccountCardEntry.all
        guard let current = entries.firstIndex(of: entry) else { return }
        if dragging != entry.id || dragStart == nil {
            dragging = entry.id
            dragStart = current
        }
        guard let start = dragStart else { return }
        let target = min(max(start + Int((translation / Self.rowStep).rounded()), 0), entries.count - 1)
        guard target != current else { return }
        let moved = entries.remove(at: current)
        entries.insert(moved, at: target)
        withAnimation(.easeInOut(duration: 0.15)) { aggregate.setOrder(Self.platformOrder(of: entries)) }
    }

    /// macOS has no List edit mode: the card shows its own grip and the whole card drags.
    private var showsOwnGrip: Bool {
        #if os(macOS)
        isReordering
        #else
        false
        #endif
    }

    private func toggle(_ item: MusicAccount) {
        Task { await perform { try await aggregate.toggle(item) } }
    }

    /// The label spans the row so the whole row, not just its text, is tappable.
    private func actionLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }

    private func perform(_ action: () async throws -> Void) async {
        do { try await action() } catch { presentation.errorMessage = error.localizedDescription }
    }
}

/// Whether the saved login still works on its platform: green valid, red expired,
/// gray while checking or when the platform cannot tell.
struct AccountValidityBadge: View {
    let status: MusicAccountValidity

    var body: some View {
        StatusDot(color: color, isChecking: status == .checking, help: status.rawValue,
                  accessibilityLabel: "登录状态：\(status.rawValue)")
    }

    private var color: Color {
        switch status {
        case .valid: return .green
        case .invalid: return .red
        case .checking, .unknown: return .gray
        }
    }
}

/// An 8 pt status dot that breathes while a check runs.
struct StatusDot: View {
    let color: Color
    var isChecking = false
    let help: String
    let accessibilityLabel: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // The timeline is paused unless the dot is breathing.
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !isPulsing)) { context in
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
                .opacity(opacity(at: context.date))
        }
        .frame(width: 8, height: 8)
        .animation(.easeInOut(duration: 0.25), value: color)
        .animation(.easeInOut(duration: 0.25), value: isChecking)
        .help(help)
        .accessibilityElement()
        .accessibilityLabel(accessibilityLabel)
    }

    private var isPulsing: Bool { isChecking && !reduceMotion }

    private func opacity(at date: Date) -> Double {
        guard isChecking else { return 1 }
        guard isPulsing else { return 0.5 }
        let phase = (sin(date.timeIntervalSinceReferenceDate * .pi / 0.75) + 1) / 2
        return 0.25 + 0.55 * phase
    }
}

/// macOS Forms draw Buttons bordered with their own icon metrics; render all account actions through one button style
/// and one label layout so icons share a column and titles line up.
struct AccountActionStyle: ViewModifier {
    func body(content: Content) -> some View {
        #if os(macOS)
        content
        .buttonStyle(.plain)
        .labelStyle(AccountActionLabelStyle())
        .foregroundStyle(Theme.accent)
        .tint(Theme.accent)
        #else
        content
        #endif
    }
}

#if os(macOS)
private struct AccountActionLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon
                .frame(width: 20, alignment: .center)
            configuration.title
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }
}
#endif

/// Apply to the settings Form, not to a Section, so presentations survive List updates.
struct MusicAccountsPresenter: ViewModifier {
    @ObservedObject var presentation: MusicAccountsPresentation
    @ObservedObject private var manager = MusicAccountManager.shared

    func body(content: Content) -> some View {
        content
            .loginSheet(adding: $presentation.addingProvider)
            .alert("账号操作失败", isPresented: Binding(get: { presentation.errorMessage != nil }, set: { if !$0 { presentation.errorMessage = nil } })) {
                Button("好", role: .cancel) { presentation.errorMessage = nil }
            } message: { Text(presentation.errorMessage ?? "") }
            .confirmationDialog("移除此账号？", isPresented: Binding(get: { presentation.pendingRemoval != nil }, set: { if !$0 { presentation.pendingRemoval = nil } }), titleVisibility: .visible) {
                if let item = presentation.pendingRemoval {
                    Button("移除账号", role: .destructive) {
                        Task {
                            do { try await manager.remove(item) } catch { presentation.errorMessage = error.localizedDescription }
                            presentation.pendingRemoval = nil
                        }
                    }
                }
                Button("取消", role: .cancel) { presentation.pendingRemoval = nil }
            } message: { Text("移除本机保存的登录凭证，之后可以重新登录。") }
    }
}

extension View {
    /// Signs in and switches to the new account.
    func loginSheet(isPresented: Binding<Bool>) -> some View {
        modifier(LoginSheetPresenter(request: Binding(
            get: { isPresented.wrappedValue ? LoginRequest() : nil },
            set: { if $0 == nil { isPresented.wrappedValue = false } })))
    }

    /// Adds an account to the list, starting on the bound platform.
    func loginSheet(adding provider: Binding<MusicProvider?>) -> some View {
        modifier(LoginSheetPresenter(request: Binding(
            get: { provider.wrappedValue.map { LoginRequest(addingProvider: $0) } },
            set: { if $0 == nil { provider.wrappedValue = nil } })))
    }
}

private struct LoginRequest: Identifiable {
    var addingProvider: MusicProvider? = nil
    var id: String { addingProvider?.rawValue ?? "" }
}

/// Owns the sign-in on the presenting side. Coming back from another app, iOS
/// tears the sheet's whole content down and builds it again, `LoginSheet` and
/// its `@StateObject`s included, so nothing inside the sheet may hold it.
private struct LoginSheetPresenter: ViewModifier {
    @Binding var request: LoginRequest?
    @StateObject private var session = PlatformLoginSession()

    func body(content: Content) -> some View {
        content
            .sheet(item: $request, onDismiss: { session.end() }) {
                LoginSheet(addingProvider: $0.addingProvider, session: session)
            }
            .onChange(of: session.isFinished) { if $0 { request = nil } }
    }
}

/// One QR login for every platform: a switcher on top, the selected platform's code below.
/// Presented with `loginSheet`, which keeps the sign-in itself.
private struct LoginSheet: View {
    /// Set when adding an account from account management: scan for this platform without switching to it.
    let addingProvider: MusicProvider?
    @ObservedObject var session: PlatformLoginSession
    // Shared instances: the sheet is also presented outside the main window's environment.
    @ObservedObject private var account = AccountStore.shared
    @ObservedObject private var toasts = ToastCenter.shared
    @Environment(\.dismiss) private var dismiss

    private var addsAccount: Bool { addingProvider != nil }

    var body: some View {
        VStack(spacing: Theme.Spacing.section) {
            Text(addsAccount ? "添加音乐平台账号" : "登录音乐平台")
                .font(Theme.Typography.sectionTitle)
                .padding(.top, Theme.Spacing.section)
            PlatformLoginPanel(initialProvider: addingProvider ?? account.provider, addsAccount: addsAccount, session: session)
            Button("取消") { dismiss() }
                .buttonStyle(.plain).font(Theme.Typography.caption).foregroundStyle(.secondary)
                .padding(.bottom, Theme.Spacing.section).disabled(session.isSaving)
        }
        .frame(width: 340)
        .interactiveDismissDisabled(session.isSaving)
        .overlay(alignment: .top) {
            if let toast = toasts.current { ToastView(toast: toast).padding(.top, Theme.Spacing.small) }
        }
    }
}

/// The platform switcher and the selected platform's QR, shared by the login sheet and onboarding.
struct PlatformLoginPanel: View {
    let initialProvider: MusicProvider
    var addsAccount: Bool
    /// Owned by whoever presents the sheet this panel is in, never by the sheet.
    @ObservedObject var session: PlatformLoginSession

    private var provider: MusicProvider { session.selection ?? initialProvider }

    var body: some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: PlatformRegistry.didChange)) { _ in session.platformsChanged() }
    }

    @ViewBuilder
    private var content: some View {
        if MusicProvider.allCases.isEmpty {
            EmptyStateView(icon: "puzzlepiece.extension", title: "尚未安装平台插件",
                           subtitle: "请先在「设置 → 插件」中安装音乐平台插件后再登录账号")
                .padding(.vertical, Theme.Spacing.section)
        } else {
            VStack(spacing: Theme.Spacing.section) {
                switcher
                let login = session.login(for: provider)
                PlatformLoginSheet(addsAccount: addsAccount, session: session, login: login)
                    // A fresh page per sign-in, so each one starts its own code.
                    .id(ObjectIdentifier(login))
            }
        }
    }

    private var switcher: some View {
        HStack(spacing: 4) {
            ForEach(MusicProvider.allCases) { item in
                let selected = item == provider
                Button {
                    guard item != provider else { return }
                    session.select(item)
                } label: {
                    VStack(spacing: 4) {
                        PlatformMark(provider: item, size: 22)
                        Text(Self.shortName(item)).font(.caption2.weight(selected ? .semibold : .regular)).lineLimit(1)
                    }
                    .foregroundStyle(selected ? Theme.accent : .secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(selected ? Theme.accent.opacity(0.12) : .clear))
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.name)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.horizontal)
        .disabled(session.isSaving)
    }

    private static func shortName(_ provider: MusicProvider) -> String {
        provider.descriptor.loginTabName ?? provider.shortName
    }
}

import Combine
import Foundation

struct MusicAccount: Codable, Identifiable {
    let id: String
    let provider: MusicProvider
    let userID: String
    var nickname: String
    var credentials: [String: String]
    var membership: MusicMembershipSnapshot? = nil
    var avatarURL: String? = nil
}

enum MusicAccountValidity: String {
    case checking = "验证中…"
    case valid = "有效"
    case invalid = "失效"
    case unknown = "暂无法验证"
}

@MainActor
final class MusicAccountManager: ObservableObject {
    static let shared = MusicAccountManager()
    @Published private(set) var accounts: [MusicAccount] = []
    @Published private(set) var isSwitching = false
    @Published private(set) var refreshingMembershipIDs: Set<String> = []
    @Published private(set) var failedMembershipIDs: Set<String> = []
    @Published private var validityResults: [String: (credentials: [String: String], status: MusicAccountValidity)] = [:]
    /// Checks in flight, keyed by account. `.checking` is reported only while
    /// one runs: a stored `.checking` marker left by a cancelled check kept the
    /// sidebar badge's 30 Hz pulse (and a window layout per frame) running forever.
    @Published private var validityChecks: [String: UUID] = [:]

    func validity(for item: MusicAccount) -> MusicAccountValidity {
        if let result = validityResults[item.id], result.credentials == item.credentials { return result.status }
        return validityChecks[item.id] == nil ? .unknown : .checking
    }

    private func checkValidity(_ item: MusicAccount) async {
        let check = UUID()
        validityChecks[item.id] = check
        defer { if validityChecks[item.id] == check { validityChecks[item.id] = nil } }
        let status: MusicAccountValidity
        do {
            status = try await item.provider.platform.validity(of: item)
        }
        catch is CancellationError { return }
        catch let error as URLError where error.code == .cancelled { return }
        catch { status = .unknown }
        // A finished answer stays valid for these credentials even if the
        // caller was cancelled meanwhile; only a changed account discards it.
        guard accounts.contains(where: { $0.id == item.id && $0.credentials == item.credentials }) else { return }
        validityResults[item.id] = (item.credentials, status)
    }

    private var syncedChanges: Set<String> = []
    private let key = "music.savedAccounts.v1"
    private init() {
        if let data = ProviderCredentialDefaults.shared.data(forKey: key), let saved = try? JSONDecoder().decode([MusicAccount].self, from: data) { accounts = saved }
    }
    var currentID: String? {
        let account = AccountStore.shared
        guard account.isLoggedIn else { return nil }
        let uid = account.provider.platform.activeUserID
        return "\(account.provider.rawValue):\(uid)"
    }
    func rememberCurrent() throws {
        let account = AccountStore.shared
        guard let id = currentID, let profile = account.profile else { return }
        let credentials = account.provider.platform.sessionCredentials
        var item = MusicAccount(id: id, provider: account.provider, userID: String(id.dropFirst(account.provider.rawValue.count + 1)), nickname: profile.nickname, credentials: credentials)
        let existing = accounts.first { $0.id == id }
        item.membership = existing?.membership
        item.avatarURL = profile.avatarUrl.flatMap { $0.isEmpty ? nil : $0 } ?? existing?.avatarURL
        var next = accounts.filter { $0.id != id }; next.append(item)
        try persist(next)
    }
    struct LoginTransfer: Codable {
        let format: String
        let version: Int
        let accounts: [MusicAccount]
    }

    private enum TransferError: LocalizedError {
        case empty, invalid
        var errorDescription: String? {
            switch self {
            case .empty: return "没有可导出的登录数据，请先登录账号。"
            case .invalid: return "剪贴板中没有有效的 Coda 登录数据，或数据版本不受支持。"
            }
        }
    }

    func exportLoginData() throws -> String {
        RunLog.info(.account, "导出登录数据（\(accounts.count) 个账号）")
        try rememberCurrent()
        guard !accounts.isEmpty else { throw TransferError.empty }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(LoginTransfer(format: "coda-login", version: 1, accounts: accounts))
        return String(decoding: data, as: UTF8.self)
    }

    /// Product/version validation happens before accessing or writing credentials.
    static func decodeLoginTransfer(_ text: String) throws -> LoginTransfer {
        guard text.utf8.count <= 5_000_000,
              let transfer = try? JSONDecoder().decode(LoginTransfer.self, from: Data(text.utf8)),
              transfer.format == "coda-login", transfer.version == 1,
              !transfer.accounts.isEmpty, transfer.accounts.count <= 100 else { throw TransferError.invalid }
        return transfer
    }

    /// Validate the entire payload before writing; importing never replaces the active session.
    func importLoginData(_ text: String) throws -> Int {
        guard !isSwitching else { throw MusicProviderError.unsupported }
        RunLog.info(.account, "导入登录数据")
        let transfer = try Self.decodeLoginTransfer(text)
        var seen = Set<String>()
        for item in transfer.accounts {
            guard !item.userID.isEmpty, item.userID != "0",
                  item.id == "\(item.provider.rawValue):\(item.userID)",
                  seen.insert(item.id).inserted else { throw TransferError.invalid }
            guard item.provider.platform.acceptsImported(item) else { throw TransferError.invalid }
        }
        // Capture current credentials in the same write so a storage failure is atomic.
        let activeID = currentID
        let imported = transfer.accounts.filter { $0.id != activeID }
        let importedIDs = Set(imported.map(\.id))
        try persist(accounts.filter { !importedIDs.contains($0.id) } + imported)
        return imported.count
    }

    private func persist(_ next: [MusicAccount]) throws {
        // Sorted keys keep an unchanged list byte-identical, so re-saving it at
        // launch skips the keychain write.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(next)
        guard ProviderCredentialDefaults.shared.set(data, forKey: key) else { throw MusicProviderError.storage(ProviderCredentialDefaults.shared.lastError ?? -1) }
        accounts = next
    }

    func refreshMemberships() async {
        for item in accounts {
            guard !Task.isCancelled else { return }
            await refreshStatus(of: item)
        }
    }

    /// Refreshes one saved account's login validity and membership.
    func refreshStatus(of item: MusicAccount) async {
        guard refreshingMembershipIDs.insert(item.id).inserted else { return }
        defer { refreshingMembershipIDs.remove(item.id) }
        await checkValidity(item)
        guard !Task.isCancelled else { return }
        do {
            let (membership, profile) = try await item.provider.platform.membership(of: item)
            if let profile { await updateProfile(of: item, from: profile) }
            guard !Task.isCancelled,
                  let index = accounts.firstIndex(where: { $0.id == item.id && $0.credentials == item.credentials }) else { return }
            guard membership != .unknown else { failedMembershipIDs.insert(item.id); return }
            // Nothing reads the check time back; an unchanged answer is not
            // worth a keychain write on every launch.
            if accounts[index].membership?.membership == membership {
                failedMembershipIDs.remove(item.id)
                return
            }
            var next = accounts
            next[index].membership = .init(membership: membership, checkedAt: Date())
            try persist(next)
            failedMembershipIDs.remove(item.id)
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled else { return }
            if accounts.contains(where: { $0.id == item.id && $0.credentials == item.credentials }) {
                failedMembershipIDs.insert(item.id)
            }
        }
    }

    /// An empty nickname or a missing avatar leaves the saved one.
    private func updateProfile(of item: MusicAccount, from profile: PlatformProfile) async {
        guard let index = accounts.firstIndex(where: { $0.id == item.id && $0.credentials == item.credentials }) else { return }
        var next = accounts
        var changed = false
        if !profile.nickname.isEmpty, profile.nickname != next[index].nickname { next[index].nickname = profile.nickname; changed = true }
        if let avatar = profile.avatarURL, avatar != next[index].avatarURL { next[index].avatarURL = avatar; changed = true }
        if changed { try? persist(next) }
    }

    /// Membership line shown under an account in settings and the sidebar.
    func membershipTitle(for item: MusicAccount) -> String {
        if refreshingMembershipIDs.contains(item.id), item.membership == nil { return "查询中…" }
        let title = item.membership?.membership.rawValue ?? MusicMembership.unknown.rawValue
        return failedMembershipIDs.contains(item.id) && item.membership != nil ? title + "（待更新）" : title
    }
    /// Makes a saved account the base one: the account behind single-account pages.
    /// Songs of every platform stay playable, so the queue is left alone.
    func makeBase(_ item: MusicAccount) async throws {
        guard !isSwitching, item.id != currentID else { return }
        RunLog.info(.account, "切换主账号为 \(item.provider.name) 账号")
        try rememberCurrent()
        isSwitching = true
        defer { isSwitching = false }
        // Persist before replacing a session; keychain failure leaves the current login intact.
        try useSession(of: item)
        await activate(item.provider)
    }

    /// Puts an account's session in use on its platform, keeping the replaced one switchable.
    func useSession(of item: MusicAccount) throws {
        // A session in use may be newer than the saved copy.
        guard liveUserID(of: item.provider) != item.userID else { return }
        syncLiveSession(of: item.provider)
        try restoreSession(of: item)
    }

    private func restoreSession(of item: MusicAccount) throws {
        try item.provider.platform.restoreSession(item)
    }

    /// The account each platform's own session belongs to, whether or not it is active.
    func liveUserID(of provider: MusicProvider) -> String? {
        guard AccountStore.hasSession(provider) else { return nil }
        let userID = provider.platform.sessionUserID(among: accounts)
        return userID.isEmpty ? nil : userID
    }

    /// A platform that arrived after launch (a plugin) gets its saved session:
    /// the base account's when it is on that platform, else the last saved one.
    func restoreSession(onArrivalOf provider: MusicProvider) {
        let saved = accounts.filter { $0.provider == provider }
        guard let item = saved.first(where: { $0.id == currentID }) ?? saved.last else { return }
        try? restoreSession(of: item)
    }

    /// Aggregation uses every saved platform, so each needs a live session.
    func restoreInactiveSessions() {
        for provider in MusicProvider.allCases where provider != AccountStore.shared.provider {
            let saved = accounts.filter { $0.provider == provider }
            guard let last = saved.last else { continue }
            if let live = liveUserID(of: provider), saved.contains(where: { $0.userID == live }) { continue }
            try? restoreSession(of: last)
        }
    }

    /// Keeps a renewed session in the saved list while its platform is not active.
    func syncLiveSession(of provider: MusicProvider) {
        guard let live = liveUserID(of: provider),
              let index = accounts.firstIndex(where: { $0.provider == provider && $0.userID == live }) else { return }
        let credentials = provider.platform.sessionCredentials
        guard accounts[index].credentials != credentials else { return }
        var next = accounts
        next[index].credentials = credentials
        try? persist(next)
    }
    func saveAndActivate(provider: MusicProvider, credentials: [String: String], nickname: String) async throws {
        guard !isSwitching else { throw MusicProviderError.unsupported }
        isSwitching = true
        defer { isSwitching = false }
        let platform = provider.platform
        let userID = try await platform.identify(credentials: credentials, nickname: nickname, readsProfile: false).userID
        try Task.checkCancellation()
        try rememberCurrent()
        guard !userID.isEmpty else { throw MusicProviderError.missingTrack }
        let id = "\(provider.rawValue):\(userID)"
        let item = MusicAccount(id: id, provider: provider, userID: userID, nickname: nickname, credentials: credentials)
        var next = accounts.filter { $0.id != id }; next.append(item)
        try persist(next)
        try platform.restoreSession(item)
        AggregateMode.shared.setEnabled(true, provider: provider)
        await activate(provider)
    }

    /// Saves a QR-scanned account to the list without switching platform or replacing the active session.
    /// When nobody is signed in, the new account becomes active and its platform is selected.
    @discardableResult
    func addAccount(provider: MusicProvider, credentials: [String: String], nickname: String) async throws -> MusicAccount {
        guard !isSwitching else { throw MusicProviderError.unsupported }
        let profile = try await provider.platform.identify(credentials: credentials, nickname: nickname, readsProfile: true)
        let (userID, name, avatar) = (profile.userID, profile.nickname, profile.avatarURL)
        try Task.checkCancellation()
        guard !userID.isEmpty, userID != "0" else { throw MusicProviderError.missingTrack }
        try rememberCurrent()
        let id = "\(provider.rawValue):\(userID)"
        var item = MusicAccount(id: id, provider: provider, userID: userID, nickname: name, credentials: credentials)
        let existing = accounts.first { $0.id == id }
        item.membership = existing?.membership
        item.avatarURL = avatar.flatMap { $0.isEmpty ? nil : $0 } ?? existing?.avatarURL
        var next = accounts.filter { $0.id != id }; next.append(item)
        try persist(next)
        let account = AccountStore.shared
        // A platform's first account is used right away; with no base session it also becomes the base.
        if !next.contains(where: { $0.provider == provider && $0.id != id }) {
            AggregateMode.shared.setEnabled(true, provider: provider)
        }
        if !account.hasAuthCookie { await AggregateMode.shared.adoptBase() }
        await AggregateMode.shared.refresh(force: true)
        return item
    }

    func addedMessage(for item: MusicAccount) -> String {
        AggregateMode.shared.isUsing(item) ? "已启用\(item.nickname)" : "已添加\(item.nickname)，可在账号列表中启用"
    }

    private func activate(_ provider: MusicProvider) async {
        MusicProviderContext.shared.activate(provider)
        await AccountStore.shared.changeProvider(provider)
    }
    func forgetCurrent() throws {
        guard let id = currentID else { return }
        try persist(accounts.filter { $0.id != id })
    }
    /// `synced`: another device signed out, which already ended the session.
    func remove(_ item: MusicAccount, synced: Bool = false) async throws {
        guard !isSwitching else { return }
        if !synced { SyncService.shared.recordRemoval(item.id, from: .accounts) }
        RunLog.info(.account, "移除 \(item.provider.name) 账号\(currentID == item.id ? "（当前账号）" : "")")
        if currentID == item.id {
            try await AccountStore.shared.logout(revoking: !synced)
        } else {
            let wasLive = liveUserID(of: item.provider) == item.userID
            try persist(accounts.filter { $0.id != item.id })
            // Another saved account of the platform takes over in refresh.
            if wasLive, !accounts.contains(where: { $0.provider == item.provider }) { try clearSession(of: item.provider) }
            await AggregateMode.shared.refresh(force: true)
        }
    }

    private func clearSession(of provider: MusicProvider) throws {
        try provider.platform.clearSession()
    }

    // MARK: - Sync

    /// The saved accounts, each with the newest credentials this device has:
    /// a session in use may have been renewed since it was saved.
    var syncedAccounts: [String: SyncedAccount] {
        var items: [String: SyncedAccount] = [:]
        for item in accounts {
            let live = liveUserID(of: item.provider) == item.userID ? item.provider.platform.sessionCredentials : [:]
            let value = SyncedAccount(provider: item.provider, userID: item.userID, nickname: item.nickname,
                                      avatarURL: item.avatarURL, credentials: live.isEmpty ? item.credentials : live)
            if item.id == value.id, value.isValid { items[item.id] = value }
        }
        return items
    }

    /// Saves an account signed in or renewed on another device. It is used
    /// right away unless the platform already uses another account here.
    func applySynced(_ value: SyncedAccount) throws -> SyncOutcome {
        guard !isSwitching, AccountStore.shared.isBootstrapped else { return .later }
        let provider = value.provider
        var item = value.account
        let isFirst = !accounts.contains { $0.provider == provider }
        let live = liveUserID(of: provider)
        var next = accounts
        if let index = next.firstIndex(where: { $0.id == item.id }) {
            item.membership = next[index].membership
            item.avatarURL = item.avatarURL ?? next[index].avatarURL
            next[index] = item
        } else {
            next.append(item)
        }
        try persist(next)
        if live == item.userID {
            provider.platform.adoptRenewedSession(item.credentials)
        } else if live == nil, provider != AccountStore.shared.provider {
            // The base platform's session is restored by `adoptBase`.
            try restoreSession(of: item)
        }
        if isFirst { AggregateMode.shared.setEnabled(true, provider: provider) }
        syncedChanges.insert(item.id)
        RunLog.info(.sync, "已同步 \(provider.name) 账号的登录")
        return .applied
    }

    func removeSynced(_ id: String) async throws -> SyncOutcome {
        guard !isSwitching, AccountStore.shared.isBootstrapped else { return .later }
        guard let item = accounts.first(where: { $0.id == id }) else { return .applied }
        RunLog.info(.sync, "其他设备已退出 \(item.provider.name) 账号，本机同步退出")
        try await remove(item, synced: true)
        return accounts.contains { $0.id == id } ? .later : .applied
    }

    /// Puts what a sync round changed in use and checks the new logins.
    /// Loads libraries, so the sync round does not wait for it.
    func finishSyncedChanges() {
        Task { await useSyncedChanges() }
    }

    private func useSyncedChanges() async {
        let changed = accounts.filter { syncedChanges.contains($0.id) }
        syncedChanges = []
        let account = AccountStore.shared
        if !account.hasAuthCookie {
            await AggregateMode.shared.adoptBase()
        } else if !account.isLoggedIn, changed.contains(where: { $0.provider == account.provider }) {
            // The base session had expired; the synced one replaces it.
            await account.changeProvider(account.provider)
        }
        await AggregateMode.shared.refresh(force: true)
        for item in changed where item.provider.isAvailable { await refreshStatus(of: item) }
    }
}

import Combine
import Foundation

/// Login state and the user's library: profile, liked track IDs, playlists.
@MainActor
final class AccountStore: ObservableObject {
    static let shared = AccountStore()

    @Published private(set) var provider = MusicProviderContext.shared.current
    @Published private(set) var sessionRevision = UUID()
    @Published var profile: UserProfile?
    @Published var likedTrackIDs: Set<Int> = []
    @Published var userPlaylists: [PlaylistSummary] = []
    @Published var likedAlbums: [AlbumSummary] = []
    @Published var likedArtists: [ArtistSummary] = []
    @Published var isBootstrapped = false

    var isLoggedIn: Bool { hasAuthCookie && profile != nil }
    /// Identifies the credentials the profile was read with: the platform's
    /// own fingerprint where it has one, else the platform activation.
    private var currentAuthenticationFingerprint: String? {
        if let fingerprint = provider.descriptor.sessionFingerprint { return fingerprint() }
        guard hasAuthCookie else { return nil }
        return "\(provider.rawValue):\(MusicProviderContext.shared.ticket)"
    }
    var hasAuthCookie: Bool { Self.hasSession(provider) }
    static func hasSession(_ provider: MusicProvider) -> Bool { provider.platform.hasSession }
    /// The account's own ID, on a platform whose credentials carry a
    /// fingerprint (its user IDs are Coda's), once the profile matches them.
    var authenticatedAccountID: Int? {
        guard provider.descriptor.sessionFingerprint != nil, isLoggedIn,
              profileBinding == currentAuthenticationFingerprint else { return nil }
        return profile?.userId
    }
    var vipType: Int { profile?.vipType ?? 0 }
    /// The signed-in account, for results that belong to it. A platform whose
    /// credentials carry a fingerprint has one only once its profile matches them.
    var accountKey: String? {
        if provider.descriptor.sessionFingerprint != nil {
            return authenticatedAccountID.map { "\(provider.rawValue):\($0)" }
        }
        return isLoggedIn ? "\(provider.rawValue):\(displayUserID)" : nil
    }
    var displayUserID: String { provider.platform.activeUserID }
    var offlineScope: String? {
        guard hasAuthCookie else { return provider.descriptor.guestOfflineScope ?? "\(provider.rawValue):guest" }
        guard profileBinding == currentAuthenticationFingerprint else { return nil }
        return profile.map { "\(provider.rawValue):\($0.userId)" }
    }
    private let libraryRefresh = PanelRefreshGate()
    private let sublistsRefresh = PanelRefreshGate()
    @Published private(set) var sublistsError: String?
    @Published private(set) var libraryRevision = 0
    private var mutationRevision = 0
    private var pendingLikes = 0
    private var pendingPlatformLikes: [Int: UUID] = [:]
    private var profileBinding: String?
    private var bootstrapGeneration = 0
    private var playlistSyncTask: Task<Void, Never>?
    private var playlistSyncID = UUID()
    private var networkObserver: AnyCancellable?
    /// The active platform's keep-alive (QQ renews musickey), cancelled on every switch.
    private var sessionMaintenance: Task<Void, Never>?
    private var snapshotSaveTask: Task<Void, Never>?

    var likedSongsPlaylist: PlaylistSummary? {
        let flagged = userPlaylists.first(where: \.isLikedSongsList)
        return provider.descriptor.likedSongsAlwaysAvailable ? flagged ?? userPlaylists.first : flagged
    }

    var createdPlaylists: [PlaylistSummary] {
        if provider == .qishui { return userPlaylists.filter { !$0.isLikedSongsList && !$0.subscribed } }
        guard let uid = profile?.userId else { return [] }
        return userPlaylists.filter { $0.creator?.userId == uid && !$0.isLikedSongsList }
    }

    var subscribedPlaylists: [PlaylistSummary] {
        if provider == .qishui { return userPlaylists.filter(\.subscribed) }
        guard let uid = profile?.userId else { return [] }
        return userPlaylists.filter { $0.creator?.userId != uid }
    }

    // MARK: - Aggregation

    /// The platform an entity belongs to, or the base one when it is unknown.
    func provider(for id: Int?) -> MusicProvider {
        guard let id else { return provider }
        return PlatformCatalogStore.shared.provider(ofID: id) ?? provider
    }

    func provider(for track: Track) -> MusicProvider { track.provider }

    func isLoggedIn(on value: MusicProvider) -> Bool {
        value == provider ? isLoggedIn : AggregateMode.shared.userID(of: value) != nil
    }

    func isSubscribed(playlistID: Int) -> Bool {
        let owner = provider(for: playlistID)
        guard owner != provider else { return subscribedPlaylists.contains { $0.id == playlistID } }
        return AggregateMode.shared.playlists(of: owner).contains {
            $0.id == playlistID && !AggregateMode.shared.isCreated($0, on: owner)
        }
    }

    func createdPlaylists(on value: MusicProvider) -> [PlaylistSummary] {
        guard value != provider else { return createdPlaylists }
        return AggregateMode.shared.playlists(of: value).filter {
            !$0.isLikedSongsList && AggregateMode.shared.isCreated($0, on: value)
        }
    }

    private init() {
        // The last account bound to these credentials shows until the platform answers.
        if let fingerprint = provider.descriptor.sessionFingerprint,
           let snapshot = AccountSnapshotStorage.shared.load(fingerprint: fingerprint()) {
            profile = snapshot.profile
            likedTrackIDs = snapshot.likedTrackIDs
            userPlaylists = snapshot.playlists
            profileBinding = snapshot.authenticationFingerprint
        }
    }

    func changeProvider(_ value: MusicProvider) async {
        RunLog.info(.account, value == provider ? "重新载入 \(value.name) 账号" : "切换平台：\(provider.name) → \(value.name)")
        bootstrapGeneration += 1
        cancelPlaylistSync()
        sessionMaintenance?.cancel()
        sessionMaintenance = nil
        provider = value
        sessionRevision = UUID()
        pendingPlatformLikes = [:]
        profileBinding = nil
        profile = nil
        likedTrackIDs = []; userPlaylists = []; likedAlbums = []; likedArtists = []
        libraryRefresh.invalidate(); sublistsRefresh.invalidate()
        SidebarResources.resetAccount()
        await bootstrap()
    }

    /// Called at launch and after login succeeds.
    func bootstrap() async {
        // Plugin platforms register first, so their saved logins restore.
        await PluginManager.shared.bootstrap()
        observeLibraryNetwork()
        // Adopting another base account bootstraps that one instead.
        if await AggregateMode.shared.adoptBase() { return }
        bootstrapGeneration += 1
        let generation = bootstrapGeneration
        defer { if generation == bootstrapGeneration { isBootstrapped = true } }
        guard hasAuthCookie else { applyProfile(nil, binding: nil); return }
        // A snapshot of other credentials is not shown while they are checked.
        if profileBinding != currentAuthenticationFingerprint { applyProfile(nil, binding: nil) }
        let platform = provider.platform
        await platform.prepareSession()
        guard generation == bootstrapGeneration, hasAuthCookie, let binding = currentAuthenticationFingerprint else { return }
        if profileBinding != binding { applyProfile(nil, binding: nil) }
        sessionMaintenance = platform.maintainSession { try? MusicAccountManager.shared.rememberCurrent() }
        // The cached account shows at once; the platform's answer replaces it.
        if let cached = platform.cachedAccount() {
            applyProfile(cached, binding: binding)
            try? MusicAccountManager.shared.rememberCurrent()
        }
        do {
            let refresh = try await platform.refreshAccount()
            guard generation == bootstrapGeneration, binding == currentAuthenticationFingerprint else { return }
            switch refresh {
            case .unchanged: break
            case .signedOut: applyProfile(nil, binding: binding)
            case .account(let account):
                if account != profile { applyProfile(account, binding: binding) }
                // Saves credentials the session may have just renewed.
                try? MusicAccountManager.shared.rememberCurrent()
            }
        } catch {
            RunLog.warning(.account, "\(provider.name) 账号资料加载失败：\(RunLog.describe(error))")
            return
        }
        guard isLoggedIn else { return }
        saveSnapshot()
        await refreshLibrary()
        if generation == bootstrapGeneration, provider.supports(.collectionArtists) { await refreshSublists(force: true) }
    }

    /// Refreshes the base platform and every other enabled one.
    func refreshLibrary(force: Bool = true) async {
        async let others: Void = AggregateMode.shared.refresh(force: force)
        await refreshActiveLibrary(force: force)
        await others
    }

    private func refreshActiveLibrary(force: Bool) async {
        guard isLoggedIn, let uid = profile?.userId,
              let binding = currentAuthenticationFingerprint, profileBinding == binding else { return }
        let mutation = mutationRevision
        guard let ticket = libraryRefresh.begin(key: "\(uid):\(binding)", lifetime: 300, force: force) else { return }
        var success = false
        defer { libraryRefresh.finish(ticket, success: success) }
        let playlists = await Self.attempt { try await MusicLibrary.userPlaylists(uid: uid) }
        guard libraryRefresh.accepts(ticket), binding == currentAuthenticationFingerprint else { return }
        let fetchedPlaylists = try? playlists.get()
        let liked = await Self.attempt { try await MusicLibrary.likedTrackIDs(uid: uid, among: fetchedPlaylists ?? userPlaylists) }
        guard libraryRefresh.accepts(ticket), binding == currentAuthenticationFingerprint, profile?.userId == uid else { return }
        if let fetchedPlaylists { userPlaylists = fetchedPlaylists.map(PlatformCatalogStore.shared.applyingLikedCover) }
        let fetchedLiked = try? liked.get()
        let likesSettled = mutation == mutationRevision && pendingLikes == 0 && pendingPlatformLikes.isEmpty
        if let fetchedLiked, likesSettled {
            likedTrackIDs = Set(fetchedLiked)
            NowPlayingManager.shared.refreshLikeState()
        }
        // A platform without liked songs has nothing to refresh there.
        let failures = [playlists.failure, liked.failure].compactMap { $0 }.filter {
            if case MusicProviderError.unsupported = $0 { return false }
            return !($0 is CancellationError)
        }
        success = failures.isEmpty && likesSettled
        if failures.isEmpty {
            sublistsError = nil
            RunLog.info(.library, "\(provider.name) 资料库已刷新：\(userPlaylists.count) 个歌单，\(likedTrackIDs.count) 首喜欢")
        } else {
            RunLog.warning(.library, "\(provider.name) 资料库刷新不完整：歌单\(fetchedPlaylists == nil ? "失败" : "成功")，喜欢列表\(fetchedLiked == nil ? "失败" : "成功")（\(failures.map(RunLog.describe).joined(separator: "；"))）")
            sublistsError = failures.first?.localizedDescription
        }
        libraryRevision += 1
        saveSnapshot()
        if provider.descriptor.keepsPlaylistsOffline { syncPlaylistContents() }
    }

    private func observeLibraryNetwork() {
        guard networkObserver == nil else { return }
        networkObserver = DownloadManager.shared.$network.map(\.connected).removeDuplicates().dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] connected in
                guard let self else { return }
                if connected { Task { await self.refreshLibrary() } }
                else { self.cancelPlaylistSync() }
            }
    }

    private func cancelPlaylistSync() {
        playlistSyncID = UUID()
        playlistSyncTask?.cancel()
        playlistSyncTask = nil
    }

    private func syncPlaylistContents() {
        guard playlistSyncTask == nil, let scope = offlineScope, profile != nil else { return }
        let ticket = UUID()
        playlistSyncID = ticket
        let playlists = userPlaylists.sorted { $0.isLikedSongsList && !$1.isLikedSongsList }
        playlistSyncTask = Task(priority: .utility) { [weak self] in
            defer { if self?.playlistSyncID == ticket { self?.playlistSyncTask = nil } }
            for playlist in playlists {
                guard !Task.isCancelled, self?.offlineScope == scope else { return }
                let network = DownloadManager.shared.network
                guard !network.isKnown || network.connected else { return }
                let model = PlaylistContent(playlistID: playlist.id)
                await model.load(summary: playlist, background: true)
            }
        }
    }

    func refreshSublists(force: Bool = true) async {
        guard provider.supports(.collectionAlbums) || provider.supports(.collectionArtists), isLoggedIn else {
            likedAlbums = []; likedArtists = []
            return
        }
        guard profileBinding == currentAuthenticationFingerprint else { return }
        let scope = offlineScope
        guard isLoggedIn, let scope,
              let ticket = sublistsRefresh.begin(key: scope, lifetime: 300, force: force) else { return }
        var success = false
        defer { sublistsRefresh.finish(ticket, success: success) }
        async let albums = Self.attempt { try await MusicLibrary.likedAlbums() }
        async let artists = Self.attempt { try await MusicLibrary.likedArtists() }
        let (albumResult, artistResult) = await (albums, artists)
        guard sublistsRefresh.accepts(ticket), scope == offlineScope else { return }
        let fetchedAlbums = try? albumResult.get(), fetchedArtists = try? artistResult.get()
        success = fetchedAlbums != nil && fetchedArtists != nil
        // An expired login says so; other failures keep the generic retry hint.
        let errors: [Error?] = [albumResult.failure, artistResult.failure]
        let expiredError = errors.compactMap { $0 }.first { ($0 as? PluginError)?.code == "auth-required" }
        sublistsError = success ? nil : expiredError?.localizedDescription ?? String(localized: "收藏加载失败，请重试")
        if !success {
            let reason = errors.compactMap { $0.map(RunLog.describe) }.joined(separator: "；")
            RunLog.warning(.library, "收藏的专辑/歌手刷新失败：\(reason)")
        }
        likedAlbums = fetchedAlbums ?? likedAlbums
        likedArtists = fetchedArtists ?? likedArtists
    }

    private static func attempt<T>(_ body: () async throws -> T) async -> Result<T, Error> {
        do { return .success(try await body()) } catch { return .failure(error) }
    }

    func invalidateLibrary() {
        mutationRevision += 1
        libraryRefresh.invalidate()
        sublistsRefresh.invalidate()
        AggregateMode.shared.invalidate()
        AggregateCollections.shared.invalidate()
        libraryRevision += 1
    }

    func insertCreatedPlaylist(_ playlist: PlaylistSummary) {
        RunLog.info(.library, "创建歌单 \(playlist.id)")
        let owner = provider(for: playlist.id)
        guard owner == provider else { AggregateMode.shared.insert(playlist, on: owner); return }
        // A library fetch started before creation must not overwrite this result.
        libraryRefresh.invalidate()
        userPlaylists = [playlist] + userPlaylists.filter { $0.id != playlist.id }
    }

    func renameCreatedPlaylist(id: Int, name: String) {
        RunLog.info(.library, "重命名歌单 \(id)")
        invalidateLibrary()
        let owner = provider(for: id)
        guard owner == provider else { AggregateMode.shared.rename(playlistID: id, name: name, on: owner); return }
        if let index = userPlaylists.firstIndex(where: { $0.id == id }) { userPlaylists[index].name = name }
    }

    func removeCreatedPlaylist(id: Int) {
        RunLog.info(.library, "删除歌单 \(id)")
        invalidateLibrary()
        let owner = provider(for: id)
        guard owner == provider else { AggregateMode.shared.remove(playlistID: id, on: owner); return }
        userPlaylists.removeAll { $0.id == id }
    }

    func isLiked(_ trackID: Int) -> Bool {
        likedTrackIDs.contains(trackID) || AggregateMode.shared.isLiked(trackID)
    }

    func toggleLike(trackID: Int) async {
        let owner = provider(for: trackID)
        guard owner == provider else { await AggregateMode.shared.toggleLike(trackID: trackID, on: owner); return }
        guard provider.supportsFavoriteChanges else { return }
        guard isLoggedIn else {
            ToastCenter.shared.show(String(localized: "登录后即可收藏歌曲"))
            return
        }
        let serialize = provider == .qishui || provider == .qq || provider == .bodian
        let session = sessionRevision
        if serialize {
            guard pendingPlatformLikes[trackID] == nil else { return }
            pendingPlatformLikes[trackID] = session
        }
        mutationRevision += 1
        pendingLikes += 1
        defer {
            if serialize, pendingPlatformLikes[trackID] == session { pendingPlatformLikes[trackID] = nil }
            pendingLikes -= 1
            mutationRevision += 1
            libraryRefresh.invalidate()
        }
        libraryRefresh.invalidate()
        let like = !likedTrackIDs.contains(trackID)
        RunLog.info(.library, "\(like ? "收藏" : "取消收藏") 歌曲 \(trackID)（\(provider.name)）")
        let scope = offlineScope
        // Optimistic update
        if like { likedTrackIDs.insert(trackID) } else { likedTrackIDs.remove(trackID) }
        do {
            try await MusicLibrary.likeTrack(id: trackID, like: like)
        } catch {
            guard session == sessionRevision, scope == offlineScope else { return }
            if like { likedTrackIDs.remove(trackID) } else { likedTrackIDs.insert(trackID) }
            RunLog.error(.library, "\(like ? "收藏" : "取消收藏") 歌曲 \(trackID) 失败：\(RunLog.describe(error))")
            ToastCenter.shared.show(error.localizedDescription)
        }
        guard session == sessionRevision, scope == offlineScope else { return }
        saveSnapshot()
        libraryRevision += 1
        NowPlayingManager.shared.refreshLikeState()
    }

    /// Ends the session on the platform's side too, unless another device
    /// already did (`revoking` false) and only this one is left to sign out.
    func logout(revoking: Bool = true) async throws {
        RunLog.info(.account, "退出登录 \(provider.name)")
        do { try await signOut(revoking: revoking) } catch {
            RunLog.error(.account, "退出登录 \(provider.name) 失败：\(RunLog.describe(error))")
            await AggregateMode.shared.adoptBase()
            throw error
        }
        await AggregateMode.shared.adoptBase()
    }

    private func signOut(revoking: Bool) async throws {
        try MusicAccountManager.shared.forgetCurrent()
        PlayerService.shared.resetForMusicAccountChange()
        let platform = provider.platform
        let credentials = platform.sessionCredentials
        try platform.clearSession()
        AccountSnapshotStorage.shared.clear()
        // Revoked before anything else may become active; the sign-out stands either way.
        var revokeFailure: Error?
        if revoking {
            do { try await platform.revokeSession(credentials) } catch { revokeFailure = error }
        }
        MusicProviderContext.shared.activate(provider)
        await changeProvider(provider)
        if let revokeFailure { throw revokeFailure }
    }

    private func applyProfile(_ value: UserProfile?, binding: String?) {
        let oldID = profile?.userId
        if oldID == nil, value != nil { RunLog.info(.account, "\(provider.name) 已登录，账号资料已加载") }
        else if oldID != nil, value == nil { RunLog.info(.account, "\(provider.name) 账号已登出或登录失效") }
        else if let oldID, let newID = value?.userId, oldID != newID { RunLog.info(.account, "\(provider.name) 切换为另一账号") }
        profile = value
        profileBinding = binding
        if oldID != value?.userId {
            libraryRefresh.invalidate(); sublistsRefresh.invalidate()
            SidebarResources.resetAccount()
            sublistsError = nil
            libraryRevision += 1
            cancelPlaylistSync()
            likedTrackIDs = []
            userPlaylists = []
            likedAlbums = []
            likedArtists = []
        }
    }

    /// Kept for platforms whose credentials carry a fingerprint, the only
    /// binding that outlives a launch.
    private func saveSnapshot() {
        guard let fingerprint = provider.descriptor.sessionFingerprint,
              let profile, let binding = profileBinding, binding == fingerprint() else { return }
        let snapshot = AccountSnapshot(authenticationFingerprint: binding, profile: profile,
                                       likedTrackIDs: likedTrackIDs, playlists: userPlaylists, savedAt: Date())
        let previous = snapshotSaveTask
        snapshotSaveTask = Task.detached(priority: .utility) {
            await previous?.value
            try? AccountSnapshotStorage.shared.save(snapshot)
        }
    }
}

// MARK: - Toasts

struct Toast: Identifiable, Equatable {
    let id = UUID()
    let message: String
}

@MainActor
final class ToastCenter: ObservableObject {
    static let shared = ToastCenter()

    @Published var current: Toast?
    private var dismissTask: Task<Void, Never>?

    private init() {}

    func show(_ message: String) {
        RunLog.info(.notice, message)
        current = Toast(message: message)
        dismissTask?.cancel()
        dismissTask = Task {
            // Longer explanations stay long enough to be read.
            let lines = message.split(separator: "\n").count
            try? await Task.sleep(for: .seconds(min(3 + 1.5 * Double(max(0, lines - 1)), 9)))
            guard !Task.isCancelled else { return }
            current = nil
        }
    }
}

private extension Result {
    var failure: Failure? { if case .failure(let error) = self { return error } else { return nil } }
}

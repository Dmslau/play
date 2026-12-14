import Combine
import CryptoKit
import Foundation
import SwiftUI

/// A platform served by a plugin: one generic adapter for every plugin source
/// (docs/architecture/plugin-system.md §4.2). Each Coda capability is mapped
/// to the plugin's standard capability; features the plugin did not register
/// stay out of the descriptor's endpoints, so the interface hides them.
@MainActor
final class ScriptPlatform: MusicPlatform {
    let runtime: PluginRuntime
    let source: PluginManifest.Source
    let manifest: PluginManifest
    private(set) var registration: PluginSourceRegistration
    private let descriptorBox: DescriptorBox
    private let fingerprintBox = FingerprintBox()

    private final class DescriptorBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: PlatformDescriptor
        init(_ value: PlatformDescriptor) { self.value = value }
        var current: PlatformDescriptor {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    private final class FingerprintBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        var current: String? {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    nonisolated var descriptor: PlatformDescriptor { descriptorBox.current }

    // Session
    private var credentials: [String: String] = [:]
    /// The plugin's own id for each cloud-drive entry, by Coda track id.
    var cloudEntries: [Int: JSONValue] = [:]
    /// Explore shelves loaded dynamically via `explore@1.getShelves`.
    var dynamicExploreShelves: [ExploreShelf]?
    private var profile: PlatformProfile?
    /// Session changes the plugin has yet to see; every call waits for them.
    private var sessionUpdate: Task<Void, Never>?

    init(runtime: PluginRuntime, source: PluginManifest.Source, registration: PluginSourceRegistration) {
        self.runtime = runtime
        self.source = source
        manifest = runtime.manifest
        self.registration = registration
        let provider = MusicProvider(rawValue: source.id)!
        let box = fingerprintBox
        let fingerprint: (@Sendable () -> String?)? = if provider == .netease { { box.current } } else { nil }
        descriptorBox = DescriptorBox(Self.makeDescriptor(provider: provider, source: source, registration: registration, runtime: runtime, sessionFingerprint: fingerprint))
    }

    /// The plugin registered again (`handle.changed()`).
    func update(_ registration: PluginSourceRegistration) {
        self.registration = registration
        let box = fingerprintBox
        let fingerprint: (@Sendable () -> String?)? = if provider == .netease { { box.current } } else { nil }
        descriptorBox.current = Self.makeDescriptor(provider: provider, source: source, registration: registration, runtime: runtime, sessionFingerprint: fingerprint)
        PlatformRegistry.refresh(self)
    }

    // MARK: - Calling the plugin

    func has(_ capability: String, _ member: String) -> Bool { registration.has(capability, member) }

    func call(_ capability: String, _ member: String, _ arguments: JSONValue..., timeout: TimeInterval? = nil) async throws -> JSONValue {
        guard has(capability, member) else { throw MusicProviderError.unsupported }
        if let sessionUpdate { await sessionUpdate.value }
        let value: JSONValue
        do {
            value = try await runtime.invoke(source: source.id, capability: capability, member: member, arguments, timeout: timeout)
        } catch let error as PluginError {
            throw Self.mapped(error)
        }
        // Results are registered in the catalog synchronously right after this
        // returns; wait for its background load instead of decoding it on the
        // main thread (a multi-MB JSON file, the cold-launch stall).
        await store.prepareCatalog()
        return value
    }

    /// The call's result, after checking that the request context did not change meanwhile.
    func checked(_ capability: String, _ member: String, _ arguments: JSONValue...) async throws -> JSONValue {
        let ticket = MusicProviderContext.shared.ticket
        guard has(capability, member) else { throw MusicProviderError.unsupported }
        if let sessionUpdate { await sessionUpdate.value }
        let value: JSONValue
        do {
            value = try await runtime.invoke(source: source.id, capability: capability, member: member, arguments)
        } catch let error as PluginError {
            throw Self.mapped(error)
        }
        await store.prepareCatalog()
        try MusicProviderContext.shared.check(ticket)
        return value
    }

    static func mapped(_ error: PluginError) -> Error {
        switch error.code {
        case "unsupported": return MusicProviderError.unsupported
        case "not-found": return MusicProviderError.missingTrack
        default: return error
        }
    }

    var store: PlatformCatalogStore { .shared }

    // MARK: - Descriptor

    private static let features: [(capability: String, member: String, features: [MusicServiceFeature])] = [
        ("search@1", "searchSongs", [.searchSongs]), ("search@1", "searchAlbums", [.searchAlbums]),
        ("search@1", "searchArtists", [.searchArtists]), ("search@1", "searchPlaylists", [.searchPlaylists]),
        ("search@1", "suggestions", [.searchSuggestions]),
        ("songs@1", "getSongs", [.songDetails]),
        ("playback.audio@1", "getAudioSource", [.playback]), ("playback.audio@1", "qualityOptions", [.audioQualities]),
        ("reports@1", "reportPlayback", [.playbackReporting]), ("reports@1", "recentPlay", [.playbackReporting]),
        ("lyrics@1", "getLyrics", [.lyrics]),
        ("auth@1", "createQr", [.login]), ("auth@1", "smsLogin", [.login]), ("auth@1", "webLogin", [.login]),
        ("auth@1", "getProfile", [.profile]),
        ("library@1", "getUserPlaylists", [.userPlaylists]), ("library@1", "getLikedSongs", [.likedSongs]),
        ("library@1", "getUserAlbums", [.collectionAlbums]), ("library@1", "getFollowedArtists", [.collectionArtists]),
        ("library@1", "getRecentSongs", [.recentPlays]),
        ("catalog@1", "getPlaylistDetail", [.playlistDetail]), ("catalog@1", "getAlbumDetail", [.albumDetail]),
        ("catalog@1", "getArtistDetail", [.artistDetail]), ("catalog@1", "getArtistAlbums", [.artistAlbums]),
        ("catalog@1", "getSimilarArtists", [.similarArtists]), ("catalog@1", "getSimilarSongs", [.personalizedSuggestions]),
        ("recommendations@1", "getDailySongs", [.dailySongs]), ("recommendations@1", "getRecommendedSongs", [.recommendedSongs]),
        ("recommendations@1", "getPersonalFm", [.personalFM]),
        ("recommendations@1", "getRecommendedCollections", [.recommendedPlaylists]),
        ("recommendations@1", "dislikeSong", [.recommendationFeedback, .fmFeedback]),
        ("recommendations@1", "getIntelligenceList", [.intelligenceList]),
        ("mutations@1", "likeSong", [.favoriteChanges]), ("mutations@1", "createPlaylist", [.playlistCreation]),
        ("mutations@1", "deletePlaylist", [.playlistDeletion]),
        ("mutations@1", "updatePlaylistTracks", [.playlistTrackAddition, .playlistChanges]),
        ("mutations@1", "subscribePlaylist", [.playlistSubscriptions]),
        ("coda.home@1", "getHomeSongs", [.regionalSongs]),
        ("coda.charts@1", "getToplists", [.toplists, .toplistSongs]),
        ("coda.comments@1", "getComments", [.comments]), ("coda.comments@1", "postComment", [.commentChanges]),
        ("coda.browse@1", "getNewAlbums", [.newAlbums]), ("coda.browse@1", "getTopArtists", [.topArtists]),
        ("coda.browse@1", "getHighQualityPlaylists", [.highQualityPlaylists]),
        ("coda.browse@1", "getRadarPlaylists", [.radarPlaylists]),
        ("coda.cloud@1", "getCloudTracks", [.cloud]), ("coda.cloud@1", "uploadCloudFile", [.cloudChanges]),
        ("coda.stats@1", "getPlayRanking", [.playRanking]), ("coda.stats@1", "getListeningRank", [.playRanking]),
        ("coda.stats@1", "getProfileStatistics", [.profileStatistics]),
    ]

    nonisolated static func makeDescriptor(provider: MusicProvider, source: PluginManifest.Source,
                                           registration: PluginSourceRegistration, runtime: PluginRuntime,
                                           sessionFingerprint: (@Sendable () -> String?)? = nil) -> PlatformDescriptor {
        var endpoints: [MusicServiceFeature: PlatformEndpoint] = [:]
        for entry in features where registration.has(entry.capability, entry.member) {
            for feature in entry.features { endpoints[feature] = .init("\(entry.capability).\(entry.member)") }
        }
        // Login needs both a way in and a way to restore the session.
        if registration.has("auth@1", "webLogin") || registration.has("auth@1", "submitLoginForm") {
            endpoints[.login] = .init("auth@1")
        }
        let palette = (source.mark?.palette ?? []).compactMap { UInt32($0.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) }
        let home = registration.capabilities["coda.home@1"]
        let blocks: [HomeFeedBlock] = (home?.values["blocks"]?.array ?? []).compactMap { block in
            guard let slot = block["slot"]?.string, let title = block["title"]?.string else { return nil }
            return HomeFeedBlock(slot: HomeDiscoverySlot(slot), title: title,
                                 layout: block["layout"]?.string == "songs" ? .songs : .playlists,
                                 requiresLogin: block["requiresLogin"]?.bool ?? false, isOptional: block["optional"]?.bool ?? true)
        }
        let modules: [HomeModule] = if let names = home?.values["modules"]?.array {
            names.compactMap(\.string).map { name -> HomeModule in
                switch name {
                case "similar": .similar
                case "scenes": .scenes
                case "albums": .albums
                case "artists": .artists
                default: .discovery(HomeDiscoverySlot(name))
                }
            }
        } else {
            // Sensible defaults when a plugin omits `modules`: similar songs
            // first, then its declared blocks, then new albums and top artists.
            (endpoints[.personalizedSuggestions] != nil ? [.similar] : [])
                + blocks.map { .discovery($0.slot) }
                + (endpoints[.newAlbums] != nil ? [.albums] : [])
                + (endpoints[.topArtists] != nil ? [.artists] : [])
        }
        let playback = registration.capabilities["playback.audio@1"]
        var descriptor = PlatformDescriptor(
            provider: provider, name: source.name.localized, shortName: (source.shortName ?? source.name).localized,
            palette: palette.count >= 4 ? Array(palette.prefix(4)) : [0x8E8E93, 0xAEAEB2, 0x636366, 0xC7C7CC],
            glyph: source.mark?.glyph, endpoints: endpoints,
            homeModules: modules, homeFeed: blocks)
        let values = registration.capabilities["recommendations@1"]?.values ?? [:]
        if let title = values["dailyTitle"]?.string { descriptor.dailySongsTitle = title }
        if let title = home?.values["dailyTitle"]?.string { descriptor.homeDailyTitle = title }
        if let mix = home?.values["continuousMix"]?.string {
            descriptor.homeContinuousMix = switch mix {
            case "guessYouLike": .guessYouLike
            case "personalFM": .personalFM
            case "scenes": .scenes
            default: nil
            }
        }
        if let note = values["dailyRefreshNote"]?.string { descriptor.dailySongsRefreshNote = note }
        let library = registration.capabilities["library@1"]?.values ?? [:]
        if let title = library["playlistSectionTitle"]?.string {
            descriptor.playlistSectionTitle = title
        }
        descriptor.followsArtistsByName = library["followsArtistsByName"]?.bool ?? false
        if let limit = library["recentPlaysLimit"]?.int, limit > 0 { descriptor.recentPlaysLimit = limit }
        descriptor.renamesPlaylists = registration.has("mutations@1", "renamePlaylist")
        descriptor.namesOwnQualityTiers = playback?.values["namesOwnTiers"]?.bool ?? false
        descriptor.audioSourceFetchesWholeFile = playback?.values["wholeFile"]?.bool ?? false
        descriptor.likedSongsAlwaysAvailable = library["likedSongsAlwaysAvailable"]?.bool ?? false
        descriptor.listsUnmatchedCloudFiles = registration.capabilities["coda.cloud@1"]?.values["listsUnmatchedFiles"]?.bool ?? false
        descriptor.commentsNeedLogin = registration.capabilities["coda.comments@1"]?.values["needsLogin"]?.bool ?? (provider == .netease)
        if provider == .netease {
            descriptor.guestOfflineScope = "guest"
            descriptor.keepsPlaylistsOffline = true
        }
        descriptor.sessionFingerprint = sessionFingerprint
        // A plugin taking other platforms' songs directly serves them through
        // PluginManager's foreign sources instead.
        if registration.has("search@1", "searchSongs"), registration.has("playback.audio@1", "getAudioSource"),
           playback?.values["foreignSongs"]?.bool != true {
            descriptor.audioSource = ScriptAudioSource(runtime: runtime, sourceID: source.id, mode: .platform)
        }
        return descriptor
    }
}

// MARK: - Session

extension ScriptPlatform {
    var hasSession: Bool { !credentials.isEmpty }
    func sessionUserID(among saved: [MusicAccount]) -> String { profile?.userID ?? credentials.platformUserID }
    var activeUserID: String { profile?.userID ?? credentials.platformUserID }
    var sessionCredentials: [String: String] { credentials }
    var sessionProfile: PlatformProfile? { profile }

    private func pushSession(_ member: String, _ arguments: JSONValue...) {
        let previous = sessionUpdate
        let runtime = runtime, id = source.id
        let has = has("auth@1", member)
        sessionUpdate = Task {
            await previous?.value
            guard has else { return }
            _ = try? await runtime.invoke(source: id, capability: "auth@1", member: member, arguments)
        }
    }

    func restoreSession(_ account: MusicAccount) throws {
        credentials = Self.credentials(of: account)
        fingerprintBox.current = Self.sessionFingerprint(for: provider, credentials: credentials)
        profile = PlatformProfile(userID: account.userID, nickname: account.nickname, avatarURL: account.avatarURL)
        pushSession("restoreSession", .from(credentials))
    }

    /// Keeps the fingerprint, as a renewal on this device does: the account,
    /// and with it the loaded profile and library, stays the same.
    func adoptRenewedSession(_ renewed: [String: String]) {
        guard hasSession, !renewed.isEmpty, renewed != credentials else { return }
        credentials = renewed
        pushSession("restoreSession", .from(renewed))
    }

    /// Identifies a saved session across snapshot checks and sync bindings.
    /// NetEase hashes `MUSIC_U` to stay compatible with pre-plugin snapshots.
    nonisolated static func sessionFingerprint(for provider: MusicProvider, credentials: [String: String]) -> String? {
        guard !credentials.isEmpty else { return nil }
        if provider == .netease,
           let token = credentials["MUSIC_U"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty {
            return SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let canonical = credentials.keys.sorted().map { "\($0)=\(credentials[$0] ?? "")" }.joined(separator: "&")
        return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// An account's credentials with its user ID: accounts the Swift
    /// platforms saved (NetEase's cookies) never carried `userid`.
    nonisolated static func credentials(of account: MusicAccount) -> [String: String] {
        var credentials = account.credentials
        if credentials.platformUserID.isEmpty, !account.userID.isEmpty, !credentials.isEmpty {
            credentials["userid"] = account.userID
        }
        return credentials
    }

    func clearSession() throws {
        credentials = [:]
        fingerprintBox.current = nil
        profile = nil
        pushSession("logout")
    }

    func makeQRLogin() -> PlatformQRLogin? {
        ScriptQRLogin.methods(of: self).isEmpty ? nil : ScriptQRLogin(platform: self)
    }

    func prepareSession() async {
        _ = await renewSessionIfNeeded()
    }

    func maintainSession(onRenewed: @escaping @MainActor () -> Void) -> Task<Void, Never>? {
        guard has("auth@1", "refreshSession") else { return nil }
        return Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.hasSession, AccountStore.shared.provider == self.provider else { return }
                let result = await self.renewSessionIfNeeded()
                if result.renewed, AccountStore.shared.provider == self.provider { onRenewed() }
                guard let delay = result.nextCheckSeconds, delay > 0 else { return }
                try? await Task.sleep(for: .seconds(min(max(delay, 60), 3600)))
            }
        }
    }

    @discardableResult
    private func renewSessionIfNeeded() async -> (renewed: Bool, nextCheckSeconds: Double?) {
        guard hasSession, has("auth@1", "refreshSession") else { return (false, nil) }
        let snapshot = credentials
        guard let value = try? await call("auth@1", "refreshSession", .from(snapshot)) else { return (false, 300) }
        guard credentials == snapshot else { return (false, nil) }
        let nextDelay = value["nextCheckSeconds"]?.double
        let renewed = Self.credentials(value["credentials"])
        guard !renewed.isEmpty, renewed != snapshot else { return (false, nextDelay) }
        credentials = renewed
        if fingerprintBox.current == nil {
            fingerprintBox.current = Self.sessionFingerprint(for: provider, credentials: renewed)
        }
        pushSession("restoreSession", .from(renewed))
        return (true, nextDelay)
    }

    func refreshSessionProfile() async -> Bool {
        guard hasSession, let value = try? await call("auth@1", "getProfile", .from(credentials)),
              let next = Self.profile(value) else { return false }
        let changed = next != profile
        profile = next
        return changed
    }

    func revokeSession(_ credentials: [String: String]) async throws {
        if has("auth@1", "revoke") { _ = try await call("auth@1", "revoke", .from(credentials)) }
    }

    func identify(credentials: [String: String], nickname: String, readsProfile: Bool) async throws -> PlatformProfile {
        // The plugin checks the credentials here; a rejection stands.
        if has("auth@1", "getProfile") {
            let value = try await call("auth@1", "getProfile", .from(credentials))
            if let profile = Self.profile(value) {
                return PlatformProfile(userID: profile.userID, nickname: profile.nickname.isEmpty ? nickname : profile.nickname,
                                       avatarURL: profile.avatarURL, vipType: profile.vipType)
            }
        }
        let id = credentials.platformUserID
        guard !id.isEmpty else { throw PluginError.host("auth-required", String(localized: "登录信息无效")) }
        return PlatformProfile(userID: id, nickname: credentials["nickname"] ?? nickname, avatarURL: credentials["avatar"])
    }

    func acceptsImported(_ account: MusicAccount) -> Bool {
        !account.credentials.isEmpty && !account.userID.isEmpty
            && Self.credentials(of: account).platformUserID == account.userID
    }

    func validity(of account: MusicAccount) async throws -> MusicAccountValidity {
        guard has("auth@1", "validate") else { return .unknown }
        let value = try await call("auth@1", "validate", .from(Self.credentials(of: account)))
        return switch value.string ?? value["status"]?.string {
        case "valid": .valid
        case "invalid": .invalid
        default: .unknown
        }
    }

    func membership(of account: MusicAccount) async throws -> (MusicMembership, PlatformProfile?) {
        guard has("auth@1", "getMembership") else { return (.unknown, nil) }
        let value = try await call("auth@1", "getMembership", .from(Self.credentials(of: account)))
        let name = value.string ?? value["name"]?.string ?? ""
        let membership = MusicMembership(rawValue: name) ?? (value["isMember"]?.bool == false ? .none : .unknown)
        return (membership, value["profile"].flatMap(Self.profile))
    }

    nonisolated static func profile(_ value: JSONValue) -> PlatformProfile? {
        guard let id = value["userId"]?.string, !id.isEmpty else { return nil }
        return PlatformProfile(userID: id, nickname: value["nickname"]?.string ?? "", avatarURL: value["avatarUrl"]?.string,
                               vipType: value["vipType"]?.int ?? 0)
    }

    nonisolated static func credentials(_ value: JSONValue?) -> [String: String] {
        (value?.object ?? [:]).compactMapValues(\.string)
    }
}

/// `auth@1` sign-in. QR: `createQr(channel?)` gives a code, `checkLogin(key)` its state.
/// Phone: `sendSmsCode`, then `smsLogin`. Web: `webLogin`, which opens the platform's page.
@MainActor
final class ScriptQRLogin: PlatformQRLogin {
    private struct ChannelSpec {
        let channel: Channel
        let prompt: String?
        let singleDeviceHint: String?
    }

    private weak var platform: ScriptPlatform?
    private let channelSpecs: [ChannelSpec]
    private var key: String?
    private var promptText = ""
    let pluginID: String
    private let offered: [Method]
    private var relay: AnyCancellable?

    /// Sending a text and signing in may stop at a check of the platform's own,
    /// which the user takes their time over.
    private static let formTimeout: TimeInterval = 10 * 60

    static func methods(of platform: ScriptPlatform) -> [Method] {
        Method.allCases.filter {
            switch $0 {
            case .qr: return platform.has("auth@1", "createQr")
            case .sms: return platform.has("auth@1", "sendSmsCode") && platform.has("auth@1", "smsLogin")
            case .web: return platform.has("auth@1", "webLogin")
            }
        }
    }

    init(platform: ScriptPlatform) {
        self.platform = platform
        pluginID = platform.runtime.manifest.id
        let raw = platform.registration.value("auth@1", "qrChannels")?.array ?? []
        channelSpecs = raw.compactMap { item in
            guard let id = item["id"]?.string, let name = item["name"]?.string else { return nil }
            return ChannelSpec(channel: Channel(id: id, name: name), prompt: item["prompt"]?.string,
                               singleDeviceHint: item["singleDeviceHint"]?.string)
        }
        offered = Self.methods(of: platform)
        super.init()
        channel = channelSpecs.first?.channel
        method = offered.first ?? .qr
        // A page the plugin shows goes over this sign-in; redraw the sheet with it.
        PluginInterface.shared.register(self)
        relay = PluginInterface.shared.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    private var page: PluginWebPage? {
        PluginInterface.shared.page.flatMap { $0.plugin.id == pluginID ? $0 : nil }
    }
    private var webSession: PluginWebSession? {
        PluginInterface.shared.webSession.flatMap { $0.isOverSignIn && $0.pluginID == pluginID ? $0 : nil }
    }
    override var verification: AnyView? {
        if let webSession { return AnyView(PluginWebSessionView(session: webSession).id(webSession.id).interactiveDismissDisabled()) }
        return page.map { AnyView(PluginWebPageView(page: $0).id($0.id).interactiveDismissDisabled()) }
    }
    override func cancelVerification() {
        webSession?.cancel()
        page?.dismiss()
    }

    private var selectedSpec: ChannelSpec? { channelSpecs.first { $0.channel.id == channel?.id } ?? channelSpecs.first }

    override var channels: [Channel] { channelSpecs.map(\.channel) }
    override var prompt: String {
        if !promptText.isEmpty { return promptText }
        if let spec = selectedSpec?.prompt { return spec }
        return ""
    }
    override var singleDeviceHint: String? { selectedSpec?.singleDeviceHint }
    override var hasPendingCode: Bool { key != nil }
    override func discardPendingCode() { key = nil; promptText = "" }
    override func cancel() {
        if let key { abandon(key) }
        cancelForm()
    }
    override func cancelForm() {
        cancelVerification()
        guard let platform, platform.has("auth@1", "cancelLogin") else { return }
        Task { _ = try? await platform.call("auth@1", "cancelLogin") }
    }

    override var methods: [Method] { offered }

    override func sendSmsCode(phone: String) async throws -> Int {
        let result = try await form("sendSmsCode", .object(["phone": .string(phone), "countryCode": .string("86")]))
        return Int(result["resendSeconds"]?.double ?? 60)
    }
    override func signIn(phone: String, smsCode: String) async throws -> Confirmed {
        try confirmed(await form("smsLogin", .object(["phone": .string(phone), "countryCode": .string("86"), "code": .string(smsCode)])))
    }
    override func signInOnWeb() async throws -> Confirmed { try confirmed(await form("webLogin")) }

    private func form(_ member: String, _ arguments: JSONValue...) async throws -> JSONValue {
        guard let platform else { throw PluginError.notRunning }
        return try await platform.call("auth@1", member, arguments.first ?? .object([:]), timeout: Self.formTimeout)
    }
    private func confirmed(_ value: JSONValue) throws -> Confirmed {
        let credentials = ScriptPlatform.credentials(value["credentials"])
        guard !credentials.isEmpty else { throw PluginError.host("script", String(localized: "平台没有返回登录凭证")) }
        return Confirmed(credentials: credentials,
                         nickname: value["nickname"]?.string ?? credentials["nickname"] ?? platform?.descriptor.name ?? "")
    }
    private func abandon(_ key: String) {
        guard let platform, platform.has("auth@1", "cancelQr") else { return }
        Task { _ = try? await platform.call("auth@1", "cancelQr", .string(key)) }
    }

    override func run() async throws -> Confirmed? {
        guard let platform else { return nil }
        let appName = selectedSpec?.channel.name ?? platform.descriptor.name
        let key: String
        if let pending = self.key {
            key = pending
        } else {
            beginNewCode()
            let qr: JSONValue
            if let channelID = channel?.id {
                qr = try await platform.call("auth@1", "createQr", .string(channelID))
            } else {
                qr = try await platform.call("auth@1", "createQr")
            }
            if Task.isCancelled {
                if let code = qr["key"]?.string { abandon(code) }
                throw CancellationError()
            }
            guard let code = qr["key"]?.string else { throw PluginError.host("script", "createQr returned no key") }
            if let image = qr["imageBase64"]?.string, let data = Data(base64Encoded: image) {
                self.image = PlatformImage(data: data)
            } else if let url = qr["url"]?.string {
                self.image = Self.qrImage(url)
            }
            promptText = qr["prompt"]?.string ?? selectedSpec?.prompt ?? String(localized: "请使用\(appName) App 扫码并确认登录")
            status = String(localized: "等待扫码")
            key = code
            self.key = code
        }
        return try await poll(confirmingIn: appName) { [weak platform] in
            guard let platform else { return .expired }
            let state = try await platform.call("auth@1", "checkLogin", .string(key))
            switch state["status"]?.string {
            case "scanned": return .scanned
            case "expired": return .expired
            case "error":
                let message = state["message"]?.string ?? String(localized: "登录失败")
                RunLog.error(.account, "\(platform.descriptor.name) 扫码登录失败：\(message)")
                return .error(message)
            case "confirmed":
                let credentials = ScriptPlatform.credentials(state["credentials"])
                return .success(Confirmed(credentials: credentials,
                                          nickname: state["nickname"]?.string ?? credentials["nickname"] ?? appName))
            default: return .waiting
            }
        }
    }
}

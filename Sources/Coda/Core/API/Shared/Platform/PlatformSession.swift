import Foundation

/// Who a session or a set of credentials belongs to, mapped from the platform's own profile.
struct PlatformProfile: Equatable, Sendable {
    let userID: String
    var nickname: String
    var avatarURL: String? = nil
    /// The platform's own VIP code, when its profile carries one (KuGou).
    var vipType = 0
}

/// A platform's login session and the accounts saved for it. Every platform
/// has one; the account manager and the account store only talk to this.
@MainActor
protocol PlatformSession: AnyObject {
    /// Whether the platform's own session is signed in, active platform or not.
    var hasSession: Bool { get }
    /// The user ID behind the session, "" without one. `saved` lets a
    /// platform whose session carries no ID find the saved account it belongs to.
    func sessionUserID(among saved: [MusicAccount]) -> String
    /// The user ID of the account in use when this platform is the active one.
    var activeUserID: String { get }
    /// The session's credentials, as saved in the account list.
    var sessionCredentials: [String: String] { get }
    /// The session's profile as cached locally; nil when the platform reads it
    /// from its own account endpoint instead.
    var sessionProfile: PlatformProfile? { get }

    func restoreSession(_ account: MusicAccount) throws
    /// Newer credentials of the account in use, renewed on another device.
    func adoptRenewedSession(_ credentials: [String: String])
    func clearSession() throws
    /// A new QR sign-in attempt for Coda's login sheet.
    func makeQRLogin() -> PlatformQRLogin?

    /// Readies a session just restored or activated (e.g. renews an expiring key).
    func prepareSession() async
    /// Keeps the active session alive while the app runs; `onRenewed` saves the new credentials.
    func maintainSession(onRenewed: @escaping @MainActor () -> Void) -> Task<Void, Never>?
    /// Re-reads the session's profile from the platform. False when the
    /// platform has nothing newer than `sessionProfile`.
    func refreshSessionProfile() async -> Bool
    /// The signed-in account as Coda shows it, from what is cached locally; nil when nothing is.
    func cachedAccount() -> UserProfile?
    /// Reads the signed-in account from the platform.
    func refreshAccount() async throws -> AccountRefresh
    /// Ends a session on the platform's side after its credentials were cleared here.
    func revokeSession(_ credentials: [String: String]) async throws
    /// Checks scanned, typed or imported credentials and reads whom they belong to.
    /// `readsProfile` also fetches the nickname and avatar where that takes a request.
    func identify(credentials: [String: String], nickname: String, readsProfile: Bool) async throws -> PlatformProfile
    /// Whether an imported account's credentials are well-formed, before anything is written.
    func acceptsImported(_ account: MusicAccount) -> Bool
    /// Whether a saved account's credentials still sign in.
    func validity(of account: MusicAccount) async throws -> MusicAccountValidity
    /// The saved account's membership, plus a fresher profile when the saved one is a placeholder.
    func membership(of account: MusicAccount) async throws -> (MusicMembership, PlatformProfile?)
}

/// What reading the signed-in account found.
enum AccountRefresh {
    /// Nothing newer than `cachedAccount()`.
    case unchanged
    /// The credentials no longer sign in.
    case signedOut
    case account(UserProfile)
}

extension PlatformSession {
    func makeQRLogin() -> PlatformQRLogin? { nil }
    func adoptRenewedSession(_ credentials: [String: String]) {}
    func prepareSession() async {}
    func maintainSession(onRenewed: @escaping @MainActor () -> Void) -> Task<Void, Never>? { nil }
    func refreshSessionProfile() async -> Bool { false }
    func revokeSession(_ credentials: [String: String]) async throws {}
}

extension MusicPlatform {
    /// A profile mapped into Coda: the account becomes a catalog handle, as
    /// the platform's user IDs are not Coda's.
    func account(from session: PlatformProfile) -> UserProfile? {
        let id = PlatformCatalogStore.identifier(provider: provider, kind: "account", value: session.userID)
        let nickname = session.nickname.isEmpty ? "\(provider.name)用户 \(session.userID)" : session.nickname
        var object: [String: Any] = ["userId": id, "nickname": nickname, "vipType": session.vipType]
        object["avatarUrl"] = session.avatarURL
        return try? PlatformCatalogStore.decode(UserProfile.self, object)
    }

    func cachedAccount() -> UserProfile? { sessionProfile.flatMap(account(from:)) }

    func refreshAccount() async throws -> AccountRefresh {
        guard await refreshSessionProfile(), let account = cachedAccount() else { return .unchanged }
        return .account(account)
    }
}

/// Credentials that carry their owner as `userid` (Qishui, Bodian, KuGou).
extension [String: String] {
    var platformUserID: String { self["userid"] ?? "" }
}

import Foundation

/// The sign-in a login page is in the middle of: the platform, its code or
/// form, and the task that waits for confirmation and saves the account.
///
/// Held by the view that presents the login sheet, never by anything inside
/// it. When the app comes back from another app, iOS tears a sheet's content
/// down and builds it again several times, losing every `@State` and
/// `@StateObject` in it. Kept in there, the code was replaced by a new one and
/// a confirmation that was just arriving got cancelled. The presenter calls
/// `end()` when the sheet is dismissed.
@MainActor
final class PlatformLoginSession: ObservableObject {
    private struct Attempt {
        let provider: MusicProvider
        weak var platform: (any MusicPlatform)?
        let login: PlatformQRLogin
        var hasStarted = false
    }

    /// The platform picked in the switcher; nil until the user picks one.
    @Published private(set) var selection: MusicProvider?
    /// What the phone form or the web page is waiting for.
    enum Activity { case sendingCode, signingIn }
    @Published private(set) var activity: Activity?
    /// A confirmed login is being saved; the page holds still meanwhile.
    @Published private(set) var isSaving = false
    /// The account is saved and the page can close.
    @Published private(set) var isFinished = false

    private var attempt: Attempt?
    private var runner: (id: UUID, task: Task<Void, Never>)?
    private let platform: @MainActor (MusicProvider) -> any MusicPlatform

    init(platform: @escaping @MainActor (MusicProvider) -> any MusicPlatform = { $0.platform }) {
        self.platform = platform
    }

    deinit {
        runner?.task.cancel()
        if let login = attempt?.login { Task { @MainActor in login.cancel() } }
    }

    func select(_ provider: MusicProvider) {
        guard !isSaving else { return }
        endAttempt()
        selection = provider
    }

    /// The sign-in in progress on `provider`. It is replaced only when another
    /// platform is shown or the plugin behind this one was restarted.
    func login(for provider: MusicProvider) -> PlatformQRLogin {
        let platform = platform(provider)
        if let attempt, isSaving || (attempt.provider == provider && attempt.platform === platform) { return attempt.login }
        endAttempt()
        let login = platform.makeQRLogin() ?? PlatformQRLogin()
        attempt = Attempt(provider: provider, platform: platform, login: login)
        return login
    }

    /// The sheet was dismissed: gives up what is pending and starts over next time.
    func end() {
        endAttempt()
        selection = nil
        isFinished = false
    }

    /// A plugin was installed, removed or restarted: the page looks up its platform again.
    func platformsChanged() { objectWillChange.send() }

    /// Shows the first code, or picks up the pending one if its loop ended.
    /// Called whenever the page appears, so it leaves a running loop alone, and
    /// an expired or failed code until the user asks for a new one.
    func start(addsAccount: Bool) {
        guard let attempt, attempt.login.method == .qr, runner == nil, !isFinished,
              !attempt.hasStarted || attempt.login.canResume else { return }
        run(addsAccount: addsAccount)
    }

    /// Only the user asks for a new code: the refresh button or another channel.
    func requestNewCode(addsAccount: Bool) {
        guard let attempt, !isSaving else { return }
        attempt.login.discardPendingCode()
        run(addsAccount: addsAccount)
    }

    /// Another way to sign in. A QR code still waiting is picked up again when
    /// the user comes back to it.
    func select(_ method: PlatformQRLogin.Method, addsAccount: Bool) {
        guard let login = attempt?.login, !isSaving, login.method != method else { return }
        stopRunner()
        login.cancelForm()
        login.message = nil
        login.method = method
        if method == .qr { run(addsAccount: addsAccount) }
    }

    func sendSmsCode() {
        guard let login = attempt?.login, activity == nil, !isSaving else { return }
        guard let phone = PlatformQRLogin.mainlandPhone(login.phone) else {
            login.message = String(localized: "请填写 11 位大陆手机号")
            return
        }
        login.phone = phone
        login.codeSent = false
        perform(.sendingCode) { login in
            let seconds = try await login.sendSmsCode(phone: phone)
            login.resendDate = Date().addingTimeInterval(TimeInterval(min(max(seconds, 1), 600)))
            login.codeSent = true
            return nil
        }
    }

    func signInWithSms(addsAccount: Bool) {
        guard let login = attempt?.login, activity == nil, !isSaving else { return }
        guard let phone = PlatformQRLogin.mainlandPhone(login.phone), let code = PlatformQRLogin.smsCode(login.smsCode) else {
            login.message = String(localized: "请填写手机号和短信中的验证码")
            return
        }
        perform(.signingIn, addsAccount: addsAccount) { try await $0.signIn(phone: phone, smsCode: code) }
    }

    func signInOnWeb(addsAccount: Bool) {
        guard activity == nil, !isSaving else { return }
        perform(.signingIn, addsAccount: addsAccount) { try await $0.signInOnWeb() }
    }

    private func perform(_ activity: Activity, addsAccount: Bool = false,
                         _ step: @escaping @MainActor (PlatformQRLogin) async throws -> PlatformQRLogin.Confirmed?) {
        attempt?.login.message = nil
        self.activity = activity
        launch(addsAccount: addsAccount, step)
    }

    private func run(addsAccount: Bool) {
        attempt?.hasStarted = true
        launch(addsAccount: addsAccount) { try await $0.run() }
    }

    /// Runs one step of the sign-in, replacing the one before, and saves the account it confirms.
    private func launch(addsAccount: Bool,
                        _ step: @escaping @MainActor (PlatformQRLogin) async throws -> PlatformQRLogin.Confirmed?) {
        guard let current = attempt else { return }
        runner?.task.cancel()
        let id = UUID()
        let (provider, login) = (current.provider, current.login)
        runner = (id, Task { [weak self] in
            do {
                if let confirmed = try await step(login) {
                    await self?.save(confirmed, provider: provider, login: login, addsAccount: addsAccount)
                }
            } catch is CancellationError {
            } catch let error as PluginError where error.code == "cancelled" && login.method != .qr {
                // The user closed the platform's page.
            } catch {
                if !Task.isCancelled {
                    RunLog.error(.account, "\(provider.name) 登录失败（\(login.method.rawValue)）：\(RunLog.describe(error))")
                    Self.report(error.localizedDescription, on: login)
                }
            }
            if let self, self.runner?.id == id { self.runner = nil; self.activity = nil }
        })
    }

    /// The QR page has a status line of its own.
    private static func report(_ text: String, on login: PlatformQRLogin) {
        if login.method == .qr { login.status = text } else { login.message = text }
    }

    private func stopRunner() {
        runner?.task.cancel()
        runner = nil
        activity = nil
    }

    private func endAttempt() {
        stopRunner()
        attempt?.login.cancel()
        attempt = nil
    }

    private func save(_ confirmed: PlatformQRLogin.Confirmed, provider: MusicProvider, login: PlatformQRLogin, addsAccount: Bool) async {
        RunLog.info(.account, "\(provider.name) 登录成功，\(addsAccount ? "添加账号" : "保存并启用")")
        isSaving = true
        defer { isSaving = false }
        do {
            if addsAccount {
                let item = try await QRLoginForeground.retrying {
                    try await MusicAccountManager.shared.addAccount(provider: provider, credentials: confirmed.credentials, nickname: confirmed.nickname)
                }
                ToastCenter.shared.show(MusicAccountManager.shared.addedMessage(for: item))
            } else {
                try await QRLoginForeground.retrying {
                    try await MusicAccountManager.shared.saveAndActivate(provider: provider, credentials: confirmed.credentials, nickname: confirmed.nickname)
                }
            }
            isFinished = true
        } catch is CancellationError {
        } catch {
            RunLog.error(.account, "\(provider.name) 登录凭证保存失败：\(RunLog.describe(error))")
            Self.report(error.localizedDescription, on: login)
        }
    }
}

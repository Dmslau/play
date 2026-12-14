import Foundation
import Testing
@testable import CodaCore

/// A sign-in outlives the views that show it: returning from another app makes
/// them appear again several times, which must not touch the pending code.
@MainActor
struct PlatformLoginSessionTests {
    private final class FakeLogin: PlatformQRLogin {
        var codes = 0
        var runs = 0
        var cancels = 0
        var expires = false
        private var pending = false
        var sent: [String] = []
        var formsCancelled = 0
        var signInError: Error?
        override var methods: [Method] { [.qr, .sms, .web] }
        override func cancelForm() { formsCancelled += 1 }
        override func sendSmsCode(phone: String) async throws -> Int { sent.append(phone); return 42 }
        override func signIn(phone: String, smsCode: String) async throws -> Confirmed { throw signInError ?? CancellationError() }
        override func signInOnWeb() async throws -> Confirmed { throw signInError ?? CancellationError() }
        override var hasPendingCode: Bool { pending }
        override func discardPendingCode() { pending = false }
        override func cancel() { cancels += 1 }
        override func run() async throws -> Confirmed? {
            runs += 1
            if !pending { codes += 1; pending = true }
            if expires { pending = false; return nil }
            try await Task.sleep(for: .seconds(60))
            return nil
        }
    }

    @MainActor
    private final class Fixture {
        let provider = MusicProvider(rawValue: "login-session-test")!
        var made: [FakeLogin] = []
        var expires = false

        /// Its own lookup: the shared registry belongs to the tests running alongside.
        private lazy var platform = makePlatform()
        lazy var session = PlatformLoginSession { [unowned self] _ in platform }

        func restartPlugin() { platform = makePlatform() }

        private func makePlatform() -> StubMusicPlatform {
            StubMusicPlatform(
                descriptor: PlatformDescriptor(provider: provider, name: "Test", shortName: "Test", palette: [0], endpoints: [:]),
                qrLogin: { [unowned self] in
                    let login = FakeLogin()
                    login.expires = expires
                    made.append(login)
                    return login
                })
        }
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(50)) }

    @Test func reappearingKeepsTheCodeAndTheRunningLoop() async throws {
        let fixture = Fixture()
        let session = fixture.session
        let login = session.login(for: fixture.provider)
        session.start(addsAccount: true)
        try await settle()
        for _ in 0..<3 {
            #expect(session.login(for: fixture.provider) === login)
            session.start(addsAccount: true)
        }
        try await settle()
        #expect(fixture.made.count == 1)
        #expect(fixture.made[0].codes == 1)
        #expect(fixture.made[0].runs == 1)
        #expect(fixture.made[0].cancels == 0)
    }

    @Test func onlyARequestIssuesAnotherCode() async throws {
        let fixture = Fixture()
        fixture.expires = true
        let session = fixture.session
        _ = session.login(for: fixture.provider)
        session.start(addsAccount: true)
        try await settle()
        session.start(addsAccount: true)
        try await settle()
        #expect(fixture.made[0].codes == 1)
        session.requestNewCode(addsAccount: true)
        try await settle()
        #expect(fixture.made[0].codes == 2)
    }

    @Test func aRestartedPluginGetsANewSignIn() async throws {
        let fixture = Fixture()
        let session = fixture.session
        let first = session.login(for: fixture.provider)
        fixture.restartPlugin()
        #expect(session.login(for: fixture.provider) !== first)
        #expect(fixture.made[0].cancels == 1)
    }

    @Test func closingThePageCancelsTheSignIn() async throws {
        let fixture = Fixture()
        let session = fixture.session
        let first = session.login(for: fixture.provider)
        session.start(addsAccount: true)
        try await settle()
        session.end()
        #expect(fixture.made[0].cancels == 1)
        // Opening it again is a new sign-in.
        #expect(session.login(for: fixture.provider) !== first)
        session.start(addsAccount: true)
        try await settle()
        #expect(fixture.made[1].codes == 1)
    }

    @Test func switchingToThePhoneFormKeepsTheCodeForLater() async throws {
        let fixture = Fixture()
        let session = fixture.session
        _ = session.login(for: fixture.provider)
        session.start(addsAccount: true)
        try await settle()
        let login = fixture.made[0]
        session.select(.sms, addsAccount: true)
        // Coming back from the Messages app must not start the QR loop.
        session.start(addsAccount: true)
        try await settle()
        #expect(login.runs == 1)
        session.select(.qr, addsAccount: true)
        try await settle()
        #expect(login.runs == 2)
        #expect(login.codes == 1)
        #expect(login.cancels == 0)
        session.end()
    }

    @Test func thePhoneFormSendsOneCodeAndReportsFailures() async throws {
        let fixture = Fixture()
        let session = fixture.session
        let login = try #require(session.login(for: fixture.provider) as? FakeLogin)
        session.select(.sms, addsAccount: true)
        login.phone = "12345"
        session.sendSmsCode()
        #expect(login.sent.isEmpty)
        #expect(login.message != nil)
        login.phone = "+86 138-0000-0000"
        session.sendSmsCode()
        session.sendSmsCode()
        #expect(session.activity == .sendingCode)
        try await settle()
        #expect(login.sent == ["13800000000"])
        #expect(session.activity == nil)
        #expect(try #require(login.resendDate).timeIntervalSinceNow > 30)
        login.smsCode = "123456"
        login.signInError = PluginError.host("rejected", "wrong code")
        session.signInWithSms(addsAccount: true)
        try await settle()
        #expect(login.message == "wrong code")
        #expect(!session.isFinished)
        // Closing the platform's page is not a failure.
        session.select(.web, addsAccount: true)
        login.signInError = PluginError.host("cancelled", "closed")
        session.signInOnWeb(addsAccount: true)
        try await settle()
        #expect(login.message == nil)
        #expect(session.activity == nil)
    }

    @Test func phoneNumbersAndCodes() {
        #expect(PlatformQRLogin.mainlandPhone("138 0000 0000") == "13800000000")
        #expect(PlatformQRLogin.mainlandPhone("+86 13800000000") == "13800000000")
        #expect(PlatformQRLogin.mainlandPhone("008613800000000") == "13800000000")
        for text in ["", "1380000000", "23800000000", "138000000001"] { #expect(PlatformQRLogin.mainlandPhone(text) == nil, "\(text)") }
        #expect(PlatformQRLogin.smsCode("12 34 56") == "123456")
        #expect(PlatformQRLogin.smsCode("12") == nil)
    }
}

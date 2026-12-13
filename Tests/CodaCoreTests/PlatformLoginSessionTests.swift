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
}

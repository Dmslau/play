import Foundation
import Testing
@testable import CodaCore

/// Devices of one user around a shared folder, each with its own defaults,
/// repository connection and list.
@MainActor
private final class Household<Value: SyncedItem> {
    @MainActor
    final class Device {
        let id: UUID
        let list = FakeList<Value>()
        let repository = SyncRepository()
        let connection = UUID()
        let suite = "coda-collection-\(UUID())"
        let defaults: UserDefaults
        let domain: SyncRepository.Domain
        private(set) var sync: CollectionSync<Value>
        var clock: SyncRevisionClock

        init(domain: SyncRepository.Domain, root: URL) async throws {
            let id = UUID()
            self.id = id
            self.domain = domain
            defaults = try #require(UserDefaults(suiteName: suite))
            sync = CollectionSync(domain: domain, source: list.source, defaults: defaults)
            clock = SyncRevisionClock(defaults: defaults, deviceID: id, deviceName: "Fixture")
            _ = try await repository.connect(to: root, connectionID: connection)
        }

        func round(reading: Bool = true) async throws {
            try await sync.synchronize(reading: reading, repository: repository, connectionID: connection, clock: clock)
        }

        /// The app quits and starts again; `identity` changes when its backup
        /// is restored to another device.
        func relaunch(identity: UUID? = nil) {
            sync = CollectionSync(domain: domain, source: list.source, defaults: defaults)
            clock = SyncRevisionClock(defaults: defaults, deviceID: identity ?? id, deviceName: "Fixture")
        }
    }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent("coda-collection-\(UUID())")
    let domain: SyncRepository.Domain
    private var devices: [Device] = []

    init(_ domain: SyncRepository.Domain) { self.domain = domain }

    func device() async throws -> Device {
        let device = try await Device(domain: domain, root: root)
        devices.append(device)
        return device
    }

    func file(_ device: Device) -> URL {
        root.appendingPathComponent("Coda/Devices/\(device.id.uuidString)/\(domain.rawValue).json")
    }

    func tearDown() {
        for device in devices { device.defaults.removePersistentDomain(forName: device.suite) }
        try? FileManager.default.removeItem(at: root)
    }
}

@Suite("Account and plugin sync", .serialized)
@MainActor
struct CollectionSyncTests {
    @Test func signInAndSignOutReachTheOtherDevice() async throws {
        let home = Household<SyncedAccount>(.accounts)
        defer { home.tearDown() }
        let mac = try await home.device(), phone = try await home.device()
        let qq = SyncedAccount.fixture("1"), kugou = SyncedAccount.fixture("2", provider: .kugou)
        mac.list.items = [qq.id: qq, kugou.id: kugou]
        try await mac.round()
        try await phone.round()
        #expect(phone.list.items == mac.list.items)
        #expect(phone.list.rounds == 1)

        phone.list.items[qq.id] = nil
        phone.sync.recordRemoval(qq.id)
        try await phone.round(reading: false)
        try await mac.round()
        #expect(mac.list.items == [kugou.id: kugou])
        #expect(mac.list.removed == [qq.id])
        // Signed out everywhere, and nobody brings it back.
        for device in [phone, mac, phone] { try await device.round() }
        #expect(phone.list.items == [kugou.id: kugou] && mac.list.items == phone.list.items)

        // Signing in again later wins over the sign-out.
        mac.list.items[qq.id] = qq
        try await mac.round(reading: false)
        try await phone.round()
        #expect(phone.list.items[qq.id] == qq)
    }

    @Test func renewedCredentialsReplaceOldOnesAndDoNotBounce() async throws {
        let home = Household<SyncedAccount>(.accounts)
        defer { home.tearDown() }
        let mac = try await home.device(), phone = try await home.device()
        let old = SyncedAccount.fixture("1", token: "old")
        mac.list.items = [old.id: old]
        for device in [mac, phone] { try await device.round() }
        let renewed = SyncedAccount.fixture("1", token: "renewed")
        phone.list.items[old.id] = renewed
        for device in [phone, mac] { try await device.round() }
        #expect(mac.list.items[old.id] == renewed)
        let files = try [mac, phone].map { try Data(contentsOf: home.file($0)) }
        // A nickname each device refreshes by itself is not an edit.
        mac.list.items[old.id]?.nickname = "Renamed"
        for device in [mac, phone, mac, phone] { try await device.round() }
        #expect(try [mac, phone].map { try Data(contentsOf: home.file($0)) } == files)
        #expect(mac.list.applied.count == 1 && phone.list.applied.count == 1)
    }

    /// An empty list nobody emptied (an unreadable keychain) must never sign
    /// the user out everywhere.
    @Test func missingItemsAreRestoredNotDeleted() async throws {
        let home = Household<SyncedAccount>(.accounts)
        defer { home.tearDown() }
        let mac = try await home.device(), phone = try await home.device()
        let account = SyncedAccount.fixture("1")
        mac.list.items = [account.id: account]
        for device in [mac, phone] { try await device.round() }
        // Only this device ever published it, and the round is publish-only.
        mac.list.items = [:]
        mac.relaunch()
        try await mac.round(reading: false)
        #expect(mac.list.items == [account.id: account])
        try await phone.round()
        #expect(phone.list.items == [account.id: account] && phone.list.removed.isEmpty)
    }

    @Test func backupRestoredToAnotherDeviceDeletesNothing() async throws {
        let home = Household<SyncedAccount>(.accounts)
        defer { home.tearDown() }
        let mac = try await home.device(), phone = try await home.device()
        let account = SyncedAccount.fixture("1")
        phone.list.items = [account.id: account]
        for device in [phone, mac] { try await device.round() }
        phone.sync.recordRemoval("qq:other")
        phone.list.items = [:]
        phone.relaunch(identity: UUID())
        for device in [phone, mac] { try await device.round() }
        #expect(phone.list.items == [account.id: account] && mac.list.items == phone.list.items)
    }

    @Test func removalSurvivesAQuitBeforeItIsPublished() async throws {
        let home = Household<SyncedAccount>(.accounts)
        defer { home.tearDown() }
        let mac = try await home.device(), phone = try await home.device()
        let account = SyncedAccount.fixture("1")
        mac.list.items = [account.id: account]
        for device in [mac, phone] { try await device.round() }
        phone.list.items = [:]
        phone.sync.recordRemoval(account.id)
        phone.relaunch()
        for device in [phone, mac] { try await device.round() }
        #expect(phone.list.items.isEmpty && mac.list.items.isEmpty)
    }

    @Test func firstConnectionKeepsWhatTheDeviceAlreadyHas() async throws {
        let home = Household<SyncedAccount>(.accounts)
        defer { home.tearDown() }
        let mac = try await home.device(), phone = try await home.device()
        let account = SyncedAccount.fixture("1")
        mac.list.items = [account.id: account]
        try await mac.round()
        mac.list.items = [:]
        mac.sync.recordRemoval(account.id)
        try await mac.round()
        // The phone joins afterwards, still signed in: an old sign-out is not its own.
        phone.list.items = [account.id: account]
        for device in [phone, mac] { try await device.round() }
        #expect(phone.list.items == [account.id: account] && mac.list.items == phone.list.items)
    }

    @Test func postponedItemsAreAppliedLaterAndNotPublishedAsEdits() async throws {
        let home = Household<SyncedAccount>(.accounts)
        defer { home.tearDown() }
        let mac = try await home.device(), phone = try await home.device()
        let newer = SyncedAccount.fixture("1", token: "newer"), older = SyncedAccount.fixture("1", token: "older")
        mac.list.items = [newer.id: newer]
        try await mac.round()
        phone.list.items = [older.id: older]
        phone.list.outcome = .later
        for device in [phone, mac] { try await device.round() }
        #expect(mac.list.items[newer.id] == newer)
        phone.list.outcome = .applied
        try await phone.round()
        #expect(phone.list.items[newer.id] == newer)
    }

    @Test(arguments: ["malformed", "downloading"])
    func anUnreadableDeviceHidesOnlyItsOwnEdits(failure: String) async throws {
        let home = Household<SyncedAccount>(.accounts)
        defer { home.tearDown() }
        let mac = try await home.device(), pad = try await home.device(), phone = try await home.device()
        let first = SyncedAccount.fixture("1"), second = SyncedAccount.fixture("2")
        mac.list.items = [first.id: first]
        try await mac.round()
        pad.list.items = [second.id: second]
        try await pad.repository.write(SyncRecord(revision: .init(counter: 1, deviceID: pad.id), deviceName: "iPad",
                                                  payload: SyncedCollection<SyncedAccount>()), domain: .accounts, connectionID: pad.connection)
        let file = home.file(pad)
        if failure == "malformed" {
            try Data("invalid JSON".utf8).write(to: file)
            try await phone.round()
            #expect(phone.list.items == [first.id: first])
        } else {
            // What iOS 16 shows for a file iCloud has not downloaded yet: its
            // edits are unknown, so nothing may be decided without them.
            try FileManager.default.moveItem(at: file, to: file.deletingLastPathComponent().appendingPathComponent(".accounts.json.icloud"))
            await #expect(throws: SyncError.self) { try await phone.round() }
            #expect(phone.list.items.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: home.file(phone).path))
        }
    }

    @Test func aForcedUploadRewritesOnlyThisDevicesRecord() async throws {
        let home = Household<SyncedAccount>(.accounts)
        defer { home.tearDown() }
        let mac = try await home.device(), phone = try await home.device()
        let account = SyncedAccount.fixture("1")
        mac.list.items = [account.id: account]
        for device in [mac, phone] { try await device.round() }
        let other = try Data(contentsOf: home.file(mac))
        try FileManager.default.removeItem(at: home.file(phone))
        phone.sync.forcePublication()
        try await phone.round(reading: false)
        #expect(FileManager.default.fileExists(atPath: home.file(phone).path))
        #expect(try Data(contentsOf: home.file(mac)) == other)
    }

    @Test func credentialsStayOutOfUserDefaults() async throws {
        let home = Household<SyncedAccount>(.accounts)
        defer { home.tearDown() }
        let mac = try await home.device()
        let account = SyncedAccount.fixture("1", token: "very-secret-token")
        mac.list.items = [account.id: account]
        try await mac.round()
        let saved = try #require(mac.defaults.data(forKey: "sync.collection.accounts"))
        #expect(!String(decoding: saved, as: UTF8.self).contains("very-secret-token"))
    }

    // MARK: Plugins

    private func plugin(_ version: String, digest: Character, approved: Bool = true) -> SyncedPlugin {
        SyncedPlugin(package: .init(version: version, digest: String(repeating: digest, count: 64), origin: .file("x.codaplugin"),
                                    approved: approved, states: ["qq": .enabled]))
    }

    @Test func uninstallAndUpdatesReachTheOtherDeviceAndOlderCopiesYield() async throws {
        let home = Household<SyncedPlugin>(.plugins)
        defer { home.tearDown() }
        let mac = try await home.device(), phone = try await home.device()
        let old = plugin("1.0.0", digest: "a"), new = plugin("1.0.1", digest: "b")
        phone.list.items = ["qq": old]
        mac.list.items = ["qq": new]
        // The older copy publishes first; the newer one still wins on first contact.
        for device in [phone, mac, phone] { try await device.round() }
        #expect(phone.list.items["qq"] == new && mac.list.items["qq"] == new)
        mac.list.items = [:]
        mac.sync.recordRemoval("qq")
        for device in [mac, phone] { try await device.round() }
        #expect(phone.list.items.isEmpty && phone.list.removed == ["qq"])
    }

    @Test func packagesRoundTripWithTheirDigestAndUnsafeOnesAreRefused() async throws {
        let home = Household<SyncedPlugin>(.plugins)
        defer { home.tearDown() }
        let mac = try await home.device(), phone = try await home.device()
        let source = home.root.appendingPathComponent("source"), target = home.root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: source.appendingPathComponent("lib"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: source.appendingPathComponent("plugin.json"))
        try Data("main".utf8).write(to: source.appendingPathComponent("lib/index.js"))
        try Data("sig".utf8).write(to: source.appendingPathComponent(PluginArchive.signatureFile))
        let digest = try PluginArchive.digest(of: source)
        let files = try PluginArchive.files(in: source)
        #expect(Set(files.keys) == ["plugin.json", "lib/index.js", PluginArchive.signatureFile])

        await #expect(throws: SyncError.self) { try await phone.repository.readPackage(digest, connectionID: phone.connection) }
        try await mac.repository.writePackage(files, digest: digest, deviceID: mac.id, connectionID: mac.connection)
        #expect(await mac.repository.hasPackage(digest, deviceID: mac.id))
        let received = try await phone.repository.readPackage(digest, connectionID: phone.connection)
        try PluginArchive.write(received, to: target)
        #expect(try PluginArchive.digest(of: target) == digest)

        await mac.repository.prunePackages(keeping: [digest], deviceID: mac.id)
        #expect(await mac.repository.hasPackage(digest, deviceID: mac.id))
        await mac.repository.prunePackages(keeping: [], deviceID: mac.id)
        #expect(await !mac.repository.hasPackage(digest, deviceID: mac.id))

        #expect(throws: PluginArchive.Failure.self) { try PluginArchive.write(["../escape.js": Data()], to: target) }
        await #expect(throws: SyncError.self) {
            try await mac.repository.writePackage(files, digest: "../../escape", deviceID: mac.id, connectionID: mac.connection)
        }
    }

    // MARK: Service

    @Test func eachDeviceChoosesWhetherAccountsAndPluginsTakePart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("coda-sync-choice-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let suites = ["coda-choice-a-\(UUID())", "coda-choice-b-\(UUID())"]
        defer { for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) } }
        let accounts = [FakeList<SyncedAccount>(), FakeList<SyncedAccount>()]
        let plugins = [FakeList<SyncedPlugin>(), FakeList<SyncedPlugin>()]
        let identities = [UUID(), UUID()]
        func service(_ index: Int) throws -> SyncService {
            let identity = identities[index]
            return SyncService(defaults: try #require(UserDefaults(suiteName: suites[index])), accounts: accounts[index].source,
                               plugins: plugins[index].source, deviceIdentity: { identity }, playbackContext: { (nil, nil) })
        }
        let mac = try service(0), phone = try service(1)
        let first = SyncedAccount.fixture("1"), second = SyncedAccount.fixture("2")
        accounts[0].items = [first.id: first, second.id: second]
        plugins[0].items = ["qq": plugin("1.0.0", digest: "a")]
        // Chosen before connecting: the phone takes plugins only.
        phone.setIncludesAccounts(false)
        for service in [mac, phone] {
            await service.connect(to: root)
            await service.setForeground(false)
        }
        #expect(plugins[1].items == plugins[0].items && accounts[1].items.isEmpty)
        #expect(try !service(1).includesAccounts && service(1).includesPlugins)

        // Joining later takes over what is there.
        phone.setIncludesAccounts(true)
        #expect(await phone.syncNow())
        #expect(accounts[1].items == accounts[0].items)

        // The Mac signs one out, then leaves: its logins go from the folder,
        // its sign-out stays, and nobody else is signed out.
        accounts[0].items[second.id] = nil
        mac.recordRemoval(second.id, from: .accounts)
        #expect(await mac.uploadNow())
        mac.setIncludesAccounts(false)
        #expect(await mac.syncNow())
        let file = root.appendingPathComponent("Coda/Devices/\(identities[0].uuidString)/accounts.json")
        #expect(try !String(contentsOf: file, encoding: .utf8).contains("synthetic-session"))
        #expect(await phone.syncNow())
        #expect(accounts[1].items == [first.id: first] && accounts[0].items == [first.id: first])

        // From here the two are independent, for accounts only.
        accounts[0].items = [:]
        mac.recordRemoval(first.id, from: .accounts)
        plugins[0].items = [:]
        mac.recordRemoval("qq", from: .plugins)
        #expect(await mac.syncNow())
        #expect(await phone.syncNow())
        #expect(accounts[1].items == [first.id: first] && plugins[1].items.isEmpty)
        for service in [mac, phone] { await service.disable() }
    }

    @Test func manualUploadAndSyncExchangeAccountsAndReportFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("coda-manual-sync-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let suites = ["coda-manual-a-\(UUID())", "coda-manual-b-\(UUID())"]
        defer { for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) } }
        let lists = [FakeList<SyncedAccount>(), FakeList<SyncedAccount>()]
        let identities = [UUID(), UUID()]
        let services = try zip(suites, zip(lists, identities)).map { suite, rest in
            SyncService(defaults: try #require(UserDefaults(suiteName: suite)), accounts: rest.0.source,
                        deviceIdentity: { rest.1 }, playbackContext: { (nil, nil) })
        }
        #expect(await !services[0].uploadNow())
        // A retired record with cookies must not stay behind in the folder.
        let retired = root.appendingPathComponent("Coda/Devices/\(identities[0].uuidString)/login.json")
        try FileManager.default.createDirectory(at: retired.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: retired)
        for service in services {
            await service.connect(to: root)
            await service.setForeground(false)
        }
        #expect(!FileManager.default.fileExists(atPath: retired.path))
        #expect(services[0].directoryName == "Coda")
        let account = SyncedAccount.fixture("1")
        lists[0].items = [account.id: account]
        #expect(await services[0].uploadNow())
        #expect(await services[1].syncNow())
        #expect(lists[1].items == [account.id: account])
        #expect(services[1].lastSyncedAt != nil && services[1].manualActivity == nil)
        lists[1].items = [:]
        services[1].recordRemoval(account.id, from: .accounts)
        #expect(await services[1].uploadNow())
        #expect(await services[0].syncNow())
        #expect(lists[0].items.isEmpty)
        try FileManager.default.removeItem(at: root)
        #expect(await !services[0].syncNow())
        for service in services { await service.disable() }
    }
}

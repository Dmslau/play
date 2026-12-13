import Foundation
import Testing
@testable import CodaCore

/// On iOS downloaded songs live in Documents under readable names, so the
/// Files app shows them; the index and staging stay private.
@Suite("Offline public folder")
struct OfflinePublicFolderTests {
    private func makeStore() -> (OfflineStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("coda-public-test-\(UUID())")
        let store = OfflineStore(directory: root.appendingPathComponent("Offline"),
                                 publicDirectory: root.appendingPathComponent("Documents/下载"), minimumFreeBytes: 0)
        return (store, root)
    }

    @Test func downloadIsStoredUnderItsReadableName() async throws {
        let fixture = try OfflineAudioFixture(.flac)
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        try await store.importFixture(fixture.data, descriptor: fixture.descriptor, name: "周杰伦 - 发如雪")
        let expected = try #require(store.publicDirectory).appendingPathComponent("周杰伦 - 发如雪.flac")
        #expect(try Data(contentsOf: expected) == fixture.data)
        let lease = try #require(try await store.acquire(accountScope: "test-account", trackID: 1, preferredQuality: "exhigh"))
        #expect(lease.url.standardizedFileURL == expected.standardizedFileURL)
        try await store.release(lease)

        // Reopening finds it there, and removal deletes it.
        let reopened = OfflineStore(directory: store.directory, publicDirectory: store.publicDirectory, minimumFreeBytes: 0)
        #expect(try await reopened.record(id: fixture.descriptor.identity.id)?.state == .complete)
        try await reopened.remove(id: fixture.descriptor.identity.id)
        #expect(!FileManager.default.fileExists(atPath: expected.path))
    }

    @Test func clashingNamesGetACounterAndForeignFilesAreKept() async throws {
        let low = try OfflineAudioFixture(), high = try OfflineAudioFixture(.flac)
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try #require(store.publicDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // A file the user put there themselves.
        try Data("mine".utf8).write(to: folder.appendingPathComponent("A_B - Song.mp3"))
        try await store.importFixture(low.data, descriptor: low.descriptor, name: "A/B - Song")
        let lossless = OfflineAudioDescriptor(identity: .init(accountScope: "test-account", trackID: 1, source: "netease",
                                                             quality: "lossless", format: .flac,
                                                             contentMD5: high.descriptor.identity.contentMD5),
                                              byteCount: high.descriptor.byteCount, duration: 3)
        try await store.importFixture(high.data, descriptor: lossless, name: "A/B - Song")
        #expect(try await store.record(id: low.descriptor.identity.id)?.fileName == "A_B - Song (2).mp3")
        #expect(try await store.record(id: lossless.identity.id)?.fileName == "A_B - Song.flac")
        #expect(try Data(contentsOf: folder.appendingPathComponent("A_B - Song.mp3")) == Data("mine".utf8))
    }

    @Test func earlierDownloadMovesIntoThePublicFolder() async throws {
        let fixture = try OfflineAudioFixture()
        let (published, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        // An earlier build kept the song in the private store.
        let legacy = OfflineStore(directory: published.directory, minimumFreeBytes: 0)
        try await legacy.importFixture(fixture.data, descriptor: fixture.descriptor)
        let id = fixture.descriptor.identity.id
        #expect(try await legacy.record(id: id)?.fileName == nil)

        try await published.publish(id: id, name: "Artist - Title")
        let moved = try #require(published.publicDirectory).appendingPathComponent("Artist - Title.mp3")
        #expect(try Data(contentsOf: moved) == fixture.data)
        #expect(try await published.record(id: id)?.fileName == "Artist - Title.mp3")
        let privateFiles = FileManager.default.enumerator(at: published.directory, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "mp3" } ?? []
        #expect(privateFiles.isEmpty)
        // Publishing twice changes nothing.
        try await published.publish(id: id, name: "Other - Name")
        #expect(try await published.record(id: id)?.fileName == "Artist - Title.mp3")
    }

    @Test func fileDeletedInFilesBecomesMissingAndCanBeDownloadedAgain() async throws {
        let fixture = try OfflineAudioFixture()
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = fixture.descriptor.identity.id
        try await store.importFixture(fixture.data, descriptor: fixture.descriptor, name: "Artist - Title")
        try await store.retain(id: id, owner: "download:1")
        let folder = try #require(store.publicDirectory)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("Artist - Title.mp3"))
        #expect(try await store.acquire(accountScope: "test-account", trackID: 1, preferredQuality: "exhigh") == nil)
        #expect(try await store.record(id: id)?.state == .missing)
        try await store.importFixture(fixture.data, descriptor: fixture.descriptor, name: "Artist - Title")
        #expect(try await store.record(id: id)?.state == .complete)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Artist - Title.mp3").path))
    }

    @Test func adoptingAnotherAccountKeepsThePublicFile() async throws {
        let fixture = try OfflineAudioFixture(scope: "old-account")
        let (store, root) = makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        try await store.importFixture(fixture.data, descriptor: fixture.descriptor, name: "Artist - Title")
        try await store.retain(id: fixture.descriptor.identity.id, owner: "download:1")
        let moved = try await store.adoptScope("device")
        let newID = try #require(moved[fixture.descriptor.identity.id])
        #expect(try await store.record(id: newID)?.fileName == "Artist - Title.mp3")
        let lease = try #require(try await store.acquire(accountScope: "device", trackID: 1, preferredQuality: "exhigh"))
        #expect(try Data(contentsOf: lease.url) == fixture.data)
        try await store.release(lease)
    }

    @Test func unsafeNamesAreCleaned() {
        #expect(OfflineStore.safeFileName("..a/b:c\n") == "a_b_c_")
        #expect(OfflineStore.safeFileName("   ") == "Untitled")
        #expect(OfflineStore.safeFileName(String(repeating: "歌", count: 100)).utf8.count <= 200)
    }
}

import Foundation
import Testing
@testable import CodaCore

@MainActor @Suite struct ListeningReportTests {
    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("listening-log-\(UUID())")
    }

    private func track(_ id: Int, artist: String, source: ProviderSongSource = .qq) -> Track {
        let song = ProviderSong(id: id, name: "song \(id)", artists: artist, album: "b", coverURL: nil,
                                duration: 200, source: source)
        return Track(id: -id, song: song, artists: [ArtistRef(id: 0, name: artist)], album: AlbumRef(id: 0, name: "", picUrl: nil))
    }

    private func event(_ track: Track, at date: Date, seconds: TimeInterval, id: UUID = UUID()) -> ListeningEvent {
        ListeningEvent(id: id, trackID: track.id, startedAt: date, seconds: seconds, duration: track.duration)
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        calendar.firstWeekday = 2
        return calendar
    }

    private func date(_ day: Int, _ hour: Int, month: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour))!
    }

    @Test func otherDevicesMergeWithoutDoubleCounting() async throws {
        let mac = ListeningDevice(id: "mac", name: "Mac", kind: .mac)
        let phone = ListeningDevice(id: "phone", name: "iPhone", kind: .iPhone)
        let macDirectory = directory(), phoneDirectory = directory()
        defer {
            try? FileManager.default.removeItem(at: macDirectory)
            try? FileManager.default.removeItem(at: phoneDirectory)
        }
        let macLog = ListeningLog(directory: macDirectory, device: mac)
        let phoneLog = ListeningLog(directory: phoneDirectory, device: phone)
        await macLog.load(); await phoneLog.load()
        let song = track(1, artist: "A")
        macLog.record(event(song, at: date(1, 10), seconds: 100), track: song)
        phoneLog.record(event(song, at: date(1, 20), seconds: 60), track: song)

        let phoneData = try await phoneLog.exportSnapshot()
        try await macLog.importSnapshot(phoneData)
        try await macLog.importSnapshot(phoneData)
        #expect(macLog.events.count == 2)
        #expect(macLog.devices.map(\.id) == ["mac", "phone"])
        #expect(Set(macLog.eventDevices.values) == ["mac", "phone"])
        await #expect(throws: ListeningLogError.self) { try await macLog.importSnapshot(try await macLog.exportSnapshot()) }

        // The imported copy survives a relaunch.
        await macLog.waitForPendingWrites()
        let reopened = ListeningLog(directory: macDirectory, device: mac)
        await reopened.load()
        #expect(reopened.events.count == 2)
        await phoneLog.waitForPendingWrites()
    }

    @Test func syncUploadsItsOwnLogAndTakesInTheOthers() async throws {
        actor Folder: ListeningSyncTransport {
            var files: [String: Data] = [:]
            func listFiles() async throws -> [String] { Array(files.keys) }
            func download(_ name: String) async throws -> Data { files[name]! }
            func upload(_ data: Data, as name: String) async throws { files[name] = data }
        }
        let folder = Folder()
        let first = ListeningLog(directory: directory(), device: .init(id: "a", name: "A", kind: .mac))
        let second = ListeningLog(directory: directory(), device: .init(id: "b", name: "B", kind: .iPad))
        let song = track(2, artist: "B")
        first.record(event(song, at: date(2, 9), seconds: 40), track: song)
        second.record(event(song, at: date(2, 21), seconds: 50), track: song)
        await first.load(); await second.load()

        _ = try await ListeningLogSync.sync(first, using: folder)
        let result = try await ListeningLogSync.sync(second, using: folder)
        _ = try await ListeningLogSync.sync(first, using: folder)
        #expect(result.imported.map(\.id) == ["a"])
        #expect(first.events.count == 2)
        #expect(second.events.count == 2)
        await first.waitForPendingWrites(); await second.waitForPendingWrites()
    }

    @Test func reportRanksSongsAndArtistsInThePeriod() {
        let a = track(1, artist: "A"), b = track(2, artist: "B", source: .kugou)
        let tracks = [a.id: a, b.id: b]
        let events = [
            event(a, at: date(1, 23), seconds: 200),
            event(a, at: date(2, 23), seconds: 200),
            event(a, at: date(3, 23), seconds: 10),  // a skip: time, but no play
            event(b, at: date(3, 8), seconds: 180),
            event(b, at: date(20, 8, month: 11), seconds: 180), // last month
        ]
        let report = ListeningReport(events: events, tracks: tracks, period: .month, offset: 0,
                                     now: date(7, 12), calendar: calendar)
        #expect(report.totalSeconds == 590)
        #expect(report.plays == 3)
        #expect(report.songs.map(\.track.id) == [a.id, b.id])
        #expect(report.songs.first?.plays == 2)
        #expect(report.artists.map(\.name) == ["A", "B"])
        #expect(report.activeDays == 3)
        #expect(report.longestStreak == 3)
        #expect(report.busiestHour == 23)
        #expect(report.buckets.count == 31)
        #expect(report.buckets[0].seconds == 200)
        #expect(report.providers.map(\.provider) == [.qq, .kugou])

        let last = ListeningReport(events: events, tracks: tracks, period: .month, offset: 1,
                                   now: date(7, 12), calendar: calendar)
        #expect(last.plays == 1)
        #expect(ListeningReportPeriod.month.label(offset: 1, now: date(7, 12), calendar: calendar) == "2026年11月")
    }
}

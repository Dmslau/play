import Foundation
import Testing
@testable import CodaCore

private final class RadarModuleProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var module = Data()
    private static var detail = Data()
    private static var songDetail = Data()
    private static var paths: [String] = []

    static func prepare(module: [String: Any], detail: [String: Any] = ["code": 500],
                        songDetail: [String: Any] = ["code": 500]) throws {
        let moduleData = try JSONSerialization.data(withJSONObject: module)
        let detailData = try JSONSerialization.data(withJSONObject: detail)
        let songData = try JSONSerialization.data(withJSONObject: songDetail)
        lock.withLock { self.module = moduleData; self.detail = detailData; self.songDetail = songData; paths = [] }
    }
    static var requests: [String] { lock.withLock { paths } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let data = Self.lock.withLock { () -> Data in
            let path = request.url!.path
            Self.paths.append(path)
            switch path {
            case "/eapi/pc/customize/block/page": return Self.module
            case "/eapi/v3/song/detail": return Self.songDetail
            default: return Self.detail
            }
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200,
            httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("Radar playlist source updates", .serialized)
@MainActor
struct RadarPlaylistTests {
    @Test func chartPreviewExpiryPreservesStaleDataAndRetriesFailures() async {
        var calls = 0
        var fails = false
        let model = HomeViewModel(fetchToplistPreview: { _ in
            calls += 1
            if fails { throw URLError(.notConnectedToInternet) }
            return ([], [42: calls], [42: Double(calls)])
        })
        let now = Date()
        await model.loadToplistTracks(id: 42, now: now)
        await model.loadToplistTracks(id: 42, now: now.addingTimeInterval(1799))
        #expect(calls == 1)
        fails = true
        await model.loadToplistTracks(id: 42, now: now.addingTimeInterval(1801))
        #expect(calls == 2)
        #expect(model.toplistPreviousRanks[42] == [42: 1])
        #expect(model.failedToplistIDs.contains(42))
        fails = false
        await model.loadToplistTracks(id: 42, now: now.addingTimeInterval(1802))
        #expect(calls == 3)
        #expect(model.toplistPreviousRanks[42] == [42: 3])
        #expect(!model.failedToplistIDs.contains(42))
        await model.loadToplistTracks(id: 42, force: true, now: now.addingTimeInterval(1803))
        #expect(calls == 4)
    }

    @Test func newerForcedChartRefreshRejectsEarlierResponse() async {
        var first: CheckedContinuation<HomeViewModel.ToplistPreview, Error>?
        var calls = 0
        let model = HomeViewModel(fetchToplistPreview: { _ in
            calls += 1
            if calls == 1 { return try await withCheckedThrowingContinuation { first = $0 } }
            return ([], [42: 2], [:])
        })
        let older = Task { await model.loadToplistTracks(id: 42) }
        while first == nil { await Task.yield() }
        await model.loadToplistTracks(id: 42, force: true)
        first?.resume(returning: ([], [42: 1], [:]))
        await older.value
        #expect(model.toplistPreviousRanks[42] == [42: 2])
    }

    private func batch(_ revision: String) -> [RadarPlaylist] {
        [91, 82, 73, 64, 55, 46].map { id in
            RadarPlaylist(id: id, title: "私人雷达", subtitle: "今天从《\(revision)》听起",
                          coverURL: "https://example.com/\(id)/\(revision).jpg")
        }
    }

    @Test func watermarkCoverPreservesQueryParameters() {
        let cover = "https://p1.music.126.net/cover.jpg?imageView=1&watermark&type=1&image=source"
        let playlist = RadarPlaylist(id: 10_106_461_201, title: "怀旧雷达", subtitle: "从《A | B》开始重温经典", coverURL: cover)
        #expect(playlist.coverURL == cover)
        #expect(playlist.coverURL?.resizedImageURL(384)?.absoluteString.contains("watermark") == true)
    }

    @Test func cachedHomeStillUpdatesAfterExpiryAndManualRefresh() async {
        await TestPlatformRegistry.withDefaults {
            var calls = 0
            let model = HomeViewModel(fetchRadarPlaylists: { calls += 1; return batch("\(calls)") })
            let now = Date()
            await model.refreshRadarPlaylists(loggedIn: true, now: now)
            await model.refreshRadarPlaylists(loggedIn: true, now: now.addingTimeInterval(30))
            #expect(calls == 1)
            await model.refreshRadarPlaylists(loggedIn: true, now: now.addingTimeInterval(301))
            #expect(calls == 2)
            #expect(model.radarPlaylists.first?.subtitle == "今天从《2》听起")
            await model.refreshRadarPlaylists(loggedIn: true, force: true, now: now.addingTimeInterval(302))
            #expect(calls == 3)
            #expect(model.radarPlaylists.first?.coverURL?.hasSuffix("/3.jpg") == true)
            // Returning to an already loaded homepage still checks source freshness.
            model.state = .loaded
            await model.load(loggedIn: false)
            #expect(model.radarPlaylists.isEmpty)
            await model.load(loggedIn: true)
            #expect(calls == 4)
        }
    }

    @Test func crossingMidnightInvalidatesEvenFreshCards() async {
        await TestPlatformRegistry.withDefaults {
            var calls = 0
            let model = HomeViewModel(fetchRadarPlaylists: { calls += 1; return batch("\(calls)") })
            let midnight = Calendar.current.startOfDay(for: Date()).addingTimeInterval(86_400)
            await model.refreshRadarPlaylists(loggedIn: true, now: midnight.addingTimeInterval(-30))
            await model.refreshRadarPlaylists(loggedIn: true, now: midnight.addingTimeInterval(30))
            #expect(calls == 2)
        }
    }

    @Test func failedModuleRefreshKeepsSnapshotAndRetries() async {
        await TestPlatformRegistry.withDefaults {
            var calls = 0
            let model = HomeViewModel(fetchRadarPlaylists: {
                calls += 1
                if calls == 2 { throw ProviderRequestError.httpStatus(503, "") }
                return batch("\(calls)")
            })
            let now = Date()
            await model.refreshRadarPlaylists(loggedIn: true, now: now)
            await model.refreshRadarPlaylists(loggedIn: true, force: true, now: now.addingTimeInterval(301))
            #expect(model.radarPlaylists == batch("1"))
            await model.refreshRadarPlaylists(loggedIn: true, now: now.addingTimeInterval(302))
            #expect(calls == 3)
            #expect(model.radarPlaylists == batch("3"))
        }
    }

    @Test func membershipRemovalsAdditionsAndOrderFollowWholeSnapshot() async {
        await TestPlatformRegistry.withDefaults {
            var calls = 0
            let next = [batch("2")[4], RadarPlaylist(
                id: 10001, title: "来源新增歌单", subtitle: "新文案", coverURL: nil), batch("2")[0]]
            let model = HomeViewModel(fetchRadarPlaylists: {
                calls += 1
                return calls == 1 ? batch("1") : next
            })
            await model.refreshRadarPlaylists(loggedIn: true)
            await model.refreshRadarPlaylists(loggedIn: true, force: true)
            #expect(model.radarPlaylists == next)
        }
    }

    @Test func successfulEmptyModuleClearsPreviousCards() async {
        await TestPlatformRegistry.withDefaults {
            var calls = 0
            let model = HomeViewModel(fetchRadarPlaylists: {
                calls += 1
                return calls == 1 ? batch("1") : []
            })
            await model.refreshRadarPlaylists(loggedIn: true)
            await model.refreshRadarPlaylists(loggedIn: true, force: true)
            #expect(model.radarPlaylists.isEmpty)
        }
    }

    @Test func logoutDiscardsInFlightResponse() async {
        await TestPlatformRegistry.withDefaults {
            var pending: CheckedContinuation<[RadarPlaylist], Never>?
            let model = HomeViewModel(fetchRadarPlaylists: {
                await withCheckedContinuation { pending = $0 }
            })
            let request = Task { await model.refreshRadarPlaylists(loggedIn: true) }
            while pending == nil { await Task.yield() }
            await model.refreshRadarPlaylists(loggedIn: false)
            pending?.resume(returning: batch("stale"))
            await request.value
            #expect(model.radarPlaylists.isEmpty)
        }
    }
}

import Foundation
import Testing
@testable import CodaCore

struct MotionCoverTests {
    // MARK: Pages, in the shape music.apple.com served on 2026-12-13

    private static func page(_ sections: [[String: Any]]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: ["data": [["data": ["sections": sections]]]])
        return "<html><script type=\"application/json\" id=\"serialized-server-data\">\(String(decoding: data, as: UTF8.self))</script></html>"
    }
    private static func links(_ names: String...) -> [[String: Any]] { names.map { ["title": $0] } }
    private static func content(_ kind: String, _ id: String, _ url: String = "") -> [String: Any] {
        ["kind": kind, "identifiers": ["storeAdamID": id], "url": url]
    }
    private static func search(albums: [(String, String, String)] = [], songs: [(String, String, String, String)] = []) -> String {
        page([
            ["id": "square-section - album", "items": albums.map {
                ["titleLinks": links($0.1), "subtitleLinks": links($0.2), "contentDescriptor": content("album", $0.0)] }],
            ["id": "track-section - song", "items": songs.map {
                ["title": $0.1, "subtitleLinks": links($0.2),
                 "contentDescriptor": content("song", $0.0, "https://music.apple.com/cn/album/x/\($0.3)?i=\($0.0)")] }],
        ])
    }
    private static func album(_ id: String, _ title: String, artist: String, tracks: [(String, Int)],
                              tall: Bool = false, square: Bool = false) -> String {
        var header: [String: Any] = ["title": title, "subtitleLinks": links(artist), "contentDescriptor": content("album", id)]
        if tall { header["tallVideoArtwork"] = ["dictionary": ["motionDetailTall": ["video": "https://mvod.test/\(id)-tall.m3u8"]]] }
        if square { header["videoArtwork"] = ["dictionary": ["motionDetailSquare": ["video": "https://mvod.test/\(id)-square.m3u8"]]] }
        return page([
            ["id": "album-detail-header-section - \(id)", "items": [header]],
            ["id": "track-list - \(id)", "items": tracks.map { ["title": $0.0, "duration": $0.1, "artistName": artist] }],
        ])
    }
    private static func track(_ name: String, artist: String, album: String, ms: Int) -> Track {
        try! JSONDecoder().decode(Track.self, from: JSONSerialization.data(withJSONObject: [
            "id": abs(name.hashValue % 100_000), "name": name, "ar": [["id": 1, "name": artist]],
            "al": ["id": 2, "name": album], "dt": ms]))
    }
    private static func matcher(search: [String: String], albums: [String: String]) -> MotionCoverMatcher {
        .init(searchPage: { search[$0] ?? page([]) }, albumPage: { albums[$0] ?? "" })
    }

    // MARK: Matching

    @Test func prefersTheSameEditionAndTheTallCut() async throws {
        let matcher = Self.matcher(
            search: ["Midnights Taylor Swift": Self.search(albums: [
                ("2", "Midnights (The Til Dawn Edition)", "Taylor Swift"), ("1", "Midnights", "Taylor Swift")])],
            albums: ["1": Self.album("1", "Midnights", artist: "Taylor Swift", tracks: [("Anti-Hero", 200_690)], tall: true, square: true),
                     "2": Self.album("2", "Midnights (The Til Dawn Edition)", artist: "Taylor Swift", tracks: [("Anti-Hero", 200_690)], tall: true)])
        let found = try await matcher.find(Self.track("Anti-Hero", artist: "Taylor Swift", album: "Midnights", ms: 200_690))
        #expect(found == .video(albumID: "1", playlist: URL(string: "https://mvod.test/1-tall.m3u8")!))
    }

    @Test func fallsBackToTheSquareVideoAndReadsTraditionalTitles() async throws {
        let matcher = Self.matcher(search: ["葉惠美 周杰倫": Self.search(albums: [("5", "叶惠美", "周杰伦")])],
                                   albums: ["5": Self.album("5", "叶惠美", artist: "周杰伦", tracks: [("晴天", 269_000)], square: true)])
        let found = try await matcher.find(Self.track("晴天", artist: "周杰倫", album: "葉惠美", ms: 269_500))
        #expect(found == .video(albumID: "5", playlist: URL(string: "https://mvod.test/5-square.m3u8")!))
    }

    @Test func anotherReleaseOfTheSongIsNotUsed() async throws {
        // The single is found by song, but only the album has motion artwork.
        let matcher = Self.matcher(
            search: ["Blinding Lights The Weeknd": Self.search(songs: [("10", "Blinding Lights", "The Weeknd", "1")])],
            albums: ["1": Self.album("1", "After Hours", artist: "The Weeknd", tracks: [("Blinding Lights", 200_040)], tall: true)])
        let found = try await matcher.find(Self.track("Blinding Lights", artist: "The Weeknd", album: "Blinding Lights", ms: 200_040))
        #expect(found == .unmatched)
    }

    @Test func aWrongLengthOrArtistIsRejected() async throws {
        let matcher = Self.matcher(
            search: ["X A": Self.search(albums: [("1", "X", "A"), ("2", "X", "B")])],
            albums: ["1": Self.album("1", "X", artist: "A", tracks: [("Song", 120_000)], tall: true),
                     "2": Self.album("2", "X", artist: "B", tracks: [("Song", 200_000)], tall: true)])
        #expect(try await matcher.find(Self.track("Song", artist: "A", album: "X", ms: 200_000)) == .unmatched)
    }

    @Test func compilationsAreFoundByTheSongAndNoVideoIsTold() async throws {
        let matcher = Self.matcher(
            search: ["歌 甲": Self.search(songs: [("9", "歌", "甲", "7")])],
            albums: ["7": Self.album("7", "原声带", artist: "甲", tracks: [("歌", 180_000)])])
        #expect(try await matcher.find(Self.track("歌", artist: "甲", album: "原声带", ms: 180_000)) == .noVideo)
    }

    @Test func aFailedPageIsAnErrorNotAMiss() async {
        let matcher = MotionCoverMatcher(searchPage: { _ in throw URLError(.timedOut) }, albumPage: { _ in "" })
        await #expect(throws: URLError.self) { try await matcher.find(Self.track("a", artist: "b", album: "c", ms: 1000)) }
    }

    // MARK: Playlists

    private let base = URL(string: "https://mvod.test/a/master.m3u8")!

    @Test func picksAPhoneSizedRendition() {
        func line(_ bandwidth: Int, _ range: String, _ codec: String, _ size: String, _ name: String) -> String {
            "#EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=\(bandwidth),_AVG-BANDWIDTH=\(bandwidth),BANDWIDTH=\(bandwidth + 1),VIDEO-RANGE=\(range),CODECS=\"\(codec)\",RESOLUTION=\(size)\n\(name)"
        }
        let master = "#EXTM3U\n" + [
            line(2_500_000, "SDR", "hvc1.2", "830x1108", "small"), line(4_700_000, "SDR", "hvc1.2", "1078x1438", "right"),
            line(4_800_000, "SDR", "avc1.64", "1078x1438", "h264"), line(8_300_000, "SDR", "hvc1.2", "1080x1440", "heavy"),
            line(4_000_000, "PQ", "hvc1.2", "1080x1440", "hdr"), line(4_900_000, "SDR", "hvc1.2", "2048x2732", "huge"),
        ].joined(separator: "\n")
        #expect(MotionCoverPlaylist.variant(in: master, at: base)?.absoluteString == "https://mvod.test/a/right")
        #expect(MotionCoverPlaylist.variant(in: "#EXTM3U", at: base) == nil)
    }

    @Test func readsTheFileBehindTheRanges() {
        let playlist = """
        #EXTM3U
        #EXT-X-MAP:URI="v.mp4",BYTERANGE="870@0"
        #EXTINF:3.7,
        #EXT-X-BYTERANGE:100@870
        v.mp4
        #EXTINF:3.7,
        #EXT-X-BYTERANGE:30@970
        v.mp4
        #EXT-X-ENDLIST
        """
        let file = MotionCoverPlaylist.mediaFile(in: playlist, at: base)
        #expect(file?.url.absoluteString == "https://mvod.test/a/v.mp4")
        #expect(file?.length == 1000)
        #expect(MotionCoverPlaylist.mediaFile(in: playlist.replacingOccurrences(of: "30@970", with: "30@990"), at: base) == nil)
    }

    @Test func readsTheStorefrontOfARedirect() {
        #expect(MotionCoverFetcher.storefrontCode(in: URL(string: "https://music.apple.com/cn/new")) == "cn")
        #expect(MotionCoverFetcher.storefrontCode(in: URL(string: "https://music.apple.com/search?term=a")) == nil)
    }

    // MARK: Live, opt-in

    /// `CODA_LIVE_MOTION=1 swift test --filter MotionCoverTests`
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CODA_LIVE_MOTION"] == "1")) @MainActor
    func liveLookup() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("motion-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MotionCoverStore(directory: directory)
        let samples: [(String, String, String, Int, Bool)] = [
            ("Anti-Hero", "Taylor Swift", "Midnights", 200_690, true),
            ("最伟大的作品", "周杰伦", "最伟大的作品", 244_000, true),
            ("Blinding Lights", "The Weeknd", "After Hours", 200_040, true),
            ("晴天", "周杰伦", "叶惠美", 269_000, false),
        ]
        for (name, artist, album, ms, expected) in samples {
            let track = Self.track(name, artist: artist, album: album, ms: ms)
            let start = Date()
            let url = await store.video(for: track)
            let size = url.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] }
            print("LIVE", name, url?.lastPathComponent ?? "-", size ?? 0, String(format: "%.1fs", Date().timeIntervalSince(start)))
            #expect((url != nil) == expected, "\(name)")
            #expect(store.cached(for: track) == url)
        }
        #expect(MotionCoverStore(directory: directory).cached(for: Self.track("x", artist: "Taylor Swift", album: "Midnights", ms: 0)) != nil)
        store.clear()
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }
}

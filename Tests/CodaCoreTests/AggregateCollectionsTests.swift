import CoreGraphics
import Foundation
import QuartzCore
import Testing
@testable import CodaCore

@Suite struct AggregateCollectionsTests {
    private func album(_ id: Int, _ name: String, _ artist: String, size: Int = 10, cover: String = "https://a/c.jpg") throws -> AlbumSummary {
        let data = try JSONSerialization.data(withJSONObject: [
            "id": id, "name": name, "picUrl": cover, "size": size, "artist": ["name": artist],
        ])
        return try JSONDecoder().decode(AlbumSummary.self, from: data)
    }

    @Test func sameAlbumOnSeveralPlatformsIsOneEntry() throws {
        let merged = CollectedItem.merge(albums: [
            (.netease, [try album(1, "最伟大的作品", "周杰伦", size: 12)]),
            (.qishui, [try album(2, "最伟大的作品", "周杰伦", size: 12)]),
            (.bodian, [try album(3, "最伟大的作品", "周杰伦", size: 12)]),
        ])
        #expect(merged.count == 1)
        #expect(merged[0].providers == [.netease, .qishui, .bodian])
        #expect(merged[0].shown.id == 1)
    }

    @Test func namesakesStayApart() throws {
        let merged = CollectedItem.merge(albums: [
            (.netease, [try album(1, "同名专辑", "歌手甲"), try album(2, "同名专辑", "歌手甲")]),
            (.qq, [try album(3, "同名专辑", "歌手乙"), try album(4, "同名专辑", "歌手甲", size: 1)]),
        ])
        #expect(merged.count == 4)
    }

    @Test func platformsAreTakenSideBySide() throws {
        let merged = CollectedItem.merge(albums: [
            (.netease, [try album(1, "A", "x"), try album(2, "B", "x")]),
            (.qq, [try album(3, "C", "x"), try album(4, "B", "x")]),
        ])
        #expect(merged.map(\.shown.name) == ["A", "C", "B"])
        #expect(merged[2].providers == [.netease, .qq])
    }

    @Test func theVersionWithACoverIsShown() throws {
        let merged = CollectedItem.merge(albums: [
            (.netease, [try album(1, "A", "x", cover: "")]),
            (.qq, [try album(2, "A", "x")]),
        ])
        #expect(merged[0].shown.id == 2)
        #expect(merged[0].providers == [.qq, .netease])
    }

    @Test func repeatedIDsAreListedOnce() throws {
        let merged = CollectedItem.merge(albums: [(.netease, [try album(1, "A", "x"), try album(1, "A", "x")])])
        #expect(merged.count == 1)
    }

    @Test func coversKeepTheirOrderAcrossTheRow() {
        let geometry = CoverFlowGeometry(size: CGSize(width: 852, height: 393))
        let places = stride(from: CGFloat(-8), through: 8, by: 0.25).map(geometry.x)
        #expect(zip(places, places.dropFirst()).allSatisfy { $0 < $1 })
        #expect(geometry.x(0) == 0)
        #expect(geometry.center.y + geometry.side / 2 < 393)
        // The row is drawn past both edges of the screen.
        #expect(geometry.x(CGFloat(geometry.reach)) > 852 / 2)
    }

    @Test func onlyCoversInSightAreDrawn() {
        let geometry = CoverFlowGeometry(size: CGSize(width: 852, height: 393))
        #expect(geometry.visible(around: 0, count: 0).isEmpty)
        #expect(geometry.visible(around: 0, count: 500) == 0..<(geometry.reach + 1))
        #expect(geometry.visible(around: 600, count: 500).upperBound == 500)
        #expect(geometry.visible(around: -3, count: 3) == 0..<min(3, geometry.reach + 1))
    }

    @Test func cardsKnowWhatIsPlaying() {
        let album = CoverFlowTarget.album([1, 2], name: "A")
        // Any platform's version of a merged album counts.
        #expect(album.isCurrent(source: .album(2), trackID: 9))
        #expect(!album.isCurrent(source: .album(2), trackID: nil))
        #expect(!album.isCurrent(source: .playlist(2), trackID: 9))
        #expect(CoverFlowTarget.playlist(5, name: "P").isCurrent(source: .playlist(5), trackID: 9))
        #expect(CoverFlowTarget.track(9).isCurrent(source: .none, trackID: 9))
        #expect(!CoverFlowTarget.track(8).isCurrent(source: .none, trackID: 9))
    }

    @Test func theRowLeavesRoomForTheBar() {
        // A landscape iPhone, less the mini player's strip.
        let geometry = CoverFlowGeometry(size: CGSize(width: 852, height: 329))
        #expect(geometry.center.y - geometry.side / 2 > 0)
        #expect(geometry.center.y + geometry.side / 2 + 50 < 329)
    }

    @Test func aFlipTurnsTheCoverToItsBack() {
        let geometry = CoverFlowGeometry(size: CGSize(width: 852, height: 329))
        #expect(CATransform3DEqualToTransform(geometry.pose(0.4, flip: 0), geometry.pose(0.4)))
        for flip: CGFloat in [-1, 1] {
            // Edge-on, the cover has no width left.
            #expect(abs(geometry.pose(0, flip: flip).m11) < 0.001)
            // Turned over, it is mirrored and as large as before.
            #expect(abs(geometry.pose(0, flip: flip * 2).m11 + 1) < 0.001)
            #expect(geometry.spread(-1, flip: flip) < 0)
            #expect(geometry.spread(1, flip: flip) > 0)
        }
        #expect(geometry.spread(0, flip: 1) == 0)
    }

    @MainActor @Test func theFlipNeverPauses() {
        let steps = stride(from: CGFloat(0), through: 1, by: 0.02).map(CoverFlowFlip.eased)
        #expect(steps.first == 0)
        #expect(abs((steps.last ?? 0) - 1) < 0.0001)
        #expect(zip(steps, steps.dropFirst()).allSatisfy { $0 < $1 || $1 > 0.999 })
        // Through the edge at a steady pace: no jump where the two halves of the curve meet.
        let before = (CoverFlowFlip.eased(0.4) - CoverFlowFlip.eased(0.39)) / 0.01
        let after = (CoverFlowFlip.eased(0.41) - CoverFlowFlip.eased(0.4)) / 0.01
        #expect(abs(before - after) < 0.1)
    }

    @Test func everyCoverPassingTheCenterIsFeltOnce() {
        var ticker = CoverFlowTicker()
        func ticks(_ path: [CGFloat], count: Int = 10) -> Int {
            path.reduce(0) { $0 + (ticker.passes($1, count: count) ? 1 : 0) }
        }
        #expect(ticks(Array(stride(from: CGFloat(0), through: 5, by: 0.05))) == 5)
        // Resting between two covers, and pulling past the last one, stay silent.
        #expect(ticks([4.5, 4.48, 4.52, 4.49]) == 0)
        ticker.index = 9
        #expect(ticks([9.8]) == 0)
        #expect(ticks([0], count: 0) == 0)
    }

    @Test func coverFlowCapsCoverSizeOnLargeCanvases() {
        let mac = CoverFlowGeometry(size: CGSize(width: 1440, height: 850))
        #expect(mac.side <= 400)
        #expect(mac.center.y - mac.side / 2 > 0)
        #expect(mac.center.y + mac.side / 2 + 50 < 850)

        let portraitPad = CoverFlowGeometry(size: CGSize(width: 834, height: 1130))
        #expect(portraitPad.side <= 400)
        #expect(portraitPad.side > 300)
        #expect(portraitPad.x(CGFloat(portraitPad.reach)) > 834 / 2)
    }

    @Test func compactBreakpointUsesHysteresis() {
        #expect(WindowLayout.resolveCompact(width: 720, current: false))
        #expect(!WindowLayout.resolveCompact(width: 750, current: false))
        #expect(WindowLayout.resolveCompact(width: 770, current: true))
        #expect(!WindowLayout.resolveCompact(width: 780, current: true))
    }

    @MainActor @Test func coverFlowAvailabilityMatchesSupportedRoutes() {
        #expect(CoverFlowOverlay.Page.isAvailable(tab: .library, path: [], collectionsTab: .albums))
        #expect(CoverFlowOverlay.Page.isAvailable(tab: .library, path: [.collections], collectionsTab: .albums))
        #expect(!CoverFlowOverlay.Page.isAvailable(tab: .library, path: [.collections], collectionsTab: .artists))
        #expect(CoverFlowOverlay.Page.isAvailable(tab: .library, path: [.playlist(1)], collectionsTab: .albums))
        #expect(CoverFlowOverlay.Page.isAvailable(tab: .home, path: [.daily], collectionsTab: .albums))
        #expect(!CoverFlowOverlay.Page.isAvailable(tab: .home, path: [], collectionsTab: .albums))
        #expect(!CoverFlowOverlay.Page.isAvailable(tab: .search, path: [], collectionsTab: .albums))
        #expect(!CoverFlowOverlay.Page.isAvailable(tab: .library, path: [.sidebar(.settings)], collectionsTab: .albums))
    }
}

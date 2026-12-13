import Foundation
import Testing
@testable import CodaCore

@Suite("Unified audio quality presentation")
struct UnifiedAudioQualityTests {
    @Test func actualRatesUseCommonNamesWithoutCodecNames() {
        #expect(AudioQualityOption.unifiedTitle(quality: .standard, bitrate: 128001) == "标准 · 128 kbps")
        #expect(AudioQualityOption.unifiedTitle(quality: .exhigh, bitrate: 320000) == "极高 · 320 kbps")
        #expect(AudioQualityOption.unifiedTitle(quality: .higher, bitrate: 192000) == "较高 · 192 kbps")
        #expect(AudioQualityOption.unifiedTitle(quality: .jymaster) == "母带")
        #expect(AudioQualityOption.unifiedTitle(quality: .lossless, bitrate: 935088) == "无损 · 935.1 kbps")
        #expect(AudioQualityOption.unifiedTitle(quality: .hires, bitrate: 1608000) == "Hi-Res · 1608 kbps")
        #expect(AudioQualityOption.unifiedTitle(quality: .lossless, bitrate: 1714000) == "无损 · 1714 kbps")
    }
    @Test func reportedBitrateWinsAndSizeDurationIsTheMarkedFallback() {
        #expect(AudioQualityOption.unifiedTitle(quality: .lossless, reportedBitrate: 1_676_000,
                                                byteCount: 31529673, durationSeconds: 269) == "无损 · 1676 kbps")
        #expect(AudioQualityOption.unifiedTitle(quality: .lossless, reportedBitrate: 0,
                                                byteCount: 31529673, durationSeconds: 269) == "无损 · 约937.7 kbps")
        #expect(AudioQualityOption.unifiedTitle(quality: .lossless, reportedBitrate: nil,
                                                byteCount: nil, durationSeconds: 269) == "无损")
        #expect(AudioQualityOption.qishui(quality: .hires, bitrate: nil, byteCount: 0, durationMS: 0).title
                == AudioQuality.hires.displayName)
    }
    @Test func allProvidersShareSizeDurationFallbackAndRejectInvalidMetadata() {
        let bitrate = AudioQualityOption.estimatedBitrate(byteCount: 31529673, durationSeconds: 269)
        #expect(AudioQualityOption.unifiedTitle(quality: .lossless, bitrate: bitrate, estimated: true) == "无损 · 约937.7 kbps")
        #expect(AudioQualityOption.estimatedBitrate(byteCount: nil, durationSeconds: 269) == nil)
        #expect(AudioQualityOption.estimatedBitrate(byteCount: 10, durationSeconds: 0) == nil)
        #expect(AudioQualityOption.estimatedBitrate(byteCount: .infinity, durationSeconds: 1) == nil)
    }

    @Test func missingOrInvalidRatesNeverBecomeInventedNumbers() {
        for rate: Double? in [nil, 0, -1, .nan, .infinity] {
            #expect(AudioQualityOption.unifiedTitle(quality: .hires, bitrate: rate) == "Hi-Res")
        }
    }
    @Test func everyPlatformSharesOneNamePerTier() {
        #expect(AudioQuality.allCases.map(\.displayName) == ["标准", "较高", "极高", "无损", "Hi-Res", "高清臻音", "全景声", "母带"])
        for quality in AudioQuality.allCases {
            #expect(AudioQualityOption.unifiedTitle(quality: quality) == quality.displayName)
            if let provider = ProviderAudioQuality(rawValue: quality.rawValue) {
                #expect(provider.displayName == quality.displayName)
            }
        }
    }
    @Test func platformBrandsOnlyAnnotateTheUnifiedName() {
        #expect(AudioQualityOption.unifiedTitle(quality: .jymaster, provider: .netease) == "母带（超清母带）")
        #expect(AudioQualityOption.unifiedTitle(quality: .jymaster, provider: .kugou, bitrate: 2_304_000) == "母带（蝰蛇超清） · 2304 kbps")
        #expect(AudioQualityOption.unifiedTitle(quality: .sky, provider: .kugou) == "全景声（蝰蛇全景声）")
        #expect(AudioQualityOption.unifiedTitle(quality: .sky, provider: .netease) == "全景声（沉浸环绕声）")
        #expect(AudioQualityOption.unifiedTitle(quality: .hires, provider: .kugou) == "Hi-Res")
        #expect(AudioQualityOption.unifiedTitle(quality: .jymaster, provider: .qq) == "母带")
        #expect(CustomSourcePin.tokenTitle("flac24bit") == "Hi-Res（24bit）")
        #expect(CustomSourcePin.tokenTitle("hires") == "Hi-Res")
        #expect(CustomSourcePin.tokenTitle("master") == "母带")
        #expect(CustomSourcePin.tokenTitle("atmos") == "全景声（杜比全景声）")
        #expect(CustomSourcePin.tokenTitle("atmos_plus") == "全景声（臻品全景声）")
    }
    /// Every tier a script can list for one platform reads differently.
    @Test func everyCustomSourceTierHasItsOwnTitle() {
        let titles = LXQualityToken.all.filter { $0.aliasOf == nil }.map(\.title)
        #expect(Set(titles).count == titles.count)
        // A script listing a token and its alias shows the tier once.
        let declared = ["128k", "320k", "flac", "flac24bit", "24bit", "hires", "jyeffect", "sky", "atmos_plus", "atmos", "spatial", "master", "jymaster"]
        let listed = DownloadSourceSearch.tokens(declared: declared).map(CustomSourcePin.tokenTitle)
        #expect(Set(listed).count == listed.count)
    }
    @Test func customSourceSummaryNamesTheBestTier() {
        #expect(CustomSourcesSection.capabilitySummary(["wy": ["128k", "flac"], "qs": ["320k"]]) == "网易云、汽水 · 最高 无损")
        #expect(CustomSourcesSection.capabilitySummary(["tx": ["flac", "flac24bit"]]) == "QQ 音乐 · 最高 Hi-Res（24bit）")
    }
    @Test func everyTierIsOfferedOnceInOrder() {
        let lower = AudioQualityOption(quality: .higher, title: "较高 · 192 kbps")
        let higher = AudioQualityOption(quality: .exhigh, title: "极高 · 320 kbps")
        let master = AudioQualityOption(quality: .jymaster, title: "母带")
        #expect(AudioQualityOption.unified([master, higher, lower, higher]) == [lower, higher, master])
    }
}

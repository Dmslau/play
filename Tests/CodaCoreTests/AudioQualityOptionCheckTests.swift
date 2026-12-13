import Foundation
import Testing
@testable import CodaCore

@Suite("音源优选: named tier against the file")
struct AudioQualityOptionCheckTests {
    @Test func losslessNameOnALossyBitrateIsMarked() {
        let option = AudioQualityOption(quality: .hires, title: "Hi-Res").checked(bitrate: 320_000)
        #expect(option.actual == .exhigh)
        #expect(option.effectiveQuality == .exhigh)
        #expect(option.warning?.contains("实际为") == true)
    }

    @Test func realLosslessBitrateIsLeftAlone() {
        #expect(AudioQualityOption(quality: .hires, title: "").checked(bitrate: 2_300_000).actual == nil)
        #expect(AudioQualityOption(quality: .lossless, title: "").checked(bitrate: 900_000).actual == nil)
        #expect(AudioQualityOption(quality: .exhigh, title: "").checked(bitrate: 320_000).actual == nil)
        #expect(AudioQualityOption(quality: .exhigh, title: "").checked(bitrate: nil).actual == nil)
    }

    @Test func lossyNameOnALowerBitrateIsMarked() {
        #expect(AudioQualityOption(quality: .exhigh, title: "").checked(bitrate: 128_000).actual == .standard)
    }

    @Test func servedMarksOnlyLowerTiers() {
        let named = AudioQualityOption(quality: .jymaster, title: "母带")
        #expect(named.served(.hires).actual == .hires)
        #expect(named.served(.jymaster).actual == nil)
        #expect(AudioQualityOption(quality: .lossless, title: "").served(.hires).actual == nil)
    }

    @Test func restrictionIsNotPlayableAndIsTheWarning() {
        let option = AudioQualityOption(quality: .lossless, title: "无损").restricted("需要会员")
        #expect(!option.isPlayable)
        #expect(option.warning == "需要会员")
    }
}

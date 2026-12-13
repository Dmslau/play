import Foundation
import Testing
import zlib
@testable import CodaCore

@Suite("Content decryption entry")
struct ContentDecryptionTests {
    @Test func keysTravelInTheFragmentPerScheme() throws {
        let url = try #require(URL(string: "https://a.example/song.m4a?sig=1"))
        let qishui = ContentDecryption.carrying(.qishui, key: "ab+c/d==", url)
        #expect(ContentDecryption.scheme(of: qishui) == .qishui)
        #expect(ContentDecryption.isEncrypted(qishui))
        #expect(ContentDecryption.remote(qishui) == url)
        let qmc = ContentDecryption.carrying(.qmc, key: "k", url)
        #expect(ContentDecryption.scheme(of: qmc) == .qmc)
        #expect(ContentDecryption.scheme(of: url) == nil)
        #expect(try ContentDecryption.fileLock(for: url) == nil)
    }

    @Test func krcRoundTrip() throws {
        let text = "[id:$00000000]\n[0,1000]<0,500,0>你<500,500,0>好"
        let plain = [UInt8](text.utf8)
        var compressed = [UInt8](repeating: 0, count: plain.count + 64)
        var size = uLongf(compressed.count)
        #expect(compress(&compressed, &size, plain, uLong(plain.count)) == Z_OK)
        let key: [UInt8] = [0x40, 0x47, 0x61, 0x77, 0x5e, 0x32, 0x74, 0x47, 0x51, 0x36, 0x31, 0x2d, 0xce, 0xd2, 0x6e, 0x69]
        let body = compressed.prefix(Int(size)).enumerated().map { $0.element ^ key[$0.offset % key.count] }
        let payload = Data([0x6b, 0x72, 0x63, 0x31] + body).base64EncodedString()
        #expect(try ContentDecryption.lyrics(.krc, payload) == text)
        #expect(try ContentDecryption.lyrics(scheme: "krc", payload) == text)
    }

    @Test func badPayloadsAndUnknownSchemesThrow() {
        #expect(throws: ContentDecryption.Failure.invalidPayload("krc")) { try ContentDecryption.lyrics(.krc, "bm90LWtyYw==") }
        #expect(throws: ContentDecryption.Failure.invalidPayload("qrc")) { try ContentDecryption.lyrics(.qrc, "zz") }
        #expect(throws: ContentDecryption.Failure.unsupportedScheme("rot13")) { try ContentDecryption.lyrics(scheme: "rot13", "x") }
    }

    @Test func lrcxTiming() {
        let factors = ContentDecryption.lrcxFactors(in: "[kuwo:013]\n[00:01.00]<10,2>a")
        #expect(factors == 11)
        #expect(ContentDecryption.lrcxFactors(in: "[ti:x]") == 11)
        let timing = ContentDecryption.lrcxWordTiming(300, 100, factors: 11)
        #expect(timing?.start == 200 && timing?.duration == 100)
        #expect(ContentDecryption.lrcxWordTiming(1, 1, factors: 10) == nil)
    }

    @Test func schemesAreListedForPlugins() {
        #expect(ContentDecryption.schemes["audio"] == ["qmc", "qishui"])
        #expect(ContentDecryption.schemes["lyrics"] == ["qrc", "krc", "lrcx"])
    }
}

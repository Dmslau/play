import CommonCrypto
import Foundation
import Testing
@testable import CodaCore

@Suite("Encrypted custom-source audio")
struct EncryptedAudioTests {
    private static func randomKey(_ count: Int) -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<count).map { _ in UInt8.random(in: 1...255, using: &generator) }
    }

    /// Both ciphers depend only on the offset: decrypting twice restores the
    /// bytes, and any split decrypts the same as the whole, so a stream can
    /// be decrypted as it arrives.
    @Test(arguments: [128, 512])
    func anyRangeDecryptsOnItsOwn(keyLength: Int) throws {
        let decryptor = try QMCDecryptor(key: Self.randomKey(keyLength))
        let original = (0..<20_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        var whole = original
        decryptor.decrypt(&whole, offset: 0)
        #expect(whole != original)
        for split in [1, 127, 128, 5119, 5120, 5121, 12_345] {
            var head = Array(original[..<split]), tail = Array(original[split...])
            decryptor.decrypt(&head, offset: 0)
            decryptor.decrypt(&tail, offset: split)
            #expect(head + tail == whole)
        }
        decryptor.decrypt(&whole, offset: 0)
        #expect(whole == original)
    }

    @Test func derivesTheSimpleKeyAsQQMusicDoes() {
        #expect(QMCDecryptor.simpleKey() == [0x69, 0x56, 0x46, 0x38, 0x2b, 0x20, 0x15, 0x0b])
        #expect(throws: QMCDecryptor.Failure.self) { _ = try QMCDecryptor(ekey: "c2hvcnQ=") }
    }

    /// The key rides in the fragment, which the server never sees.
    @Test func carriesTheKeyOutOfTheServersSight() throws {
        let url = try #require(URL(string: "https://a.example/F0M0abc.mflac?vkey=1"))
        let keyed = EncryptedAudio.carrying("ab+c/d==", url)
        #expect(EncryptedAudio.key(in: keyed) == "ab+c/d==")
        #expect(EncryptedAudio.remote(keyed) == url)
        #expect(EncryptedAudio.key(in: url) == nil)
        #expect(EncryptedAudio.looksEncrypted(url))
        #expect(!EncryptedAudio.looksEncrypted(try #require(URL(string: "https://a.example/a.flac"))))
        // Empty fragment key still marks QMC encryption so playable() resolves it via tail/GetEkey.
        let emptyKeyed = ContentDecryption.carrying(.qmc, key: "", url)
        #expect(ContentDecryption.isEncrypted(emptyKeyed))
        #expect(EncryptedAudio.key(in: emptyKeyed) == "")
        // Qishui spade key travels in its own fragment and is recognized as encrypted.
        let qishui = try #require(URL(string: "https://vod-luna.douyin.com/a.mp4"))
        let spadeCarried = ContentDecryption.carrying(.qishui, key: "playAuthToken", qishui)
        #expect(ContentDecryption.isEncrypted(spadeCarried))
        #expect(ContentDecryption.scheme(of: spadeCarried) == .qishui)
        #expect(ContentDecryption.remote(spadeCarried) == qishui)
        // Both QMC and fast-start Qishui streams decrypt on the fly.
        #expect(!ContentDecryption.requiresWholeFileDecryption(keyed))
        #expect(!ContentDecryption.requiresWholeFileDecryption(spadeCarried))
    }

    @Test func parsesDecryptedFLACStreamInfoForStreamingFormat() {
        func makeFLAC(sampleRate: UInt32, channels: UInt32, bitDepth: UInt32) -> Data {
            var bytes = [UInt8]("fLaC".utf8)
            bytes += [0x80, 0x00, 0x00, 34] // last metadata block, type 0 (STREAMINFO), length 34
            bytes += [UInt8](repeating: 0, count: 10)
            let b10 = UInt8((sampleRate >> 12) & 0xFF)
            let b11 = UInt8((sampleRate >> 4) & 0xFF)
            let srLow: UInt32 = (sampleRate & 0x0F) << 4
            let chBits: UInt32 = ((channels - 1) & 0x07) << 1
            let bdHigh: UInt32 = ((bitDepth - 1) >> 4) & 0x01
            let b12 = UInt8(srLow | chBits | bdHigh)
            let b13 = UInt8(((bitDepth - 1) & 0x0F) << 4)
            bytes += [b10, b11, b12, b13]
            bytes += [UInt8](repeating: 0, count: 20)
            return Data(bytes)
        }
        let master = makeFLAC(sampleRate: 192_000, channels: 2, bitDepth: 24)
        let masterInfo = AudioPlaybackFormat.flacStreamInfo(from: master)
        #expect(masterInfo?.sampleRate == 192_000)
        #expect(masterInfo?.channels == 2)

        let surround = makeFLAC(sampleRate: 96_000, channels: 6, bitDepth: 24)
        let surroundInfo = AudioPlaybackFormat.flacStreamInfo(from: surround)
        #expect(surroundInfo?.sampleRate == 96_000)
        #expect(surroundInfo?.channels == 6)

        // ID3v2-prefixed FLAC (common on QQ Music) is still parsed cleanly.
        let id3 = Data("ID3".utf8) + Data([4, 0, 0, 0, 0, 0, 12]) + Data(count: 12)
        let taggedInfo = AudioPlaybackFormat.flacStreamInfo(from: id3 + master)
        #expect(taggedInfo?.sampleRate == 192_000)
        #expect(taggedInfo?.channels == 2)
    }

    @Test func readsAKeyFromTheEndOfTheFile() {
        let payload = Array("ZWtleQ==,12345,2".utf8)
        let size = payload.count
        let tail = [UInt8](repeating: 7, count: 20) + payload
            + [UInt8(size >> 24 & 0xff), UInt8(size >> 16 & 0xff), UInt8(size >> 8 & 0xff), UInt8(size & 0xff)] + Array("QTag".utf8)
        let found = QMCDecryptor.embeddedKey(tail: tail, fileSize: 1000)
        #expect(found?.ekey == "ZWtleQ==")
        #expect(found?.audioSize == 1000 - 8 - size)
        #expect(QMCDecryptor.embeddedKey(tail: [UInt8](repeating: 0, count: 12) + Array("STag".utf8), fileSize: 16) == nil)
    }

    @Test func asksQishuiForQishuiSongsFirst() {
        let declared: LXScriptRuntime.Capabilities = ["wy": [], "qs": []]
        #expect(CustomAudioSource.platforms(for: .qishui, declared: declared) == ["qs", "wy"])
        #expect(CustomSourcePin.platformName("qs") == MusicProvider.qishui.name)
    }

    // MARK: - Qishui streaming MP4 decryption

    private static func be32(_ value: UInt32) -> Data {
        Data([
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF),
        ])
    }

    private static func be16(_ value: UInt16) -> Data {
        Data([UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)])
    }

    private static func mp4Box(_ type: String, _ payload: Data) -> Data {
        be32(UInt32(8 + payload.count)) + Data(type.utf8) + payload
    }

    private static func aesCTR(key: Data, iv: Data, input: Data) throws -> Data {
        var paddedIV = iv
        if paddedIV.count < 16 { paddedIV.append(Data(count: 16 - paddedIV.count)) }
        var ref: CCCryptorRef?
        let status = key.withUnsafeBytes { keyPtr in
            paddedIV.withUnsafeBytes { ivPtr in
                CCCryptorCreateWithMode(
                    CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding), ivPtr.baseAddress, keyPtr.baseAddress, key.count,
                    nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &ref
                )
            }
        }
        try #require(status == kCCSuccess && ref != nil)
        defer { CCCryptorRelease(ref) }
        var out = Data(count: input.count)
        var written = 0
        let update = out.withUnsafeMutableBytes { outPtr in
            input.withUnsafeBytes { inPtr in
                CCCryptorUpdate(ref, inPtr.baseAddress, input.count, outPtr.baseAddress, outPtr.count, &written)
            }
        }
        try #require(update == kCCSuccess && written == input.count)
        return out
    }

    private static func buildEncryptedQishuiMP4(
        key: Data,
        ivLength: Int,
        samples: [Data],
        subsamples: [[(clear: Int, encrypted: Int)]]? = nil,
        includeFreeBeforeMdat: Bool = false
    ) throws -> Data {
        let ftyp = mp4Box("ftyp", Data("isom".utf8) + be32(0) + Data("isom".utf8))

        // Build dfLa box carrying 96kHz, 2ch, 24-bit FLAC STREAMINFO.
        var streamInfo = [UInt8](repeating: 0, count: 34)
        let rate: UInt32 = 96_000
        let ch: UInt32 = 2
        let depth: UInt32 = 24
        streamInfo[10] = UInt8((rate >> 12) & 0xFF)
        streamInfo[11] = UInt8((rate >> 4) & 0xFF)
        let srLow: UInt32 = (rate & 0x0F) << 4
        let chBits: UInt32 = ((ch - 1) & 0x07) << 1
        let bdHigh: UInt32 = ((depth - 1) >> 4) & 0x01
        streamInfo[12] = UInt8(srLow | chBits | bdHigh)
        streamInfo[13] = UInt8(((depth - 1) & 0x0F) << 4)
        let dflaPayload = be32(0) + Data([0x80, 0x00, 0x00, 34]) + Data(streamInfo)
        let dfla = mp4Box("dfLa", dflaPayload)

        let frma = mp4Box("frma", Data("fLaC".utf8))
        var tencPayload = Data(count: 8)
        tencPayload[7] = UInt8(ivLength)
        let tenc = mp4Box("tenc", tencPayload)
        let schi = mp4Box("schi", tenc)
        let sinf = mp4Box("sinf", frma + schi)

        // AudioSampleEntry header (28 bytes) + child boxes.
        var entryHeader = Data(count: 28)
        entryHeader[16] = 0
        entryHeader[17] = 2 // 2 channels
        entryHeader[24] = 0xBB
        entryHeader[25] = 0x80 // 48000 in 16.16 fixed point (dfLa overrides to 96000)
        let enca = mp4Box("enca", entryHeader + dfla + sinf)
        let stsd = mp4Box("stsd", be32(0) + be32(1) + enca)

        var stszPayload = be32(0) + be32(0) + be32(UInt32(samples.count))
        for sample in samples { stszPayload += be32(UInt32(sample.count)) }
        let stsz = mp4Box("stsz", stszPayload)

        let useSubsamples = subsamples != nil
        var sencPayload = be32(useSubsamples ? 2 : 0) + be32(UInt32(samples.count))
        var encryptedMdat = Data()
        for (i, sample) in samples.enumerated() {
            var iv = Data(count: ivLength)
            for b in 0..<ivLength { iv[b] = UInt8((i * 17 + b * 31 + 5) & 0xFF) }
            sencPayload += iv
            if let subList = subsamples?[i] {
                sencPayload += be16(UInt16(subList.count))
                var cursor = 0
                var plainConcat = Data()
                for sub in subList {
                    sencPayload += be16(UInt16(sub.clear)) + be32(UInt32(sub.encrypted))
                    cursor += sub.clear
                    if sub.encrypted > 0 {
                        plainConcat += sample[cursor..<(cursor + sub.encrypted)]
                    }
                    cursor += sub.encrypted
                }
                let cipherConcat = try aesCTR(key: key, iv: iv, input: plainConcat)
                cursor = 0
                var encCursor = 0
                for sub in subList {
                    encryptedMdat += sample[cursor..<(cursor + sub.clear)]
                    cursor += sub.clear
                    if sub.encrypted > 0 {
                        encryptedMdat += cipherConcat[encCursor..<(encCursor + sub.encrypted)]
                        encCursor += sub.encrypted
                        cursor += sub.encrypted
                    }
                }
                if cursor < sample.count {
                    encryptedMdat += sample[cursor..<sample.count]
                }
            } else {
                encryptedMdat += try aesCTR(key: key, iv: iv, input: sample)
            }
        }
        let senc = mp4Box("senc", sencPayload)

        let stbl = mp4Box("stbl", stsd + stsz + senc)
        let minf = mp4Box("minf", stbl)
        let mdia = mp4Box("mdia", minf)
        let trak = mp4Box("trak", mdia)
        let moov = mp4Box("moov", trak)
        let freeBefore = includeFreeBeforeMdat ? mp4Box("free", Data(repeating: 0xAA, count: 24)) : Data()
        let mdat = mp4Box("mdat", encryptedMdat)
        let trailingFree = mp4Box("free", Data("tail-box".utf8))
        return ftyp + moov + freeBefore + mdat + trailingFree
    }

    @Test(arguments: [8, 16])
    func qishuiStreamDecryptorMatchesWholeFileForAnyChunkingAndSeek(ivLength: Int) throws {
        let key = Data(Self.randomKey(16))
        let samples = [
            Data((0..<73).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ 1) }),
            Data((0..<19).map { UInt8(truncatingIfNeeded: $0 &* 29 &+ 7) }),
            Data((0..<517).map { UInt8(truncatingIfNeeded: $0 &* 41 &+ 3) }),
            Data((0..<128).map { UInt8(truncatingIfNeeded: $0 &* 53 &+ 9) }),
        ]
        let encrypted = try Self.buildEncryptedQishuiMP4(
            key: key,
            ivLength: ivLength,
            samples: samples,
            includeFreeBeforeMdat: ivLength == 16
        )

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("enc.mp4")
        let dst = dir.appendingPathComponent("dec.m4a")
        try encrypted.write(to: src)
        try QishuiAudio.decryptFile(src, to: dst, key: key)
        let expected = try Data(contentsOf: dst)

        // Build stream decryptor using ONLY the prefix through the 8-byte mdat header (no sample bytes).
        let header = try #require(QishuiAudio.parseStreamHeader(from: encrypted))
        let headerOnly = Data(encrypted.prefix(header.mdatPayloadStart))
        let decryptor = try QishuiAudio.StreamDecryptor(headerData: headerOnly, key: key)
        #expect(decryptor.audioFormatInfo?.sampleRate == 96_000)
        #expect(decryptor.audioFormatInfo?.channels == 2)

        // Chunked streaming across awkward boundaries (1B, 7B, 15B, 16B, 17B, 64B, 257B).
        for chunkSize in [1, 7, 15, 16, 17, 64, 257] {
            var assembled = Data()
            var offset = 0
            while offset < encrypted.count {
                let end = min(encrypted.count, offset + chunkSize)
                assembled += decryptor.decrypt(encrypted[offset..<end], offset: offset)
                offset = end
            }
            #expect(assembled == expected)
        }

        // Arbitrary seek slices across sample & AES-block boundaries.
        for seekOffset in [0, 12, header.mdatPayloadStart - 3, header.mdatPayloadStart + 19, header.mdatPayloadStart + 111, encrypted.count - 15] {
            let sliceEnd = min(encrypted.count, seekOffset + 137)
            let decryptedSlice = decryptor.decrypt(encrypted[seekOffset..<sliceEnd], offset: seekOffset)
            #expect(decryptedSlice == expected[seekOffset..<sliceEnd])
        }
    }

    @Test func qishuiStreamDecryptorMatchesWholeFileWithSubsampleEncryption() throws {
        let key = Data(Self.randomKey(16))
        let samples = [
            Data((0..<120).map { UInt8(truncatingIfNeeded: $0 &* 19 &+ 2) }),
            Data((0..<260).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 5) }),
        ]
        let subsamples: [[(clear: Int, encrypted: Int)]] = [
            [(5, 19), (3, 37), (11, 23)], // leaves 22 clear tail bytes
            [(0, 17), (14, 65), (9, 48)], // crosses multiple 16-byte AES blocks
        ]
        let encrypted = try Self.buildEncryptedQishuiMP4(key: key, ivLength: 8, samples: samples, subsamples: subsamples)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("enc-sub.mp4")
        let dst = dir.appendingPathComponent("dec-sub.m4a")
        try encrypted.write(to: src)
        try QishuiAudio.decryptFile(src, to: dst, key: key)
        let expected = try Data(contentsOf: dst)

        let header = try #require(QishuiAudio.parseStreamHeader(from: encrypted))
        let decryptor = try QishuiAudio.StreamDecryptor(headerData: Data(encrypted.prefix(header.mdatPayloadStart)), key: key)

        for chunkSize in [1, 13, 31, 97] {
            var assembled = Data()
            var offset = 0
            while offset < encrypted.count {
                let end = min(encrypted.count, offset + chunkSize)
                assembled += decryptor.decrypt(encrypted[offset..<end], offset: offset)
                offset = end
            }
            #expect(assembled == expected)
        }
    }

    @Test func qishuiParseStreamHeaderRejectsNonFastStartMP4() {
        let ftyp = Self.mp4Box("ftyp", Data("isom".utf8))
        let mdat = Self.mp4Box("mdat", Data(repeating: 0x11, count: 64))
        let moov = Self.mp4Box("moov", Data(repeating: 0x22, count: 32))
        #expect(QishuiAudio.parseStreamHeader(from: ftyp + mdat + moov) == nil)
    }
}

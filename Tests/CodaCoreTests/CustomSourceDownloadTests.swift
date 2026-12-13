import AVFoundation
import Foundation
import Testing
@testable import CodaCore

@Suite("Custom source downloads")
struct CustomSourceDownloadTests {
    @Test func recognisesDownloadableFormatsFromTheirFirstBytes() {
        #expect(CustomSourceDownload.format(header: Data("fLaC".utf8) + Data(count: 38)) == .flac)
        #expect(CustomSourceDownload.format(header: Data([0, 0, 0, 0x20]) + Data("ftypM4A ".utf8)) == .m4a)
        #expect(CustomSourceDownload.format(header: Data("ID3".utf8) + Data(count: 9)) == .mp3)
        #expect(CustomSourceDownload.format(header: Data([0xff, 0xfb, 0x90, 0x64])) == .mp3)
        // Whatever LX Music saves: ADTS AAC, Ogg and WAV as well.
        #expect(CustomSourceDownload.format(header: Data([0xff, 0xf1, 0x50, 0x80])) == .aac)
        #expect(CustomSourceDownload.format(header: Data("OggS".utf8)) == .ogg)
        #expect(CustomSourceDownload.format(header: Data("RIFF".utf8) + Data(count: 4) + Data("WAVE".utf8)) == .wav)
        #expect(CustomSourceDownload.format(header: Data("<html>".utf8)) == nil)
    }

    /// AAC and WAV downloads pass the same full decode as the other formats.
    @Test func aacAndWavePassTheFullDecode() throws {
        let source = URL(fileURLWithPath: "/System/Library/Sounds/Glass.aiff")
        let input = try AVAudioFile(forReading: source)
        let seconds = Double(input.length) / input.processingFormat.sampleRate
        for (ext, settings) in [("aac", [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2]),
                                ("wav", [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: input.processingFormat.sampleRate,
                                         AVNumberOfChannelsKey: Int(input.processingFormat.channelCount), AVLinearPCMBitDepthKey: 16])] {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\(ext)")
            defer { try? FileManager.default.removeItem(at: file) }
            do {
                let reader = try AVAudioFile(forReading: source)
                let buffer = try #require(AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: AVAudioFrameCount(reader.length)))
                try reader.read(into: buffer)
                let writer = try AVAudioFile(forWriting: file, settings: settings as [String: Any])
                try writer.write(from: buffer)
            }
            let header = try FileHandle(forReadingFrom: file).read(upToCount: 12) ?? Data()
            let format = try #require(CustomSourceDownload.format(header: header))
            #expect(format.rawValue == ext)
            let size = try #require(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            let descriptor = OfflineAudioDescriptor(
                identity: .init(accountScope: "custom", trackID: 1, source: CustomSourceDownload.source,
                                quality: "exhigh", format: format, contentMD5: ""),
                byteCount: Int64(size), duration: seconds)
            try OfflineAudioValidator.validate(url: file, descriptor: descriptor)
        }
    }

    @Test func customDescriptorsNeedNoChecksumButPlatformOnesStillDo() throws {
        func descriptor(source: String, trackID: Int, md5: String) -> OfflineAudioDescriptor {
            OfflineAudioDescriptor(identity: .init(accountScope: "qq:1", trackID: trackID, source: source,
                                                   quality: "exhigh", format: .mp3, contentMD5: md5),
                                   byteCount: 4_000_000, duration: 200)
        }
        try descriptor(source: CustomSourceDownload.source, trackID: -42, md5: "").validate()
        #expect(throws: OfflineAudioError.invalidResource) { try descriptor(source: CustomSourceDownload.source, trackID: 0, md5: "").validate() }
        #expect(throws: OfflineAudioError.invalidResource) { try descriptor(source: "netease", trackID: 42, md5: "").validate() }
    }

    @MainActor @Test func failureMessagesCarryTheUnderlyingCode() {
        let lost = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost,
                           userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: 54)])
        #expect(DownloadManager.errorCode(lost) == "URL -1005 / POSIX 54")
        #expect(DownloadManager.message(for: lost).contains("URL -1005 / POSIX 54"))
        let cannotCreate = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotCreateFile)
        #expect(DownloadManager.urlReason(cannotCreate) != nil)
        #expect(DownloadManager.message(for: cannotCreate).contains("URL -3000"))
        #expect(DownloadManager.httpReason(403) != nil && DownloadManager.httpReason(302) == nil)
        #expect(DownloadManager.message(for: OfflineAudioError.invalidAudio).contains("invalidAudio"))
        #expect(DownloadManager.message(for: DownloadManager.RejectedResponse(statusCode: 403, mimeType: "text/html")).contains("HTTP 403 text/html"))
        #expect(DownloadManager.message(for: OfflineAudioError.database("disk I/O")).contains("database"))
        // Self-explanatory failures stay as they were.
        #expect(DownloadManager.message(for: OfflineAudioError.insufficientSpace) == String(localized: "存储空间不足，请释放空间后重试"))
    }
}

import AVFoundation
import XCTest
@testable import CodaCore

final class AudioSeekTests: XCTestCase {
    func testExactDurationDoesNotUseBitrateEstimate() throws {
        let decoder = try Decoder(data: Data(count: 12_000_000), hint: kAudioFileMP3Type)
        decoder.entry.audioStreamFormat = AudioStreamBasicDescription(
            mSampleRate: 44_100, mFormatID: kAudioFormatMPEGLayer3,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1152,
            mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        decoder.entry.processedPacketsState.count = 100
        decoder.entry.processedPacketsState.sizeTotal = 32_000
        decoder.entry.sampleRate = 44_100
        decoder.entry.packetDuration = 1152.0 / 44_100
        XCTAssertGreaterThan(decoder.entry.duration(), 0)
        XCTAssertEqual(decoder.entry.duration(allowEstimate: false), 0)
        decoder.entry.audioStreamState.packetTableInfo = AudioFilePacketTableInfo(
            mNumberValidFrames: 44_100 * 240, mPrimingFrames: 0, mRemainderFrames: 0)
        XCTAssertEqual(decoder.entry.duration(allowEstimate: false), 240)
    }

    func testSeekDoesNotAdvanceWhileWaitingForDecodedAudio() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "vbr", withExtension: "mp3", subdirectory: "Fixtures"))
        let decoder = try Decoder(data: Data(contentsOf: url), hint: kAudioFileMP3Type)
        decoder.context.setInternalState(to: .waitingForDataAfterSeek)
        let render = AudioPlayerRenderProcessor(playerContext: decoder.context,
            rendererContext: decoder.renderer,
            outputAudioFormat: AVAudioFormat(commonFormat: .pcmFormatFloat32,
                sampleRate: 44_100, channels: 2, interleaved: true)!.basicStreamDescription)
        // More than one second of output requests with no decoded input.
        for _ in 0..<12 { _ = render.inRender(inNumberFrames: 4096) }
        XCTAssertEqual(decoder.context.state.value, .bufferring)
        XCTAssertEqual(decoder.entry.framesPlayed, 0)
    }

    /// The time pitch unit asks for more input than the hardware wants output
    /// (512 frames for a 471 frame slice); the surplus must not be written past
    /// the hardware's buffer, which macOS 27 checks when it frees it.
    func testEngineInputNeverOverrunsTheHardwareBuffer() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "vbr", withExtension: "mp3", subdirectory: "Fixtures"))
        let data = try Data(contentsOf: url)
        let decoder = try Decoder(data: data, hint: kAudioFileMP3Type)
        try decoder.feed(data)
        decoder.context.setInternalState(to: .playing)
        let render = AudioPlayerRenderProcessor(playerContext: decoder.context,
            rendererContext: decoder.renderer,
            outputAudioFormat: AVAudioFormat(commonFormat: .pcmFormatFloat32,
                sampleRate: 44_100, channels: 2, interleaved: true)!.basicStreamDescription)
        render.renderBlock = { frames, output, _ in
            let input = render.inRender(inNumberFrames: 512)!
            XCTAssertEqual(input.pointee.mBuffers.mDataByteSize, 512 * 8)
            memcpy(output.pointee.mBuffers.mData, input.pointee.mBuffers.mData, Int(frames) * 8)
            return .success
        }
        let bytes = 471 * 8
        let hardware = UnsafeMutablePointer<UInt8>.allocate(capacity: 512 * 8)
        defer { hardware.deallocate() }
        memset(hardware, 0xAB, 512 * 8)
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: 2, mDataByteSize: UInt32(bytes), mData: hardware))
        var flags = AudioUnitRenderActionFlags()
        XCTAssertEqual(render.render(inNumberFrames: 471, ioData: &list, flags: &flags), noErr)
        XCTAssertTrue((bytes..<512 * 8).allSatisfy { hardware[$0] == 0xAB })
        XCTAssertEqual(decoder.entry.framesPlayed, 512)
    }

    func testSeekMatchesDecodedAudioForCBRAndVBRAndLossless() throws {
        for (name, ext, hint) in [
            ("cbr", "mp3", kAudioFileMP3Type),
            ("vbr", "mp3", kAudioFileMP3Type),
            ("audio", "m4a", kAudioFileM4AType),
            ("audio", "flac", kAudioFileFLACType),
        ] {
            let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures"))
            let data = try Data(contentsOf: url)
            let baseline = try Decoder(data: data, hint: hint)
            try baseline.feed(data)
            let reference = baseline.samples
            let file = try AVAudioFile(forReading: url)
            XCTAssertEqual(reference.count / 2, Int(file.length), "Valid frame count: \(name).\(ext)")
            let native = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096)!
            try file.read(into: native)
            let nativeLeft = native.floatChannelData![0]
            let baselineRMS = sqrt((0..<Int(native.frameLength)).reduce(0.0) {
                $0 + pow(Double(reference[$1 * 2] - nativeLeft[$1]), 2)
            } / Double(native.frameLength))
            XCTAssertLessThan(baselineRMS, 0.008, "Native file timeline mismatch: \(name).\(ext), RMS \(baselineRMS)")
            let decoder = try Decoder(data: data, hint: hint)
            try decoder.feed(data.prefix(8192))
            // Forward, backward, repeated and fractional-second lyric jumps.
            for target in [4.125, 1.325, 5.425, 0, 2.437, 2.437] {
                decoder.entry.seekRequest.time = target
                decoder.processor.processSeek()
                XCTAssertEqual(decoder.context.state.value, .bufferring)
                try decoder.feed(data.dropFirst(decoder.source.position))
                let actual = Array(decoder.samples.prefix(4096))
                let offset = Int((target * 44_100).rounded()) * 2
                let expected = Array(reference.dropFirst(offset).prefix(actual.count))
                XCTAssertGreaterThan(actual.count, 1000, "\(name) @ \(target)")
                XCTAssertEqual(actual.count, expected.count)
                let rms = sqrt(zip(actual, expected).reduce(0.0) { $0 + pow(Double($1.0 - $1.1), 2) } / Double(max(actual.count, 1)))
                XCTAssertLessThan(rms, 0.008, "\(name).\(ext) @ \(target): RMS \(rms)")
            }
        }
    }

    /// QQ's FLAC carries a SEEKTABLE: a seek starts at the point before the
    /// target instead of re-reading the file from byte 0, and still lands on
    /// the same samples a full decode gives.
    func testFLACSeekStartsAtTheSeekTablePoint() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "audio-seektable", withExtension: "flac", subdirectory: "Fixtures"))
        let data = try Data(contentsOf: url)
        guard case .table(let table) = FLACSeekTable.parse(data) else { return XCTFail("fixture has no seek table") }
        let baseline = try Decoder(data: data, hint: kAudioFileFLACType)
        try baseline.feed(data)
        let reference = baseline.samples
        let decoder = try Decoder(data: data, hint: kAudioFileFLACType)
        try decoder.feed(data.prefix(16_384))
        XCTAssertNotNil(decoder.entry.flacSeekTable)
        for target in [4.125, 1.325, 5.425, 2.437] {
            decoder.entry.seekRequest.time = target
            decoder.processor.processSeek()
            let point = try XCTUnwrap(table.point(atOrBefore: target))
            XCTAssertEqual(decoder.source.position, Int(table.byteOffset(of: point)), "seek @ \(target) should start at its seek point")
            try decoder.feed(data.dropFirst(decoder.source.position))
            let actual = Array(decoder.samples.prefix(4096))
            let offset = Int((target * 44_100).rounded()) * 2
            let expected = Array(reference.dropFirst(offset).prefix(actual.count))
            XCTAssertGreaterThan(actual.count, 1000, "@ \(target)")
            let rms = sqrt(zip(actual, expected).reduce(0.0) { $0 + pow(Double($1.0 - $1.1), 2) } / Double(max(actual.count, 1)))
            XCTAssertLessThan(rms, 0.008, "@ \(target): RMS \(rms)")
        }
    }
}

private final class MemorySource: CoreAudioStreamSource {
    var position = 0
    let length: Int
    let audioFileHint: AudioFileTypeID
    weak var delegate: AudioStreamSourceDelegate?
    let underlyingQueue = DispatchQueue(label: "seek-test")
    init(length: Int, hint: AudioFileTypeID) { self.length = length; audioFileHint = hint }
    func seek(at offset: Int) { position = offset }
    func close() {}
    func suspend() {}
    func resume() {}
}

private final class Decoder {
    let source: MemorySource
    let context = AudioPlayerContext()
    let renderer: AudioRendererContext
    let entry: AudioEntry
    let processor: AudioFileStreamProcessor
    var failure: AudioPlayerError?

    init(data: Data, hint: AudioFileTypeID) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 2, interleaved: true)!
        source = MemorySource(length: data.count, hint: hint)
        entry = AudioEntry(source: source, entryId: AudioEntryId(id: "fixture"), outputAudioFormat: format)
        renderer = AudioRendererContext(configuration: AudioPlayerConfiguration(bufferSizeInSeconds: 8), outputAudioFormat: format)
        context.audioPlayingEntry = entry
        context.audioReadingEntry = entry
        processor = AudioFileStreamProcessor(playerContext: context, rendererContext: renderer, outputAudioFormat: format.basicStreamDescription)
        processor.fileStreamCallback = { [weak self] effect in
            if case let .raiseError(error) = effect { self?.failure = error }
        }
        XCTAssertEqual(processor.openFileStream(with: hint), noErr)
    }
    deinit { processor.closeFileStreamIfNeeded(); renderer.clean() }
    func feed(_ data: Data) throws {
        entry.noteStreamBytes(data)
        let status = processor.parseFileStreamBytes(data: data)
        XCTAssertEqual(status, noErr)
        XCTAssertNil(failure)
        if let stream = processor.audioFileStream { _ = AudioFileStreamParseBytes(stream, 0, nil, []) }
    }
    var samples: [Float] {
        guard let data = renderer.audioBuffer.mData else { return [] }
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: Int(renderer.bufferContext.frameUsedCount) * 2))
    }
}

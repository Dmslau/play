import Testing
@testable import CodaCore
import AVFoundation
import AudioToolbox
import Foundation
import Darwin

// Shared audio fixtures and a local HTTP server for the streaming and cache
// tests. Fixtures are generated into a temp directory; nothing binary is
// committed. Kept from the removed macOS engine smoke tests.

enum Fixtures {

    static let dir: URL = {
        let d = FileManager.default.temporaryDirectory
            .appendingPathComponent("PlaybackEngineSmoke-\(ProcessInfo.processInfo.processIdentifier)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    /// 6 s 44.1 kHz mono sine .caf — file-deck fixture.
    static let sixSecondCAF: URL = try! writeSineCAF(seconds: 6, name: "six")

    /// 8 s variant for the gapless "A" deck.
    static let eightSecondCAF: URL = try! writeSineCAF(seconds: 8, name: "eight")

    /// 21 s AAC/ADTS — long enough for many 0.5 s stream buffers and to cross
    /// the engine's 40-buffer (≈20 s) high-water backpressure mark.
    static let streamADTS: URL = try! writeSineADTS(seconds: 21, name: "stream")

    /// 18 s AAC/ADTS — 36 buffers, stays below the 40-buffer high-water mark
    /// so the download is never suspended. Used by the happy-path streaming
    /// test; the 21 s fixture above deterministically reproduces a suspend /
    /// completion race (see streamBackpressureSwallowsCompletion).
    static let streamShortADTS: URL = try! writeSineADTS(seconds: 18, name: "stream18")

    /// 8 s 44.1 kHz *stereo* sine .caf — matches the graph format exactly, so
    /// the deck takes the sample-accurate `.file` / scheduleSegment path
    /// rather than the chunk-converted `.convertedFile` one the mono fixtures
    /// above go through.
    static let eightSecondStereoCAF: URL = try! writeSineCAF(seconds: 8, channels: 2, name: "eight-stereo")

    /// 6 s stereo twin of `sixSecondCAF` — the incoming deck of the
    /// seek-fallback test has to take the `.file` path too, or a `.gapless`
    /// hand-over cannot be armed on the host clock (armGaplessLocked).
    static let sixSecondStereoCAF: URL = try! writeSineCAF(seconds: 6, channels: 2, name: "six-stereo")

    /// 8 s 44.1 kHz *mono* sine that goes digitally silent after 4 s. Mono →
    /// the chunk-converted (buffer-fed) deck path. Used by the seek-residue
    /// test: seek from the loud half into the silent half and anything the
    /// monitor still hears is audio from the pre-seek position.
    static let loudThenSilentCAF: URL =
        try! writeSineCAF(seconds: 8, silentAfter: 4, name: "loud-silent")

    /// Stereo twin of the above → the sample-accurate `.file` deck path.
    static let loudThenSilentStereoCAF: URL =
        try! writeSineCAF(seconds: 8, channels: 2, silentAfter: 4, name: "loud-silent-stereo")

    /// 12 s 44.1 kHz stereo **ramp**: frame i carries (i + 1)·1e-7 on both
    /// channels, so a sample read off the engine's output says which frame of
    /// the file it is. `.file` deck path (stereo at the graph rate).
    static let rampRate: Double = 44_100
    static let rampStereoCAF: URL = try! writeRampCAF(seconds: 12, name: "ramp-stereo")

    static func writeRampCAF(seconds: Double, name: String) throws -> URL {
        try writeCAF(seconds: seconds, sampleRate: rampRate, channels: 2, name: name) {
            Float($0 + 1) * 1e-7
        }
    }

    static func writeSineCAF(seconds: Double, sampleRate: Double = 44_100,
                             channels: AVAudioChannelCount = 1,
                             silentAfter: Double? = nil, name: String) throws -> URL {
        let lastLoudFrame = silentAfter.map { Int($0 * sampleRate) } ?? Int.max
        return try writeCAF(seconds: seconds, sampleRate: sampleRate, channels: channels,
                            name: name) { frame in
            frame < lastLoudFrame
                ? 0.25 * sinf(2 * .pi * 440 * Float(frame) / Float(sampleRate))
                : 0
        }
    }

    /// Every channel carries `sample(frame)`. Cached by name.
    static func writeCAF(seconds: Double, sampleRate: Double, channels: AVAudioChannelCount,
                         name: String, sample: (Int) -> Float) throws -> URL {
        let url = dir.appendingPathComponent("\(name).caf")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        let chunkFrames: AVAudioFrameCount = 4096
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames)!
        var frame = 0
        let total = Int(seconds * sampleRate)
        while frame < total {
            let n = min(Int(chunkFrames), total - frame)
            for channel in 0..<Int(channels) {
                let data = buffer.floatChannelData![channel]
                for i in 0..<n { data[i] = sample(frame + i) }
            }
            buffer.frameLength = AVAudioFrameCount(n)
            try file.write(from: buffer)
            frame += n
        }
        return url
    }

    /// AAC in ADTS framing via ExtAudioFile (hardware-independent encoder).
    static func writeSineADTS(seconds: Double, sampleRate: Double = 44_100, name: String) throws -> URL {
        let url = dir.appendingPathComponent("\(name).aac")
        if FileManager.default.fileExists(atPath: url.path) { return url }

        var outDesc = AudioStreamBasicDescription()
        outDesc.mSampleRate = sampleRate
        outDesc.mFormatID = kAudioFormatMPEG4AAC
        outDesc.mChannelsPerFrame = 1
        // Leave the rest zero: the encoder fills them in.

        var extFile: ExtAudioFileRef?
        var status = ExtAudioFileCreateWithURL(url as CFURL, kAudioFileAAC_ADTSType,
                                               &outDesc, nil,
                                               AudioFileFlags.eraseFile.rawValue, &extFile)
        guard status == noErr, let ext = extFile else {
            throw NSError(domain: "Fixtures", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "ExtAudioFileCreateWithURL(ADTS) failed (\(status))"])
        }
        defer { ExtAudioFileDispose(ext) }

        // Client format: interleaved (packed) float32 mono LPCM.
        var clientDesc = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        status = ExtAudioFileSetProperty(ext, kExtAudioFileProperty_ClientDataFormat,
                                         UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
                                         &clientDesc)
        guard status == noErr else {
            throw NSError(domain: "Fixtures", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "SetProperty(ClientDataFormat) failed (\(status))"])
        }

        let chunk = 4096
        var samples = [Float](repeating: 0, count: chunk)
        var frame = 0
        let total = Int(seconds * sampleRate)
        while frame < total {
            let n = min(chunk, total - frame)
            for i in 0..<n {
                samples[i] = 0.25 * sinf(2 * .pi * 440 * Float(frame + i) / Float(sampleRate))
            }
            status = samples.withUnsafeMutableBufferPointer { ptr -> OSStatus in
                var abl = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 1,
                                          mDataByteSize: UInt32(n * 4),
                                          mData: UnsafeMutableRawPointer(ptr.baseAddress)))
                return ExtAudioFileWrite(ext, UInt32(n), &abl)
            }
            guard status == noErr else {
                throw NSError(domain: "Fixtures", code: Int(status),
                              userInfo: [NSLocalizedDescriptionKey: "ExtAudioFileWrite failed (\(status))"])
            }
            frame += n
        }
        return url
    }
}

// MARK: - Minimal local HTTP server (POSIX sockets)

final class TestHTTPServer: @unchecked Sendable {

    let port: UInt16
    private let data: Data
    private let listenFD: Int32
    private let thread: Thread

    init(serving data: Data, pauseAfterBytes: Int? = nil, pauseDuration: TimeInterval = 0) throws {
        self.data = data
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0 // random port
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bindResult == 0, listen(fd, 8) == 0 else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(fd, $0, &len) }
        }
        listenFD = fd
        port = UInt16(bigEndian: bound.sin_port)

        let serveData = data
        let serveFD = fd
        thread = Thread {
            while true {
                let client = accept(serveFD, nil, nil)
                if client < 0 { break } // listen socket closed → stop
                TestHTTPServer.handle(client: client, data: serveData, pauseAfterBytes: pauseAfterBytes, pauseDuration: pauseDuration)
            }
        }
        thread.name = "TestHTTPServer"
        thread.start()
    }

    var url: URL { URL(string: "http://127.0.0.1:\(port)/fixture.aac")! }

    func stop() { close(listenFD) }

    private static func handle(client: Int32, data: Data, pauseAfterBytes: Int?, pauseDuration: TimeInterval) {
        defer { close(client) }
        var yes: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        // Read until end of headers (tiny requests; one read is usually enough).
        var request = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while !request.contains(0x0D) || request.range(of: Data("\r\n\r\n".utf8)) == nil {
            let n = read(client, &buf, buf.count)
            guard n > 0 else { return }
            request.append(contentsOf: buf[0..<n])
            if request.count > 65_536 { return }
        }
        let head = String(decoding: request, as: UTF8.self)

        // Range support: "Range: bytes=N-" and "bytes=N-M".
        var lo = 0
        var hi = data.count - 1
        var partial = false
        for line in head.split(separator: "\r\n") where line.lowercased().hasPrefix("range:") {
            let spec = line.dropFirst("range:".count).trimmingCharacters(in: .whitespaces)
            guard spec.lowercased().hasPrefix("bytes=") else { continue }
            let parts = spec.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
            if parts.count == 2, let start = Int(parts[0]), start < data.count {
                lo = start
                if let end = Int(parts[1]), end < data.count { hi = end }
                partial = true
            }
        }

        let body = data.subdata(in: lo..<(hi + 1))
        var header = partial
            ? "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(lo)-\(hi)/\(data.count)\r\n"
            : "HTTP/1.1 200 OK\r\n"
        header += "Content-Type: audio/aac\r\nAccept-Ranges: bytes\r\n"
        header += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"

        let pauseAt = pauseAfterBytes.map { min(header.utf8.count + $0, header.utf8.count + body.count) }
        var out = Data(header.utf8)
        out.append(body)
        out.withUnsafeBytes { raw in
            var sent = 0
            var paused = false
            while sent < raw.count {
                if let pauseAt, sent >= pauseAt, !paused {
                    Thread.sleep(forTimeInterval: pauseDuration)
                    paused = true
                }
                let limit = pauseAt.map { sent < $0 ? $0 : raw.count } ?? raw.count
                let n = write(client, raw.baseAddress! + sent, limit - sent)
                if n <= 0 { return }
                sent += n
            }
        }
    }
}

/// afconvert an existing fixture .caf to FLAC. Cached per-process.
func flacFixture(from caf: URL, name: String) throws -> URL {
    let url = Fixtures.dir.appendingPathComponent("\(name).flac")
    if FileManager.default.fileExists(atPath: url.path) { return url }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
    p.arguments = ["-f", "flac", "-d", "flac", caf.path, url.path]
    try p.run()
    p.waitUntilExit()
    guard p.terminationStatus == 0,
          FileManager.default.fileExists(atPath: url.path) else {
        throw NSError(domain: "AudioTestFixtures", code: Int(p.terminationStatus),
                      userInfo: [NSLocalizedDescriptionKey: "afconvert to FLAC failed (\(p.terminationStatus))"])
    }
    return url
}

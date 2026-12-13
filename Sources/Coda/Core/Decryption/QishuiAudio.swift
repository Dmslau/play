// SPDX-License-Identifier: AGPL-3.0-or-later
// Swift adaptation of libresoda 5edd2ff, src/soda/crypto.rs (AGPL-3.0-or-later).
// Attribution and corresponding source are listed in ThirdPartyNotices/Qishui-API.md.
import CommonCrypto
import Foundation

enum QishuiAudioError: LocalizedError {
    case encryptedAudio
    case unavailable

    var errorDescription: String? {
        switch self {
        case .encryptedAudio: return "音频解密失败"
        case .unavailable: return "音频文件不可用"
        }
    }
}

private final class QishuiAudioNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum QishuiAudio {
    static let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Coda-Qishui-Audio", isDirectory: true)

    static func localURL(_ url: URL) -> URL? {
        let path = url.standardizedFileURL
        guard url.isFileURL, path.deletingLastPathComponent().path == directory.standardizedFileURL.path,
              path.pathExtension == "m4a", path.deletingPathExtension().lastPathComponent.count == 64 else { return nil }
        return path
    }

    static func key(from playAuth: String) throws -> Data {
        guard let data = Data(base64Encoded: playAuth.trimmingCharacters(in: .whitespacesAndNewlines)), data.count >= 3 else {
            throw QishuiAudioError.encryptedAudio
        }
        let padding = Int(data[0] ^ data[1] ^ data[2]) - 48
        guard padding >= 0, padding <= data.count - 2 else { throw QishuiAudioError.encryptedAudio }
        let encoded = Array(data[1..<(data.count - padding)])
        let prefix: [UInt8] = [0xfa, 0x55]
        let decoded = encoded.enumerated().map { index, byte in
            let previous = index < 2 ? prefix[index] : encoded[index - 2]
            let value = Int(byte ^ previous) - index.nonzeroBitCount - 21
            return UInt8(value < 0 ? value + 255 : value)
        }
        guard let skip = Int(String(UnicodeScalar(decoded[0])), radix: 36),
              decoded.count - skip == 33 else { throw QishuiAudioError.encryptedAudio }
        let hex = String(decoding: decoded[1..<33], as: UTF8.self)
        guard hex.utf8.count == 32, hex.utf8.allSatisfy({ $0 < 128 }) else { throw QishuiAudioError.encryptedAudio }
        let digits = Array(hex)
        var key = Data()
        for offset in stride(from: 0, to: 32, by: 2) {
            guard let value = UInt8(String(digits[offset...offset + 1]), radix: 16) else { throw QishuiAudioError.encryptedAudio }
            key.append(value)
        }
        return key
    }

    private struct Box {
        let type: String
        let start: Int
        let payload: Range<Int>
        var end: Int { payload.upperBound }
    }

    private static func read(_ bytes: Data, _ offset: Int, _ count: Int = 4) -> UInt64 {
        bytes[offset..<offset + count].reduce(0) { ($0 << 8) | UInt64($1) }
    }

    private static func boxes(in bytes: Data, range: Range<Int>) throws -> [Box] {
        var boxes: [Box] = []
        var cursor = range.lowerBound
        while cursor < range.upperBound {
            let remaining = range.upperBound - cursor
            guard remaining >= 8, boxes.count < 8192 else { throw QishuiAudioError.encryptedAudio }
            var size = read(bytes, cursor)
            let header = size == 1 ? 16 : 8
            if size == 1 {
                guard remaining >= header else { throw QishuiAudioError.encryptedAudio }
                size = read(bytes, cursor + 8, 8)
            } else if size == 0 {
                size = UInt64(remaining)
            }
            guard size >= header, size <= remaining else { throw QishuiAudioError.encryptedAudio }
            let end = cursor + Int(size)
            let type = String(decoding: bytes[cursor + 4..<cursor + 8], as: UTF8.self)
            boxes.append(.init(type: type, start: cursor, payload: cursor + header..<end))
            cursor = end
        }
        return boxes
    }

    private static func sampleTable(in bytes: Data, movie: Box) throws -> Box {
        var current = movie
        for type in ["trak", "mdia", "minf", "stbl"] {
            guard let box = try boxes(in: bytes, range: current.payload).first(where: { $0.type == type }) else {
                throw QishuiAudioError.encryptedAudio
            }
            current = box
        }
        return current
    }

    /// Bytes from the start of the file that hold `ftyp` and the whole `moov`,
    /// or nil while more are needed. Qishui files are fast-start: `moov` sits
    /// before `mdat` and is not encrypted.
    static func headerLength(_ bytes: Data) -> Int? {
        var cursor = 0
        while cursor + 8 <= bytes.count {
            var size = Int(read(bytes, bytes.startIndex + cursor))
            let type = String(decoding: bytes[(bytes.startIndex + cursor + 4)..<(bytes.startIndex + cursor + 8)], as: UTF8.self)
            if size == 1, cursor + 16 <= bytes.count { size = Int(read(bytes, bytes.startIndex + cursor + 8, 8)) }
            guard size >= 8 else { return nil }
            if type == "moov" { return cursor + size }
            if type == "mdat" { return nil }
            cursor += size
        }
        return nil
    }

    /// The channel count of the file's audio sample entry, from its header
    /// (`ftyp` + `moov`); more than two is a spatial mix.
    static func channelCount(_ header: Data) -> Int? {
        guard let length = headerLength(header) else { return nil }
        let bytes = Data(header.prefix(length))
        guard let movie = try? boxes(in: bytes, range: 0..<bytes.count).first(where: { $0.type == "moov" }),
              let table = try? sampleTable(in: bytes, movie: movie),
              let description = try? boxes(in: bytes, range: table.payload).first(where: { $0.type == "stsd" }),
              description.payload.count >= 8,
              let entry = try? boxes(in: bytes, range: description.payload.lowerBound + 8..<description.end).first,
              entry.payload.count >= 28 else { return nil }
        // AudioSampleEntry: 6 reserved, data reference index, 8 reserved, then channelcount.
        let channels = Int(read(bytes, entry.payload.lowerBound + 16, 2))
        return channels > 0 ? channels : nil
    }

    /// The tier of the audio described by a file's header (`ftyp` + `moov`),
    /// read from the protected sample entry's original format and its codec
    /// configuration. Nil when the header does not say (lossy or unknown codecs).
    static func headerTier(_ header: Data) -> AudioQuality? {
        guard let length = headerLength(header) else { return nil }
        let bytes = Data(header.prefix(length))
        guard let movie = try? boxes(in: bytes, range: 0..<bytes.count).first(where: { $0.type == "moov" }),
              let table = try? sampleTable(in: bytes, movie: movie),
              let description = try? boxes(in: bytes, range: table.payload).first(where: { $0.type == "stsd" }),
              description.payload.count >= 8,
              let entry = try? boxes(in: bytes, range: description.payload.lowerBound + 8..<description.end).first,
              entry.payload.count >= 28,
              let children = try? boxes(in: bytes, range: entry.payload.lowerBound + 28..<entry.end) else { return nil }
        let protection = children.first { $0.type == "sinf" }
        let protectionChildren = protection.flatMap { try? boxes(in: bytes, range: $0.payload) } ?? []
        let original = (protectionChildren.first { $0.type == "frma" && $0.payload.count >= 4 })
            .map { String(decoding: bytes[$0.payload.lowerBound..<$0.payload.lowerBound + 4], as: UTF8.self) } ?? entry.type
        switch original {
        case "fLaC":
            // dfLa: full box header, then FLAC metadata blocks starting with STREAMINFO.
            guard let config = children.first(where: { $0.type == "dfLa" }), config.payload.count >= 4 + 4 + 34 else { return nil }
            let info = config.payload.lowerBound + 8
            let packed = read(bytes, info + 10, 8)
            let rate = Double(packed >> 44)
            let depth = Int((packed >> 36) & 31) + 1
            return rate > 0 ? AudioQualityCheck.losslessTier(sampleRate: rate, bitDepth: depth) : nil
        case "alac":
            // alac: full box header, then ALACSpecificConfig.
            guard let config = children.first(where: { $0.type == "alac" }), config.payload.count >= 4 + 24 else { return nil }
            let base = config.payload.lowerBound + 4
            let depth = Int(bytes[base + 5])
            let rate = Double(read(bytes, base + 20))
            return rate > 0 && depth > 0 ? AudioQualityCheck.losslessTier(sampleRate: rate, bitDepth: depth) : nil
        default:
            return nil
        }
    }

    static func decryptFile(_ source: URL, to destination: URL, key: Data) throws {
        let bytes = try Data(contentsOf: source, options: .mappedIfSafe)
        let top = try boxes(in: bytes, range: 0..<bytes.count)
        guard let movie = top.first(where: { $0.type == "moov" }),
              let media = top.first(where: { $0.type == "mdat" }), key.count == 16 else {
            throw QishuiAudioError.encryptedAudio
        }
        let table = try sampleTable(in: bytes, movie: movie)
        let children = try boxes(in: bytes, range: table.payload)
        let movieChildren = try boxes(in: bytes, range: movie.payload)
        guard let sizes = children.first(where: { $0.type == "stsz" }), sizes.payload.count >= 12,
              let description = children.first(where: { $0.type == "stsd" }), description.payload.count >= 8,
              let encryption = (children + movieChildren).first(where: { $0.type == "senc" }),
              encryption.payload.count >= 8 else { throw QishuiAudioError.encryptedAudio }

        let sizeOffset = sizes.payload.lowerBound
        let fixedSize = Int(read(bytes, sizeOffset + 4))
        let sampleCount = Int(read(bytes, sizeOffset + 8))
        var info = encryption.payload.lowerBound
        let flags = read(bytes, info) & 0x00ff_ffff
        guard flags & ~2 == 0, sampleCount > 0, sampleCount <= 4_194_304,
              sampleCount == Int(read(bytes, info + 4)),
              fixedSize != 0 || sampleCount <= (sizes.payload.count - 12) / 4 else {
            throw QishuiAudioError.encryptedAudio
        }
        info += 8

        let entries = try boxes(in: bytes, range: description.payload.lowerBound + 8..<description.end)
        guard let entry = entries.first(where: { $0.type == "enca" }), entry.payload.count >= 28 else { throw QishuiAudioError.encryptedAudio }
        let entryChildren = try boxes(in: bytes, range: entry.payload.lowerBound + 28..<entry.end)
        let protection = (entryChildren + children).first { $0.type == "sinf" }
        let protectionChildren = try protection.map { try boxes(in: bytes, range: $0.payload) } ?? []
        let format = (protectionChildren + entryChildren).first { $0.type == "frma" && $0.payload.count >= 4 }
        let original = format.map { bytes.subdata(in: $0.payload.lowerBound..<$0.payload.lowerBound + 4) } ?? Data("mp4a".utf8)
        let scheme = protectionChildren.first { $0.type == "schi" }
        let trackEncryption = try scheme.flatMap { try boxes(in: bytes, range: $0.payload).first { $0.type == "tenc" } }
        let ivLength = trackEncryption.flatMap { $0.payload.count >= 8 ? Int(bytes[$0.payload.lowerBound + 7]) : nil } ?? 8
        guard [8, 16].contains(ivLength), sampleCount <= (encryption.end - info) / ivLength else { throw QishuiAudioError.encryptedAudio }

        let manager = FileManager.default
        let folder = destination.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staging = folder.appendingPathComponent(UUID().uuidString)
        guard manager.createFile(atPath: staging.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw QishuiAudioError.unavailable
        }
        defer { try? manager.removeItem(at: staging) }
        let output = try FileHandle(forWritingTo: staging)
        defer { try? output.close() }

        let flushThreshold = 512 * 1024
        var pending = Data()
        pending.reserveCapacity(flushThreshold + 65536)
        func flushPending() throws {
            guard !pending.isEmpty else { return }
            try output.write(contentsOf: pending)
            pending.removeAll(keepingCapacity: true)
        }
        func emit(_ slice: Data) throws {
            pending.append(slice)
            if pending.count >= flushThreshold { try flushPending() }
        }
        func writeClear(_ range: Range<Int>) throws {
            let typeOffset = entry.start + 4
            if range.contains(typeOffset) {
                try emit(bytes[range.lowerBound..<typeOffset])
                try emit(original)
                try emit(bytes[typeOffset + 4..<range.upperBound])
            } else {
                try emit(bytes[range])
            }
        }
        try writeClear(0..<media.payload.lowerBound)
        var position = media.payload.lowerBound
        var iv = [UInt8](repeating: 0, count: 16)
        let cipher = try Cipher(key: key, iv: iv)
        var scratch = Data()
        for sample in 0..<sampleCount {
            if sample.isMultiple(of: 256) { try Task.checkCancellation() }
            let size = fixedSize > 0 ? fixedSize : Int(read(bytes, sizeOffset + 12 + sample * 4))
            guard size > 0, size <= media.end - position, ivLength <= encryption.end - info else {
                throw QishuiAudioError.encryptedAudio
            }
            for b in 0..<ivLength { iv[b] = bytes[info + b] }
            for b in ivLength..<16 { iv[b] = 0 }
            info += ivLength
            let end = position + size
            try cipher.reset(iv: iv)
            if flags & 2 == 0 {
                try cipher.apply(bytes[position..<end], into: &scratch)
                try emit(scratch)
                position = end
                continue
            }
            guard encryption.end - info >= 2 else { throw QishuiAudioError.encryptedAudio }
            let count = Int(read(bytes, info, 2))
            info += 2
            guard count <= (encryption.end - info) / 6 else { throw QishuiAudioError.encryptedAudio }
            for _ in 0..<count {
                let clear = Int(read(bytes, info, 2))
                let encrypted = Int(read(bytes, info + 2))
                info += 6
                guard clear <= end - position, encrypted <= end - position - clear else { throw QishuiAudioError.encryptedAudio }
                try emit(bytes[position..<position + clear])
                position += clear
                if encrypted > 0 {
                    try cipher.apply(bytes[position..<position + encrypted], into: &scratch)
                    try emit(scratch)
                }
                position += encrypted
            }
            try emit(bytes[position..<end])
            position = end
        }
        guard position == media.end, info == encryption.end else { throw QishuiAudioError.encryptedAudio }
        try writeClear(media.end..<bytes.count)
        try flushPending()
        try output.close()
        try Task.checkCancellation()
        do {
            try manager.moveItem(at: staging, to: destination)
        } catch {
            // Another resolver may have committed the same verified asset.
            guard manager.fileExists(atPath: destination.path) else { throw error }
        }
    }

    private final class Cipher {
        private let key: Data
        private var ref: CCCryptorRef
        init(key: Data, iv: [UInt8]) throws {
            self.key = key
            self.ref = try Self.makeCryptor(key: key, iv: iv)
        }
        deinit { CCCryptorRelease(ref) }

        private static func makeCryptor(key: Data, iv: [UInt8]) throws -> CCCryptorRef {
            var cryptor: CCCryptorRef?
            let status = key.withUnsafeBytes { key in
                iv.withUnsafeBytes { iv in
                    CCCryptorCreateWithMode(CCOperation(kCCDecrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
                        CCPadding(ccNoPadding), iv.baseAddress, key.baseAddress, key.count, nil, 0, 0,
                        CCModeOptions(kCCModeOptionCTR_BE), &cryptor)
                }
            }
            guard status == kCCSuccess, let cryptor else { throw QishuiAudioError.encryptedAudio }
            return cryptor
        }

        func reset(iv: [UInt8]) throws {
            let status = iv.withUnsafeBytes { ivPtr in
                CCCryptorReset(ref, ivPtr.baseAddress)
            }
            if status != kCCSuccess {
                let fresh = try Self.makeCryptor(key: key, iv: iv)
                CCCryptorRelease(ref)
                ref = fresh
            }
        }

        func apply(_ input: Data, into result: inout Data) throws {
            result.count = input.count
            var written = 0
            let status = result.withUnsafeMutableBytes { output in
                input.withUnsafeBytes { input in
                    CCCryptorUpdate(ref, input.baseAddress, input.count, output.baseAddress, output.count, &written)
                }
            }
            guard status == kCCSuccess, written == input.count else { throw QishuiAudioError.encryptedAudio }
        }
    }

    struct StreamHeader: Sendable {
        /// Contiguous prefix bytes starting at offset 0 (contains `ftyp` + `moov`).
        let data: Data
        /// File byte offset where the `mdat` box payload (first sample) begins.
        let mdatPayloadStart: Int
        /// File byte offset where the `mdat` box ends, or nil when `mdat` has size 0 (until EOF).
        let mdatEnd: Int?
    }

    /// Parses `ftyp` + `moov` and locates the following `mdat` box header inside `data`.
    /// Returns nil when `moov` is incomplete, `mdat` comes before `moov` (not fast-start),
    /// or the `mdat` box header is not yet covered by `data`.
    static func parseStreamHeader(from data: Data) -> StreamHeader? {
        var cursor = 0
        var seenMoov = false
        while cursor + 8 <= data.count {
            let rawSize = read(data, data.startIndex + cursor)
            let headerLen = rawSize == 1 ? 16 : 8
            let size: UInt64
            if rawSize == 1 {
                guard cursor + 16 <= data.count else { return nil }
                size = read(data, data.startIndex + cursor + 8, 8)
            } else {
                size = rawSize
            }
            let type = String(decoding: data[(data.startIndex + cursor + 4)..<(data.startIndex + cursor + 8)], as: UTF8.self)
            if type == "mdat" {
                guard seenMoov else { return nil }
                if rawSize != 0, size < UInt64(headerLen) { return nil }
                let payloadStart = cursor + headerLen
                let end: Int? = rawSize == 0 ? nil : cursor + Int(size)
                return StreamHeader(data: data, mdatPayloadStart: payloadStart, mdatEnd: end)
            }
            guard size >= UInt64(headerLen), size <= UInt64(data.count - cursor) else { return nil }
            if type == "moov" { seenMoov = true }
            cursor += Int(size)
        }
        return nil
    }

    /// Fetches the unencrypted `ftyp` + `moov` prefix and locates `mdat` with Range requests
    /// so Qishui MP4 streams can be decrypted on the fly without downloading the whole file.
    nonisolated static func fetchStreamHeader(_ url: URL, session: URLSession, agent: String) async -> StreamHeader? {
        func fetchRange(_ lower: Int, _ upper: Int) async -> Data? {
            var request = URLRequest(url: url, timeoutInterval: 8)
            request.setValue(agent, forHTTPHeaderField: "User-Agent")
            request.setValue("bytes=\(lower)-\(upper)", forHTTPHeaderField: "Range")
            guard let (data, response) = try? await session.data(for: request),
                  let status = (response as? HTTPURLResponse)?.statusCode,
                  status == 206 || (lower == 0 && status == 200),
                  !data.isEmpty else { return nil }
            return data
        }

        guard var data = await fetchRange(0, 64 * 1024 - 1) else { return nil }
        if let parsed = parseStreamHeader(from: data) { return parsed }
        // Reject non-fast-start files where `mdat` precedes `moov`.
        if mdatBeforeMoov(in: data) { return nil }

        if let moovEnd = headerLength(data) ?? moovEnd(in: data) {
            if moovEnd + 16 > data.count, moovEnd <= 4 * 1024 * 1024 {
                guard let more = await fetchRange(data.count, moovEnd + 63) else { return nil }
                data.append(more)
                if let parsed = parseStreamHeader(from: data) { return parsed }
            }
            // If a large non-mdat box (e.g. `free`) sits between `moov` and `mdat`, skip up to 4 boxes.
            var cursor = moovEnd
            for _ in 0..<4 {
                guard let boxHeader = await fetchRange(cursor, cursor + 15), boxHeader.count >= 8 else { return nil }
                let rawSize = read(boxHeader, boxHeader.startIndex)
                let headerLen = rawSize == 1 ? 16 : 8
                let size: UInt64
                if rawSize == 1 {
                    guard boxHeader.count >= 16 else { return nil }
                    size = read(boxHeader, boxHeader.startIndex + 8, 8)
                } else {
                    size = rawSize
                }
                let type = String(decoding: boxHeader[boxHeader.startIndex + 4..<boxHeader.startIndex + 8], as: UTF8.self)
                if type == "mdat" {
                    if rawSize != 0, size < UInt64(headerLen) { return nil }
                    let end: Int? = rawSize == 0 ? nil : cursor + Int(size)
                    return StreamHeader(data: data, mdatPayloadStart: cursor + headerLen, mdatEnd: end)
                }
                guard rawSize != 0, size >= UInt64(headerLen) else { return nil }
                cursor += Int(size)
            }
        }
        return nil
    }

    nonisolated private static func mdatBeforeMoov(in data: Data) -> Bool {
        var cursor = 0
        while cursor + 8 <= data.count {
            let rawSize = read(data, data.startIndex + cursor)
            let headerLen = rawSize == 1 ? 16 : 8
            let size: UInt64
            if rawSize == 1 {
                guard cursor + 16 <= data.count else { return false }
                size = read(data, data.startIndex + cursor + 8, 8)
            } else {
                size = rawSize
            }
            let type = String(decoding: data[(data.startIndex + cursor + 4)..<(data.startIndex + cursor + 8)], as: UTF8.self)
            if type == "moov" { return false }
            if type == "mdat" { return true }
            guard size >= UInt64(headerLen), size <= UInt64(data.count - cursor) else { return false }
            cursor += Int(size)
        }
        return false
    }

    /// The file's `ftyp` + `moov`, fetched with Range requests.
    nonisolated static func fetchHeader(_ url: URL, session: URLSession, agent: String) async -> Data? {
        func range(_ upper: Int) async -> Data? {
            var request = URLRequest(url: url, timeoutInterval: 8)
            request.setValue(agent, forHTTPHeaderField: "User-Agent")
            request.setValue("bytes=0-\(upper - 1)", forHTTPHeaderField: "Range")
            guard let (data, response) = try? await session.data(for: request, delegate: QishuiAudioNoRedirect()),
                  let status = (response as? HTTPURLResponse)?.statusCode, status == 206 || status == 200 else { return nil }
            return data
        }
        guard var data = await range(64 * 1024) else { return nil }
        let needed = ContentDecryption.qishuiHeaderLength(data) ?? moovEnd(in: data)
        if let needed, needed > data.count, data.count >= 64 * 1024, needed <= 4 * 1024 * 1024 {
            guard let more = await range(needed) else { return nil }
            data = more
        }
        guard let length = ContentDecryption.qishuiHeaderLength(data), length <= data.count else { return nil }
        return data
    }

    nonisolated private static func moovEnd(in data: Data) -> Int? {
        var cursor = 0
        while cursor + 8 <= data.count {
            let size = data[cursor..<cursor + 4].reduce(0) { ($0 << 8) | Int($1) }
            let type = String(decoding: data[cursor + 4..<cursor + 8], as: UTF8.self)
            guard size >= 8 else { return nil }
            if type == "moov" { return cursor + size }
            cursor += size
        }
        return nil
    }

    nonisolated static let parallelDownloadThreshold = 4 * 1024 * 1024
    nonisolated static let parallelDownloadParts = 4

    nonisolated static func parallelDownload(_ url: URL, size: Int, session: URLSession, agent: String,
                                             followsRedirects: Bool = false,
                                             headers: [String: String] = [:]) async throws -> URL? {
        let parts = parallelDownloadParts
        let step = (size + parts - 1) / parts
        let ranges = (0..<parts).map { index in (index * step)..<min(size, (index + 1) * step) }.filter { !$0.isEmpty }
        let pieces: [Int: URL]
        do {
            pieces = try await withThrowingTaskGroup(of: (Int, URL).self) { group in
                for (index, range) in ranges.enumerated() {
                    group.addTask {
                        var request = URLRequest(url: url)
                        request.setValue(agent, forHTTPHeaderField: "User-Agent")
                        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
                        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
                        let (file, response) = try await session.download(for: request, delegate: followsRedirects ? nil : QishuiAudioNoRedirect())
                        let http = response as? HTTPURLResponse
                        let count = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
                        let total = http?.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int($0) }
                        guard http?.statusCode == 206, count == range.count, total == nil || total == size else {
                            try? FileManager.default.removeItem(at: file)
                            throw QishuiAudioError.unavailable
                        }
                        return (index, file)
                    }
                }
                var collected: [Int: URL] = [:]
                do {
                    for try await (index, file) in group { collected[index] = file }
                } catch {
                    collected.values.forEach { try? FileManager.default.removeItem(at: $0) }
                    throw error
                }
                return collected
            }
        } catch {
            try Task.checkCancellation()
            return nil
        }
        defer { pieces.values.forEach { try? FileManager.default.removeItem(at: $0) } }
        let joined = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: joined.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return nil }
        do {
            let output = try FileHandle(forWritingTo: joined)
            defer { try? output.close() }
            for index in ranges.indices {
                guard let piece = pieces[index] else { throw QishuiAudioError.unavailable }
                try output.write(contentsOf: Data(contentsOf: piece, options: .mappedIfSafe))
            }
        } catch {
            try? FileManager.default.removeItem(at: joined)
            return nil
        }
        return joined
    }

    /// On-the-fly AES-128-CTR stream decryptor for fast-start Qishui MP4 files.
    /// Built from the unencrypted `ftyp` + `moov` header, supports arbitrary byte offsets and seeks.
    final class StreamDecryptor: @unchecked Sendable {
        struct Subsample: Sendable {
            let clear: Int
            let encrypted: Int
        }

        struct Sample: Sendable {
            let start: Int
            let size: Int
            let iv: [UInt8]
            let subsamples: [Subsample]
        }

        let mdatPayloadStart: Int
        let mdatEnd: Int
        let audioFormatInfo: (sampleRate: Double, channels: UInt32)?

        private let key: [UInt8]
        private let encaTypeOffset: Int
        private let originalCodec: [UInt8]
        private let samples: [Sample]

        convenience init(headerData: Data, key: Data) throws {
            guard let header = QishuiAudio.parseStreamHeader(from: headerData) else {
                throw QishuiAudioError.encryptedAudio
            }
            try self.init(header: header, key: key)
        }

        init(header: StreamHeader, key: Data) throws {
            guard key.count == 16 else { throw QishuiAudioError.encryptedAudio }
            let bytes = Data(header.data)
            guard let headerLen = QishuiAudio.headerLength(bytes), headerLen <= bytes.count else {
                throw QishuiAudioError.encryptedAudio
            }
            let prefix = Data(bytes.prefix(headerLen))
            let top = try QishuiAudio.boxes(in: prefix, range: 0..<prefix.count)
            guard let movie = top.first(where: { $0.type == "moov" }) else {
                throw QishuiAudioError.encryptedAudio
            }
            let table = try QishuiAudio.sampleTable(in: prefix, movie: movie)
            let children = try QishuiAudio.boxes(in: prefix, range: table.payload)
            let movieChildren = try QishuiAudio.boxes(in: prefix, range: movie.payload)
            guard let sizes = children.first(where: { $0.type == "stsz" }), sizes.payload.count >= 12,
                  let description = children.first(where: { $0.type == "stsd" }), description.payload.count >= 8,
                  let encryption = (children + movieChildren).first(where: { $0.type == "senc" }),
                  encryption.payload.count >= 8 else { throw QishuiAudioError.encryptedAudio }

            let sizeOffset = sizes.payload.lowerBound
            let fixedSize = Int(QishuiAudio.read(prefix, sizeOffset + 4))
            let sampleCount = Int(QishuiAudio.read(prefix, sizeOffset + 8))
            var info = encryption.payload.lowerBound
            let flags = QishuiAudio.read(prefix, info) & 0x00ff_ffff
            guard flags & ~2 == 0, sampleCount > 0, sampleCount <= 4_194_304,
                  sampleCount == Int(QishuiAudio.read(prefix, info + 4)),
                  fixedSize != 0 || sampleCount <= (sizes.payload.count - 12) / 4 else {
                throw QishuiAudioError.encryptedAudio
            }
            info += 8

            let entries = try QishuiAudio.boxes(in: prefix, range: description.payload.lowerBound + 8..<description.end)
            guard let entry = entries.first(where: { $0.type == "enca" }), entry.payload.count >= 28 else {
                throw QishuiAudioError.encryptedAudio
            }
            let entryChildren = try QishuiAudio.boxes(in: prefix, range: entry.payload.lowerBound + 28..<entry.end)
            let protection = (entryChildren + children).first { $0.type == "sinf" }
            let protectionChildren = try protection.map { try QishuiAudio.boxes(in: prefix, range: $0.payload) } ?? []
            let format = (protectionChildren + entryChildren).first { $0.type == "frma" && $0.payload.count >= 4 }
            let original = format.map { prefix.subdata(in: $0.payload.lowerBound..<$0.payload.lowerBound + 4) } ?? Data("mp4a".utf8)
            let scheme = protectionChildren.first { $0.type == "schi" }
            let trackEncryption = try scheme.flatMap { try QishuiAudio.boxes(in: prefix, range: $0.payload).first { $0.type == "tenc" } }
            let ivLength = trackEncryption.flatMap { $0.payload.count >= 8 ? Int(prefix[$0.payload.lowerBound + 7]) : nil } ?? 8
            guard [8, 16].contains(ivLength), sampleCount <= (encryption.end - info) / ivLength else {
                throw QishuiAudioError.encryptedAudio
            }

            let originalName = String(decoding: original, as: UTF8.self)
            self.audioFormatInfo = Self.parseAudioFormatInfo(bytes: prefix, entry: entry, entryChildren: entryChildren, codec: originalName)

            var parsedSamples: [Sample] = []
            parsedSamples.reserveCapacity(sampleCount)
            var position = header.mdatPayloadStart
            for sampleIndex in 0..<sampleCount {
                let size = fixedSize > 0 ? fixedSize : Int(QishuiAudio.read(prefix, sizeOffset + 12 + sampleIndex * 4))
                guard size > 0, ivLength <= encryption.end - info else { throw QishuiAudioError.encryptedAudio }
                if let expectedEnd = header.mdatEnd, size > expectedEnd - position {
                    throw QishuiAudioError.encryptedAudio
                }
                var iv = [UInt8](repeating: 0, count: 16)
                for b in 0..<ivLength { iv[b] = prefix[info + b] }
                info += ivLength

                var subsamples: [Subsample] = []
                if flags & 2 != 0 {
                    guard encryption.end - info >= 2 else { throw QishuiAudioError.encryptedAudio }
                    let count = Int(QishuiAudio.read(prefix, info, 2))
                    info += 2
                    guard count <= (encryption.end - info) / 6 else { throw QishuiAudioError.encryptedAudio }
                    subsamples.reserveCapacity(count)
                    var covered = 0
                    for _ in 0..<count {
                        let clear = Int(QishuiAudio.read(prefix, info, 2))
                        let encrypted = Int(QishuiAudio.read(prefix, info + 2))
                        info += 6
                        guard clear <= size - covered, encrypted <= size - covered - clear else {
                            throw QishuiAudioError.encryptedAudio
                        }
                        subsamples.append(Subsample(clear: clear, encrypted: encrypted))
                        covered += clear + encrypted
                    }
                }
                parsedSamples.append(Sample(start: position, size: size, iv: iv, subsamples: subsamples))
                position += size
            }
            guard info == encryption.end else { throw QishuiAudioError.encryptedAudio }
            if let expectedEnd = header.mdatEnd {
                guard position == expectedEnd else { throw QishuiAudioError.encryptedAudio }
            }

            self.key = Array(key)
            self.encaTypeOffset = entry.start + 4
            self.originalCodec = Array(original)
            self.mdatPayloadStart = header.mdatPayloadStart
            self.mdatEnd = position
            self.samples = parsedSamples
        }

        private static func parseAudioFormatInfo(bytes: Data, entry: Box, entryChildren: [Box], codec: String) -> (sampleRate: Double, channels: UInt32)? {
            switch codec {
            case "fLaC":
                if let config = entryChildren.first(where: { $0.type == "dfLa" }), config.payload.count >= 4 + 4 + 34 {
                    let info = config.payload.lowerBound + 8
                    let packed = QishuiAudio.read(bytes, info + 10, 8)
                    let rate = Double(packed >> 44)
                    let channels = UInt32(((packed >> 41) & 7) + 1)
                    if rate > 0, channels > 0 { return (rate, channels) }
                }
            case "alac":
                if let config = entryChildren.first(where: { $0.type == "alac" }), config.payload.count >= 4 + 24 {
                    let base = config.payload.lowerBound + 4
                    let channels = UInt32(bytes[base + 9])
                    let rate = Double(QishuiAudio.read(bytes, base + 20, 4))
                    if rate > 0, channels > 0 { return (rate, channels) }
                }
            default:
                break
            }
            let channels = UInt32(QishuiAudio.read(bytes, entry.payload.lowerBound + 16, 2))
            let rate = Double(QishuiAudio.read(bytes, entry.payload.lowerBound + 24, 4) >> 16)
            return rate > 0 && channels > 0 ? (rate, channels) : nil
        }

        func decrypt(_ data: Data, offset: Int) -> Data {
            guard !data.isEmpty, offset >= 0 else { return data }
            var output = data
            output.withUnsafeMutableBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                decrypt(UnsafeMutableBufferPointer(start: base, count: raw.count), offset: offset)
            }
            return output
        }

        func decrypt(_ bytes: inout [UInt8], offset: Int) {
            bytes.withUnsafeMutableBufferPointer { buffer in
                decrypt(buffer, offset: offset)
            }
        }

        private func decrypt(_ bytes: UnsafeMutableBufferPointer<UInt8>, offset: Int) {
            let length = bytes.count
            guard length > 0, offset >= 0 else { return }
            let chunkEnd = offset + length

            // 1. Rewrite `enca` sample-entry type in-place to the original codec (`mp4a`/`fLaC`/`alac`).
            let encaEnd = encaTypeOffset + 4
            let patchLo = max(offset, encaTypeOffset)
            let patchHi = min(chunkEnd, encaEnd)
            if patchLo < patchHi {
                for pos in patchLo..<patchHi {
                    bytes[pos - offset] = originalCodec[pos - encaTypeOffset]
                }
            }

            // 2. Decrypt any overlap with `mdat` samples in-place via AES-128-CTR,
            // reusing a single CCCryptorRef across all samples in this chunk.
            let mediaLo = max(offset, mdatPayloadStart)
            let mediaHi = min(chunkEnd, mdatEnd)
            guard mediaLo < mediaHi, !samples.isEmpty else { return }

            var low = 0
            var high = samples.count
            while low < high {
                let mid = (low + high) >> 1
                if samples[mid].start + samples[mid].size <= mediaLo {
                    low = mid + 1
                } else {
                    high = mid
                }
            }

            var reusableCryptor: CCCryptorRef?
            defer { if let c = reusableCryptor { CCCryptorRelease(c) } }

            var index = low
            while index < samples.count {
                let sample = samples[index]
                if sample.start >= mediaHi { break }
                let sampleLo = sample.start
                let sampleHi = sample.start + sample.size
                let segLo = max(mediaLo, sampleLo)
                let segHi = min(mediaHi, sampleHi)

                if sample.subsamples.isEmpty {
                    decryptCTR(in: bytes, outOffset: segLo - offset, length: segHi - segLo,
                               iv: sample.iv, encryptedByteOffset: segLo - sampleLo,
                               cryptor: &reusableCryptor)
                } else {
                    var cursor = sampleLo
                    var encStreamPos = 0
                    for sub in sample.subsamples {
                        cursor += sub.clear
                        if sub.encrypted > 0 {
                            let encLo = max(segLo, cursor)
                            let encHi = min(segHi, cursor + sub.encrypted)
                            if encLo < encHi {
                                decryptCTR(in: bytes, outOffset: encLo - offset, length: encHi - encLo,
                                           iv: sample.iv, encryptedByteOffset: encStreamPos + (encLo - cursor),
                                           cryptor: &reusableCryptor)
                            }
                            cursor += sub.encrypted
                            encStreamPos += sub.encrypted
                        }
                        if cursor >= segHi { break }
                    }
                }
                index += 1
            }
        }

        private func decryptCTR(in bytes: UnsafeMutableBufferPointer<UInt8>, outOffset: Int, length: Int,
                                iv: [UInt8], encryptedByteOffset: Int, cryptor reusable: inout CCCryptorRef?) {
            guard length > 0, let base = bytes.baseAddress else { return }
            var counter = iv
            var carry = UInt64(encryptedByteOffset >> 4)
            var idx = 15
            while carry > 0 && idx >= 0 {
                let sum = UInt64(counter[idx]) + (carry & 0xFF)
                counter[idx] = UInt8(sum & 0xFF)
                carry = (carry >> 8) + (sum >> 8)
                idx -= 1
            }

            let cryptor: CCCryptorRef
            if let existing = reusable,
               counter.withUnsafeBytes({ CCCryptorReset(existing, $0.baseAddress) }) == kCCSuccess {
                cryptor = existing
            } else {
                var fresh: CCCryptorRef?
                let createStatus = key.withUnsafeBytes { keyPtr in
                    counter.withUnsafeBytes { ivPtr in
                        CCCryptorCreateWithMode(
                            CCOperation(kCCDecrypt),
                            CCMode(kCCModeCTR),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCPadding(ccNoPadding),
                            ivPtr.baseAddress,
                            keyPtr.baseAddress,
                            key.count,
                            nil, 0, 0,
                            CCModeOptions(kCCModeOptionCTR_BE),
                            &fresh
                        )
                    }
                }
                guard createStatus == kCCSuccess, let created = fresh else { return }
                if let old = reusable { CCCryptorRelease(old) }
                reusable = created
                cryptor = created
            }

            let blockOffset = encryptedByteOffset & 15
            if blockOffset > 0 {
                var scratch: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                              UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
                    (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
                var skipped = 0
                let skipStatus = withUnsafeMutableBytes(of: &scratch) { ptr in
                    CCCryptorUpdate(cryptor, ptr.baseAddress, blockOffset, ptr.baseAddress, blockOffset, &skipped)
                }
                guard skipStatus == kCCSuccess, skipped == blockOffset else { return }
            }

            var written = 0
            let ptr = base.advanced(by: outOffset)
            _ = CCCryptorUpdate(cryptor, ptr, length, ptr, length, &written)
        }
    }
}

import Foundation

/// Tencent Music's encrypted audio (QQ Music's mflac/mgg, Kuwo's mflac): the
/// file is the plain FLAC or Ogg XOR-ed with a keystream that depends only on
/// the byte's offset, so any range decrypts on its own, which lets a stream
/// be decrypted as it arrives. The key comes from an `ekey`, given by the
/// source or found at the end of the file.
struct QMCDecryptor: Sendable {
    private enum Cipher: Sendable {
        case map([UInt8])
        case rc4(key: [UInt8], box: [UInt8], hash: UInt32)
    }

    private let cipher: Cipher

    enum Failure: LocalizedError {
        case invalidKey
        var errorDescription: String? { String(localized: "加密文件的密钥无效") }
    }

    init(ekey: String) throws {
        try self.init(key: try Self.deriveKey(ekey))
    }

    /// From a key already derived from its ekey.
    init(key: [UInt8]) throws {
        guard !key.isEmpty else { throw Failure.invalidKey }
        if key.count > 300 {
            let n = key.count
            var box = (0..<n).map { UInt8(truncatingIfNeeded: $0) }
            var j = 0
            for i in 0..<n {
                j = (j + Int(box[i]) + Int(key[i % n])) % n
                box.swapAt(i, j)
            }
            var hash: UInt32 = 1
            for value in key where value != 0 {
                let next = hash &* UInt32(value)
                if next == 0 || next <= hash { break }
                hash = next
            }
            cipher = .rc4(key: key, box: box, hash: hash)
        } else {
            cipher = .map(key)
        }
    }

    /// Decrypts `bytes` that start at `offset` in the file, in place.
    func decrypt(_ bytes: inout [UInt8], offset: Int) {
        bytes.withUnsafeMutableBufferPointer { buffer in
            decrypt(buffer, offset: offset)
        }
    }

    func decrypt(_ data: Data, offset: Int) -> Data {
        guard !data.isEmpty else { return data }
        var output = data
        output.withUnsafeMutableBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            decrypt(UnsafeMutableBufferPointer(start: base, count: raw.count), offset: offset)
        }
        return output
    }

    private func decrypt(_ bytes: UnsafeMutableBufferPointer<UInt8>, offset: Int) {
        switch cipher {
        case .map(let key): Self.mapDecrypt(bytes, offset: offset, key: key)
        case .rc4(let key, let box, let hash): Self.rc4Decrypt(bytes, offset: offset, key: key, box: box, hash: hash)
        }
    }

    // MARK: - Map cipher (short keys)

    private static func mapDecrypt(_ bytes: UnsafeMutableBufferPointer<UInt8>, offset: Int, key: [UInt8]) {
        let n = key.count
        for i in 0..<bytes.count {
            var position = offset + i
            if position > 0x7FFF { position %= 0x7FFF }
            let index = (position * position + 71214) % n
            let value = key[index]
            let rotate = (UInt8(index & 0x7) + 4) % 8
            bytes[i] ^= (value << rotate) | (value >> rotate)
        }
    }

    // MARK: - RC4 cipher (long keys)

    private static let firstSegment = 128
    private static let segment = 5120

    private static func segmentKey(_ id: Int, key: [UInt8], hash: UInt32) -> Int {
        let n = key.count
        let seed = Int(key[id % n])
        guard seed != 0 else { return 0 }
        let index = Int64(Double(hash) / Double((id + 1) * seed) * 100)
        return Int(index % Int64(n))
    }

    private static func rc4Decrypt(_ bytes: UnsafeMutableBufferPointer<UInt8>, offset start: Int, key: [UInt8], box: [UInt8], hash: UInt32) {
        var offset = start
        var position = 0
        var remaining = bytes.count
        func advance(_ count: Int) { position += count; offset += count; remaining -= count }

        if offset < firstSegment {
            let count = min(remaining, firstSegment - offset)
            for i in 0..<count { bytes[position + i] ^= key[segmentKey(offset + i, key: key, hash: hash)] }
            advance(count)
        }
        var scratch = box
        while remaining > 0 {
            let count = min(remaining, segment - offset % segment)
            segmentDecrypt(bytes, range: position..<(position + count), offset: offset, key: key, original: box, scratch: &scratch, hash: hash)
            advance(count)
        }
    }

    private static func segmentDecrypt(_ bytes: UnsafeMutableBufferPointer<UInt8>, range: Range<Int>, offset: Int,
                                       key: [UInt8], original: [UInt8], scratch box: inout [UInt8], hash: UInt32) {
        let n = key.count
        box.withUnsafeMutableBufferPointer { dst in
            original.withUnsafeBufferPointer { src in
                if let d = dst.baseAddress, let s = src.baseAddress {
                    d.update(from: s, count: n)
                }
            }
            var j = 0, k = 0
            let skip = offset % segment + segmentKey(offset / segment, key: key, hash: hash)
            for i in -skip..<range.count {
                j += 1
                if j == n { j = 0 }
                k += Int(dst[j])
                if k >= n { k %= n }
                let tmp = dst[j]
                dst[j] = dst[k]
                dst[k] = tmp
                if i >= 0 {
                    var sum = Int(dst[j]) + Int(dst[k])
                    if sum >= n { sum %= n }
                    bytes[range.lowerBound + i] ^= dst[sum]
                }
            }
        }
    }

    // MARK: - Key derivation

    private static let v2Prefix = Array("QQMusic EncV2,Key:".utf8)
    private static let mixKey1: [UInt8] = [0x33, 0x38, 0x36, 0x5A, 0x4A, 0x59, 0x21, 0x40, 0x23, 0x2A, 0x24, 0x25, 0x5E, 0x26, 0x29, 0x28]
    private static let mixKey2: [UInt8] = [0x2A, 0x2A, 0x23, 0x21, 0x28, 0x23, 0x24, 0x25, 0x26, 0x5E, 0x61, 0x31, 0x63, 0x5A, 0x2C, 0x54]

    static func deriveKey(_ ekey: String) throws -> [UInt8] {
        let trimmed = ekey.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        guard var raw = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters).map([UInt8].init) else {
            throw Failure.invalidKey
        }
        if raw.starts(with: v2Prefix) {
            var inner = Array(raw.dropFirst(v2Prefix.count))
            inner = try teaDecrypt(inner, key: mixKey1)
            inner = try teaDecrypt(inner, key: mixKey2)
            guard let decoded = Data(base64Encoded: Data(inner), options: .ignoreUnknownCharacters) else { throw Failure.invalidKey }
            raw = [UInt8](decoded)
        }
        guard raw.count >= 16 else { throw Failure.invalidKey }
        let simple = simpleKey()
        var teaKey = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            teaKey[i << 1] = simple[i]
            teaKey[(i << 1) + 1] = raw[i]
        }
        return Array(raw.prefix(8)) + (try teaDecrypt(Array(raw.dropFirst(8)), key: teaKey))
    }

    /// `|tan(106 + i/10)| × 100`, as bytes.
    static func simpleKey() -> [UInt8] {
        (0..<8).map { UInt8(truncatingIfNeeded: Int(abs(tan(106 + Double($0) * 0.1)) * 100)) }
    }

    /// Tencent's TEA mode (16 rounds, a two-byte salt and seven zero bytes
    /// around the payload, each block chained with the one before).
    static func teaDecrypt(_ input: [UInt8], key: [UInt8]) throws -> [UInt8] {
        guard input.count % 8 == 0, input.count >= 16, key.count == 16 else { throw Failure.invalidKey }
        let k = (0..<4).map { i in key[i * 4..<i * 4 + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
        func block(_ bytes: [UInt8]) -> [UInt8] {
            var v0 = bytes[0..<4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            var v1 = bytes[4..<8].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let delta: UInt32 = 0x9E37_79B9
            var sum = delta &* 16
            for _ in 0..<16 {
                v1 &-= ((v0 << 4) &+ k[2]) ^ (v0 &+ sum) ^ ((v0 >> 5) &+ k[3])
                v0 &-= ((v1 << 4) &+ k[0]) ^ (v1 &+ sum) ^ ((v1 >> 5) &+ k[1])
                sum &-= delta
            }
            return [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: v0 >> $0) } + [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: v1 >> $0) }
        }
        var dest = block(Array(input[0..<8]))
        let padding = Int(dest[0] & 0x7)
        let outputCount = input.count - 1 - padding - 2 - 7
        guard outputCount >= 0 else { throw Failure.invalidKey }
        var output: [UInt8] = []
        output.reserveCapacity(outputCount)
        var previous = [UInt8](repeating: 0, count: 8)
        var current = Array(input[0..<8])
        var position = 8
        var index = 1 + padding
        func next() throws {
            guard position + 8 <= input.count else { throw Failure.invalidKey }
            previous = current
            current = Array(input[position..<position + 8])
            for i in 0..<8 { dest[i] ^= current[i] }
            dest = block(dest)
            position += 8
            index = 0
        }
        var salt = 1
        while salt <= 2 {
            if index < 8 { index += 1; salt += 1 } else { try next() }
        }
        while output.count < outputCount {
            if index < 8 {
                output.append(dest[index] ^ previous[index])
                index += 1
            } else {
                try next()
            }
        }
        return output
    }

    // MARK: - Embedded keys

    /// The key some files carry at their end, and how many bytes of audio
    /// come before it: QQ Music's `QTag` trailer, or a little-endian length
    /// before the end. `STag` files carry no key.
    static func embeddedKey(tail: [UInt8], fileSize: Int) -> (ekey: String, audioSize: Int)? {
        guard tail.count >= 8 else { return nil }
        let last4 = Array(tail.suffix(4))
        if last4 == Array("QTag".utf8) {
            let sizeBytes = tail[(tail.count - 8)..<(tail.count - 4)]
            let size = Int(sizeBytes.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
            guard size > 0, size + 8 <= tail.count else { return nil }
            let payload = tail[(tail.count - 8 - size)..<(tail.count - 8)]
            guard let text = String(bytes: payload, encoding: .utf8),
                  let ekey = text.split(separator: ",").first.map(String.init), !ekey.isEmpty else { return nil }
            return (ekey, fileSize - 8 - size)
        }
        if last4 == Array("STag".utf8) { return nil }
        let size = Int(last4.reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        guard size > 0, size < 0x400, size + 4 <= tail.count else { return nil }
        let payload = tail[(tail.count - 4 - size)..<(tail.count - 4)]
        guard let ekey = String(bytes: payload, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters),
              (try? deriveKey(ekey)) != nil else { return nil }
        return (ekey, fileSize - 4 - size)
    }
}

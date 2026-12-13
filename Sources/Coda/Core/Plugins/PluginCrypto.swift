import CommonCrypto
import CryptoKit
import Foundation
import os
import Security
import zlib

/// The byte-level primitives behind `coda.crypto` and `coda.codec`. Plugins run
/// in an interpreter-only JavaScriptCore on iOS, so every per-byte loop lives
/// here instead. Protocol code (request signing, response ciphers) stays in the
/// plugins; content decryption (audio, lyrics) is `ContentDecryption`.
enum PluginCrypto {
    enum Failure: LocalizedError, Equatable {
        case invalidArgument(String)
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .invalidArgument(let detail): "Invalid argument: \(detail)"
            case .failed(let detail): detail
            }
        }
    }

    // MARK: Hashes

    static func digest(_ algorithm: String, _ data: Data) throws -> Data {
        switch algorithm.lowercased() {
        case "md5": Data(Insecure.MD5.hash(data: data))
        case "sha1": Data(Insecure.SHA1.hash(data: data))
        case "sha256": Data(SHA256.hash(data: data))
        case "sha384": Data(SHA384.hash(data: data))
        case "sha512": Data(SHA512.hash(data: data))
        default: throw Failure.invalidArgument("hash \(algorithm)")
        }
    }

    static func hmac(_ algorithm: String, key: Data, data: Data) throws -> Data {
        let key = SymmetricKey(data: key)
        switch algorithm.lowercased() {
        case "md5": return Data(HMAC<Insecure.MD5>.authenticationCode(for: data, using: key))
        case "sha1": return Data(HMAC<Insecure.SHA1>.authenticationCode(for: data, using: key))
        case "sha256": return Data(HMAC<SHA256>.authenticationCode(for: data, using: key))
        case "sha384": return Data(HMAC<SHA384>.authenticationCode(for: data, using: key))
        case "sha512": return Data(HMAC<SHA512>.authenticationCode(for: data, using: key))
        default: throw Failure.invalidArgument("hmac \(algorithm)")
        }
    }

    // MARK: Block ciphers

    struct CipherOptions {
        var algorithm = "aes" // aes, des, 3des
        var mode = "cbc" // ecb, cbc, ctr, gcm
        var encrypt = true
        var key = Data()
        var iv = Data()
        var padding = true
        var additionalData = Data()
        var tag = Data()
    }

    /// AES (ECB / CBC / CTR / GCM), DES and 3DES (ECB / CBC). GCM encryption
    /// returns ciphertext followed by the 16-byte tag; decryption takes the tag
    /// in `tag` or, when empty, as the last 16 bytes of `data`.
    static func cipher(_ data: Data, _ options: CipherOptions) throws -> Data {
        let mode = options.mode.lowercased()
        let algorithm = options.algorithm.lowercased()
        if mode == "gcm" {
            guard algorithm == "aes" else { throw Failure.invalidArgument("gcm needs aes") }
            let key = SymmetricKey(data: options.key)
            let nonce = try AES.GCM.Nonce(data: options.iv)
            if options.encrypt {
                let box = try AES.GCM.seal(data, using: key, nonce: nonce, authenticating: options.additionalData)
                return box.ciphertext + box.tag
            }
            let tag = options.tag.isEmpty ? data.suffix(16) : options.tag
            let body = options.tag.isEmpty ? data.dropLast(16) : data
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: body, tag: tag)
            return try AES.GCM.open(box, using: key, authenticating: options.additionalData)
        }
        let (ccAlgorithm, blockSize, keySizes): (CCAlgorithm, Int, [Int]) = switch algorithm {
        case "aes": (CCAlgorithm(kCCAlgorithmAES), kCCBlockSizeAES128, [16, 24, 32])
        case "des": (CCAlgorithm(kCCAlgorithmDES), kCCBlockSizeDES, [8])
        case "3des", "des-ede3": (CCAlgorithm(kCCAlgorithm3DES), kCCBlockSize3DES, [24])
        default: throw Failure.invalidArgument("cipher \(algorithm)")
        }
        guard keySizes.contains(options.key.count) else { throw Failure.invalidArgument("key length \(options.key.count)") }
        let ccMode: CCMode
        switch mode {
        case "ecb": ccMode = CCMode(kCCModeECB)
        case "cbc": ccMode = CCMode(kCCModeCBC)
        case "ctr": ccMode = CCMode(kCCModeCTR)
        default: throw Failure.invalidArgument("mode \(mode)")
        }
        let iv: Data
        if mode == "ecb" { iv = Data() } else {
            iv = options.iv.isEmpty ? Data(count: blockSize) : options.iv
            guard iv.count == blockSize else { throw Failure.invalidArgument("iv length \(iv.count)") }
        }
        let padding = mode == "ctr" || !options.padding ? CCPadding(ccNoPadding) : CCPadding(ccPKCS7Padding)
        var reference: CCCryptorRef?
        let status = options.key.withUnsafeBytes { keyBytes in
            iv.withUnsafeBytes { ivBytes in
                CCCryptorCreateWithMode(CCOperation(options.encrypt ? kCCEncrypt : kCCDecrypt), ccMode, ccAlgorithm, padding,
                                        iv.isEmpty ? nil : ivBytes.baseAddress, keyBytes.baseAddress, options.key.count,
                                        nil, 0, 0, CCModeOptions(mode == "ctr" ? kCCModeOptionCTR_BE : 0), &reference)
            }
        }
        guard status == kCCSuccess, let cryptor = reference else { throw Failure.failed("cipher setup \(status)") }
        defer { CCCryptorRelease(cryptor) }
        var output = Data(count: CCCryptorGetOutputLength(cryptor, data.count, true))
        var moved = 0, finalMoved = 0
        let capacity = output.count
        let update = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                CCCryptorUpdate(cryptor, input.baseAddress, data.count, out.baseAddress, capacity, &moved)
            }
        }
        guard update == kCCSuccess else { throw Failure.failed("cipher \(update)") }
        let final = output.withUnsafeMutableBytes { out in
            CCCryptorFinal(cryptor, out.baseAddress! + moved, capacity - moved, &finalMoved)
        }
        guard final == kCCSuccess else { throw Failure.failed("cipher final \(final)") }
        return output.prefix(moved + finalMoved)
    }

    // MARK: RSA

    private static let rsaKeyCache = OSAllocatedUnfairLock<[String: SecKey]>(initialState: [:])

    private static func cachedRSAPublicKey(for pem: String) throws -> SecKey {
        if let cached = rsaKeyCache.withLock({ $0[pem] }) { return cached }
        let der: Data
        if let modulus = hexModulus(pem) {
            der = pkcs1PublicKey(modulus: modulus, exponent: Data([0x01, 0x00, 0x01]))
        } else {
            let body = pem.components(separatedBy: .newlines)
                .filter { !$0.hasPrefix("-----") }.joined()
                .components(separatedBy: .whitespaces).joined()
            guard let decoded = Data(base64Encoded: body) else { throw Failure.invalidArgument("public key") }
            der = stripSubjectPublicKeyInfo(decoded)
        }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ]
        guard let key = SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil) else {
            throw Failure.invalidArgument("public key")
        }
        rsaKeyCache.withLock { cache in
            if cache.count >= 64 { cache.removeAll(keepingCapacity: true) }
            cache[pem] = key
        }
        return key
    }

    /// `none` is the raw modular exponentiation (input left-padded with zeros
    /// to the key size) that NetEase's weapi and LX scripts rely on.
    static func rsa(_ data: Data, publicKey pem: String, padding: String, encrypt: Bool = true) throws -> Data {
        let key = try cachedRSAPublicKey(for: pem)
        let algorithm: SecKeyAlgorithm
        var input = data
        switch padding.lowercased() {
        case "none", "raw":
            algorithm = .rsaEncryptionRaw
            let size = SecKeyGetBlockSize(key)
            input = Data(count: max(0, size - data.count)) + data.suffix(size)
        case "pkcs1": algorithm = .rsaEncryptionPKCS1
        case "oaep", "oaep-sha1": algorithm = .rsaEncryptionOAEPSHA1
        case "oaep-sha256": algorithm = .rsaEncryptionOAEPSHA256
        default: throw Failure.invalidArgument("padding \(padding)")
        }
        guard encrypt else { throw Failure.invalidArgument("public-key decryption is not offered") }
        var error: Unmanaged<CFError>?
        guard let output = SecKeyCreateEncryptedData(key, algorithm, input as CFData, &error) else {
            throw Failure.failed(error?.takeRetainedValue().localizedDescription ?? "rsa")
        }
        return output as Data
    }

    /// A bare hex modulus (NetEase's weapi key), as the SDK allows for `padding: 'none'`.
    static func hexModulus(_ text: String) -> Data? {
        var hex = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if hex.hasPrefix("0x") { hex.removeFirst(2) }
        guard hex.count >= 32, hex.allSatisfy(\.isHexDigit) else { return nil }
        if hex.count % 2 == 1 { hex = "0" + hex }
        var bytes = [UInt8]()
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return Data(bytes.drop { $0 == 0 })
    }

    /// DER `RSAPublicKey ::= SEQUENCE { modulus INTEGER, publicExponent INTEGER }`.
    static func pkcs1PublicKey(modulus: Data, exponent: Data) -> Data {
        func length(_ count: Int) -> Data {
            guard count >= 0x80 else { return Data([UInt8(count)]) }
            var bytes = [UInt8]()
            var value = count
            while value > 0 { bytes.insert(UInt8(value & 0xff), at: 0); value >>= 8 }
            return Data([0x80 | UInt8(bytes.count)] + bytes)
        }
        func integer(_ value: Data) -> Data {
            let body = (value.first ?? 0) & 0x80 != 0 ? Data([0]) + value : value
            return Data([0x02]) + length(body.count) + body
        }
        let content = integer(modulus) + integer(exponent)
        return Data([0x30]) + length(content.count) + content
    }

    /// SecKey wants PKCS#1; PEM public keys are usually X.509 SubjectPublicKeyInfo.
    static func stripSubjectPublicKeyInfo(_ der: Data) -> Data {
        let bytes = [UInt8](der)
        let rsaOID: [UInt8] = [0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01]
        guard let oidRange = bytes.firstRange(of: rsaOID) else { return der }
        var index = oidRange.upperBound
        while index < bytes.count, bytes[index] != 0x03 { index += 1 }
        guard index + 1 < bytes.count else { return der }
        index += 1
        if bytes[index] & 0x80 != 0 { index += Int(bytes[index] & 0x7f) }
        index += 2
        return index < bytes.count ? Data(bytes[index...]) : der
    }

    static func randomBytes(_ count: Int) -> Data {
        var data = Data(count: max(0, min(count, 1 << 16)))
        let size = data.count
        _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, size, $0.baseAddress!) }
        return data
    }

    // MARK: Compression

    /// zlib (`zlib`), gzip (`gzip`) or headerless deflate (`raw`).
    static func inflate(_ data: Data, format: String = "zlib") throws -> Data {
        try stream(data, format: format, compress: false)
    }

    static func deflate(_ data: Data, format: String = "zlib") throws -> Data {
        try stream(data, format: format, compress: true)
    }

    private static func stream(_ data: Data, format: String, compress: Bool) throws -> Data {
        let windowBits: Int32 = switch format.lowercased() {
        case "gzip": 15 + 16
        case "raw", "deflate": -15
        case "auto": 15 + 32
        default: 15
        }
        var stream = z_stream()
        let initStatus = compress
            ? deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, windowBits, 8, Z_DEFAULT_STRATEGY,
                            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
            : inflateInit2_(&stream, windowBits,
                            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else { throw Failure.failed("zlib init \(initStatus)") }
        defer { if compress { deflateEnd(&stream) } else { inflateEnd(&stream) } }
        var output = Data()
        let chunk = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunk)
        let limit = 256 * 1024 * 1024
        var status: Int32 = Z_OK
        try data.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(data.count)
            repeat {
                try buffer.withUnsafeMutableBufferPointer { out in
                    stream.next_out = out.baseAddress
                    stream.avail_out = uInt(chunk)
                    status = compress ? zlib.deflate(&stream, Z_FINISH) : zlib.inflate(&stream, Z_NO_FLUSH)
                    guard status == Z_OK || status == Z_STREAM_END || (status == Z_BUF_ERROR && stream.avail_out == 0) else {
                        throw Failure.failed("zlib \(status)")
                    }
                    output.append(out.baseAddress!, count: chunk - Int(stream.avail_out))
                }
                if output.count > limit { throw Failure.failed("zlib output too large") }
                if !compress, status == Z_OK, stream.avail_in == 0, stream.avail_out != 0 { break }
            } while status != Z_STREAM_END
        }
        return output
    }
}

extension Data {
    init?(hex: String) {
        let characters = Array(hex.utf8)
        guard characters.count.isMultiple(of: 2) else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(characters.count / 2)
        func value(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: c - 48
            case 65...70: c - 55
            case 97...102: c - 87
            default: nil
            }
        }
        var index = 0
        while index < characters.count {
            guard let high = value(characters[index]), let low = value(characters[index + 1]) else { return nil }
            bytes.append(high << 4 | low)
            index += 2
        }
        self.init(bytes)
    }

    var hexString: String {
        let digits = Array("0123456789abcdef".utf8)
        var output = [UInt8]()
        output.reserveCapacity(count * 2)
        for byte in self {
            output.append(digits[Int(byte >> 4)])
            output.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: output, as: UTF8.self)
    }
}

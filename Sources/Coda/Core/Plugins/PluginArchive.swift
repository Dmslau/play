import CryptoKit
import Foundation
import zlib

/// Reads `.codaplugin` packages (zip, stored or deflated entries) without any
/// third-party code, and digests an unpacked plugin the same way on every
/// device, so approval and author signatures do not depend on how it was zipped.
enum PluginArchive {
    static let sizeLimit = 32 * 1024 * 1024
    static let signatureFile = "coda.sig.json"

    enum Failure: LocalizedError, Equatable {
        case notZip
        case tooLarge
        case unsupported(String)
        case unsafePath(String)
        case corrupt(String)

        var errorDescription: String? {
            switch self {
            case .notZip: String(localized: "不是有效的插件包")
            case .tooLarge: String(localized: "插件包超过 32 MB")
            case .unsupported(let detail): String(localized: "插件包使用了不支持的格式：\(detail)")
            case .unsafePath(let path): String(localized: "插件包含有不安全的路径：\(path)")
            case .corrupt(let detail): String(localized: "插件包已损坏：\(detail)")
            }
        }
    }

    /// Unpacks `data` into `directory`. A package whose files sit in one top
    /// folder (`bodian/plugin.json`) is unpacked from inside that folder.
    static func extract(_ data: Data, to directory: URL) throws {
        guard data.count <= sizeLimit else { throw Failure.tooLarge }
        let entries = try centralDirectory(data)
        let names = entries.map(\.name).filter { !$0.hasSuffix("/") && !$0.hasPrefix("__MACOSX/") }
        let prefix: String = {
            guard !names.contains("plugin.json") else { return "" }
            let tops = Set(names.compactMap { $0.split(separator: "/", maxSplits: 1).count == 2 ? String($0.split(separator: "/")[0]) : nil })
            if tops.count == 1, let top = tops.first, names.contains("\(top)/plugin.json") { return top + "/" }
            return ""
        }()
        var total = 0
        for entry in entries {
            guard !entry.name.hasSuffix("/"), !entry.name.hasPrefix("__MACOSX/"), entry.name.hasPrefix(prefix) else { continue }
            let relative = String(entry.name.dropFirst(prefix.count))
            let parts = relative.split(separator: "/")
            guard !relative.hasPrefix("/"), !parts.contains(".."), !parts.isEmpty, !relative.contains("\\") else {
                throw Failure.unsafePath(entry.name)
            }
            let content = try contents(of: entry, in: data)
            total += content.count
            guard total <= sizeLimit * 2 else { throw Failure.tooLarge }
            let target = directory.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: target)
        }
    }

    /// SHA-256 over every file but the author signature: sorted relative paths,
    /// each with its own SHA-256. Approval and signatures bind to this.
    static func digest(of directory: URL) throws -> String {
        var lines: [String] = []
        let base = directory.standardizedFileURL.path
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else {
            throw Failure.corrupt("unreadable")
        }
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            var relative = url.standardizedFileURL.path
            if relative.hasPrefix(base) { relative = String(relative.dropFirst(base.count)) }
            relative = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard relative != signatureFile, !relative.hasPrefix("."), !relative.contains("/.") else { continue }
            let hash = SHA256.hash(data: try Data(contentsOf: url))
            lines.append(relative + "\u{0}" + Data(hash).hexString)
        }
        let joined = lines.sorted().joined(separator: "\n")
        return Data(SHA256.hash(data: Data(joined.utf8))).hexString
    }

    /// Every file `digest(of:)` covers plus the author signature, by relative
    /// path: a package in the form sync carries it.
    static func files(in directory: URL) throws -> [String: Data] {
        let base = directory.standardizedFileURL.path
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else {
            throw Failure.corrupt("unreadable")
        }
        var files: [String: Data] = [:]
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            var relative = url.standardizedFileURL.path
            if relative.hasPrefix(base) { relative = String(relative.dropFirst(base.count)) }
            relative = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !relative.hasPrefix("."), !relative.contains("/.") else { continue }
            files[relative] = try Data(contentsOf: url)
        }
        return files
    }

    /// Writes `files(in:)` back, with the same limits as an archive.
    static func write(_ files: [String: Data], to directory: URL) throws {
        guard files.values.reduce(0, { $0 + $1.count }) <= sizeLimit * 2 else { throw Failure.tooLarge }
        for (relative, content) in files {
            let parts = relative.split(separator: "/")
            guard !relative.hasPrefix("/"), !parts.contains(".."), !parts.isEmpty, !relative.contains("\\") else {
                throw Failure.unsafePath(relative)
            }
            let target = directory.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: target)
        }
    }

    /// An author's Ed25519 signature over `digest(of:)`.
    struct Signature: Codable, Equatable, Sendable {
        /// Raw 32-byte public key, base64.
        var publicKey: String
        /// Signature over the UTF-8 hex digest, base64.
        var signature: String

        func verifies(digest: String) -> Bool {
            guard let keyData = Data(base64Encoded: publicKey), let signatureData = Data(base64Encoded: signature),
                  let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else { return false }
            return key.isValidSignature(signatureData, for: Data(digest.utf8))
        }
    }

    static func signature(in directory: URL) -> Signature? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(signatureFile)) else { return nil }
        return try? JSONDecoder().decode(Signature.self, from: data)
    }

    // MARK: Zip

    struct Entry {
        let name: String
        let method: UInt16
        let compressedSize: Int
        let size: Int
        let localOffset: Int
        let crc: UInt32
    }

    static func centralDirectory(_ data: Data) throws -> [Entry] {
        let bytes = [UInt8](data)
        guard bytes.count >= 22 else { throw Failure.notZip }
        var end = -1
        var index = bytes.count - 22
        let lowest = max(0, bytes.count - 22 - 65_535)
        while index >= lowest {
            if bytes[index] == 0x50, bytes[index + 1] == 0x4b, bytes[index + 2] == 0x05, bytes[index + 3] == 0x06 { end = index; break }
            index -= 1
        }
        guard end >= 0 else { throw Failure.notZip }
        let count = Int(u16(bytes, end + 10))
        var offset = Int(u32(bytes, end + 16))
        guard count != 0xffff, offset != 0xffff_ffff else { throw Failure.unsupported("zip64") }
        var entries: [Entry] = []
        for _ in 0..<count {
            guard offset + 46 <= bytes.count, u32(bytes, offset) == 0x0201_4b50 else { throw Failure.corrupt("central directory") }
            let flags = u16(bytes, offset + 8)
            guard flags & 0x1 == 0 else { throw Failure.unsupported("encrypted") }
            let method = u16(bytes, offset + 10)
            let crc = u32(bytes, offset + 16)
            let compressed = Int(u32(bytes, offset + 20))
            let size = Int(u32(bytes, offset + 24))
            let nameLength = Int(u16(bytes, offset + 28))
            let extraLength = Int(u16(bytes, offset + 30))
            let commentLength = Int(u16(bytes, offset + 32))
            let local = Int(u32(bytes, offset + 42))
            guard offset + 46 + nameLength <= bytes.count else { throw Failure.corrupt("name") }
            let name = String(decoding: bytes[(offset + 46)..<(offset + 46 + nameLength)], as: UTF8.self)
            entries.append(Entry(name: name, method: method, compressedSize: compressed, size: size, localOffset: local, crc: crc))
            offset += 46 + nameLength + extraLength + commentLength
        }
        return entries
    }

    static func contents(of entry: Entry, in data: Data) throws -> Data {
        let bytes = data
        let start = data.startIndex + entry.localOffset
        guard entry.localOffset + 30 <= data.count,
              data.withUnsafeBytes({ $0.loadUnaligned(fromByteOffset: entry.localOffset, as: UInt32.self) }).littleEndian == 0x0403_4b50 else {
            throw Failure.corrupt("local header")
        }
        let nameLength = Int(UInt16(bytes[start + 26]) | UInt16(bytes[start + 27]) << 8)
        let extraLength = Int(UInt16(bytes[start + 28]) | UInt16(bytes[start + 29]) << 8)
        let body = entry.localOffset + 30 + nameLength + extraLength
        guard body + entry.compressedSize <= data.count else { throw Failure.corrupt(entry.name) }
        let raw = data.subdata(in: (data.startIndex + body)..<(data.startIndex + body + entry.compressedSize))
        let content: Data
        switch entry.method {
        case 0: content = raw
        case 8:
            do { content = try PluginCrypto.inflate(raw, format: "raw") } catch { throw Failure.corrupt(entry.name) }
        default: throw Failure.unsupported("method \(entry.method)")
        }
        guard content.count == entry.size, crc32(content) == entry.crc else { throw Failure.corrupt(entry.name) }
        return content
    }

    private static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16 { UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8 }
    private static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }

    static func crc32(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { buffer in
            UInt32(zlibCRC(buffer))
        }
    }
}

private func zlibCRC(_ buffer: UnsafeRawBufferPointer) -> UInt {
    guard let base = buffer.bindMemory(to: Bytef.self).baseAddress else { return UInt(zlib.crc32(0, nil, 0)) }
    return UInt(zlib.crc32(0, base, uInt(buffer.count)))
}

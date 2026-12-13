import Foundation

/// What an audio file is, read from its first bytes rather than from the
/// server's Content-Type or the address's extension: QQ Music serves FLAC as
/// `audio/x-ogg`, and some addresses carry no extension at all. Shared by the
/// address check, both players and downloads.
enum AudioContainer: String, Sendable {
    case flac, mp3, m4a, aac, ogg, wav

    var fileExtension: String { rawValue }

    /// The container the bytes announce, looking past an ID3 tag when the
    /// bytes reach beyond it; nil when they are not a known audio file.
    static func sniff(_ header: Data) -> AudioContainer? {
        let bytes = [UInt8](header)
        if let tagEnd = id3End(bytes) {
            // Behind the tag: FLAC from QQ Music, otherwise MPEG audio.
            if bytes.count >= tagEnd + 4, let inner = plain(Array(bytes[tagEnd...])), inner != .mp3 { return inner }
            return .mp3
        }
        if bytes.starts(with: [0x49, 0x44, 0x33]) { return .mp3 }
        return plain(bytes)
    }

    /// Byte length of a leading ID3v2 tag, footer included.
    static func id3End(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 10, bytes[0] == 0x49, bytes[1] == 0x44, bytes[2] == 0x33 else { return nil }
        let size = (Int(bytes[6] & 0x7f) << 21) | (Int(bytes[7] & 0x7f) << 14) | (Int(bytes[8] & 0x7f) << 7) | Int(bytes[9] & 0x7f)
        return 10 + size + (bytes[5] & 0x10 != 0 ? 10 : 0)
    }

    private static func plain(_ bytes: [UInt8]) -> AudioContainer? {
        func starts(_ prefix: String, at offset: Int = 0) -> Bool {
            let wanted = [UInt8](prefix.utf8)
            return bytes.count >= offset + wanted.count && Array(bytes[offset..<offset + wanted.count]) == wanted
        }
        if starts("fLaC") { return .flac }
        if starts("ftyp", at: 4) { return .m4a }
        if starts("OggS") { return .ogg }
        if starts("RIFF") { return .wav }
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] & 0xE0 == 0xE0 {
            // MPEG audio, or ADTS AAC (layer bits zero).
            return bytes[1] & 0x06 == 0 ? .aac : .mp3
        }
        return nil
    }

    /// The first bytes as hex, for the playback journal.
    static func hex(_ header: Data, count: Int = 12) -> String {
        header.prefix(count).map { String(format: "%02x", $0) }.joined()
    }
}

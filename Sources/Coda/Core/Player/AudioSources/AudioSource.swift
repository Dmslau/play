import Foundation

/// Where a gray track's replacement audio can come from: the user's imported
/// custom sources, or a platform's own stream source other than the track's own.
struct AudioSourceID: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
    let rawValue: String
    init(rawValue: String) { self.rawValue = rawValue }

    static let custom = AudioSourceID(rawValue: "custom")
    static let netease = AudioSourceID(rawValue: "netease")
    static let qq = AudioSourceID(rawValue: "qq")
    static let kugou = AudioSourceID(rawValue: "kugou")
    static let qishui = AudioSourceID(rawValue: "qishui")

    /// The platform's own source, when its descriptor offers one.
    init?(platform: MusicProvider) {
        guard platform.descriptor.audioSource != nil else { return nil }
        self.init(rawValue: platform.rawValue)
    }

    /// The platform behind the source; nil for imported scripts and for
    /// source-only plugins, which serve no platform of their own.
    var platform: MusicProvider? {
        guard self != .custom, let provider = MusicProvider(rawValue: rawValue), provider.isAvailable else { return nil }
        return provider
    }

    var displayName: String {
        if self == .custom { return "自定义音源" }
        return platform?.name ?? PluginSourceDirectory.name(rawValue) ?? rawValue
    }

    var description: String { rawValue }

    /// Imported sources: no account, tried before the platforms.
    var isImported: Bool { platform == nil }
}

/// A playable stream and the tier it actually serves, when known.
struct AudioSourceStream: Sendable, Equatable {
    let url: URL
    let quality: AudioQuality?
    /// Bits per second, when the source reports it.
    var bitrate: Int? = nil
    /// The unified quality title, with the reported or estimated bitrate.
    var title: String? = nil
    /// The script, platform and tier that gave the address, for a custom source.
    var pin: CustomSourcePin? = nil
}

struct ResolvedAudioSource: Sendable {
    let id: AudioSourceID
    var url: URL
    let quality: AudioQuality?
    /// Bits per second, when the source reports it.
    let bitrate: Int?
    /// The unified quality title, with the reported or estimated bitrate.
    let title: String?
    /// The script, platform and tier that gave the address, for a custom source.
    let pin: CustomSourcePin?

    var displayName: String { id.displayName }

    /// Prepares an encrypted stream for playback (`ContentDecryption`): both
    /// QMC and fast-start Qishui streams decrypt on the fly (non-fast-start
    /// Qishui falls back to a local decrypted copy).
    func playable() async throws -> ResolvedAudioSource {
        var copy = self
        copy.url = try await ContentDecryption.prepareForPlayback(url)
        return copy
    }

    init(id: AudioSourceID, stream: AudioSourceStream) {
        self.id = id
        url = stream.url
        quality = stream.quality
        bitrate = stream.bitrate
        title = stream.title
        pin = stream.pin
    }
}

/// The platform-neutral description of the song being looked for.
struct AudioSourceQuery: Sendable, Hashable {
    let origin: MusicProvider
    let title: String
    let artists: [String]
    let album: String
    let durationMS: Int
    /// The NetEase song ID when the track itself comes from NetEase.
    let neteaseID: Int?
    /// The track's own song ID and handles on its platform, for sources that take them directly.
    var platformSongID: Int? = nil
    var reference: PlatformTrackReference? = nil
    /// What a search hit is compared with (`AudioSourceTrackMatcher`).
    let target: RecordingTarget

    var qq: QQTrackReference? { if case .qq(let value) = reference { value } else { nil } }
    var kugou: KugouTrackReference? { if case .kugou(let value) = reference { value } else { nil } }
    var qishuiID: String? {
        switch reference {
        case .qishui(let value): value?.trackID
        case .plugin(.qishui, let data): data[PluginData.handleKey]?.string
        default: nil
        }
    }
    /// Bodian serves Kuwo's catalog under the same music IDs.
    var kuwoID: String? {
        switch reference {
        case .bodian(let value): value?.musicID
        case .plugin(.bodian, let data): data[PluginData.handleKey]?.string
        default: nil
        }
    }

    init(track: Track) {
        let platform = track.platformSong.map { MusicProvider(rawValue: $0.source.rawValue) ?? .netease } ?? .netease
        origin = platform
        title = track.name
        artists = track.artists.map(\.name).filter { !$0.isEmpty }
        album = track.album.name
        durationMS = track.durationMS
        neteaseID = platform == .netease && track.id > 0 ? track.id : nil
        target = RecordingTarget(track: track)
        if let song = track.platformSong {
            platformSongID = song.id
            reference = song.reference
        }
    }

    init(origin: MusicProvider, title: String, artists: [String], album: String, durationMS: Int, neteaseID: Int? = nil) {
        self.origin = origin
        self.title = title
        self.artists = artists
        self.album = album
        self.durationMS = durationMS
        self.neteaseID = neteaseID
        target = RecordingTarget(title: title, artists: artists, album: album, duration: TimeInterval(durationMS) / 1000)
    }

    var keyword: String {
        "\(title) \(artists.first ?? "")".trimmingCharacters(in: .whitespaces)
    }
}

/// One search hit on another platform, reduced to what matching needs.
struct AudioSourceCandidate<Payload> {
    let title: String
    let artist: String
    let album: String
    let durationMS: Int
    let payload: Payload
}

protocol AudioSource: Sendable {
    var id: AudioSourceID { get }
    /// Whether the source can be tried at all right now (e.g. has an account).
    func isAvailable() async -> Bool
    /// Whether a signed-in account backs this source; signed-in sources go first.
    func isSignedIn() async -> Bool
    /// A full-length stream of the same recording, or nil when there is none.
    func resolve(_ query: AudioSourceQuery, quality: AudioQuality) async throws -> AudioSourceStream?
    /// Every tier this source serves for the recording, titled like the platform menus.
    func qualityOptions(_ query: AudioSourceQuery) async throws -> [AudioQualityOption]
}

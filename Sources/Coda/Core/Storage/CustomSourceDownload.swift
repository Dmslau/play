import Foundation

/// Downloads go only through the user's own imported custom sources. Coda
/// ships no source and never asks a music platform for a download address.
enum CustomSourceDownload {
    static let source = "custom"

    enum Failure: LocalizedError {
        case noSource
        case unsupportedFormat

        var errorDescription: String? {
            switch self {
            case .noSource: return String(localized: "没有可用的音源")
            case .unsupportedFormat: return String(localized: "音源返回的音频格式不支持下载")
            }
        }
    }

    static func resource(track: Track, level: String, accountScope: String) async throws -> OfflineAudioResource {
        let custom = CustomAudioSource()
        guard await custom.isAvailable() else { throw Failure.noSource }
        guard track.id != 0, track.duration > 0 else { throw OfflineAudioError.unavailable }
        let quality = AudioQuality(rawValue: level) ?? .exhigh
        let outcome = await AudioSourceResolver.attempt(custom, query: AudioSourceQuery(track: track), quality: quality,
                                                    timeout: AudioSourceResolver.importedTimeout)
        try Task.checkCancellation()
        switch outcome {
        case .failed(let reason):
            throw AudioSourceMiss.noStream(reason)
        case .found(let winner):
            return try await resource(track: track, url: winner.url, reported: winner.quality, wanted: quality,
                                      accountScope: accountScope)
        }
    }

    /// The address one script gives for one platform and tier: what the user
    /// picked in the source list. Retries ask the same script again.
    static func resource(track: Track, pin: CustomSourcePin, accountScope: String) async throws -> OfflineAudioResource {
        guard track.id != 0, track.duration > 0 else { throw OfflineAudioError.unavailable }
        guard await CustomSourceStore.shared.sources.contains(where: { $0.id == pin.sourceID }) else {
            throw AudioSourceMiss.noStream(String(localized: "音源「\(pin.sourceName)」已被删除"))
        }
        let query = AudioSourceQuery(track: track)
        let wanted = CustomSourcePin.quality(token: pin.token)
        // The address the source list just showed, while it is fresh; one
        // that no longer answers is asked for again.
        if let known = await CustomSourceResults.shared.found(query, pin), known.reached {
            do {
                return try await resource(track: track, url: known.stream.url, reported: nil, wanted: wanted,
                                          token: pin.token, accountScope: accountScope)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                await CustomSourceResults.shared.invalidate(query, pin)
            }
        }
        let (runtime, _) = try await CustomSourceStore.shared.runtime(for: pin.sourceID)
        guard let info = try await CustomAudioSource.musicInfo(platform: pin.platform, query: query) else {
            throw AudioSourceMiss.noMatch
        }
        let url = try await CustomAudioSource.ask(pin, info: info, runtime: runtime, query: query).stream.url
        try Task.checkCancellation()
        return try await resource(track: track, url: url, reported: nil, wanted: wanted,
                                  token: pin.token, accountScope: accountScope)
    }

    private static func resource(track: Track, url: URL, reported: AudioQuality?, wanted: AudioQuality,
                                 token: String? = nil, accountScope: String) async throws -> OfflineAudioResource {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            throw OfflineAudioError.invalidResource
        }
        // An encrypted file keeps its key with the address; the transfer
        // decrypts it as it lands (`BackgroundDownloadTransport`).
        let keyed = try await ContentDecryption.findKey(url)
        let url = keyed?.url ?? url
        let probe = try await CustomAudioSource.downloadProbe(url, decryptor: keyed?.decryptor)
        guard let format = format(header: probe.header) else { throw Failure.unsupportedFormat }
        let qishui = await CustomAudioSource.qishuiHeader(url)
        let measured = qishui.flatMap(ContentDecryption.qishuiHeaderTier)
            ?? servedQuality(header: probe.header, format: format, byteCount: probe.byteCount, duration: track.duration)
        let served = reported ?? CustomAudioSource.labelled(measured, token: token, header: probe.header,
                                                                 channels: qishui.flatMap(ContentDecryption.qishuiChannelCount)) ?? wanted
        // Custom sources report no checksum; the file is accepted on size,
        // a full decode and a duration that matches the song.
        let identity = OfflineAudioIdentity(accountScope: accountScope, trackID: track.id, source: source,
                                            quality: served.rawValue, format: format, contentMD5: "")
        let descriptor = OfflineAudioDescriptor(identity: identity, byteCount: probe.byteCount, duration: track.duration)
        try descriptor.validate()
        return OfflineAudioResource(descriptor: descriptor, url: url)
    }

    /// The tier a file holds, read from its header or estimated from its size.
    static func servedQuality(header: Data, format: OfflineAudioFormat, byteCount: Int64, duration: TimeInterval) -> AudioQuality? {
        AudioQualityCheck.flacTier(header: header)
            ?? ([.flac, .wav].contains(format) ? .lossless : AudioQualityCheck.lossyTier(
                bitrate: AudioQualityOption.estimatedBitrate(byteCount: Double(byteCount), durationSeconds: duration)))
    }

    /// The stored format, by the file's own bytes, as LX Music saves any
    /// audio a script serves; the full decode after the transfer decides
    /// whether this device can play it.
    static func format(header: Data) -> OfflineAudioFormat? {
        switch AudioContainer.sniff(header) {
        case .flac: return .flac
        case .m4a: return .m4a
        case .mp3: return .mp3
        case .aac: return .aac
        case .ogg: return .ogg
        case .wav: return .wav
        case nil: return nil
        }
    }
}

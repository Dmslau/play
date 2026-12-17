import Foundation

/// Why a track cannot play, in words the listener can act on.
struct PlaybackFailure: Equatable, Sendable {
    /// The track's own platform, named in front of its answer.
    var platform: String?
    /// What the track's own platform answered.
    var official: String?
    /// Why nothing was asked, or what happened when no source answered.
    var reason: String?
    var sources: [AudioSourceResolver.Failure] = []

    /// The song and each thing that was tried, one per line.
    func message(for track: Track) -> String {
        ([String(localized: "《\(track.name)》无法播放")] + lines).joined(separator: "\n")
    }

    var lines: [String] {
        var lines: [String] = []
        if let official { lines.append(platform.map { Self.line($0, official) } ?? official) }
        if let reason { lines.append(reason) }
        if let custom = sources.first(where: { $0.source.isImported }) {
            lines.append(Self.line(custom.source.displayName, custom.reason))
        }
        // Platforms that failed the same way share a line.
        var grouped: [(reason: String, names: [String])] = []
        for failure in sources where !failure.source.isImported {
            if let index = grouped.firstIndex(where: { $0.reason == failure.reason }) {
                grouped[index].names.append(failure.source.displayName)
            } else {
                grouped.append((failure.reason, [failure.source.displayName]))
            }
        }
        lines += grouped.map { Self.line($0.names.joined(separator: "、"), $0.reason) }
        return lines
    }

    private static func line(_ name: String, _ reason: String) -> String {
        // Platform errors often open with the platform's own name.
        reason.hasPrefix(name) ? reason : "\(name)：\(reason)"
    }

    static func describe(_ error: Error) -> String {
        let error = ConnectivityFailure.unwrapped(error)
        if error is CancellationError { return String(localized: "请求被取消") }
        let value = error as NSError
        guard value.domain == NSURLErrorDomain else { return error.localizedDescription }
        switch value.code {
        case NSURLErrorTimedOut: return String(localized: "连接超时")
        case NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff:
            return String(localized: "没有网络连接")
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return String(localized: "找不到服务器（域名解析失败）")
        case NSURLErrorCannotConnectToHost: return String(localized: "无法连接服务器")
        case NSURLErrorNetworkConnectionLost: return String(localized: "网络连接中断")
        case NSURLErrorCancelled: return String(localized: "请求被取消")
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorServerCertificateNotYetValid:
            return String(localized: "服务器证书无效")
        case NSURLErrorBadServerResponse: return String(localized: "服务器响应异常")
        default: return value.localizedDescription
        }
    }
}

/// NetEase answers a refused song with a code and the song's fee type.
enum NeteaseRefusal {
    static func describe(code: Int?, fee: Int) -> String {
        switch fee {
        case 1: return String(localized: "VIP 专属，当前账号没有播放权限")
        case 4: return String(localized: "付费专辑，需要购买")
        default: break
        }
        switch code {
        case 404, -110, -105: return String(localized: "无版权或已下架")
        case 301: return String(localized: "需要登录")
        case let code? where code != 200: return String(localized: "播放请求被拒绝（\(code)）")
        default: return String(localized: "没有返回播放地址")
        }
    }
}

/// The one way every platform's track turns into something playable, on both
/// iOS and macOS. `PlaybackSourceMode` decides who is asked: the enabled
/// platforms, the track's own among them (official), the enabled custom
/// sources (third-party), or all of them in one race (automatic), each asked
/// for the expected tier. The platform's preview comes last. Every source
/// that fails leaves a reason.
@MainActor
enum PlaybackSourceResolver {
    struct Official {
        var data: SongURLData?
        var error: Error?

        var isConnectivityFailure: Bool { error.map(ConnectivityFailure.matches) ?? false }
    }

    struct Resolution {
        var url: URL?
        /// The platform's answer, when its stream is the one to play.
        var data: SongURLData?
        var external: ResolvedAudioSource?
        var attemptedSources: Set<AudioSourceID> = []
        var failure: PlaybackFailure
        /// The platform's answer, when it was asked: callers that resolve
        /// again reuse it instead of asking twice.
        var official: Official?

        var isTrial: Bool { external == nil && data?.freeTrialInfo != nil }
    }

    /// The failure shown when no source gave an address.
    static let noSourceFailure = PlaybackFailure(reason: String(localized: "没有可用的音源"))

    /// Once every platform has answered and the best falls short of the
    /// expected tier, how long the custom sources still have to beat it,
    /// rather than the rest of the race's window.
    static let catchUp: TimeInterval = 2.5

    /// Asks the track's own platform.
    static func official(_ track: Track) async -> Official {
        let settings = SettingsManager.shared
        do {
            // The spatial mix is asked for alone first: a platform without it
            // answers a lower tier, which the slider's own request decides.
            if settings.preferSpatialAudio,
               let spatial = try? await MusicLibrary.preferredSongURL(id: track.id, quality: .sky, alwaysHighest: false),
               spatial.resolvedAudioQuality == .sky, spatial.freeTrialInfo == nil, spatial.url?.isEmpty == false {
                return Official(data: spatial)
            }
            return Official(data: try await MusicLibrary.preferredSongURL(
                id: track.id, quality: settings.preferredPlaybackQuality,
                alwaysHighest: settings.alwaysHighestAudioQuality))
        } catch {
            return Official(error: error)
        }
    }

    /// - Parameter official: the platform's answer when the caller already has
    ///   it; pass a failed one to go straight to the other sources.
    ///
    /// Official mode asks every enabled platform at once, the track's own
    /// among them; automatic mode adds the custom sources to the same race;
    /// third-party mode asks only the custom sources. The first answer
    /// serving the expected tier plays (`QualityRace`).
    static func resolve(_ track: Track, official known: Official? = nil,
                        excluding excluded: Set<AudioSourceID> = [],
                        purpose: AudioSourceResolver.Purpose = .playback,
                        aiRetried: Bool = false) async -> Resolution {
        let goal = QualityRace.Goal.current
        let wanted = goal.wanted
        let mode = SettingsManager.shared.playbackSourceMode
        let start = Date()
        PlaybackDiagnostics.note("resolve start \(PlaybackDiagnostics.name(track)) mode=\(mode.rawValue) wanted=\(wanted.rawValue)"
            + "\(goal.strict ? " strict" : "")\(goal.spatial ? " spatial" : "") "
            + "excluded=\(excluded.map(\.rawValue).sorted()) known=\(known.map { $0.error == nil ? "ok" : "failed" } ?? "none") "
            + "purpose=\(purpose == .playback ? "playback" : "prefetch")"
            + " aiWash=\(SettingsManager.shared.aiWashEnabled ? "on" : "off")")
        var resolution: Resolution
        switch mode {
        case .custom:
            // An encrypted file arrives decrypted (`AudioSourceResolver`).
            resolution = await resolveCustom(track, excluding: excluded, wanted: wanted)
        case .official:
            resolution = await resolveRace(track, official: known, excluding: excluded.union([.custom]),
                                           purpose: purpose, goal: goal)
        case .auto:
            resolution = await resolveRace(track, official: known, excluding: excluded, purpose: purpose, goal: goal)
        }
        // A platform's own encrypted file (e.g. QQ Music's mflac, Qishui's
        // encrypted MP4, Bodian's mflac): QMC and fast-start Qishui streams
        // decrypt on the fly; non-fast-start Qishui falls back to a local copy.
        if resolution.external == nil, let officialURL = resolution.url, ContentDecryption.isEncrypted(officialURL) {
            do {
                resolution.url = try await ContentDecryption.prepareForPlayback(officialURL)
            } catch {
                let reason = PlaybackFailure.describe(error)
                PlaybackDiagnostics.note("  official decrypt failed: \(reason)")
                resolution.failure.official = reason
                resolution.url = nil
                resolution.data = nil
                if !Task.isCancelled, mode != .custom {
                    var nextExcluded = excluded
                    if let ownID = AudioSourceID(platform: track.provider) { nextExcluded.insert(ownID) }
                    let retry = await resolveRace(track, official: Official(error: error),
                                                  excluding: mode == .official ? nextExcluded.union([.custom]) : nextExcluded,
                                                  purpose: purpose, goal: goal)
                    resolution.failure.sources += retry.failure.sources
                    resolution.attemptedSources.formUnion(retry.attemptedSources)
                    if let external = retry.external {
                        if ContentDecryption.isEncrypted(external.url) {
                            if let playable = try? await external.playable() {
                                resolution.external = playable
                                resolution.url = playable.url
                            }
                        } else {
                            resolution.external = external
                            resolution.url = external.url
                        }
                    }
                }
            }
        }
        // A custom source's encrypted file plays from a decrypted copy; one
        // that cannot be decrypted is set aside and the custom sources are
        // asked again without it.
        if let external = resolution.external, ContentDecryption.isEncrypted(external.url) {
            do {
                let playable = try await external.playable()
                resolution.external = playable
                resolution.url = playable.url
            } catch {
                let reason = PlaybackFailure.describe(error)
                PlaybackDiagnostics.note("  decrypt failed: \(reason)")
                if let pin = external.pin {
                    await CustomSourceResults.shared.markUnplayable(AudioSourceQuery(track: track), pin)
                }
                resolution.failure.sources.append(.init(source: external.id, reason: reason))
                resolution.external = nil
                resolution.url = nil
                resolution.data = nil
                if external.id == .custom, !Task.isCancelled {
                    let retry = await AudioSourceResolver.resolve(track, quality: wanted, excluding: excluded)
                    resolution.failure.sources += retry.failures
                    resolution.attemptedSources.formUnion(retry.attemptedSources)
                    if let source = retry.source {
                        resolution.external = source
                        resolution.url = source.url
                    }
                }
            }
        }
        // 不管洗不洗，每次解析都留一行检查结果：能分出「没走到这里」「开关关了」「任务已取消」。
        if !aiRetried {
            PlaybackDiagnostics.note("[AI洗歌] 检查：开关=\(SettingsManager.shared.aiWashEnabled ? "开" : "关")"
                + " 取消=\(Task.isCancelled ? "是" : "否")"
                + " 直链=\(resolution.url == nil ? "无" : "有")"
                + " 外部源=\(resolution.external == nil ? "无" : "有")")
        }

        // 所有音源都没给出直链：让 AI 把歌名/歌手洗成国内平台的写法，再把全部音源重走一遍。
        // 只在「一个都没成」时触发，能正常播的歌完全不受影响；只重试一次，不会来回打转。
        if !aiRetried, resolution.external == nil, resolution.url == nil, !Task.isCancelled,
           SettingsManager.shared.aiWashEnabled {
            let artistNames = track.artistNames
            PlaybackDiagnostics.note("[AI洗歌] 全部音源都没给出直链，开始洗：\(track.name) / \(artistNames)")
            ToastCenter.shared.show("音源都没找到，正在用 AI 换名字重试…")
            let washed = await AIWash.shared.wash(
                title: track.name, artist: artistNames, album: track.album.name,
                configuration: AIWash.Configuration.current)
            if let washed, !washed.title.isEmpty {
                // 只认真实影响搜索的差异：空白、大小写不算，繁简和译名转换才算。
                func normalized(_ value: String) -> String {
                    value.lowercased().replacingOccurrences(of: " ", with: "")
                }
                let changed = normalized(washed.title) != normalized(track.name)
                    || normalized(washed.artists.joined(separator: "/"))
                        != normalized(track.artists.map(\.name).joined(separator: "/"))
                if changed {
                    // 重搜期间所有音源日志自动带 [AI重搜]，出来就还原。
                    let restore = PlaybackDiagnostics.prefix
                    PlaybackDiagnostics.prefix = "[AI重搜] "
                    let retry = await resolve(
                        track.washed(title: washed.title, artists: washed.artists, album: washed.album),
                        official: nil, excluding: excluded, purpose: purpose, aiRetried: true)
                    PlaybackDiagnostics.prefix = restore
                    resolution.attemptedSources.formUnion(retry.attemptedSources)
                    resolution.failure.sources += retry.failure.sources
                    if let external = retry.external {
                        resolution.external = external
                        resolution.url = external.url
                    } else if let url = retry.url {
                        resolution.url = url
                        resolution.data = retry.data
                        resolution.official = retry.official
                    }
                    PlaybackDiagnostics.note("[AI洗歌] 重搜结束：\(resolution.url == nil ? "仍然没有直链" : "拿到直链")")
                } else {
                    PlaybackDiagnostics.note("[AI洗歌] 洗出来的名字和原来一样，不重搜")
                }
            } else {
                PlaybackDiagnostics.note("[AI洗歌] 没洗出结果，放弃（原因见上一条）")
            }
        } else if !aiRetried, resolution.url == nil, resolution.external == nil,
                  !SettingsManager.shared.aiWashEnabled {
            PlaybackDiagnostics.note("[AI洗歌] 已关闭，没去洗（设置 › 自定义源管理 › AI 洗歌）")
        }
        let chosen: String
        if let external = resolution.external {
            chosen = "\(external.id.rawValue) \(external.quality?.rawValue ?? "?")"
                + (external.pin.map { " pin=\($0.sourceName)/\($0.platform)/\($0.token)" } ?? "")
        } else if resolution.url != nil {
            chosen = resolution.isTrial ? "official trial" : "official \(resolution.data?.level ?? "?")"
        } else {
            chosen = "none"
        }
        PlaybackDiagnostics.note("resolve end \(track.id) -> \(chosen) in \(String(format: "%.1f", Date().timeIntervalSince(start)))s "
            + "attempted=\(resolution.attemptedSources.map(\.rawValue).sorted()) failures=\(resolution.failure.lines)")
        return resolution
    }

    /// Only the custom sources; the platforms are never asked.
    private static func resolveCustom(_ track: Track, excluding excluded: Set<AudioSourceID>,
                                      wanted: AudioQuality) async -> Resolution {
        var failure = PlaybackFailure()
        guard await CustomAudioSource().isAvailable() else {
            failure.sources = [.init(source: .custom, reason: CustomSourceDownload.Failure.noSource.localizedDescription)]
            return Resolution(failure: failure)
        }
        let replacement = await AudioSourceResolver.resolve(track, quality: wanted, excluding: excluded)
        failure.sources = replacement.failures
        return Resolution(url: replacement.source?.url, external: replacement.source,
                          attemptedSources: replacement.attemptedSources, failure: failure)
    }

    private enum Candidate: @unchecked Sendable {
        case official(Official)
        case other(AudioSourceID, AudioSourceStream)

        /// An encrypted file plays only once it is downloaded whole. The
        /// custom sources' own race has already waited for a quick one.
        var isSlow: Bool {
            switch self {
            case .official(let value):
                return value.data?.url.flatMap(URL.init(string:)).map(ContentDecryption.requiresWholeFileDecryption) ?? false
            case .other(let id, let stream):
                return id != .custom && ContentDecryption.requiresWholeFileDecryption(stream.url)
            }
        }
    }

    /// Every enabled platform (the track's own among them, and Qishui) and,
    /// unless excluded, the custom sources in one race, all started at once,
    /// each asked for the expected tier: the first answer serving it plays;
    /// failing that, the best answer once all have answered or the race's
    /// deadline has passed. The custom sources share the race's deadline so
    /// their best arrives before it ends; once every platform has answered
    /// short of the tier, the rest have `catchUp` seconds to beat them. The
    /// platform's preview plays only when nothing has a full stream.
    ///
    /// The track's own platform is asked only while it is enabled, unless the
    /// caller already has its answer (`known`).
    private static func resolveRace(_ track: Track, official known: Official?, excluding excluded: Set<AudioSourceID>,
                                    purpose: AudioSourceResolver.Purpose, goal: QualityRace.Goal) async -> Resolution {
        let wanted = goal.wanted
        let query = AudioSourceQuery(track: track)
        let box = TrackBox(track)
        let others = await AudioSourceResolver.platformCandidates(query, excluding: excluded, purpose: purpose)
        let enabled = await AudioSourceResolver.enabledPlatforms()
        let asksOwn = known != nil || (AudioSourceID(platform: track.provider).map(excluded.contains) != true
            && enabled.contains(track.provider))
        let officialEntries: [@Sendable () async -> QualityRace.Answer<Candidate>] = asksOwn ? [{
            let official: Official
            if let known { official = known } else { official = await Self.official(box.track) }
            return await MainActor.run {
                let url = official.data?.url.flatMap { box.track.playbackURL($0) }
                guard url != nil, official.data?.freeTrialInfo == nil else {
                    return .failed(reason(official, url: url, track: box.track) ?? "", .official(official))
                }
                let data = official.data
                let served = (data?.resolvedAudioQuality?.rawValue ?? data?.level).flatMap(AudioQuality.init(rawValue:))
                return .found(.official(official), served)
            }
        }] : []
        let otherEntries: [@Sendable () async -> QualityRace.Answer<Candidate>] = others.map { source in
            {
                switch await AudioSourceResolver.attempt(source, query: query, quality: wanted,
                                                         timeout: AudioSourceResolver.timeout(for: source.id)) {
                case .found(let stream): return .found(.other(source.id, stream), stream.quality)
                case .failed(let reason): return .failed(reason, nil)
                }
            }
        }
        let deadline = QualityRace.Deadline(after: goal.spatial ? QualityRace.spatialWindow : QualityRace.window)
        // The custom sources race their scripts and platforms a tier at a
        // time (`CustomAudioSource`) and answer as one entry here.
        let custom = CustomAudioSource()
        let usesCustom = excluded.contains(.custom) ? false : await custom.isAvailable()
        let customEntries: [@Sendable () async -> QualityRace.Answer<Candidate>] = usesCustom ? [{
            do {
                let stream = try await AudioSourceResolver.withTimeout(AudioSourceResolver.importedTimeout) {
                    try await custom.resolve(query, goal: goal, store: .shared, within: deadline)
                }
                guard let stream else { return .failed(AudioSourceMiss.noMatch.localizedDescription, nil) }
                return .found(.other(.custom, stream), stream.quality)
            } catch {
                return .failed(PlaybackFailure.describe(error), nil)
            }
        }] : []
        let platformCount = officialEntries.count + others.count
        guard platformCount + customEntries.count > 0 else {
            return Resolution(failure: noSourceFailure)
        }
        let raceStart = Date()
        let ids: [AudioSourceID?] = (asksOwn ? [nil] : []) + others.map(\.id) + (usesCustom ? [.custom] : [])
        let names = ids.map { $0?.rawValue ?? "official" }
        let entries = officialEntries + otherEntries + customEntries
        let timed: [@Sendable () async -> QualityRace.Answer<Candidate>] = zip(names, entries).map { name, entry in
            {
                let answer = await entry()
                let elapsed = String(format: "%.1f", Date().timeIntervalSince(raceStart))
                switch answer {
                case .found(_, let quality): PlaybackDiagnostics.note("  \(name) found \(quality?.rawValue ?? "?") at \(elapsed)s")
                case .failed(let reason, _): PlaybackDiagnostics.note("  \(name) failed at \(elapsed)s: \(reason)")
                }
                return answer
            }
        }
        let (winner, answers) = await QualityRace.run(
            timed, goal: goal, deadline: deadline,
            catchUp: platformCount > 0 ? (platformCount, catchUp) : nil, isSlow: { $0.isSlow })
        PlaybackDiagnostics.note("  race winner=\(winner.map { names[$0] } ?? "none") unanswered=\(answers.indices.filter { answers[$0] == nil }.map { names[$0] })")

        // The race may end before the platform answers; then it was not asked.
        var answered = known
        if asksOwn, case .found(.official(let value), _)? = answers[0] { answered = value }
        if asksOwn, case .failed(_, .official(let value)?)? = answers[0] { answered = value }
        let official = answered ?? Official()
        let url = official.data?.url.flatMap { track.playbackURL($0) }
        var failure = PlaybackFailure(platform: platformName(track),
                                      official: answered.flatMap { reason($0, url: url, track: track) })
        // Only sources that failed, and the one that plays, count as tried: a
        // source that answered but lost the race is still there if the
        // winner's stream will not play.
        var attempted = Set<AudioSourceID>()
        for (index, id) in ids.enumerated() {
            guard let id, case .failed(let reason, _)? = answers[index] else { continue }
            attempted.insert(id)
            failure.sources.append(.init(source: id, reason: reason))
        }
        switch winner.flatMap({ answers[$0] }) {
        case .found(.official, _)?:
            return Resolution(url: url, data: official.data, attemptedSources: attempted, failure: failure, official: answered)
        case .found(.other(let id, let stream), _)?:
            attempted.insert(id)
            return Resolution(url: stream.url, external: ResolvedAudioSource(id: id, stream: stream),
                              attemptedSources: attempted, failure: failure, official: answered)
        default:
            break
        }
        // None has a full stream: the platform's preview, if it gave one.
        return Resolution(url: url, data: url == nil ? nil : official.data,
                          attemptedSources: attempted, failure: failure, official: answered)
    }

    private final class TrackBox: @unchecked Sendable {
        let track: Track
        init(_ track: Track) { self.track = track }
    }

    static func platformName(_ track: Track) -> String {
        (track.platformSong.flatMap { MusicProvider(rawValue: $0.source.rawValue) } ?? .netease).name
    }

    private static func reason(_ official: Official, url: URL?, track: Track) -> String? {
        if let error = official.error { return PlaybackFailure.describe(error) }
        if official.data?.freeTrialInfo != nil { return String(localized: "仅提供试听片段") }
        guard url == nil else { return nil }
        if let reason = track.playability(privilege: nil, isLoggedIn: AccountStore.shared.isLoggedIn,
                                          vipType: AccountStore.shared.vipType).reason { return reason }
        if track.platformSong == nil {
            return NeteaseRefusal.describe(code: official.data?.code, fee: official.data?.fee ?? 0)
        }
        return String(localized: "没有返回播放地址")
    }
}

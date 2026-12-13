import SwiftUI

/// 音源优选, opened from the quality badge under the scrubber: the source mode
/// and quality preference, the tiers of the song's own platform and of every
/// other enabled platform, and, when any is enabled, every custom source's
/// answers for the song that is playing. The platforms are asked when the page opens; the custom
/// sources, which count against a quota, show what playback and earlier
/// looks already found (`CustomSourceResults`) until the user asks for a row
/// or for the rest. The song's downloaded copies and its cached file come
/// first, as the local source. Picking one moves playback there at the
/// current position; the best is marked.
struct PlaybackSourcePicker: View {
    let track: Track
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var settings = SettingsManager.shared
    @StateObject private var search: DownloadSourceSearch
    @State private var official: [AudioQualityOption] = []
    @State private var officialState = OfficialState.loading
    /// Every other enabled platform's tiers for the same song.
    @State private var platforms: [AudioSourceID: PlatformState] = [:]
    @ObservedObject private var aggregate = AggregateMode.shared
    @ObservedObject private var customSources = CustomSourceStore.shared
    @Environment(\.dismiss) private var dismiss
    /// The playing file's average bitrate, in bits per second.
    @State private var currentBitrate: Int?
    /// The song's downloaded copies, best tier first.
    @State private var downloads: [LocalCopy] = []
    /// The song's copy in the playback cache.
    @State private var cached: LocalCopy?
    @State private var localLoaded = false

    private enum OfficialState: Equatable {
        case loading, loaded, failed(String)
        /// The platform answered but serves this account nothing.
        case restricted(String)
    }

    private enum PlatformState: Equatable {
        case loading
        case loaded([AudioQualityOption])
        case restricted(String)
    }

    private enum Best: Equatable {
        case downloaded(String, AudioQuality)
        case cached(AudioQuality)
        case official(AudioQuality)
        case platform(AudioSourceID, AudioQuality)
        case custom(CustomSourcePin, AudioQuality)
    }

    /// A file on this device: a download, or the cached copy.
    private struct LocalCopy: Identifiable, Equatable {
        /// The download's record id; the cached copy has one id of its own.
        let id: String
        let option: AudioQualityOption
        /// Where the file came from, as the row's detail says it.
        let detail: String
        /// For the cached copy: the platform that served it, and the tier it
        /// asked for, so that platform's row can say it is cached.
        var cachedFrom: AudioCacheSource? = nil
        var cachedQuality: AudioQuality? = nil
    }

    init(track: Track) {
        self.track = track
        _search = StateObject(wrappedValue: DownloadSourceSearch(track: track))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.name).font(.headline).lineLimit(2)
                        Text(currentDescription).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                        if let currentWarning {
                            Text(currentWarning).font(.caption).foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 2)
                }
                // Without a custom source the mode has nothing to choose
                // between; it stays only to undo a third-party-only setting.
                if hasCustomSources || settings.playbackSourceMode == .custom {
                    PlaybackSourceModeSection()
                }
                PlaybackQualitySection()
                Section {
                    Button { if let best { apply(best) } } label: {
                        SourceOptionLabel(title: String(localized: "切换到最佳音源"), detail: bestDescription,
                                          isLoading: isComparing && best == nil, isAvailable: best != nil && !isPlaying(best))
                    }
                    .buttonStyle(.plain)
                    .disabled(best == nil || isPlaying(best))
                } footer: {
                    Text(bestFooter)
                }
                localSection
                officialSection
                ForEach(platformIDs, id: \.self) { id in platformSection(id) }
                if hasCustomSources {
                    CustomSourceSections(search: search, bestPin: bestPin, currentPin: currentPin) { pin, _ in
                        choose(.custom(pin))
                    }
                }
            }
            .pageFormRows()
            .pageFormStyle()
            .navigationTitle("音源优选")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
                if hasCustomSources {
                    ToolbarItem(placement: .primaryAction) {
                        Button { search.start() } label: { Label("查询其余", systemImage: "magnifyingglass") }
                            .disabled(search.isSearching || !search.hasUnasked)
                            .help("查询还没有结果的自定义音源，每个平台查到可用音质即停")
                    }
                }
            }
            .disabled(player.isSwitchingAudioQuality)
            .overlay {
                if player.isSwitchingAudioQuality {
                    ProgressView("正在切换音源…")
                        .padding(16)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 560, idealHeight: 680)
        #endif
        .task { reloadOfficial() }
        .task { await loadLocal() }
        .task(id: bitrateKey) { await measureBitrate() }
        .onDisappear { search.cancel() }
        .onChange(of: player.currentTrack?.id) { id in
            if id != track.id { dismiss() }
        }
    }

    // MARK: - Local

    /// The downloaded copies and the cached file; shown once there is one.
    @ViewBuilder
    private var localSection: some View {
        if !downloads.isEmpty || cached != nil {
            Section {
                ForEach(downloads) { copy in localRow(copy, choice: .downloaded(copy.id), best: .downloaded(copy.id, copy.option.quality)) }
                if let cached { localRow(cached, choice: .cached, best: .cached(cached.option.quality)) }
            } header: {
                Text("本地")
            } footer: {
                Text("已下载和已缓存的文件，无需联网即可播放。")
            }
        }
    }

    private func localRow(_ copy: LocalCopy, choice: PlaybackSourceChoice, best: Best) -> some View {
        let current = isCurrentLocal(choice)
        let shown = current ? checkedAgainstPlayback(copy.option) : copy.option
        return Button { if !current { choose(choice) } } label: {
            SourceOptionLabel(title: copy.option.title,
                              detail: current ? copy.detail + " · " + String(localized: "正在播放") : copy.detail,
                              warning: shown.warning, isBest: self.best == best, isCurrent: current)
        }
        .buttonStyle(.plain)
    }

    private func isCurrentLocal(_ choice: PlaybackSourceChoice) -> Bool {
        guard isCurrentTrack else { return false }
        switch choice {
        case .downloaded(let id): return player.playingDownloadID == id
        case .cached: return player.playsCachedCopy
        default: return false
        }
    }

    /// Reads the song's local files; their bitrates are measured off the main thread.
    private func loadLocal() async {
        let track = track
        let files = (try? await OfflineStore.shared.playableCopies(accountScope: DownloadManager.scope, trackID: track.id)) ?? []
        let entry = try? await AudioCache.shared.storedEntry(for: track.id)
        let platformName = track.provider.name
        let found = await Task.detached(priority: .userInitiated) { () -> ([LocalCopy], LocalCopy?) in
            let downloads = files.compactMap { file -> LocalCopy? in
                let identity = file.descriptor.identity
                guard let reported = AudioQualityCheck.localLevel(url: file.url, reported: identity.quality)
                        .flatMap(AudioQuality.init(rawValue:)) else { return nil }
                let option = AudioQualityOption.unifiedLocal(url: file.url, quality: reported, duration: file.descriptor.duration)
                let detail = String(localized: "已下载") + " · " + identity.format.rawValue.uppercased()
                return LocalCopy(id: identity.id, option: option, detail: detail)
            }
            let cached = entry.flatMap { entry -> LocalCopy? in
                let metadata = entry.metadata
                guard let quality = AudioQualityCheck.localLevel(url: entry.fileURL, reported: metadata.servedQuality)
                        .flatMap(AudioQuality.init(rawValue:)) else { return nil }
                let option = metadata.servedBitrate.map {
                    AudioQualityOption(quality: quality, title: AudioQualityOption.unifiedTitle(quality: quality, bitrate: Double($0)))
                } ?? AudioQualityOption.unifiedLocal(url: entry.fileURL, quality: quality, duration: track.duration)
                // A custom source's file names its script and platform.
                let from: String
                switch metadata.source {
                case .netease: from = platformName
                case .external(let name):
                    from = metadata.pin.map { "\($0.sourceName) · \(CustomSourcePin.platformName($0.platform))" } ?? name
                }
                return LocalCopy(id: "cache", option: option, detail: String(localized: "已缓存") + " · " + from,
                                 cachedFrom: metadata.source,
                                 cachedQuality: metadata.servedQuality.flatMap(AudioQuality.init(rawValue:)))
            }
            return (downloads, cached)
        }.value
        guard !Task.isCancelled else { return }
        downloads = found.0
        cached = found.1
        localLoaded = true
    }

    /// Whether the cached file is this platform's stream at this tier.
    private func isCached(_ source: AudioCacheSource, _ quality: AudioQuality) -> Bool {
        guard let cached, cached.cachedFrom == source else { return false }
        return cached.cachedQuality == quality
    }

    /// A platform row's detail, with 已缓存 when its stream is the cached file.
    private func rowDetail(_ detail: String, cached: Bool) -> String {
        guard cached else { return detail }
        let mark = String(localized: "已缓存")
        return detail.isEmpty ? mark : detail + " · " + mark
    }

    // MARK: - Official

    @ViewBuilder
    private var officialSection: some View {
        Section {
            switch officialState {
            case .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在获取音质…").foregroundStyle(.secondary)
                }
            case .failed(let reason):
                Text(reason).font(.callout).foregroundStyle(.secondary)
            case .restricted(let reason):
                Self.restrictionNotice(reason)
            case .loaded:
                if official.isEmpty {
                    Text("官方音源暂无可播放音质").font(.callout).foregroundStyle(.secondary)
                } else if !official.contains(where: \.isPlayable) {
                    Self.restrictionNotice(String(localized: "当前账号没有这首歌的播放权限"))
                }
                ForEach(official) { option in
                    let current = isCurrentOfficial(option.quality)
                    let shown = current ? checkedAgainstPlayback(option) : option
                    Button { chooseOfficial(option.quality) } label: {
                        SourceOptionLabel(title: option.title,
                                          detail: rowDetail(isPreferred(option.quality) ? String(localized: "期望音质") : "",
                                                            cached: isCached(.netease, option.quality)),
                                          warning: shown.warning, isAvailable: option.isPlayable || current,
                                          isBest: best == .official(option.quality), isCurrent: current)
                    }
                    .buttonStyle(.plain)
                    .disabled(!option.isPlayable)
                }
            }
        } header: {
            PlaybackSourceAccountHeader(provider: track.provider)
        } footer: {
            Text("选择官方音质会同时设为当前网络的期望音质。")
        }
    }

    /// The other platforms playback may use: every enabled platform but the
    /// song's own, plus the one serving the song if it has since been switched off.
    private var platformIDs: [AudioSourceID] {
        var ids = aggregate.browsingProviders
            .filter { $0 != track.provider }
            .compactMap(AudioSourceID.init(platform:))
        if isCurrentTrack, let serving = player.currentExternalSourceID, !serving.isImported,
           serving.platform != track.provider, !ids.contains(serving) {
            ids.append(serving)
        }
        return ids
    }

    /// One platform's tiers for this song; picking one plays that platform's stream.
    private func platformSection(_ id: AudioSourceID) -> some View {
        Section {
            switch platforms[id] ?? .loading {
            case .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在获取音质…").foregroundStyle(.secondary)
                }
            case .restricted(let reason):
                Self.restrictionNotice(reason)
            case .loaded(let options):
                if options.isEmpty {
                    Text("没有找到这首歌或暂无可播放音质").font(.callout).foregroundStyle(.secondary)
                } else if !options.contains(where: \.isPlayable) {
                    Self.restrictionNotice(String(localized: "当前账号没有这首歌的播放权限"))
                }
                ForEach(platformOptions(id, options)) { option in
                    let current = isCurrentPlatform(id, option.quality)
                    let shown = current ? checkedAgainstPlayback(option) : option
                    Button { if !current { choose(.platform(id, option.quality)) } } label: {
                        SourceOptionLabel(title: option.title,
                                          detail: rowDetail(current ? String(localized: "正在播放") : "",
                                                            cached: isCached(.external(id.displayName), option.quality)),
                                          warning: shown.warning, isAvailable: option.isPlayable || current,
                                          isBest: best == .platform(id, option.quality), isCurrent: current)
                    }
                    .buttonStyle(.plain)
                    .disabled(!option.isPlayable)
                }
            }
        } header: {
            if let platform = id.platform {
                PlaybackSourceAccountHeader(provider: platform)
            } else {
                Text(id.displayName)
            }
        }
    }

    /// A platform's tiers, with the served one titled as it plays.
    private func platformOptions(_ id: AudioSourceID, _ loaded: [AudioQualityOption]) -> [AudioQualityOption] {
        var options = loaded
        if isCurrentTrack, player.currentExternalSourceID == id,
           let served = player.servedQuality.flatMap(AudioQuality.init(rawValue:)) {
            let option = AudioQualityOption(quality: served, title: player.externalQualityTitle
                ?? AudioQualityOption.unifiedTitle(quality: served))
            if let index = options.firstIndex(where: { $0.quality == served }) {
                if let title = player.externalQualityTitle {
                    // Retitled as it plays; what the check found stays.
                    let found = options[index]
                    options[index] = AudioQualityOption(quality: served, title: title, actual: found.actual,
                                                        actualTitle: found.actualTitle, restriction: found.restriction)
                }
            } else {
                options.append(option)
            }
        }
        return AudioQualityOption.unified(options)
    }

    private func isCurrentPlatform(_ id: AudioSourceID, _ quality: AudioQuality) -> Bool {
        guard isCurrentTrack, player.currentExternalSourceID == id, !player.playsDownloadedCopy, !player.playsCachedCopy,
              let servedQuality else { return false }
        return servedQuality == quality
    }

    private func isCurrentOfficial(_ quality: AudioQuality) -> Bool {
        guard isCurrentTrack, player.currentExternalSourceID == nil, !player.playsDownloadedCopy, !player.playsCachedCopy,
              let servedQuality else { return false }
        return servedQuality == quality
    }

    private func loadPlatforms() async {
        let ids = platformIDs
        platforms = Dictionary(uniqueKeysWithValues: ids.map { ($0, PlatformState.loading) })
        await withTaskGroup(of: (AudioSourceID, PlatformState).self) { group in
            for id in ids {
                group.addTask {
                    do {
                        return (id, .loaded(try await AudioSourceResolver.qualityOptions(for: track, source: id)))
                    } catch {
                        return (id, .restricted(error.localizedDescription))
                    }
                }
            }
            for await (id, state) in group {
                guard !Task.isCancelled else { return }
                platforms[id] = state
            }
        }
    }

    private func isPreferred(_ quality: AudioQuality) -> Bool {
        !settings.alwaysHighestAudioQuality && settings.audioQuality == quality
    }

    /// Qishui names its own tiers; every other platform shares the unified names.
    private func officialOptions(_ options: [AudioQualityOption]) -> [AudioQualityOption] {
        guard track.provider.descriptor.namesOwnQualityTiers else { return AudioQualityOption.unified(options) }
        var options = options
        if isCurrentTrack, let served = player.servedQuality.flatMap(AudioQuality.init(rawValue:)) {
            let servedOption = player.servedQishuiQualityOption.flatMap { $0.quality == served ? $0 : nil }
            if let index = options.firstIndex(where: { $0.quality == served }) {
                if let servedOption, options[index].title == served.displayName { options[index] = servedOption }
            } else {
                options.append(servedOption ?? .init(quality: served, title: served.displayName))
            }
        }
        let order = AudioQuality.allCases
        return options.sorted { (order.firstIndex(of: $0.quality) ?? 0) < (order.firstIndex(of: $1.quality) ?? 0) }
    }

    private func loadOfficial() async {
        officialState = .loading
        official = []
        guard DownloadManager.shared.network.connected else {
            officialState = .failed(String(localized: "没有网络连接"))
            return
        }
        do {
            let options = officialOptions(try await MusicLibrary.songAudioQualityOptions(id: track.id))
            guard !Task.isCancelled else { return }
            official = options
            officialState = .loaded
        } catch let restriction as PlaybackRestriction {
            guard !Task.isCancelled else { return }
            officialState = .restricted(restriction.reason)
        } catch {
            guard !Task.isCancelled else { return }
            officialState = .failed(PlaybackFailure.describe(error))
        }
    }

    /// The playing option, checked against the bitrate measured for the file.
    private func checkedAgainstPlayback(_ option: AudioQualityOption) -> AudioQualityOption {
        option.checked(bitrate: currentBitrate.map(Double.init))
    }

    /// A refusal, stated plainly in red.
    private static func restrictionNotice(_ reason: String) -> some View {
        Label(reason, systemImage: "lock.fill")
            .font(.callout)
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Current and best

    /// Whether any custom source is enabled; without one the page names none.
    private var hasCustomSources: Bool { customSources.hasEnabledSources }

    private var bestFooter: String {
        hasCustomSources
            ? String(localized: "比对本地文件、各已启用平台与已查到的自定义音源结果，切换到音质最高的一个，只影响当前歌曲；音质相同时优先本地文件。自定义音源不会自动发出请求，可点右上角「查询其余」补全。")
            : String(localized: "比对本地文件与各已启用平台的结果，切换到音质最高的一个，只影响当前歌曲。音质相同时优先本地文件。")
    }

    private var isCurrentTrack: Bool { player.currentTrack?.id == track.id }

    private var currentPin: CustomSourcePin? {
        guard isCurrentTrack, player.currentExternalSourceID == .custom,
              let pinned = player.pinnedSource, pinned.trackID == track.id else { return nil }
        return pinned.pin
    }

    /// The served tier; a restored song that has not loaded yet still shows the badge's tier.
    private var servedQuality: AudioQuality? {
        if let served = player.servedQuality.flatMap(AudioQuality.init(rawValue:)) { return served }
        if case .quality(let level)? = player.audioQualityBadgeState { return AudioQuality(rawValue: level) }
        return nil
    }

    /// Changes when playback moves to another file.
    private var bitrateKey: String {
        [player.currentTrack.map { "\($0.id)" } ?? "", player.servedQuality ?? "", player.currentExternalSourceID?.rawValue ?? "",
         currentPin.map { "\($0.sourceID)/\($0.platform)/\($0.token)" } ?? "", player.playsDownloadedCopy ? "local" : "", player.playsCachedCopy ? "cache" : "",
         player.isSwitchingAudioQuality ? "switching" : ""].joined(separator: "|")
    }

    private func measureBitrate() async {
        currentBitrate = nil
        guard isCurrentTrack, !player.isSwitchingAudioQuality, let url = player.currentAudioURL else { return }
        let duration = player.duration > 0 ? player.duration : track.duration
        // The size the source's first bytes told, without asking the server again.
        if let pin = currentPin, duration > 0,
           let bytes = CustomSourceResults.shared.found(AudioSourceQuery(track: track), pin)?.byteCount, bytes > 0 {
            currentBitrate = Int((Double(bytes) * 8 / duration).rounded())
            return
        }
        let measured = await PlaybackBitrate.average(of: url, duration: duration)
        guard !Task.isCancelled else { return }
        currentBitrate = measured
    }

    private var currentDescription: String {
        guard isCurrentTrack else { return "" }
        var quality = servedQuality.map { AudioQualityOption.unifiedTitle(quality: $0) } ?? String(localized: "未知音质")
        if let currentBitrate { quality += " · " + PlaybackBitrate.title(currentBitrate) }
        if player.playsDownloadedCopy { return String(localized: "当前：已下载的文件 · \(quality)") }
        if player.playsCachedCopy { return String(localized: "当前：已缓存的文件 · \(quality)") }
        if let pin = currentPin {
            return String(localized: "当前：\(pin.sourceName) · \(CustomSourcePin.platformName(pin.platform)) · \(quality)")
        }
        if let source = player.currentExternalSourceID {
            return String(localized: "当前：\(source.displayName) · \(quality)")
        }
        return String(localized: "当前：\(track.provider.name) · \(quality)")
    }

    /// The red line under the header: the file playing holds less than the
    /// tier it is named, by its measured bitrate.
    private var currentWarning: String? {
        guard isCurrentTrack, let served = servedQuality else { return nil }
        return AudioQualityOption(quality: served, title: "").checked(bitrate: currentBitrate.map(Double.init)).warning
    }

    /// Still asking: the platforms, or the custom sources the user asked for.
    private var isComparing: Bool {
        (hasCustomSources && search.isSearching) || officialState == .loading
            || platforms.values.contains(.loading) || !localLoaded
    }

    /// The highest tier on offer; a local file wins a tie, then the song's
    /// own platform, the other platforms in order, then the custom sources.
    /// Ranked by the tier each file holds, never by the name a source gives
    /// it; tiers the account may not play are left out.
    private var best: Best? {
        var candidates: [(Best, AudioQuality)] = downloads.map {
            (.downloaded($0.id, $0.option.quality),
             (isCurrentLocal(.downloaded($0.id)) ? checkedAgainstPlayback($0.option) : $0.option).effectiveQuality)
        }
        if let cached {
            candidates.append((.cached(cached.option.quality),
                               (isCurrentLocal(.cached) ? checkedAgainstPlayback(cached.option) : cached.option).effectiveQuality))
        }
        candidates += official.filter(\.isPlayable).map {
            (.official($0.quality), (isCurrentOfficial($0.quality) ? checkedAgainstPlayback($0) : $0).effectiveQuality)
        }
        for id in platformIDs {
            guard case .loaded(let options)? = platforms[id] else { continue }
            candidates += options.filter(\.isPlayable).map {
                (.platform(id, $0.quality), (isCurrentPlatform(id, $0.quality) ? checkedAgainstPlayback($0) : $0).effectiveQuality)
            }
        }
        if let custom = search.best { candidates.append((.custom(custom.pin, custom.found.quality), custom.found.quality)) }
        var result: (Best, AudioQuality)?
        for candidate in candidates
        where result.map({ preference(candidate.1) > preference($0.1) }) ?? true {
            result = candidate
        }
        return result?.0
    }

    /// Orders the tiers for "best". Master, effect and surround share the top
    /// rank; among them the master stereo file wins, or the surround mix when
    /// spatial audio is preferred.
    private func preference(_ quality: AudioQuality) -> Int {
        let top: Int
        switch quality {
        case .sky: top = settings.preferSpatialAudio ? 3 : 0
        case .jymaster: top = 2
        case .jyeffect: top = 1
        default: top = 0
        }
        return DownloadSourceSearch.rank(quality) * 10 + top
    }

    private var bestPin: CustomSourcePin? {
        if case .custom(let pin, _)? = best { return pin }
        return nil
    }

    private var bestDescription: String {
        switch best {
        case .downloaded(let id, let quality)?:
            let held = downloads.first { $0.id == id }?.option.effectiveQuality ?? quality
            return String(localized: "已下载的文件 · \(AudioQualityOption.unifiedTitle(quality: held))")
        case .cached(let quality)?:
            let held = cached?.option.effectiveQuality ?? quality
            return String(localized: "已缓存的文件 · \(AudioQualityOption.unifiedTitle(quality: held))")
        case .official(let quality)?:
            let held = official.first { $0.quality == quality }?.effectiveQuality ?? quality
            return String(localized: "\(track.provider.name) · \(AudioQualityOption.unifiedTitle(quality: held))")
        case .platform(let id, let quality)?:
            var held = quality
            if case .loaded(let options)? = platforms[id] {
                held = options.first { $0.quality == quality }?.effectiveQuality ?? quality
            }
            return String(localized: "\(id.displayName) · \(AudioQualityOption.unifiedTitle(quality: held))")
        case .custom(let pin, let quality)?:
            return String(localized: "\(pin.sourceName) · \(CustomSourcePin.platformName(pin.platform)) · \(AudioQualityOption.unifiedTitle(quality: quality))")
        case nil:
            return isComparing ? String(localized: "正在比对各平台…") : String(localized: "没有可用的音源")
        }
    }

    private func isPlaying(_ best: Best?) -> Bool {
        switch best {
        case .downloaded(let id, _)?: return isCurrentLocal(.downloaded(id))
        case .cached?: return isCurrentLocal(.cached)
        case .official(let quality)?: return isCurrentOfficial(quality)
        case .platform(let id, let quality)?: return isCurrentPlatform(id, quality)
        case .custom(let pin, _)?: return currentPin == pin
        case nil: return false
        }
    }

    // MARK: - Actions

    /// The platforms are asked on every open; they count against no quota.
    private func reloadOfficial() {
        Task { await loadOfficial() }
        Task { await loadPlatforms() }
    }

    private func apply(_ best: Best) {
        switch best {
        case .downloaded(let id, _): choose(.downloaded(id))
        case .cached: choose(.cached)
        case .official(let quality): choose(.official(quality))
        case .platform(let id, let quality): choose(.platform(id, quality))
        case .custom(let pin, _): choose(.custom(pin))
        }
    }

    /// An official tier becomes the playback preference, like the quality
    /// menu it replaces. On the platform's own stream that switch also moves
    /// playback; from another source, playback moves to the platform.
    private func chooseOfficial(_ quality: AudioQuality) {
        guard isCurrentTrack else { return }
        if player.currentExternalSourceID == nil, !player.playsDownloadedCopy {
            Task { await player.switchAudioQuality(to: quality, alwaysHighest: false) }
        } else {
            settings.alwaysHighestAudioQuality = false
            settings.audioQuality = quality
            choose(.official(quality))
        }
    }

    private func choose(_ choice: PlaybackSourceChoice) {
        guard isCurrentTrack else { return }
        Task { await player.switchSource(to: choice) }
    }
}

/// A platform section's header in 音源优选: the platform, then the account
/// it plays with (avatar, name and membership tier), or 未登录.
private struct PlaybackSourceAccountHeader: View {
    let provider: MusicProvider
    @ObservedObject private var aggregate = AggregateMode.shared
    @ObservedObject private var accounts = MusicAccountManager.shared
    @ObservedObject private var store = AccountStore.shared

    private static let avatarSize: CGFloat = 18

    private var account: MusicAccount? { aggregate.account(of: provider) }

    /// The base platform's profile is the freshest; other platforms use their saved account.
    private var identity: (nickname: String, avatarURL: String?)? {
        if provider == store.provider, let profile = store.profile {
            return (profile.nickname, profile.avatarUrl ?? account?.avatarURL)
        }
        guard let account else { return nil }
        return (account.nickname, account.avatarURL)
    }

    private var membership: MusicMembership? { account?.membership?.membership }

    var body: some View {
        HStack(spacing: 6) {
            Text(provider.name)
            Text("·").accessibilityHidden(true)
            if let identity {
                avatar(identity)
                Text(identity.nickname).lineLimit(1).truncationMode(.tail)
                if let membership, membership != .unknown {
                    membershipBadge(membership)
                }
            } else {
                Text("未登录").foregroundStyle(.tertiary)
            }
        }
        .textCase(nil)
        .accessibilityElement(children: .combine)
    }

    private func avatar(_ identity: (nickname: String, avatarURL: String?)) -> some View {
        CachedAsyncImage(url: identity.avatarURL.flatMap { $0.isEmpty ? nil : URL(string: $0) }) {
            ZStack {
                Circle().fill(.secondary.opacity(0.25))
                Text(String(identity.nickname.prefix(1))).font(.system(size: 10, weight: .semibold))
            }
        }
        .frame(width: Self.avatarSize, height: Self.avatarSize)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }

    private func membershipBadge(_ membership: MusicMembership) -> some View {
        let tint = membership.isMember ? Theme.accent : Color.secondary
        return Text(membership.rawValue)
            .font(Theme.Typography.badge.weight(.bold))
            .foregroundStyle(tint)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, Theme.Spacing.tight)
            .padding(.vertical, Theme.Spacing.micro)
            .overlay(
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .stroke(tint.opacity(0.8), lineWidth: 1)
            )
    }
}

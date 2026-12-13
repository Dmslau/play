import Combine
import CryptoKit
import Foundation
import os.log

/// How a plugin source takes part: everywhere, only for matching (streams and
/// lyrics for other platforms' songs), or not at all (folia's three states).
enum PluginSourceState: String, Codable, CaseIterable, Sendable {
    case enabled, matchOnly, disabled

    var title: String {
        switch self {
        case .enabled: String(localized: "启用")
        case .matchOnly: String(localized: "只用于匹配")
        case .disabled: String(localized: "停用")
        }
    }
}

/// One installed plugin, as the registry keeps it.
struct InstalledPlugin: Codable, Identifiable, Hashable, Sendable {
    enum Origin: Codable, Hashable, Sendable {
        case file(String)
        case url(String)
        case index(index: String, url: String)
        case development(String)

        var title: String {
            switch self {
            case .file(let name): String(localized: "文件：\(name)")
            case .url(let url): String(localized: "网址：\(url)")
            case .index(let index, _): String(localized: "插件源：\(index)")
            case .development(let path): String(localized: "开发目录：\(path)")
            }
        }
    }

    enum SignatureState: Hashable, Sendable {
        case unsigned, pinned, mismatch
    }

    var manifest: PluginManifest
    var digest: String
    var origin: Origin
    var installedAt: Date
    /// The author's public key, recorded at the first signed install.
    var pinnedKey: String?
    /// The digest the user confirmed when enabling; a changed package waits for a new confirmation.
    var approvedDigest: String?
    /// Old platforms whose saved data the user handed to this plugin.
    var legacyGrants: [String] = []
    var signedBy: String?

    var id: String { manifest.id }
    var isApproved: Bool { approvedDigest == digest }
    var isDevelopment: Bool { if case .development = origin { true } else { false } }

    var signatureState: SignatureState {
        guard let signedBy else { return pinnedKey == nil ? .unsigned : .mismatch }
        return pinnedKey == nil || pinnedKey == signedBy ? .pinned : .mismatch
    }

    /// The old keychain items this plugin may read.
    var legacyKeys: Set<String> {
        Set(legacyGrants.flatMap { manifest.legacy?[$0]?.keychain ?? [] })
    }
}

/// A plugin unpacked and checked, waiting to be installed.
struct StagedPlugin: Identifiable, Sendable {
    let id = UUID()
    let manifest: PluginManifest
    let directory: URL
    let digest: String
    let origin: InstalledPlugin.Origin
    let signature: PluginArchive.Signature?
    /// The installed version this replaces.
    let replacing: InstalledPlugin?
}

/// A user-added plugin index (similar to an AltStore source).
struct PluginIndex: Codable, Identifiable, Hashable, Sendable {
    struct Entry: Codable, Hashable, Sendable, Identifiable {
        var id: String
        var name: String
        var version: String
        var description: String?
        var author: String?
        var url: String
        var sha256: String?
    }

    var url: String
    var name: String
    var entries: [Entry]
    var fetchedAt: Date?
    var id: String { url }
}

/// Installs, enables and runs plugins, and registers what they serve:
/// platforms into `PlatformRegistry`, stream sources into `AudioSourceResolver`.
/// Coda ships no plugin and no plugin index (docs/architecture/plugin-system.md §8).
@MainActor
final class PluginManager: ObservableObject {
    static let shared = PluginManager()
    private static let log = Logger(subsystem: "wow.caicai.coda", category: "plugins")

    enum Status: Equatable {
        case stopped
        case starting
        case running
        case failed(String)
    }

    struct LogEntry: Identifiable, Hashable {
        let id = UUID()
        let date: Date
        let level: String
        let message: String
    }

    enum InstallError: LocalizedError {
        case missingMain
        case sourceTaken(String, by: String)
        case signatureMismatch
        case digestMismatch
        case download(String)
        case notFound

        var errorDescription: String? {
            switch self {
            case .missingMain: String(localized: "插件包里没有入口脚本")
            case .sourceTaken(let id, let plugin): String(localized: "平台 \(id) 已由插件 \(plugin) 提供，请先卸载它")
            case .signatureMismatch: String(localized: "签名与已安装版本不符，已拒绝更新")
            case .digestMismatch: String(localized: "插件包的 SHA-256 与插件源给出的不一致")
            case .download(let message): String(localized: "下载失败：\(message)")
            case .notFound: String(localized: "没有找到这个插件")
            }
        }
    }

    /// Isolated from `PluginManager` so plugin warning/error log writes never
    /// invalidate player chrome menus that observe `lyricProviders`.
    @MainActor
    final class LogStore: ObservableObject {
        static let shared = LogStore()
        @Published fileprivate(set) var entriesByPlugin: [String: [LogEntry]] = [:]
    }

    @Published private(set) var plugins: [InstalledPlugin] = []
    @Published private(set) var states: [String: PluginSourceState] = [:]
    @Published private(set) var statuses: [String: Status] = [:]
    var logs: [String: [LogEntry]] { LogStore.shared.entriesByPlugin }
    @Published private(set) var indexes: [PluginIndex] = []
    @Published private(set) var updates: [String: PluginIndex.Entry] = [:]
    /// Active plugin sources (`enabled` or `matchOnly`) that provide `lyrics@1`.
    @Published private(set) var lyricProviders: [MusicProvider] = []
    /// Plugins that were starting when the app last quit unexpectedly:
    /// skipped until the user starts them again.
    @Published private(set) var crashedPlugins: Set<String> = []

    private var runtimes: [String: PluginRuntime] = [:]
    private var platforms: [String: ScriptPlatform] = [:]
    /// Stream sources of source-only plugins, by source id.
    private var foreignSources: [String: ScriptAudioSource] = [:]
    private var bootstrapTask: Task<Void, Never>?
    private var isBootstrapped = false

    /// Synced plugins waiting for the user's one confirmation: id → digest.
    @Published private(set) var awaitingApproval: [String: String] =
        UserDefaults.standard.dictionary(forKey: awaitingKey) as? [String: String] ?? [:]

    private static let registryFile = "registry.json"
    private static let awaitingKey = "plugins.awaitingApproval"
    private static let trustsSyncedKey = "plugins.trustsSynced"
    private static let startingKey = "plugins.startingPlugin"

    private struct Registry: Codable {
        var plugins: [InstalledPlugin] = []
        var states: [String: PluginSourceState] = [:]
        var indexes: [PluginIndex] = []
    }

    private init() {}

    // MARK: - Lifecycle

    /// Reads the registry and starts every approved plugin with a source in
    /// use, before accounts restore (`AccountStore.bootstrap`), so a saved
    /// login on a plugin platform finds its platform. Runs once.
    func bootstrap() async {
        if let bootstrapTask { return await bootstrapTask.value }
        let task = Task { @MainActor in
            PluginInterface.shared.install()
            load()
            #if DEBUG
            loadDevelopmentPlugins()
            #endif
            publishSourceNames()
            let crashed = Set(UserDefaults.standard.stringArray(forKey: Self.startingKey) ?? [])
            if !crashed.isEmpty {
                crashedPlugins = crashed
                UserDefaults.standard.removeObject(forKey: Self.startingKey)
                Self.log.error("plugins=\(crashed.sorted().joined(separator: ","), privacy: .public) were starting when the app quit; skipped")
                RunLog.warning(.plugin, "上次启动插件时应用意外退出，已暂停：\(crashed.sorted().joined(separator: "、"))")
            }
            let starts = plugins.filter { $0.isApproved && !crashed.contains($0.id) && isInUse($0) }.compactMap { start($0.id) }
            for start in starts { await start.value }
            isBootstrapped = true
        }
        bootstrapTask = task
        await task.value
    }

    private func load() {
        let url = PluginDirectories.packages.appendingPathComponent(Self.registryFile)
        guard let data = try? Data(contentsOf: url), let registry = try? JSONDecoder().decode(Registry.self, from: data) else { return }
        plugins = registry.plugins.filter { FileManager.default.fileExists(atPath: PluginDirectories.package($0.id).path) }
        states = registry.states
        indexes = registry.indexes
    }

    private func save() {
        publishSourceNames()
        let registry = Registry(plugins: plugins.filter { !$0.isDevelopment }, states: states, indexes: indexes)
        guard let data = try? JSONEncoder().encode(registry) else { return }
        try? data.write(to: PluginDirectories.packages.appendingPathComponent(Self.registryFile), options: .atomic)
    }

    func plugin(_ id: String) -> InstalledPlugin? { plugins.first { $0.id == id } }

    func state(of source: String) -> PluginSourceState { states[source] ?? .disabled }

    func status(of plugin: String) -> Status { statuses[plugin] ?? .stopped }

    private func isInUse(_ plugin: InstalledPlugin) -> Bool {
        plugin.manifest.sources.contains { state(of: $0.id) != .disabled }
    }

    /// The plugin that serves a source id, if one is installed.
    func owner(ofSource source: String) -> InstalledPlugin? {
        plugins.first { $0.manifest.sources.contains { $0.id == source } }
    }

    /// The running runtime for a source id (enabled or matchOnly), if available.
    func runtime(forSource sourceID: String) -> PluginRuntime? {
        guard state(of: sourceID) != .disabled,
              let plugin = owner(ofSource: sourceID),
              let runtime = runtimes[plugin.id],
              runtime.sourceRegistrations[sourceID] != nil else { return nil }
        return runtime
    }

    /// Whether an active plugin (`enabled` or `matchOnly`) can fetch lyrics for `provider`.
    func canFetchLyrics(provider: MusicProvider) -> Bool {
        runtime(forSource: provider.rawValue)?
            .sourceRegistrations[provider.rawValue]?
            .has("lyrics@1", "getLyrics") == true
    }

    /// Whether an active plugin (`enabled` or `matchOnly`) can search songs for `provider`.
    func canSearchSongs(provider: MusicProvider) -> Bool {
        runtime(forSource: provider.rawValue)?
            .sourceRegistrations[provider.rawValue]?
            .has("search@1", "searchSongs") == true
    }

    /// Searches a platform via its installed plugin (enabled or matchOnly).
    func searchSongs(provider: MusicProvider, keyword: String, limit: Int = 10) async throws -> [ProviderSong] {
        guard let runtime = runtime(forSource: provider.rawValue),
              runtime.sourceRegistrations[provider.rawValue]?.has("search@1", "searchSongs") == true else { return [] }
        let value = try await runtime.invoke(source: provider.rawValue, capability: "search@1", member: "searchSongs",
                                             [.string(keyword), .number(Double(limit)), .number(0)])
        return PluginModels.songs(value, provider: provider)
    }

    /// Fetches lyrics for a song via its installed plugin (enabled or matchOnly).
    func lyrics(provider: MusicProvider, song: ProviderSong) async throws -> LyricResponse? {
        guard let runtime = runtime(forSource: provider.rawValue),
              runtime.sourceRegistrations[provider.rawValue]?.has("lyrics@1", "getLyrics") == true else { return nil }
        let value = try await runtime.invoke(source: provider.rawValue, capability: "lyrics@1", member: "getLyrics",
                                             [PluginModels.json(song)])
        return try PluginModels.lyrics(value)
    }

    /// Recomputes `lyricProviders` whenever plugins start, stop, register, or change state.
    private func refreshLyricProviders() {
        var candidates: [MusicProvider] = []
        var seen = Set<MusicProvider>()
        for plugin in plugins {
            guard let runtime = runtimes[plugin.id] else { continue }
            for source in plugin.manifest.sources {
                guard state(of: source.id) != .disabled,
                      runtime.sourceRegistrations[source.id]?.has("lyrics@1", "getLyrics") == true,
                      let provider = MusicProvider(rawValue: source.id),
                      seen.insert(provider).inserted else { continue }
                candidates.append(provider)
            }
        }
        let legacyOrder = MusicProvider.legacy
        let preferredOrder = PlatformRegistry.providers
        candidates.sort { lhs, rhs in
            let lEnabled = preferredOrder.firstIndex(of: lhs)
            let rEnabled = preferredOrder.firstIndex(of: rhs)
            if lEnabled != rEnabled {
                return (lEnabled ?? Int.max) < (rEnabled ?? Int.max)
            }
            let lLegacy = legacyOrder.firstIndex(of: lhs)
            let rLegacy = legacyOrder.firstIndex(of: rhs)
            if lLegacy != rLegacy {
                return (lLegacy ?? Int.max) < (rLegacy ?? Int.max)
            }
            return lhs.rawValue < rhs.rawValue
        }
        guard candidates != lyricProviders else { return }
        lyricProviders = candidates
        Task { await LyricsSelectionCache.shared.clear() }
    }

    // MARK: - Running

    @discardableResult
    func start(_ id: String) -> Task<Void, Never>? {
        guard let plugin = plugin(id), plugin.isApproved, runtimes[id] == nil else { return nil }
        let directory = plugin.isDevelopment ? developmentDirectory(of: plugin) : PluginDirectories.package(id)
        let runtime = PluginRuntime(manifest: plugin.manifest, directory: directory, dataDirectory: PluginDirectories.data(id),
                                    legacyKeys: plugin.legacyKeys)
        runtime.onRegistration = { [weak self] source, registration in
            Task { @MainActor in self?.registered(source, registration, plugin: id) }
        }
        runtime.onLog = { [weak self] level, message in
            Task { @MainActor in self?.record(id, level, message) }
        }
        runtimes[id] = runtime
        statuses[id] = .starting
        crashedPlugins.remove(id)
        Self.markStarting(id, true)
        return Task {
            do {
                try await runtime.start()
                Self.markStarting(id, false)
                guard runtimes[id] === runtime else { return }
                statuses[id] = .running
                // Registrations made during activation arrive before this.
                for (source, registration) in runtime.sourceRegistrations { registered(source, registration, plugin: id) }
            } catch {
                Self.markStarting(id, false)
                let message = (error as? PluginError)?.message ?? error.localizedDescription
                record(id, "error", message)
                stop(id)
                statuses[id] = .failed(message)
            }
        }
    }

    private static func markStarting(_ id: String, _ starting: Bool) {
        var ids = Set(UserDefaults.standard.stringArray(forKey: startingKey) ?? [])
        if starting { ids.insert(id) } else { ids.remove(id) }
        UserDefaults.standard.set(ids.sorted(), forKey: startingKey)
    }

    func stop(_ id: String) {
        guard let runtime = runtimes.removeValue(forKey: id) else { return }
        for source in runtime.manifest.sources {
            if platforms.removeValue(forKey: source.id) != nil, let provider = MusicProvider(rawValue: source.id) {
                PlatformRegistry.unregister(provider)
            }
            foreignSources[source.id] = nil
        }
        runtime.stop()
        statuses[id] = .stopped
        refreshLyricProviders()
    }

    func restart(_ id: String) {
        stop(id)
        start(id)
    }

    private func registered(_ source: String, _ registration: PluginSourceRegistration, plugin id: String) {
        guard let runtime = runtimes[id], let manifestSource = runtime.manifest.sources.first(where: { $0.id == source }),
              let provider = MusicProvider(rawValue: source) else { return }
        let foreign = registration.value("playback.audio@1", "foreignSongs")?.bool == true
        let isSourceOnly = registration.capabilities.keys.allSatisfy { $0 == "playback.audio@1" || $0 == "lyrics@1" || $0.hasPrefix("x.") }
        if foreign || isSourceOnly {
            foreignSources[source] = ScriptAudioSource(runtime: runtime, sourceID: source, mode: .foreign)
        } else if state(of: source) == .matchOnly, registration.has("search@1", "searchSongs"),
                  registration.has("playback.audio@1", "getAudioSource") {
            // Not shown as a platform: it only finds and plays other platforms' songs.
            foreignSources[source] = ScriptAudioSource(runtime: runtime, sourceID: source, mode: .platform)
        } else {
            foreignSources[source] = nil
        }
        if isSourceOnly {
            refreshLyricProviders()
            return
        }
        if let existing = platforms[source], existing.runtime === runtime {
            existing.update(registration)
        } else {
            platforms[source] = ScriptPlatform(runtime: runtime, source: manifestSource, registration: registration)
        }
        if state(of: source) == .enabled, let platform = platforms[source] {
            let arriving = !(PlatformRegistry.platform(for: provider) === platform)
            PlatformRegistry.register(platform)
            if arriving {
                MusicAccountManager.shared.restoreSession(onArrivalOf: provider)
                // Enabled later, while its account is the base one: load it now.
                if isBootstrapped, AccountStore.shared.provider == provider {
                    Task { await AccountStore.shared.changeProvider(provider) }
                } else if isBootstrapped, !AccountStore.shared.hasAuthCookie {
                    // Its account may have been saved before it (sync, import).
                    Task { await AggregateMode.shared.adoptBase() }
                }
            }
        } else if platforms[source] != nil {
            PlatformRegistry.unregister(provider)
        }
        refreshLyricProviders()
    }

    private func record(_ id: String, _ level: String, _ message: String) {
        var entries = LogStore.shared.entriesByPlugin[id] ?? []
        entries.append(LogEntry(date: Date(), level: level, message: String(message.prefix(2000))))
        if entries.count > 100 { entries.removeFirst(entries.count - 100) }
        LogStore.shared.entriesByPlugin[id] = entries
        let name = plugin(id)?.manifest.name.localized ?? id
        switch level {
        case "error": RunLog.error(.plugin, "\(name)：\(message.prefix(500))")
        case "warn": RunLog.warning(.plugin, "\(name)：\(message.prefix(500))")
        default: break
        }
    }

    /// Stream sources of every source-only plugin in use, for `AudioSourceResolver`.
    var foreignAudioSources: [any AudioSource] {
        foreignSources.filter { state(of: $0.key) != .disabled }.sorted { $0.key < $1.key }.map(\.value)
    }

    private func publishSourceNames() {
        var names: [String: String] = [:]
        for plugin in plugins {
            for source in plugin.manifest.sources { names[source.id] = source.name.localized }
        }
        PluginSourceDirectory.names = names
    }

    // MARK: - States

    func setState(_ state: PluginSourceState, for source: String) {
        guard let plugin = owner(ofSource: source) else { return }
        states[source] = state
        save()
        if state == .disabled, !isInUse(plugin) {
            stop(plugin.id)
            return
        }
        guard plugin.isApproved else { return }
        if runtimes[plugin.id] == nil {
            start(plugin.id)
        } else if let runtime = runtimes[plugin.id], let registration = runtime.sourceRegistrations[source] {
            if state != .enabled, let provider = MusicProvider(rawValue: source), platforms[source] != nil {
                PlatformRegistry.unregister(provider)
            }
            registered(source, registration, plugin: plugin.id)
        }
    }

    /// The user confirmed the plugin's platforms, permissions and hosts for
    /// this exact package; `legacy` lists the old platforms whose saved login
    /// it may take over.
    func approve(_ id: String, legacy: [String]) {
        guard let index = plugins.firstIndex(where: { $0.id == id }) else { return }
        plugins[index].approvedDigest = plugins[index].digest
        setAwaitingApproval(id, nil)
        plugins[index].legacyGrants = legacy.filter { plugins[index].manifest.legacy?[$0] != nil }
        for source in plugins[index].manifest.sources where states[source.id] == nil || states[source.id] == .disabled {
            states[source.id] = .enabled
        }
        save()
        restart(id)
    }

    // MARK: - Installing

    /// Unpacks and checks a `.codaplugin` without installing it.
    nonisolated func stage(_ data: Data, origin: InstalledPlugin.Origin, expectedSHA256: String? = nil) async throws -> StagedPlugin {
        if let expectedSHA256, !expectedSHA256.isEmpty {
            guard Data(SHA256.hash(data: data)).hexString == expectedSHA256.lowercased() else { throw InstallError.digestMismatch }
        }
        let directory = PluginDirectories.staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try PluginArchive.extract(data, to: directory)
            return try await stage(directory: directory, origin: origin)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    nonisolated func stage(directory: URL, origin: InstalledPlugin.Origin) async throws -> StagedPlugin {
        let manifestData = try Data(contentsOf: directory.appendingPathComponent("plugin.json"))
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: manifestData)
        try manifest.validate()
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(manifest.main).path) else {
            throw InstallError.missingMain
        }
        let digest = try PluginArchive.digest(of: directory)
        let signature = PluginArchive.signature(in: directory).flatMap { $0.verifies(digest: digest) ? $0 : nil }
        return try await MainActor.run {
            for source in manifest.sources {
                if let other = owner(ofSource: source.id), other.id != manifest.id { throw InstallError.sourceTaken(source.id, by: other.id) }
            }
            let replacing = plugin(manifest.id)
            if let pinned = replacing?.pinnedKey, signature?.publicKey != pinned { throw InstallError.signatureMismatch }
            return StagedPlugin(manifest: manifest, directory: directory, digest: digest, origin: origin,
                                signature: signature, replacing: replacing)
        }
    }

    /// Moves a staged plugin into place. New plugins start disabled; an
    /// update of a running plugin keeps running only if its content is unchanged.
    @discardableResult
    func install(_ staged: StagedPlugin) throws -> InstalledPlugin {
        let id = staged.manifest.id
        stop(id)
        let target = PluginDirectories.package(id)
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: target.path) {
            _ = try fileManager.replaceItemAt(target, withItemAt: staged.directory)
        } else {
            try fileManager.moveItem(at: staged.directory, to: target)
        }
        var installed = InstalledPlugin(manifest: staged.manifest, digest: staged.digest, origin: staged.origin, installedAt: Date(),
                                        pinnedKey: staged.replacing?.pinnedKey ?? staged.signature?.publicKey,
                                        approvedDigest: staged.replacing?.approvedDigest, legacyGrants: staged.replacing?.legacyGrants ?? [],
                                        signedBy: staged.signature?.publicKey)
        if !installed.isApproved { installed.approvedDigest = staged.replacing?.approvedDigest }
        plugins.removeAll { $0.id == id }
        plugins.append(installed)
        plugins.sort { $0.manifest.name.localized.localizedStandardCompare($1.manifest.name.localized) == .orderedAscending }
        updates[id] = nil
        save()
        if installed.isApproved, isInUse(installed) { start(id) }
        return installed
    }

    func discard(_ staged: StagedPlugin) {
        try? FileManager.default.removeItem(at: staged.directory)
    }

    func stage(fileAt url: URL) async throws -> StagedPlugin {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
        if values.isDirectory == true {
            let directory = PluginDirectories.staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: PluginDirectories.staging, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: directory)
            do {
                return try await stage(directory: directory, origin: .file(url.lastPathComponent))
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }
        guard (values.fileSize ?? 0) <= PluginArchive.sizeLimit else { throw PluginArchive.Failure.tooLarge }
        return try await stage(try Data(contentsOf: url), origin: .file(url.lastPathComponent))
    }

    func stage(remote address: String, expectedSHA256: String? = nil, index: String? = nil) async throws -> StagedPlugin {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme == "https" else {
            throw InstallError.download(String(localized: "只支持 https 地址"))
        }
        let data = try await Self.download(url)
        let origin: InstalledPlugin.Origin = index.map { .index(index: $0, url: address) } ?? .url(address)
        return try await stage(data, origin: origin, expectedSHA256: expectedSHA256)
    }

    private nonisolated static func download(_ url: URL) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw InstallError.download("HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        guard data.count <= PluginArchive.sizeLimit else { throw PluginArchive.Failure.tooLarge }
        return data
    }

    /// `synced`: another device uninstalled it, so this one has nothing to tell.
    func uninstall(_ id: String, synced: Bool = false) {
        stop(id)
        guard let plugin = plugin(id) else { return }
        if !synced, !plugin.isDevelopment { SyncService.shared.recordRemoval(id, from: .plugins) }
        setAwaitingApproval(id, nil)
        for source in plugin.manifest.sources { states[source.id] = nil }
        plugins.removeAll { $0.id == id }
        if !plugin.isDevelopment { try? FileManager.default.removeItem(at: PluginDirectories.package(id)) }
        clearData(id, restarting: false)
        LogStore.shared.entriesByPlugin[id] = nil
        statuses[id] = nil
        save()
    }

    /// Clears the plugin's storage, cookies and keychain slots. Old platform
    /// keychain items are never removed here.
    func clearData(_ id: String, restarting: Bool = true) {
        let running = runtimes[id] != nil
        stop(id)
        if let plugin = plugin(id) {
            PluginSecrets(pluginID: id, slots: plugin.manifest.secrets ?? [], legacyKeys: []).clear()
        }
        try? FileManager.default.removeItem(at: PluginDirectories.data.appendingPathComponent(id, isDirectory: true))
        if restarting, running { start(id) }
    }

    // MARK: - Plugin indexes and updates

    func addIndex(_ address: String) async throws {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme == "https" else {
            throw InstallError.download(String(localized: "只支持 https 地址"))
        }
        let index = try await Self.fetchIndex(url)
        indexes.removeAll { $0.url == index.url }
        indexes.append(index)
        save()
        refreshUpdates()
    }

    func removeIndex(_ url: String, synced: Bool = false) {
        if !synced { SyncService.shared.recordRemoval(SyncedPlugin.indexID(url), from: .plugins) }
        indexes.removeAll { $0.url == url }
        save()
        refreshUpdates()
    }

    func refreshIndexes() async {
        for index in indexes {
            guard let url = URL(string: index.url), let fresh = try? await Self.fetchIndex(url) else { continue }
            if let position = indexes.firstIndex(where: { $0.url == index.url }) { indexes[position] = fresh }
        }
        save()
        refreshUpdates()
    }

    private nonisolated static func fetchIndex(_ url: URL) async throws -> PluginIndex {
        struct Document: Decodable {
            var name: String?
            var plugins: [PluginIndex.Entry]
        }
        let data = try await download(url)
        let document = try JSONDecoder().decode(Document.self, from: data)
        return PluginIndex(url: url.absoluteString, name: document.name ?? url.host ?? url.absoluteString,
                           entries: document.plugins, fetchedAt: Date())
    }

    /// Newer versions offered by an index or `updateURL`, by plugin id.
    func refreshUpdates() {
        var found: [String: PluginIndex.Entry] = [:]
        for plugin in plugins where !plugin.isDevelopment {
            let installed = SemanticVersion(plugin.manifest.version)
            for index in indexes {
                guard let entry = index.entries.first(where: { $0.id == plugin.id }),
                      let offered = SemanticVersion(entry.version), let installed, offered > installed else { continue }
                if let current = found[plugin.id], let currentVersion = SemanticVersion(current.version), currentVersion >= offered { continue }
                found[plugin.id] = entry
            }
        }
        updates = found
    }

    /// Checks each plugin's own `updateURL` (`{ version, url, sha256 }`).
    func checkUpdateURLs() async {
        struct Offer: Decodable { var version: String; var url: String; var sha256: String? }
        for plugin in plugins where !plugin.isDevelopment && updates[plugin.id] == nil {
            guard let address = plugin.manifest.updateURL, let url = URL(string: address), url.scheme == "https",
                  let data = try? await Self.download(url), let offer = try? JSONDecoder().decode(Offer.self, from: data),
                  let offered = SemanticVersion(offer.version), let installed = SemanticVersion(plugin.manifest.version),
                  offered > installed else { continue }
            updates[plugin.id] = .init(id: plugin.id, name: plugin.manifest.name.localized, version: offer.version,
                                       url: offer.url, sha256: offer.sha256)
        }
    }

    // MARK: - Sync

    /// Installed plugins and added indexes, as offered to the user's other
    /// devices. A plugin still waiting for confirmation here counts as
    /// approved: that it waits is no edit the other devices should follow.
    var syncedPlugins: [String: SyncedPlugin] {
        var items: [String: SyncedPlugin] = [:]
        for plugin in plugins where !plugin.isDevelopment {
            let own = plugin.manifest.sources.compactMap { source in states[source.id].map { (source.id, $0) } }
            items[plugin.id] = SyncedPlugin(package: .init(
                version: plugin.manifest.version, digest: plugin.digest, origin: plugin.origin,
                approved: plugin.isApproved || awaitingApproval[plugin.id] == plugin.digest,
                states: Dictionary(uniqueKeysWithValues: own)))
        }
        for index in indexes { items[SyncedPlugin.indexID(index.url)] = SyncedPlugin(index: index.url) }
        return items
    }

    func packageFiles(of id: String, digest: String) throws -> [String: Data]? {
        guard let plugin = plugin(id), !plugin.isDevelopment, plugin.digest == digest else { return nil }
        return try PluginArchive.files(in: PluginDirectories.package(id))
    }

    /// Takes over a plugin or an index from another device. `package` fetches
    /// the files of a digest; they must hash to it and pass the same checks as
    /// any other installation, the pinned author key included.
    func applySynced(_ id: String, _ value: SyncedPlugin,
                     package: (String) async throws -> [String: Data]) async throws -> SyncOutcome {
        if let address = value.index {
            guard id == SyncedPlugin.indexID(address), let url = URL(string: address), url.scheme == "https" else { return .rejected }
            guard !indexes.contains(where: { $0.url == address }) else { return .applied }
            indexes.append(PluginIndex(url: address, name: url.host ?? address, entries: []))
            save()
            Task { await refreshIndexes() }
            return .applied
        }
        guard let offered = value.package, PluginManifest.isValidID(id) else { return .rejected }
        if let local = plugin(id), local.isDevelopment { return .rejected }
        if plugin(id)?.digest != offered.digest {
            let files = try await package(offered.digest)
            let directory = PluginDirectories.staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let staged: StagedPlugin
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try PluginArchive.write(files, to: directory)
                staged = try await stage(directory: directory, origin: offered.origin)
                guard staged.manifest.id == id, staged.digest == offered.digest else { throw SyncError.invalidRecord }
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
            try install(staged)
            RunLog.info(.sync, "已安装其他设备同步的插件 \(staged.manifest.name.localized) \(staged.manifest.version)")
        }
        guard let position = plugins.firstIndex(where: { $0.id == id }) else { return .rejected }
        for source in plugins[position].manifest.sources {
            if let state = offered.states[source.id] { states[source.id] = state }
        }
        if offered.approved, !plugins[position].isApproved {
            if UserDefaults.standard.bool(forKey: Self.trustsSyncedKey) { plugins[position].approvedDigest = offered.digest }
            else { setAwaitingApproval(id, offered.digest) }
        }
        save()
        stop(id)
        if plugins[position].isApproved, isInUse(plugins[position]) { start(id) }
        return .applied
    }

    func removeSynced(_ id: String) -> SyncOutcome {
        if let index = indexes.first(where: { SyncedPlugin.indexID($0.url) == id }) {
            removeIndex(index.url, synced: true)
        } else if let plugin = plugin(id) {
            guard !plugin.isDevelopment else { return .rejected }
            RunLog.info(.sync, "其他设备已卸载插件 \(plugin.manifest.name.localized)，本机同步卸载")
            uninstall(id, synced: true)
        }
        return .applied
    }

    /// Synced plugins the user has not confirmed on this device.
    var pluginsAwaitingApproval: [InstalledPlugin] {
        plugins.filter { !$0.isApproved && awaitingApproval[$0.id] == $0.digest }
    }

    /// The user's one confirmation: enables the waiting plugins, and from now
    /// on whatever they enable on another device.
    func approveSyncedPlugins() {
        UserDefaults.standard.set(true, forKey: Self.trustsSyncedKey)
        let waiting = pluginsAwaitingApproval.map(\.id)
        for id in waiting {
            guard let position = plugins.firstIndex(where: { $0.id == id }) else { continue }
            plugins[position].approvedDigest = plugins[position].digest
            setAwaitingApproval(id, nil)
        }
        save()
        for id in waiting { if let plugin = plugin(id), isInUse(plugin) { restart(id) } }
        RunLog.info(.plugin, "已启用 \(waiting.count) 个同步的插件")
    }

    private func setAwaitingApproval(_ id: String, _ digest: String?) {
        guard awaitingApproval[id] != digest else { return }
        awaitingApproval[id] = digest
        UserDefaults.standard.set(awaitingApproval, forKey: Self.awaitingKey)
    }

    // MARK: - Development plugins

    #if DEBUG
    /// DEBUG builds load every plugin folder under `CODA_PLUGIN_DEV_DIR`
    /// directly, approved and enabled, so scripts can be edited without packaging.
    private func loadDevelopmentPlugins() {
        guard let path = ProcessInfo.processInfo.environment["CODA_PLUGIN_DEV_DIR"], !path.isEmpty else { return }
        let root = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for folder in folders + [root] {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("plugin.json")),
                  let manifest = try? JSONDecoder().decode(PluginManifest.self, from: data) else { continue }
            do { try manifest.validate() } catch {
                Self.log.error("dev plugin \(folder.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                continue
            }
            plugins.removeAll { $0.id == manifest.id }
            let digest = (try? PluginArchive.digest(of: folder)) ?? UUID().uuidString
            plugins.append(InstalledPlugin(manifest: manifest, digest: digest, origin: .development(folder.path), installedAt: Date(),
                                           approvedDigest: digest, legacyGrants: Array((manifest.legacy ?? [:]).keys)))
            for source in manifest.sources where states[source.id] == nil { states[source.id] = .enabled }
        }
    }
    #endif

    private func developmentDirectory(of plugin: InstalledPlugin) -> URL {
        if case .development(let path) = plugin.origin { return URL(fileURLWithPath: path, isDirectory: true) }
        return PluginDirectories.package(plugin.id)
    }
}

/// Names of every installed plugin source, readable off the main actor.
enum PluginSourceDirectory {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var storage: [String: String] = [:]

    static var names: [String: String] {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }

    static func name(_ id: String) -> String? { names[id] }
}

import Foundation
import os.log

/// One imported LX Music custom-source script.
struct CustomSource: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var summary: String
    var version: String
    var author: String
    var homepage: String
    var script: String
    /// Where an online import came from, for re-downloading.
    var sourceURL: String?
    var isEnabled: Bool
    var importedAt: Date
    /// Platforms and tiers from the last successful load, shown before loading again.
    var capabilities: [String: [String]]?

    var info: [String: String] {
        ["name": name, "description": summary, "version": version, "author": author,
         "homepage": homepage, "rawScript": script]
    }
}

/// The user's imported audio sources: stored in Application Support, tried in
/// list order before the built-in platforms. Scripts are evaluated only when a
/// track needs them or the settings page is open.
@MainActor
public final class CustomSourceStore: ObservableObject {
    public static let shared = CustomSourceStore()

    enum Status: Equatable {
        case idle
        case loading
        case ready
        case failed(String)
    }

    enum Latency: Equatable {
        case measuring
        case measured(milliseconds: Int)
        case failed(String)
    }

    enum ImportError: LocalizedError {
        case empty, tooLarge, notScript, invalidURL, download(Int, detail: String = "")

        var errorDescription: String? {
            switch self {
            case .empty: return String(localized: "文件为空")
            case .tooLarge: return String(localized: "脚本超过 5 MB")
            case .notScript: return String(localized: "不是有效的音源脚本")
            case .invalidURL: return String(localized: "请输入 http 或 https 链接")
            case .download(let status, let detail):
                return detail.isEmpty ? String(localized: "下载失败（HTTP \(status)）") : detail
            }
        }
    }

    static let maximumScriptSize = 5 * 1024 * 1024
    private static let log = Logger(subsystem: "wow.caicai.coda", category: "custom-source")

    @Published private(set) var sources: [CustomSource] = []
    @Published private(set) var statuses: [String: Status] = [:]
    @Published private(set) var updateNotices: [String: LXScriptRuntime.UpdateNotice] = [:]

    /// Last latency check of each loaded script; not stored.
    @Published private(set) var latencies: [String: Latency] = [:]

    private var measurements: [String: Task<Void, Never>] = [:]
    private var runtimes: [String: LXScriptRuntime] = [:]
    /// Finishes only once the runtime is registered, so every waiter can use it.
    private var loading: [String: (token: UUID, task: Task<LXScriptRuntime.Capabilities, Error>)] = [:]
    private let fileURL: URL

    // MARK: - GitHub 音源仓库订阅

    /// 已订阅的 GitHub 音源仓库链接；每次更新会把仓库里全部 `.js` 文件作为音源导入。
    @Published var subscribedGitHubRepoURLs: [String] = [] {
        didSet {
            UserDefaults.standard.set(subscribedGitHubRepoURLs, forKey: Keys.subscribedRepos)
        }
    }

    /// 已订阅且启用自动更新的 GitHub 音源仓库链接；只有开启的仓库才会在更新时拉取。
    @Published var enabledGitHubRepoURLs: Set<String> = [] {
        didSet {
            UserDefaults.standard.set(Array(enabledGitHubRepoURLs), forKey: Keys.enabledRepos)
        }
    }

    /// 最后一次更新的结果提示，供设置页展示。
    @Published var lastUpdateResult: String?

    /// 上次更新的时间；存在 UserDefaults 里，用来保证每天只自动更新一次。
    @Published var lastUpdateDate: Date? {
        didSet {
            if let lastUpdateDate {
                UserDefaults.standard.set(lastUpdateDate, forKey: Keys.lastUpdateDate)
            } else {
                UserDefaults.standard.removeObject(forKey: Keys.lastUpdateDate)
            }
        }
    }

    private enum Keys {
        static let subscribedRepos = "CodaCustomSourceSubscribedGitHubRepoURLs"
        static let enabledRepos = "CodaCustomSourceEnabledGitHubRepoURLs"
        static let lastUpdateDate = "CodaCustomSourceLastUpdateDate"
    }

    init(fileURL: URL = CodaDirectories.applicationSupport("CustomSources").appendingPathComponent("sources.json")) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let stored = try? JSONDecoder().decode([CustomSource].self, from: data) {
            sources = Self.enabledFirst(stored)
        }
        subscribedGitHubRepoURLs = UserDefaults.standard.stringArray(forKey: Keys.subscribedRepos) ?? []
        enabledGitHubRepoURLs = Set(UserDefaults.standard.stringArray(forKey: Keys.enabledRepos) ?? [])
        lastUpdateDate = UserDefaults.standard.object(forKey: Keys.lastUpdateDate) as? Date
    }

    /// Enabled sources first, each group keeping its relative order.
    private static func enabledFirst(_ sources: [CustomSource]) -> [CustomSource] {
        sources.filter(\.isEnabled) + sources.filter { !$0.isEnabled }
    }

    var enabledSources: [CustomSource] { sources.filter(\.isEnabled) }
    var hasEnabledSources: Bool { sources.contains(where: \.isEnabled) }

    // MARK: - 自动更新

    /// 启动时调用：距上次更新超过 24 小时就把所有已启用的订阅重新拉取一遍。
    public func checkAndUpdateOnLaunch() {
        let shouldUpdate: Bool
        if let lastUpdateDate, let nextDay = Calendar.current.date(byAdding: .day, value: 1, to: lastUpdateDate) {
            shouldUpdate = Date() >= nextDay
        } else {
            shouldUpdate = true  // 从未更新过
        }
        guard shouldUpdate else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.updateAllSubscriptions()
            self.lastUpdateDate = Date()
        }
    }

    /// 「立即更新音源」：手动触发一次完整更新。
    func updateNow() async {
        await updateAllSubscriptions()
        lastUpdateDate = Date()
    }

    /// 重新下载所有带 `sourceURL` 的已启用音源，按名字原地替换并保留启用状态。
    func updateAllEnabledSources() async {
        // 由仓库订阅负责的文件跳过，避免和仓库更新同时下载同一个脚本。
        let targets = enabledSources.filter { source in
            guard let address = source.sourceURL, !address.isEmpty else { return false }
            return !isCoveredByRepoSubscription(address)
        }
        for source in targets {
            guard let urlString = source.sourceURL else { continue }
            do {
                let updated = try await importOnline(urlString)
                Self.log.info("Auto-update custom source succeeded: \(updated.name, privacy: .public)")
            } catch {
                Self.log.error("Auto-update custom source failed \(source.name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// 这个 raw 文件是否已经由某个启用的仓库订阅负责更新。
    private func isCoveredByRepoSubscription(_ rawURLString: String) -> Bool {
        guard let url = URL(string: rawURLString),
              url.host?.lowercased() == "raw.githubusercontent.com" else { return false }
        let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        guard parts.count >= 2 else { return false }
        let repository = "https://github.com/\(parts[0])/\(parts[1])".lowercased()
        return enabledGitHubRepoURLs.contains { $0.lowercased().hasPrefix(repository) }
    }

    /// 同时更新「按链接导入的音源」和「已订阅的 GitHub 仓库」。
    func updateAllSubscriptions() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.updateAllEnabledSources() }
            group.addTask { await self.updateGitHubRepoSubscriptions() }
        }
    }

    // MARK: - GitHub 仓库订阅

    /// 订阅/取消订阅一个仓库；取消时同时关掉它的自动更新。
    func toggleRepoSubscription(_ url: String) {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let index = subscribedGitHubRepoURLs.firstIndex(of: trimmed) {
            subscribedGitHubRepoURLs.remove(at: index)
            enabledGitHubRepoURLs.remove(trimmed)
            RunLog.info(.source, "取消订阅 GitHub 音源仓库 \(trimmed)")
        } else {
            subscribedGitHubRepoURLs.append(trimmed)
            enabledGitHubRepoURLs.insert(trimmed)
            RunLog.info(.source, "订阅 GitHub 音源仓库 \(trimmed)")
        }
    }

    func isRepoSubscribed(_ url: String) -> Bool {
        subscribedGitHubRepoURLs.contains(url)
    }

    /// 某个仓库是否参与自动更新。
    func isRepoEnabled(_ url: String) -> Bool {
        enabledGitHubRepoURLs.contains(url)
    }

    func setRepoEnabled(_ url: String, enabled: Bool) {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if enabled {
            enabledGitHubRepoURLs.insert(trimmed)
        } else {
            enabledGitHubRepoURLs.remove(trimmed)
        }
    }

    /// 拉取所有「已订阅且启用」的仓库，把里面全部 `.js` 脚本导入为音源。
    func updateGitHubRepoSubscriptions() async {
        guard !enabledGitHubRepoURLs.isEmpty else { return }
        let urls = subscribedGitHubRepoURLs.filter { enabledGitHubRepoURLs.contains($0) }
        guard !urls.isEmpty else { return }
        var totalImported = 0
        var details: [String] = []
        for url in urls {
            do {
                let result = try await importGitHubRepo(url)
                totalImported += result.count
                details.append(contentsOf: result.details)
            } catch {
                // 403 是 GitHub API 的速率限制，换分支也没用，直接停下。
                if let importError = error as? ImportError, case .download(403, _) = importError {
                    details.append("\(url)：\(error.localizedDescription)")
                    break
                }
                details.append("\(url)：\(error.localizedDescription)")
            }
        }
        let summary = String(localized: "导入完成：共 \(totalImported) 个音源")
        lastUpdateResult = details.isEmpty ? summary : summary + "\n" + details.joined(separator: "; ")
        RunLog.info(.source, "GitHub 音源仓库更新完成：\(totalImported) 个音源")
    }

    // MARK: - Import

    /// Imports a script file; an existing source with the same name is replaced.
    @discardableResult
    func importScript(_ data: Data, fileName: String, sourceURL: String? = nil) async throws -> CustomSource {
        guard !data.isEmpty else { throw ImportError.empty }
        guard data.count <= Self.maximumScriptSize else { throw ImportError.tooLarge }
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else {
            throw ImportError.notScript
        }
        let source = try upsert(script: text, fallbackName: (fileName as NSString).deletingPathExtension, sourceURL: sourceURL)
        RunLog.info(.source, "导入音源 \(source.name) \(source.version)（\(sourceURL == nil ? "本地文件" : "在线链接")）")
        _ = try? await capabilities(of: source.id)
        return source
    }

    /// Adds or replaces (by name) a source without loading it.
    @discardableResult
    private func upsert(script text: String, fallbackName: String, sourceURL: String?) throws -> CustomSource {
        guard !text.isEmpty else { throw ImportError.empty }
        guard text.utf8.count <= Self.maximumScriptSize else { throw ImportError.tooLarge }
        guard text.contains("lx") else { throw ImportError.notScript }
        let header = Self.header(of: text)
        let name = header["name"].flatMap { $0.isEmpty ? nil : $0 } ?? (fallbackName.isEmpty ? String(localized: "未命名音源") : fallbackName)
        let existing = sources.firstIndex { $0.name == String(name.prefix(48)) }
        let source = CustomSource(
            id: existing.map { sources[$0].id } ?? UUID().uuidString,
            name: String(name.prefix(48)),
            summary: String((header["description"] ?? "").prefix(200)),
            version: String((header["version"] ?? "").prefix(24)),
            author: String((header["author"] ?? "").prefix(48)),
            homepage: String((header["homepage"] ?? "").prefix(200)),
            script: text,
            sourceURL: sourceURL,
            isEnabled: existing.map { sources[$0].isEnabled } ?? true,
            importedAt: Date(),
            capabilities: nil)
        if let existing {
            sources[existing] = source
        } else {
            sources.append(source)
        }
        sources = Self.enabledFirst(sources)
        unload(source.id)
        save()
        return source
    }

    func importOnline(_ address: String) async throws -> CustomSource {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw ImportError.invalidURL }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw ImportError.download(http.statusCode)
        }
        return try await importScript(data, fileName: url.lastPathComponent, sourceURL: url.absoluteString)
    }

    /// Reads `@name`, `@version` and similar tags from the leading comment block.
    nonisolated static func header(of script: String) -> [String: String] {
        guard let start = script.range(of: "/*"), let end = script.range(of: "*/", range: start.upperBound..<script.endIndex),
              script[script.startIndex..<start.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return [:] }
        var fields: [String: String] = [:]
        for line in script[start.upperBound..<end.lowerBound].split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: CharacterSet(charactersIn: "* \t!"))
            guard trimmed.hasPrefix("@") else { continue }
            let parts = trimmed.dropFirst().split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let key = parts.first, fields[String(key)] == nil else { continue }
            fields[String(key)] = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
        }
        return fields
    }

    // MARK: - Editing

    func setEnabled(_ id: String, _ enabled: Bool) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        RunLog.info(.source, "\(enabled ? "启用" : "停用")音源 \(sources[index].name)")
        sources[index].isEnabled = enabled
        sources = Self.enabledFirst(sources)
        if !enabled { unload(id) }
        save()
    }

    func remove(_ id: String) {
        if let source = sources.first(where: { $0.id == id }) { RunLog.info(.source, "删除音源 \(source.name)") }
        unload(id)
        sources.removeAll { $0.id == id }
        statuses[id] = nil
        updateNotices[id] = nil
        save()
    }

    func reload(_ id: String) async {
        if let source = sources.first(where: { $0.id == id }) { RunLog.info(.source, "重新载入音源 \(source.name)") }
        unload(id)
        _ = try? await capabilities(of: id)
    }

    /// Loads every enabled script so the settings page can show what each offers.
    func loadEnabled() async {
        await withTaskGroup(of: Void.self) { group in
            for source in enabledSources where runtimes[source.id] == nil && loading[source.id] == nil {
                group.addTask { _ = try? await self.capabilities(of: source.id) }
            }
        }
    }

    // MARK: - Latency

    var isMeasuringLatency: Bool { latencies.values.contains(.measuring) }

    /// Measures every enabled script. Only runs when the user asks: each check
    /// is a real request to the script's service.
    func measureLatencies() {
        for source in enabledSources { measureLatency(source.id) }
    }

    @discardableResult
    func measureLatency(_ id: String) -> Task<Void, Never>? {
        if let running = measurements[id] { return running }
        guard sources.contains(where: { $0.id == id && $0.isEnabled }) else { return nil }
        latencies[id] = .measuring
        let task = Task {
            let result: Latency
            do {
                let (runtime, capabilities) = try await runtime(for: id)
                result = .measured(milliseconds: try await CustomAudioSource.measureLatency(runtime: runtime, capabilities: capabilities))
            } catch {
                result = .failed(PlaybackFailure.describe(error))
            }
            // Cancelled when the script was unloaded, so the result is stale.
            guard !Task.isCancelled else { return }
            measurements[id] = nil
            latencies[id] = result
        }
        measurements[id] = task
        return task
    }

    // MARK: - Runtimes

    /// The loaded runtime and its declared platforms, loading the script on first use.
    func runtime(for id: String) async throws -> (LXScriptRuntime, LXScriptRuntime.Capabilities) {
        let capabilities = try await capabilities(of: id)
        guard let runtime = runtimes[id] else { throw LXScriptRuntime.RuntimeError.notLoaded }
        return (runtime, capabilities)
    }

    @discardableResult
    private func capabilities(of id: String) async throws -> LXScriptRuntime.Capabilities {
        if let pending = loading[id] { return try await pending.task.value }
        guard let source = sources.first(where: { $0.id == id }) else { throw LXScriptRuntime.RuntimeError.notLoaded }
        if runtimes[id] != nil { return source.capabilities ?? [:] }

        let runtime = LXScriptRuntime(name: source.name)
        runtime.onUpdateNotice = { [weak self] notice in
            Task { @MainActor in self?.updateNotices[id] = notice }
        }
        statuses[id] = .loading
        let token = UUID()
        let task = Task { try await self.load(source, into: runtime, token: token) }
        loading[id] = (token, task)
        return try await task.value
    }

    private func load(_ source: CustomSource, into runtime: LXScriptRuntime, token: UUID) async throws -> LXScriptRuntime.Capabilities {
        let id = source.id
        do {
            let capabilities = try await runtime.load(script: source.script, info: source.info)
            // A newer import, reload or removal replaced this load while it ran.
            guard loading[id]?.token == token else { throw LXScriptRuntime.RuntimeError.notLoaded }
            loading[id] = nil
            runtimes[id] = runtime
            statuses[id] = capabilities.isEmpty ? .failed(String(localized: "脚本没有声明可用的平台")) : .ready
            if capabilities.isEmpty {
                RunLog.warning(.source, "音源 \(source.name) 已加载，但没有声明可用的平台")
            } else {
                RunLog.info(.source, "音源 \(source.name) 已加载：\(capabilities.keys.sorted().joined(separator: "、"))")
                // Tiers in words Coda does not know are never asked: say which, to add them.
                let unknown = Set(capabilities.values.flatMap(LXQualityToken.unknown)).sorted()
                if !unknown.isEmpty {
                    RunLog.info(.source, "音源 \(source.name) 声明了未识别的音质：\(unknown.joined(separator: "、"))")
                }
            }
            if let index = sources.firstIndex(where: { $0.id == id }), sources[index].capabilities != capabilities {
                sources[index].capabilities = capabilities
                save()
            }
            return capabilities
        } catch {
            runtime.close()
            if loading[id]?.token == token {
                loading[id] = nil
                statuses[id] = .failed(error.localizedDescription)
            }
            Self.log.error("load script=\(source.name, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            RunLog.error(.source, "音源 \(source.name) 加载失败：\(RunLog.describe(error))")
            throw error
        }
    }

    /// 清空全部已导入的自定义音源（不可撤销）。
    func removeAll() {
        for id in sources.map(\.id) { unload(id) }
        sources.removeAll()
        statuses.removeAll()
        updateNotices.removeAll()
        save()
        RunLog.info(.source, "清空全部自定义音源")
    }

    private func unload(_ id: String) {
        measurements.removeValue(forKey: id)?.cancel()
        latencies[id] = nil
        loading[id]?.task.cancel()
        loading[id] = nil
        runtimes.removeValue(forKey: id)?.close()
        statuses[id] = .idle
        updateNotices[id] = nil
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(sources)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            Self.log.error("save error=\(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - GitHub 仓库读取

    /// 读取 GitHub 仓库某个分支的文件树，返回所有 `.js` 文件的相对路径。
    /// 403 通常是未登录的 API 速率限制，提示用户稍后或换网络再试。
    private func fetchGitHubJSTree(owner: String, repo: String, branch: String) async throws -> [String] {
        guard let apiURL = URL(string: "https://api.github.com/repos/\(owner)/\(repo)/git/trees/\(branch)?recursive=1") else {
            throw ImportError.invalidURL
        }
        var request = URLRequest(url: apiURL, timeoutInterval: 60)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ImportError.download(0, detail: String(localized: "获取 GitHub 文件树失败：无响应"))
        }
        if http.statusCode == 403 {
            throw ImportError.download(403, detail: String(localized: "GitHub API 速率限制（HTTP 403），请稍后再试或更换网络 IP 后重试"))
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ImportError.download(http.statusCode, detail: String(localized: "获取 GitHub 文件树失败（HTTP \(http.statusCode)）"))
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tree = json["tree"] as? [[String: Any]] else {
            return []
        }
        return tree.compactMap { entry in
            guard entry["type"] as? String == "blob",
                  let path = entry["path"] as? String,
                  path.lowercased().hasSuffix(".js") else { return nil }
            return path
        }
    }

    /// 从 raw.githubusercontent.com 下载单个 `.js` 脚本并导入。
    /// 返回导入的条数；脚本在加载阶段就被判定为不可用时撤回，不留无效音源。
    private func importGitHubJS(owner: String, repo: String, branch: String, path: String) async throws -> Int {
        let encodedPath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        guard let rawURL = URL(string: "https://raw.githubusercontent.com/\(owner)/\(repo)/\(branch)/\(encodedPath)") else {
            return 0
        }
        var request = URLRequest(url: rawURL, timeoutInterval: 60)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            return 0
        }
        // 记住的是文件本身的地址，单个音源也能用「重新下载」单独更新。
        let source = try await importScript(data, fileName: (path as NSString).lastPathComponent,
                                           sourceURL: rawURL.absoluteString)
        if case .failed = statuses[source.id] {
            remove(source.id)
            return 0
        }
        return 1
    }

    /// 导入一个仓库：先用 GitHub API 取文件树，再逐个下载 `.js` 脚本。
    /// `main`、`master` 依次尝试，都不行才报错。
    private func importGitHubRepo(_ repoURL: String) async throws -> (count: Int, details: [String]) {
        let trimmed = repoURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw ImportError.invalidURL }
        guard url.host?.lowercased() == "github.com" else {
            throw ImportError.download(0, detail: String(localized: "请输入形如 https://github.com/用户名/仓库名 的链接"))
        }
        let pathParts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        guard pathParts.count >= 2 else {
            throw ImportError.download(0, detail: String(localized: "请输入形如 https://github.com/用户名/仓库名 的链接"))
        }
        let owner = pathParts[0]
        let repo = pathParts[1]
        var lastError: Error?
        var details: [String] = []
        for branch in ["main", "master"] {
            do {
                let result = try await importGitHubRepo(owner: owner, repo: repo, branch: branch)
                details.append(contentsOf: result.details)
                if result.count > 0 { return result }
            } catch {
                lastError = error
            }
        }
        if let lastError { throw lastError }
        return (0, details)
    }

    private func importGitHubRepo(owner: String, repo: String, branch: String) async throws -> (count: Int, details: [String]) {
        let jsPaths = try await fetchGitHubJSTree(owner: owner, repo: repo, branch: branch)
        guard !jsPaths.isEmpty else {
            throw ImportError.download(0, detail: String(localized: "分支 \(branch) 里没有可导入的 .js 音源脚本"))
        }
        var imported = 0
        var details: [String] = []
        for path in jsPaths {
            do {
                let count = try await importGitHubJS(owner: owner, repo: repo, branch: branch, path: path)
                imported += count
                if count > 0 { details.append("\(path)：导入成功") }
            } catch {
                details.append("\(path)：\(error.localizedDescription)")
            }
        }
        return (imported, details)
    }
}

import Foundation
import os.log
import Security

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
        case empty, tooLarge, notScript, invalidURL
        case download(Int, detail: String = "")
        /// GitHub 接口限额用尽；`resetAt` 是限额重置时间（读得到响应头时才有）。
        case rateLimited(resetAt: Date?)

        var errorDescription: String? {
            switch self {
            case .empty: return String(localized: "文件为空")
            case .tooLarge: return String(localized: "脚本超过 5 MB")
            case .notScript: return String(localized: "不是有效的音源脚本")
            case .invalidURL: return String(localized: "请输入 http 或 https 链接")
            case .download(let status, let detail):
                return detail.isEmpty ? String(localized: "下载失败（HTTP \(status)）") : detail
            case .rateLimited(let resetAt):
                guard let resetAt else {
                    return String(localized: "GitHub 接口被限流，请切换到其它网络节点后重试，或开启并使用访问令牌")
                }
                let time = resetAt.formatted(.dateTime.hour().minute())
                return String(localized: "GitHub 接口被限流，将于 \(time) 恢复；可切换网络节点重试，或开启并使用访问令牌")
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

    /// 更新仓库时是否先清空本机全部音源再按仓库重建，让本地音源与已启用的仓库完全一致。
    /// 默认关闭：只按 `@name` 覆盖同名音源，仓库里删掉的文件仍会留在本地。
    @Published var forceReplaceOnRepoUpdate: Bool = false {
        didSet {
            UserDefaults.standard.set(forceReplaceOnRepoUpdate, forKey: Keys.forceReplaceOnRepoUpdate)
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

    // MARK: - GitHub 访问令牌

    /// 是否使用访问令牌。默认关闭，走匿名请求：GitHub 按出口 IP 每小时只给
    /// 60 次，共享 IP 时很容易被限；填了令牌是按账号每小时 5000 次。
    @Published private(set) var gitHubTokenEnabled: Bool = !GitHubTokenStore.read().isEmpty

    /// 令牌只存在 Keychain，只用于请求头，不写日志、不进 UserDefaults。
    @Published private(set) var gitHubToken: String = GitHubTokenStore.read()

    var hasGitHubToken: Bool { !gitHubToken.isEmpty }

    /// 脱敏展示：前 4 位 + 圆点 + 后 4 位。
    var maskedGitHubToken: String {
        guard !gitHubToken.isEmpty else { return "" }
        guard gitHubToken.count > 10 else { return String(repeating: "•", count: gitHubToken.count) }
        return "\(gitHubToken.prefix(4))••••••••\(gitHubToken.suffix(4))"
    }

    /// 开关：关闭时把已保存的令牌一并清掉，真正回到匿名请求。
    func setGitHubTokenEnabled(_ enabled: Bool) {
        gitHubTokenEnabled = enabled
        guard !enabled else { return }
        gitHubToken = ""
        GitHubTokenStore.write("")
    }

    /// 保存或清除令牌；传空字符串表示清除，同时把开关关掉。
    func saveGitHubToken(_ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        gitHubToken = trimmed
        GitHubTokenStore.write(trimmed)
        gitHubTokenEnabled = !trimmed.isEmpty
        RunLog.info(.source, trimmed.isEmpty ? "已清除 GitHub 访问令牌" : "已保存 GitHub 访问令牌（长度 \(trimmed.count)）")
    }

    private enum Keys {
        static let subscribedRepos = "CodaCustomSourceSubscribedGitHubRepoURLs"
        static let enabledRepos = "CodaCustomSourceEnabledGitHubRepoURLs"
        static let lastUpdateDate = "CodaCustomSourceLastUpdateDate"
        static let forceReplaceOnRepoUpdate = "CodaCustomSourceForceReplaceOnRepoUpdate"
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
        forceReplaceOnRepoUpdate = UserDefaults.standard.bool(forKey: Keys.forceReplaceOnRepoUpdate)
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
            let rateLimited = await self.updateAllSubscriptions()
            // 被限流不算更新过：不记时间，下次启动立刻重试，而不是等满一天。
            if !rateLimited { self.lastUpdateDate = Date() }
        }
    }

    /// 「立即更新音源」：手动触发一次完整更新。
    func updateNow() async {
        let rateLimited = await updateAllSubscriptions()
        if rateLimited {
            RunLog.warning(.source, "本次更新因 GitHub 限流中断，未记录更新时间")
        } else {
            lastUpdateDate = Date()
        }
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
    /// 返回是否因为 GitHub 限流而中断。
    @discardableResult
    func updateAllSubscriptions() async -> Bool {
        // 强制覆盖模式：不单独更新按链接导入的音源，直接清空本机音源后只从已启用的仓库重建。
        if forceReplaceOnRepoUpdate,
           subscribedGitHubRepoURLs.contains(where: { enabledGitHubRepoURLs.contains($0) }) {
            return await rebuildAllSourcesFromRepos()
        }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await self.updateAllEnabledSources()
                return false
            }
            group.addTask { await self.updateGitHubRepoSubscriptions() }
            var rateLimited = false
            for await hitLimit in group where hitLimit {
                rateLimited = true
            }
            return rateLimited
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
    /// 返回是否因为 GitHub 限流而中断。
    @discardableResult
    func updateGitHubRepoSubscriptions() async -> Bool {
        guard !enabledGitHubRepoURLs.isEmpty else { return false }
        let urls = subscribedGitHubRepoURLs.filter { enabledGitHubRepoURLs.contains($0) }
        guard !urls.isEmpty else { return false }
        var totalImported = 0
        var details: [String] = []
        var rateLimited = false
        var failedRepos = 0
        for url in urls {
            do {
                let result = try await importGitHubRepo(url)
                totalImported += result.count
                details.append(contentsOf: result.details)
            } catch {
                failedRepos += 1
                details.append("\(url)：\(error.localizedDescription)")
                // 限流时后面的仓库同样会被拒，不必继续白跑。
                if let importError = error as? ImportError, case .rateLimited = importError {
                    rateLimited = true
                    break
                }
            }
        }
        if rateLimited {
            // 明确写成「未完成」，不要让人误以为这次更新成功了。
            lastUpdateResult = String(localized: "更新未完成：GitHub 接口被限流。可切换网络节点后重试，或开启并使用访问令牌。")
                + (details.isEmpty ? "" : "\n" + details.joined(separator: "; "))
            RunLog.warning(.source, "GitHub 音源仓库更新被限流中断：已导入 \(totalImported) 个音源")
            return true
        }
        let summary = String(localized: "导入完成：共 \(totalImported) 个音源")
        lastUpdateResult = details.isEmpty ? summary : summary + "\n" + details.joined(separator: "; ")
        if failedRepos > 0 {
            RunLog.warning(.source, "GitHub 音源仓库更新完成：\(totalImported) 个音源，\(failedRepos) 个仓库失败")
        } else {
            RunLog.info(.source, "GitHub 音源仓库更新完成：\(totalImported) 个音源")
        }
        return false
    }

    /// 强制覆盖模式：先把所有已启用仓库的文件树取回来，全部成功后再清空本机全部音源，
    /// 然后只按这些文件树重新导入，使本地音源与已启用的仓库完全一致。
    /// 只要有任何一个仓库取不到文件列表（含被限流），本次就不删除任何本地音源。
    /// 返回是否因为 GitHub 限流而中断。
    private func rebuildAllSourcesFromRepos() async -> Bool {
        let urls = subscribedGitHubRepoURLs.filter { enabledGitHubRepoURLs.contains($0) }
        guard !urls.isEmpty else { return false }

        // 第一步：先把每个仓库的文件树拿到手。失败就原样保留本地音源。
        var plans: [(owner: String, repo: String, branch: String, paths: [String])] = []
        for url in urls {
            do {
                let (owner, repo) = try parseGitHubRepo(url)
                let tree = try await resolveGitHubTree(owner: owner, repo: repo)
                plans.append((owner, repo, tree.branch, tree.paths))
            } catch {
                let reason = "\(url)：\(error.localizedDescription)"
                if let importError = error as? ImportError, case .rateLimited = importError {
                    lastUpdateResult = String(localized: "更新未完成：GitHub 接口被限流。可切换网络节点后重试，或开启并使用访问令牌。")
                        + "\n" + reason
                    RunLog.warning(.source, "强制覆盖更新被限流中断，本地音源保持不变：\(url)")
                    return true
                }
                lastUpdateResult = String(localized: "更新未完成，本地音源保持不变。") + "\n" + reason
                RunLog.warning(.source, "强制覆盖更新中止，本地音源保持不变：\(reason)")
                return false
            }
        }

        // 第二步：文件树都确认能取到，才清空本机全部音源并重建。
        removeAll()
        RunLog.info(.source, "强制覆盖更新：已清空全部本地音源，开始按 \(plans.count) 个仓库重新导入")

        var totalImported = 0
        var details: [String] = []
        for plan in plans {
            for path in plan.paths {
                do {
                    let count = try await importGitHubJS(owner: plan.owner, repo: plan.repo, branch: plan.branch, path: path)
                    totalImported += count
                    if count > 0 { details.append("\(path)：导入成功") }
                } catch {
                    details.append("\(path)：\(error.localizedDescription)")
                }
            }
        }
        let summary = String(localized: "已清空旧音源并重新导入：共 \(totalImported) 个音源")
        lastUpdateResult = details.isEmpty ? summary : summary + "\n" + details.joined(separator: "; ")
        RunLog.info(.source, "强制覆盖更新完成：重新导入 \(totalImported) 个音源")
        return false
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
    /// 开了访问令牌就带上 Authorization，限额从按 IP 的每小时 60 次提到按账号的 5000 次。
    private func fetchGitHubJSTree(owner: String, repo: String, branch: String) async throws -> [String] {
        guard let apiURL = URL(string: "https://api.github.com/repos/\(owner)/\(repo)/git/trees/\(branch)?recursive=1") else {
            throw ImportError.invalidURL
        }
        var request = URLRequest(url: apiURL, timeoutInterval: 60)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        if gitHubTokenEnabled, !gitHubToken.isEmpty {
            request.setValue("Bearer \(gitHubToken)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ImportError.download(0, detail: String(localized: "获取 GitHub 文件树失败：无响应"))
        }
        if http.statusCode == 403 || http.statusCode == 429 {
            throw rateLimitError(http)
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

    /// 把 403/429 分成「限流」和「仓库不可访问」两种情况。
    /// 只有 `x-ratelimit-remaining` 为 0 或带 `retry-after` 才算限流，
    /// 否则是私有仓库或权限问题，换分支、重试都没用。
    private func rateLimitError(_ http: HTTPURLResponse) -> ImportError {
        let remaining = http.value(forHTTPHeaderField: "x-ratelimit-remaining")
        let retryAfter = http.value(forHTTPHeaderField: "retry-after")
        guard remaining == "0" || retryAfter != nil else {
            return .download(http.statusCode, detail: String(localized: "GitHub 拒绝了请求（HTTP \(http.statusCode)），请确认仓库是公开的"))
        }
        var resetAt: Date?
        if let raw = http.value(forHTTPHeaderField: "x-ratelimit-reset"), let seconds = Double(raw) {
            resetAt = Date(timeIntervalSince1970: seconds)
        } else if let raw = retryAfter, let seconds = Double(raw) {
            resetAt = Date().addingTimeInterval(seconds)
        }
        RunLog.warning(.source, "GitHub 接口被限流（\(gitHubTokenEnabled ? "使用访问令牌" : "匿名请求，每小时 60 次")）")
        return .rateLimited(resetAt: resetAt)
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
        // raw 域名不占 API 限额，但私有仓库同样需要令牌。
        if gitHubTokenEnabled, !gitHubToken.isEmpty {
            request.setValue("Bearer \(gitHubToken)", forHTTPHeaderField: "Authorization")
        }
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

    /// 从 `https://github.com/owner/repo` 里解析出 owner 和 repo。
    private func parseGitHubRepo(_ repoURL: String) throws -> (owner: String, repo: String) {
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
        return (pathParts[0], pathParts[1])
    }

    /// 依次尝试 `main`、`master`，返回第一个能取到 `.js` 文件列表的分支。
    private func resolveGitHubTree(owner: String, repo: String) async throws -> (branch: String, paths: [String]) {
        var lastError: Error?
        for branch in ["main", "master"] {
            do {
                let paths = try await fetchGitHubJSTree(owner: owner, repo: repo, branch: branch)
                if !paths.isEmpty { return (branch, paths) }
                lastError = ImportError.download(0, detail: String(localized: "分支 \(branch) 里没有可导入的 .js 音源脚本"))
            } catch {
                lastError = error
            }
        }
        throw lastError ?? ImportError.download(0, detail: String(localized: "分支里没有可导入的 .js 音源脚本"))
    }

    /// 导入一个仓库：先用 GitHub API 取文件树，再逐个下载 `.js` 脚本。
    /// `main`、`master` 依次尝试，都不行才报错。
    private func importGitHubRepo(_ repoURL: String) async throws -> (count: Int, details: [String]) {
        let (owner, repo) = try parseGitHubRepo(repoURL)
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

/// GitHub 访问令牌的 Keychain 存取。令牌只用来拼请求头，
/// 不写日志、不进 UserDefaults、也不随音源配置一起导出。
private enum GitHubTokenStore {
    private static var service: String { CodaIdentity.keychainService("custom-source.github") }
    private static let account = "token"

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func read() -> String {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func write(_ value: String) {
        guard !value.isEmpty else {
            SecItemDelete(query as CFDictionary)
            return
        }
        let data = Data(value.utf8)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query
            q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(q as CFDictionary, nil)
        }
        if status != errSecSuccess {
            Logger(subsystem: "wow.caicai.coda", category: "custom-source")
                .error("GitHub token keychain write failed: \(status)")
        }
    }
}

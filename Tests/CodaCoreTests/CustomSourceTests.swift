import Foundation
import Testing
@testable import CodaCore

@Suite("Custom source tests")
struct CustomSourceTests {
    /// A self-contained script: no network, but it exercises init, the request
    /// event, timers and the crypto/buffer helpers.
    private static let script = #"""
    /**
     * @name Fixture Source
     * @description For tests
     * @version 1.2.0
     * @author Coda
     */
    const { EVENT_NAMES, on, send, utils } = globalThis.lx
    on(EVENT_NAMES.request, ({ source, action, info }) => new Promise((resolve, reject) => {
      if (action !== 'musicUrl') return reject(new Error('unsupported'))
      setTimeout(() => {
        const md5 = utils.crypto.md5('abc')
        const b64 = utils.buffer.bufToString(utils.buffer.from('音源'), 'base64')
        const back = utils.buffer.bufToString(utils.buffer.from(b64, 'base64'), 'utf8')
        resolve(`https://example.com/${source}/${info.musicInfo.songmid}?q=${info.type}&md5=${md5}&b64=${encodeURIComponent(b64)}&back=${encodeURIComponent(back)}`)
      }, 5)
    }))
    send(EVENT_NAMES.inited, {
      sources: {
        wy: { name: 'wy', type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k', 'flac'] },
        kw: { name: 'kw', type: 'music', actions: ['musicUrl'], qualitys: ['128k'] },
        tx: { name: 'tx', type: 'lyric', actions: ['lyric'], qualitys: [] },
      },
    })
    """#

    @Test func readsTheScriptHeader() {
        let header = CustomSourceStore.header(of: Self.script)
        #expect(header["name"] == "Fixture Source")
        #expect(header["version"] == "1.2.0")
        #expect(header["author"] == "Coda")
        #expect(CustomSourceStore.header(of: "const a = 1 /* @name Late */").isEmpty)
    }

    @Test func runsAnLXScript() async throws {
        let runtime = LXScriptRuntime(name: "fixture")
        defer { runtime.close() }
        let capabilities = try await runtime.load(script: Self.script, info: ["name": "Fixture Source"])
        #expect(capabilities == ["wy": ["128k", "320k", "flac"], "kw": ["128k"]])
        let address = try await runtime.musicURL(platform: "wy", quality: "flac", musicInfo: ["songmid": "42"])
        let url = try #require(URLComponents(string: address))
        #expect(url.path == "/wy/42")
        let query = Dictionary(uniqueKeysWithValues: (url.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(query["q"] == "flac")
        #expect(query["md5"] == "900150983cd24fb0d6963f7d28e17f72")
        #expect(query["b64"] == Data("音源".utf8).base64EncodedString())
        #expect(query["back"] == "音源")
    }

    @Test func reportsScriptErrors() async {
        let runtime = LXScriptRuntime(name: "broken")
        defer { runtime.close() }
        await #expect(throws: LXScriptRuntime.RuntimeError.self) {
            _ = try await runtime.load(script: "throw new Error('boom')", info: [:])
        }
    }

    @Test func stepsDownThroughTheDeclaredTiers() {
        #expect(CustomAudioSource.tokens(for: .hires, declared: ["128k", "320k", "flac"]) == ["flac", "320k", "128k"])
        #expect(CustomAudioSource.tokens(for: .standard, declared: ["flac"]) == ["flac"])
        #expect(CustomAudioSource.tokens(for: .exhigh, declared: []) == ["320k", "128k"])
        #expect(CustomAudioSource.platforms(for: .bodian, declared: ["kw": [], "wy": []]) == ["kw", "wy"])
    }

    /// LX Music's further tiers, as scripts declare them for QQ Music and KuGou.
    @Test func asksForTheTiersLXMusicOffers() {
        let tx = ["128k", "320k", "flac", "flac24bit", "hires", "atmos", "atmos_plus", "master"]
        let kg = ["128k", "320k", "flac", "hires", "atmos", "master"]
        #expect(CustomAudioSource.tokens(for: .jymaster, declared: tx) == ["master", "hires", "flac24bit", "flac", "320k", "128k"])
        #expect(CustomAudioSource.tokens(for: .hires, declared: kg) == ["hires", "flac", "320k", "128k"])
        #expect(CustomAudioSource.tokens(for: .sky, declared: kg) == ["atmos", "hires", "flac", "320k", "128k"])
        #expect(CustomAudioSource.tokens(for: .jymaster, declared: []) == ["flac24bit", "flac", "320k", "128k"])
        #expect(CustomAudioSource.tokens(for: .hires, declared: ["128k", "flac24bit"]) == ["flac24bit", "128k"])
    }

    /// Scripts' own words for a tier (NetEase's levels, 24bit) stand in for
    /// the LX token they mean, and are asked in those words.
    @Test func asksInTheScriptsOwnWordsForATier() {
        let wy = ["128k", "320k", "flac", "flac24bit", "hires", "jyeffect", "sky", "atmos_plus", "atmos", "master", "jymaster"]
        let bit = ["24bit", "flac", "320k", "192k", "128k"]
        // An alias only where the script does not list the LX token itself.
        #expect(CustomAudioSource.tokens(for: .jymaster, declared: wy) == ["master", "hires", "flac24bit", "flac", "320k", "128k"])
        #expect(CustomAudioSource.tokens(for: .jymaster, declared: ["128k", "flac", "jymaster"]) == ["jymaster", "flac", "128k"])
        #expect(CustomAudioSource.tokens(for: .hires, declared: bit) == ["24bit", "flac", "320k", "192k", "128k"])
        #expect(CustomAudioSource.token(for: .higher, declared: bit) == "192k")
        // The spatial and effect tiers come first when wanted, the better known first.
        #expect(CustomAudioSource.tokens(for: .sky, declared: wy) == ["atmos_plus", "atmos", "sky", "hires", "flac24bit", "flac", "320k", "128k"])
        #expect(CustomAudioSource.tokens(for: .sky, declared: ["128k", "flac", "spatial"]) == ["spatial", "flac", "128k"])
        #expect(CustomAudioSource.tokens(for: .jyeffect, declared: wy) == ["jyeffect", "hires", "flac24bit", "flac", "320k", "128k"])
        #expect(CustomAudioSource.tokens(for: .jyeffect, declared: ["128k", "flac", "hires"]) == ["hires", "flac", "128k"])
        #expect(CustomAudioSource.tokens(for: .hires, declared: ["128k", "dolby"]) == ["128k"])
        // The source list: each tier once, highest first.
        #expect(DownloadSourceSearch.tokens(declared: wy) == ["master", "atmos_plus", "atmos", "sky", "jyeffect", "hires", "flac24bit", "flac", "320k", "128k"])
        #expect(DownloadSourceSearch.tokens(declared: bit) == ["24bit", "flac", "320k", "192k", "128k"])
        #expect(CustomSourcePin.quality(token: "24bit") == .hires)
        #expect(CustomSourcePin.quality(token: "jymaster") == .jymaster)
        #expect(CustomSourcePin.quality(token: "jyeffect") == .jyeffect)
        #expect(CustomSourcePin.quality(token: "spatial") == .sky)
        #expect(CustomSourcePin.quality(token: "dolby") == .standard)
        #expect(CustomSourcePin.tokenTitle("sky") == "全景声（沉浸环绕声）")
        #expect(CustomSourcePin.tokenTitle("24bit") == "Hi-Res（24bit）")
        #expect(LXQualityToken.unknown(["128k", "dolby", "jymaster"]) == ["dolby"])
    }

    /// A script's platform under its own key (qsvip) serves as Qishui, asked
    /// under that key; an address may come in an object.
    @Test func servesAliasedPlatformsAndAddressesInObjects() async throws {
        let script = """
        const { EVENT_NAMES, on, send } = globalThis.lx
        on(EVENT_NAMES.request, ({ source, action, info }) => {
          if (source === 'qsvip') return Promise.resolve({ url: 'https://example.com/qsvip/' + info.musicInfo.songmid + '?q=' + info.type })
          if (source !== 'wy') return Promise.reject(new Error('asked as ' + source))
          if (info.type === 'flac') return Promise.resolve({ code: 200, data: { url: 'https://example.com/data/wy' } })
          return Promise.resolve({ code: 200, msg: 'no url' })
        })
        send(EVENT_NAMES.inited, { sources: {
          wy: { type: 'music', actions: ['musicUrl'], qualitys: ['128k', 'flac'] },
          qsvip: { type: 'music', actions: ['musicSearch', 'musicUrl'], qualitys: ['128k', 'flac24bit'] },
        } })
        """
        let runtime = LXScriptRuntime(name: "alias")
        defer { runtime.close() }
        let capabilities = try await runtime.load(script: script, info: [:])
        #expect(capabilities == ["wy": ["128k", "flac"], "qs": ["128k", "flac24bit"]])
        #expect(try await runtime.musicURL(platform: "qs", quality: "flac24bit", musicInfo: ["songmid": "7"]) == "https://example.com/qsvip/7?q=flac24bit")
        #expect(try await runtime.musicURL(platform: "wy", quality: "flac", musicInfo: ["songmid": "1"]) == "https://example.com/data/wy")
        await #expect(throws: LXScriptRuntime.RuntimeError.self) {
            _ = try await runtime.musicURL(platform: "wy", quality: "128k", musicInfo: ["songmid": "1"])
        }

        // A script that declares Qishui itself keeps it; the alias is left unused.
        let both = """
        const { EVENT_NAMES, on, send } = globalThis.lx
        on(EVENT_NAMES.request, ({ source }) => Promise.resolve('https://example.com/' + source))
        send(EVENT_NAMES.inited, { sources: {
          qs: { type: 'music', actions: ['musicUrl'], qualitys: ['128k'] },
          qsvip: { type: 'music', actions: ['musicUrl'], qualitys: ['flac'] },
        } })
        """
        let second = LXScriptRuntime(name: "both")
        defer { second.close() }
        #expect(try await second.load(script: both, info: [:]) == ["qs": ["128k"]])
        #expect(try await second.musicURL(platform: "qs", quality: "128k", musicInfo: [:]) == "https://example.com/qs")
    }

    @Test func acceptsAddressesWithUnescapedText() {
        #expect(LXScriptRuntime.url("https://a.example/周杰伦 晴天.mp3?k=%E6%99%B4")?.absoluteString
                == "https://a.example/%E5%91%A8%E6%9D%B0%E4%BC%A6%20%E6%99%B4%E5%A4%A9.mp3?k=%E6%99%B4")
    }

    /// Two songs asking at once (playback and prefetch) share one load, and
    /// both must get the runtime.
    @Test @MainActor func concurrentFirstUsesShareOneLoad() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("custom-sources-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let source = try await CustomSourceStore(fileURL: file).importScript(Data(Self.script.utf8), fileName: "fixture.js")
        let store = CustomSourceStore(fileURL: file)
        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<8 { group.addTask { try await store.runtime(for: source.id).1.count } }
            for try await count in group { #expect(count == 2) }
        }
    }

    @Test @MainActor func aFailingScriptExplainsItself() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("custom-sources-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let script = """
        /** @name 失效音源 */
        const { EVENT_NAMES, on, send } = globalThis.lx
        on(EVENT_NAMES.request, () => Promise.reject(new Error('卡密已过期')))
        send(EVENT_NAMES.inited, { sources: { wy: { type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k'] } } })
        """
        let store = CustomSourceStore(fileURL: file)
        try await store.importScript(Data(script.utf8), fileName: "x.js")
        let query = AudioSourceQuery(origin: .netease, title: "歌", artists: ["人"], album: "", durationMS: 1000, neteaseID: 1)
        do {
            _ = try await CustomAudioSource().resolve(query, quality: .exhigh, store: store)
            Issue.record("expected a failure")
        } catch {
            #expect(error.localizedDescription.contains("卡密已过期"))
        }
    }

    /// A script that answers `wy` after `delay` ms, with an address or an error.
    private static func timedScript(_ name: String, delay: Int, address: String?) -> String {
        let answer = address.map { "resolve('\($0)')" } ?? "reject(new Error('\(name) 没有这首歌'))"
        return """
        /** @name \(name) */
        const { EVENT_NAMES, on, send } = globalThis.lx
        on(EVENT_NAMES.request, () => new Promise((resolve, reject) => setTimeout(() => \(answer), \(delay))))
        send(EVENT_NAMES.inited, { sources: { wy: { type: 'music', actions: ['musicUrl'], qualitys: ['128k'] } } })
        """
    }

    @MainActor
    private func store(_ scripts: [String]) async throws -> (CustomSourceStore, URL) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("custom-sources-\(UUID().uuidString).json")
        let store = CustomSourceStore(fileURL: file)
        for (index, script) in scripts.enumerated() {
            try await store.importScript(Data(script.utf8), fileName: "s\(index).js")
        }
        return (store, file)
    }

    private static let parallelQuery = AudioSourceQuery(origin: .netease, title: "歌", artists: ["人"], album: "",
                                                    durationMS: 1000, neteaseID: 1)

    /// Scripts look at the same time, so two slow ones cost one wait, and a
    /// later script's answer is used once the earlier one has failed.
    @Test @MainActor func scriptsLookAtTheSameTime() async throws {
        let (store, file) = try await store([
            Self.timedScript("甲", delay: 1500, address: nil),
            Self.timedScript("乙", delay: 1500, address: "https://127.0.0.1:1/b.mp3"),
        ])
        defer { try? FileManager.default.removeItem(at: file) }
        let clock = ContinuousClock()
        let start = clock.now
        let stream = try await CustomAudioSource().resolve(Self.parallelQuery, quality: .standard, store: store)
        #expect(stream?.url.path == "/b.mp3")
        #expect(clock.now - start < .milliseconds(2800))
    }

    /// The list order ranks nothing: with equal answers, the first to arrive plays.
    @Test @MainActor func theFasterScriptWins() async throws {
        let (store, file) = try await store([
            Self.timedScript("甲", delay: 400, address: "https://127.0.0.1:1/a.mp3"),
            Self.timedScript("乙", delay: 0, address: "https://127.0.0.1:1/b.mp3"),
        ])
        defer { try? FileManager.default.removeItem(at: file) }
        let stream = try await CustomAudioSource().resolve(Self.parallelQuery, quality: .standard, store: store)
        #expect(stream?.url.path == "/b.mp3")
    }

    /// A tier whose address would not play is skipped the next time, so the
    /// script steps down to the tier below.
    @Test @MainActor func aTierThatWouldNotPlayStepsDown() async throws {
        let script = """
        /** @name 分级 */
        const { EVENT_NAMES, on, send } = globalThis.lx
        on(EVENT_NAMES.request, ({ info }) => Promise.resolve('https://127.0.0.1:1/' + info.type + '.mp3'))
        send(EVENT_NAMES.inited, { sources: { wy: { type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k'] } } })
        """
        let (store, file) = try await store([script])
        defer { try? FileManager.default.removeItem(at: file) }
        let query = AudioSourceQuery(origin: .netease, title: "降级", artists: ["人"], album: "", durationMS: 1000, neteaseID: 1)
        let first = try await CustomAudioSource().resolve(query, quality: .exhigh, store: store)
        let pin = try #require(first?.pin)
        #expect(pin.token == "320k")
        CustomSourceResults.shared.markUnplayable(query, pin)
        let next = try await CustomAudioSource().resolve(query, quality: .exhigh, store: store)
        #expect(next?.url.path == "/128k.mp3")
        #expect(next?.pin?.token == "128k")
    }

    /// Rounds go by tier: every script is asked for the wanted tier before
    /// any steps down, so another script's answer at the wanted tier beats
    /// one script's quicker answer a tier lower.
    @Test @MainActor func everyScriptIsAskedForATierBeforeAnyStepsDown() async throws {
        let stepsDown = """
        /** @name 降一档 */
        const { EVENT_NAMES, on, send } = globalThis.lx
        on(EVENT_NAMES.request, ({ info }) => info.type === 'flac'
            ? Promise.reject(new Error('没有无损'))
            : Promise.resolve('https://127.0.0.1:1/a-' + info.type + '.mp3'))
        send(EVENT_NAMES.inited, { sources: { wy: { type: 'music', actions: ['musicUrl'], qualitys: ['320k', 'flac'] } } })
        """
        let lossless = """
        /** @name 无损 */
        const { EVENT_NAMES, on, send } = globalThis.lx
        on(EVENT_NAMES.request, () => new Promise(resolve => setTimeout(() => resolve('https://127.0.0.1:1/b-flac.mp3'), 300)))
        send(EVENT_NAMES.inited, { sources: { wy: { type: 'music', actions: ['musicUrl'], qualitys: ['flac'] } } })
        """
        let (store, file) = try await store([stepsDown, lossless])
        defer { try? FileManager.default.removeItem(at: file) }
        let query = AudioSourceQuery(origin: .netease, title: "整轮-\(UUID().uuidString)", artists: ["人"], album: "",
                                     durationMS: 1000, neteaseID: 2)
        let stream = try await CustomAudioSource().resolve(query, quality: .lossless, store: store, window: 2)
        #expect(stream?.url.path == "/b-flac.mp3")
    }

    @Test func roundsGoFromTheSpatialMixDownTheLadder() {
        #expect(CustomAudioSource.round(of: "atmos") > CustomAudioSource.round(of: "jyeffect"))
        #expect(CustomAudioSource.round(of: "jyeffect") > CustomAudioSource.round(of: "master"))
        #expect(CustomAudioSource.round(of: "master") > CustomAudioSource.round(of: "hires"))
        #expect(CustomAudioSource.round(of: "hires") == CustomAudioSource.round(of: "flac24bit"))
        #expect(CustomAudioSource.round(of: "flac24bit") > CustomAudioSource.round(of: "flac"))
        #expect(CustomAudioSource.round(of: "320k") > CustomAudioSource.round(of: "128k"))
    }

    /// The platforms of one script are peers: when its own platform fails,
    /// the answer it has on another platform is used.
    @Test @MainActor func aScriptsPlatformsArePeers() async throws {
        let script = """
        /** @name 多平台 */
        const { EVENT_NAMES, on, send } = globalThis.lx
        on(EVENT_NAMES.request, ({ source, info }) => source === 'wy'
            ? Promise.reject(new Error('网易云没有'))
            : Promise.resolve('https://127.0.0.1:1/' + source + '.mp3'))
        send(EVENT_NAMES.inited, { sources: {
            wy: { type: 'music', actions: ['musicUrl'], qualitys: ['128k'] },
            kw: { type: 'music', actions: ['musicUrl'], qualitys: ['128k'] } } })
        """
        let (store, file) = try await store([script])
        defer { try? FileManager.default.removeItem(at: file) }
        var query = AudioSourceQuery(origin: .bodian, title: "同级", artists: ["人"], album: "", durationMS: 1000, neteaseID: 1)
        query.reference = .bodian(BodianTrackReference(musicID: "1"))
        let entries = await CustomAudioSource.entries(query, quality: .standard, store: store)
        #expect(entries.map(\.platform).contains("kw") && entries.map(\.platform).contains("wy"))
        let stream = try await CustomAudioSource().resolve(query, quality: .standard, store: store, window: 0.5)
        #expect(stream?.pin?.platform == "kw")
    }

    /// A file the player cannot read rules out every tier of that platform.
    @Test @MainActor func anUnreadableFileRulesOutThePlatform() {
        let query = AudioSourceQuery(origin: .qq, title: "格式", artists: ["人"], album: "", durationMS: 1000)
        let pin = CustomSourcePin(sourceID: "fmt", sourceName: "甲", platform: "tx", token: "flac")
        let results = CustomSourceResults.shared
        results.markUnplayable(query, pin, wholePlatform: true)
        for token in CustomAudioSource.tokenOrder {
            #expect(results.hasFailedPlaying(query, CustomSourcePin(sourceID: "fmt", sourceName: "甲", platform: "tx", token: token)))
        }
        #expect(!results.hasFailedPlaying(query, CustomSourcePin(sourceID: "fmt", sourceName: "甲", platform: "kg", token: "flac")))
    }

    /// Past the window, a ready script no longer waits for a slow one.
    @Test @MainActor func windowEndsTheWait() async throws {
        let (store, file) = try await store([
            Self.timedScript("甲", delay: 6000, address: "https://127.0.0.1:1/a.mp3"),
            Self.timedScript("乙", delay: 0, address: "https://127.0.0.1:1/b.mp3"),
        ])
        defer { try? FileManager.default.removeItem(at: file) }
        let stream = try await CustomAudioSource().resolve(Self.parallelQuery, quality: .standard, store: store,
                                                             window: 0.5)
        #expect(stream?.url.path == "/b.mp3")
    }

    /// Every script's reason survives, in list order.
    @Test @MainActor func everyScriptExplainsItself() async throws {
        let (store, file) = try await store([
            Self.timedScript("甲", delay: 200, address: nil),
            Self.timedScript("乙", delay: 0, address: nil),
        ])
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            _ = try await CustomAudioSource().resolve(Self.parallelQuery, quality: .standard, store: store)
            Issue.record("expected a failure")
        } catch {
            let message = error.localizedDescription
            let first = try #require(message.range(of: "「甲」"))
            let second = try #require(message.range(of: "「乙」"))
            #expect(first.lowerBound < second.lowerBound)
        }
    }

    @Test @MainActor func latencyCheckReportsWhyItFailed() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("custom-sources-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let script = """
        /** @name 失效音源 */
        const { EVENT_NAMES, on, send } = globalThis.lx
        on(EVENT_NAMES.request, () => Promise.reject(new Error('卡密已过期')))
        send(EVENT_NAMES.inited, { sources: { wy: { type: 'music', actions: ['musicUrl'], qualitys: ['128k'] } } })
        """
        let store = CustomSourceStore(fileURL: file)
        let source = try await store.importScript(Data(script.utf8), fileName: "x.js")
        let check = store.measureLatency(source.id)
        #expect(store.isMeasuringLatency)
        await check?.value
        guard case .failed(let message) = store.latencies[source.id] else {
            Issue.record("expected a failure")
            return
        }
        #expect(message.contains("卡密已过期"))
        store.setEnabled(source.id, false)
        #expect(store.latencies[source.id] == nil)
        #expect(store.measureLatency(source.id) == nil)
    }

    /// Turning a script off mid-check must not leave a stale result behind.
    @Test @MainActor func unloadingDropsARunningLatencyCheck() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("custom-sources-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let script = """
        /** @name 无响应音源 */
        const { EVENT_NAMES, on, send } = globalThis.lx
        on(EVENT_NAMES.request, () => new Promise(() => {}))
        send(EVENT_NAMES.inited, { sources: { wy: { type: 'music', actions: ['musicUrl'], qualitys: ['128k'] } } })
        """
        let store = CustomSourceStore(fileURL: file)
        let source = try await store.importScript(Data(script.utf8), fileName: "x.js")
        let check = store.measureLatency(source.id)
        store.setEnabled(source.id, false)
        await check?.value
        #expect(store.latencies[source.id] == nil)
        #expect(!store.isMeasuringLatency)
    }

    @Test func picksTheClosestDeclaredTier() {
        let declared = ["128k", "320k", "flac"]
        #expect(CustomAudioSource.token(for: .standard, declared: declared) == "128k")
        #expect(CustomAudioSource.token(for: .exhigh, declared: declared) == "320k")
        #expect(CustomAudioSource.token(for: .hires, declared: declared) == "flac")
        #expect(CustomAudioSource.token(for: .lossless, declared: ["320k"]) == "320k")
        #expect(CustomAudioSource.token(for: .standard, declared: ["flac"]) == "flac")
        #expect(CustomAudioSource.token(for: .lossless, declared: []) == "flac")
        // 192k, which few scripts list, rounds up to 320k rather than down.
        #expect(CustomAudioSource.token(for: .higher, declared: declared) == "320k")
        #expect(CustomAudioSource.token(for: .higher, declared: ["128k", "192k", "320k"]) == "192k")
        #expect(CustomAudioSource.token(for: .higher, declared: []) == "320k")
        #expect(CustomAudioSource.tokens(for: .higher, declared: ["128k", "192k", "320k"]) == ["192k", "128k"])
    }

    /// With the spatial mix wanted, the declared spatial tokens are asked
    /// first, then the slider's tier and below.
    @Test func asksForTheSpatialMixFirstWhenWanted() {
        let tx = ["128k", "320k", "flac", "flac24bit", "hires", "atmos", "atmos_plus", "master"]
        #expect(CustomAudioSource.tokens(for: .exhigh, declared: tx, spatial: true) == ["atmos_plus", "atmos", "320k", "128k"])
        #expect(CustomAudioSource.tokens(for: .exhigh, declared: ["128k", "320k"], spatial: true) == ["320k", "128k"])
    }

    /// A master request served at high resolution is the master tier; a
    /// spatial request is the spatial mix only when the file is one.
    @Test func labelsTheTierTheTokenAskedFor() {
        func flac(channels: Int) -> Data {
            var bytes = [UInt8](repeating: 0, count: 42)
            bytes[0...3] = [0x66, 0x4C, 0x61, 0x43]
            bytes[7] = 34
            // 96 kHz, 24 bit: sample rate (20 bits), channels - 1 (3 bits), bits - 1 (5 bits).
            let info = (UInt64(96_000) << 44) | (UInt64(channels - 1) << 41) | (UInt64(23) << 36)
            for index in 0..<8 { bytes[18 + index] = UInt8((info >> (56 - 8 * UInt64(index))) & 0xff) }
            return Data(bytes)
        }
        #expect(AudioQualityCheck.flacChannels(header: flac(channels: 6)) == 6)
        #expect(CustomAudioSource.labelled(.hires, token: "master", header: flac(channels: 2)) == .jymaster)
        #expect(CustomAudioSource.labelled(.lossless, token: "master", header: flac(channels: 2)) == .lossless)
        #expect(CustomAudioSource.labelled(.hires, token: "atmos", header: flac(channels: 6)) == .sky)
        #expect(CustomAudioSource.labelled(.hires, token: "atmos", header: flac(channels: 2)) == .hires)
        #expect(CustomAudioSource.labelled(.hires, token: "hires", header: flac(channels: 6)) == .hires)
        // The scripts' aliases are read the same way.
        #expect(CustomAudioSource.labelled(.hires, token: "jymaster", header: flac(channels: 2)) == .jymaster)
        #expect(CustomAudioSource.labelled(.hires, token: "sky", header: flac(channels: 6)) == .sky)
        #expect(CustomAudioSource.labelled(.lossless, token: "sky", header: flac(channels: 2)) == .lossless)
        #expect(CustomSourcePin.quality(token: "192k") == .higher)
        #expect(CustomSourcePin.quality(token: "master") == .jymaster)
    }

    /// Migu songs are found the way LX Music finds them.
    @Test func readsMiguSearchResults() {
        #expect(CustomSourceSongSearch.miguSignature(keyword: "a", time: "1") == "8adaf206e31daa71882b4bbee8ed3970")
        let json: [String: Any] = ["code": "000000", "songResultData": ["resultList": [[
            ["songId": "1146188375", "copyrightId": "14452301805", "name": "海阔天空(Beyond版)", "singerList": [["name": "冷季"]],
             "album": "单曲发行", "albumId": "2", "duration": 30],
            ["songId": "11333", "copyrightId": "6005751R9TE", "name": "海阔天空", "singerList": [["name": "Beyond"]],
             "album": "乐与怒", "albumId": "16651", "duration": 325],
        ]]]]
        let song = CustomSourceSongSearch.best(CustomAudioSource.latencyQuery, in: json)
        #expect(song == CustomSourceSongSearch.Song(songmid: "11333", copyrightID: "6005751R9TE", albumID: "16651"))
    }

    @Test func triesTheTracksOwnPlatformFirst() {
        let declared: LXScriptRuntime.Capabilities = ["wy": [], "tx": [], "kg": [], "kw": []]
        #expect(CustomAudioSource.platforms(for: .qq, declared: declared) == ["tx", "wy", "kg", "kw"])
        #expect(CustomAudioSource.platforms(for: .qishui, declared: declared) == ["wy", "tx", "kg", "kw"])
        #expect(CustomAudioSource.platforms(for: .qishui, declared: declared.merging(["qs": []]) { $1 }) == ["qs", "wy", "tx", "kg", "kw"])
        #expect(CustomAudioSource.platforms(for: .netease, declared: ["mg": [], "kw": []]) == ["kw", "mg"])
        #expect(CustomAudioSource.platforms(for: .netease, declared: ["kg": []]) == ["kg"])
    }

    @Test @MainActor func importsReplaceSourcesWithTheSameName() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("custom-sources-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = CustomSourceStore(fileURL: file)
        let first = try await store.importScript(Data(Self.script.utf8), fileName: "fixture.js")
        let second = try await store.importScript(Data(Self.script.utf8), fileName: "fixture.js")
        #expect(store.sources.count == 1)
        #expect(first.id == second.id)
        #expect(store.sources[0].capabilities?["wy"] == ["128k", "320k", "flac"])
        #expect(CustomSourceStore(fileURL: file).sources.map(\.name) == ["Fixture Source"])
        await #expect(throws: CustomSourceStore.ImportError.self) {
            _ = try await store.importScript(Data("hello".utf8), fileName: "x.txt")
        }
        store.remove(first.id)
        #expect(store.sources.isEmpty)
    }

    @Test func versionKeepsASingleV() {
        func source(_ version: String, _ author: String = "") -> CustomSource {
            CustomSource(id: "x", name: "x", summary: "", version: version, author: author, homepage: "",
                         script: "", sourceURL: nil, isEnabled: true, importedAt: Date(), capabilities: nil)
        }
        #expect(CustomSourcesSection.detail(source("5")) == "v5")
        #expect(CustomSourcesSection.detail(source("v5", "w")) == "v5 · w")
        #expect(CustomSourcesSection.detail(source("V3.0.0")) == "V3.0.0")
        #expect(CustomSourcesSection.detail(source("")) == nil)
    }

    /// A song asked about again is answered from the record, without a request.
    @Test @MainActor func aKnownAnswerIsNotAskedAgain() async throws {
        let (store, file) = try await store([Self.timedScript("复用", delay: 0, address: "https://127.0.0.1:1/r.mp3")])
        defer { try? FileManager.default.removeItem(at: file) }
        let id = try #require(store.enabledSources.first?.id)
        let query = AudioSourceQuery(origin: .netease, title: "复用", artists: ["人"], album: "", durationMS: 1000, neteaseID: 1)
        _ = try await CustomAudioSource().resolve(query, quality: .standard, store: store, window: 0.5)
        let pin = CustomSourcePin(sourceID: id, sourceName: "复用", platform: "wy", token: "128k")
        #expect(CustomSourceResults.shared.outcome(query, pin) != nil)
        let again = try await CustomAudioSource().resolve(query, quality: .standard, store: store, window: 0.5)
        #expect(again?.url.path == "/r.mp3")
    }

    @Test func readsTheExpiryAnAddressNames() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let soon = URL(string: "https://a.example/x.mp3?expire=1000120")!
        #expect(CustomSourceResults.expiry(of: soon, now: now) == Date(timeIntervalSince1970: 1_000_090))
        let plain = URL(string: "https://a.example/x.mp3")!
        #expect(CustomSourceResults.expiry(of: plain, now: now) == now.addingTimeInterval(CustomSourceResults.addressLifetime))
    }
}

import Foundation
import Testing
@testable import CodaCore

/// Verifies that the host ships with zero built-in platforms and that all five
/// external JS plugins in `coda-plugins/` activate, register valid capabilities,
/// and satisfy `PlatformCapabilityContract` on the plugin-only host.
@Suite("Plugin-only host and external plugins", .serialized)
@MainActor
struct ExternalPluginsSmokeTests {
    private nonisolated static var pluginsRoot: URL {
        ProcessInfo.processInfo.environment["CODA_PLUGINS_DIR"].map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("coda-plugins")
    }

    @Test func unregisteredPlatformReturnsUnavailablePlaceholder() throws {
        let missing = try #require(MusicProvider(rawValue: "uninstalled-test-platform"))
        #expect(!missing.isAvailable)
        #expect(missing.platform is UnavailablePlatform)
    }

    @Test(.enabled(if: FileManager.default.fileExists(atPath: ExternalPluginsSmokeTests.pluginsRoot.appendingPathComponent("netease/plugin.json").path)))
    func allFiveExternalPluginsActivateAndRegister() async throws {
        let names = ["bodian", "kugou", "netease", "qishui", "qq"]
        for name in names {
            let folder = Self.pluginsRoot.appendingPathComponent(name, isDirectory: true)
            let data = try Data(contentsOf: folder.appendingPathComponent("plugin.json"))
            let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)
            try manifest.validate(hostVersion: "1.0.0")

            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("coda-smoke-\(name)-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }

            let runtime = PluginRuntime(manifest: manifest, directory: folder, dataDirectory: tmp, legacyKeys: [])
            try await runtime.start()
            defer { runtime.stop() }

            let source = try #require(manifest.sources.first)
            let registration = try #require(runtime.sourceRegistrations[source.id])
            let platform = ScriptPlatform(runtime: runtime, source: source, registration: registration)

            #expect(!platform.descriptor.endpoints.isEmpty)
            for requirement in PlatformCapabilityContract.requirements {
                for feature in requirement.features where platform.descriptor.endpoints[feature] != nil {
                    #expect(requirement.isAdopted(platform),
                            "\(name) registers \(feature) without adopting \(requirement.name)")
                }
            }

            switch name {
            case "netease":
                #expect(platform.descriptor.homeModules == [
                    .similar, .discovery(.trending), .discovery(.regional), .discovery(.playlists), .albums, .artists,
                ])
                #expect(platform.descriptor.homeFeed.map(\.slot) == [.playlists, .trending, .regional])
                #expect(platform.descriptor.homeFeed.allSatisfy { !$0.isOptional })
                #expect(platform.descriptor.endpoints[.personalizedSuggestions] != nil)
                #expect(platform.descriptor.endpoints[.regionalSongs] != nil)
                #expect(platform.descriptor.endpoints[.newAlbums] != nil)
                #expect(platform.descriptor.endpoints[.topArtists] != nil)
                #expect(platform.descriptor.endpoints[.radarPlaylists] != nil)
                #expect(platform.descriptor.commentsNeedLogin)
                #expect(platform.descriptor.keepsPlaylistsOffline)
                let fingerprint = try #require(platform.descriptor.sessionFingerprint)
                #expect(fingerprint() == nil)
                try platform.restoreSession(MusicAccount(id: "netease:42", provider: .netease, userID: "42",
                                                         nickname: "Tester", credentials: ["MUSIC_U": "token-123"]))
                #expect(fingerprint() == ScriptPlatform.sessionFingerprint(for: .netease, credentials: ["MUSIC_U": "token-123"]))
                try platform.clearSession()
                #expect(fingerprint() == nil)
            case "qq":
                #expect(platform.descriptor.homeModules == [
                    .similar, .discovery(.newSongs), .discovery(.playlists), .discovery(.radios), .albums, .artists,
                ])
                #expect(platform.descriptor.homeContinuousMix == .guessYouLike)
                #expect(platform.descriptor.dailySongsTitle == "每日 30 首")
                #expect(platform.descriptor.endpoints[.personalizedSuggestions] != nil)
            case "kugou":
                #expect(platform.descriptor.homeModules == [
                    .discovery(.trending), .discovery(.init("forYou")), .discovery(.newSongs), .discovery(.init("hiddenGems")),
                    .discovery(.playlists), .albums, .artists,
                ])
            case "qishui":
                #expect(platform.descriptor.homeModules == [.scenes, .discovery(.radios)])
                #expect(platform.descriptor.homeContinuousMix == .scenes)
                #expect(platform.has("coda.home@1", "getListeningScenes"))
                #expect(platform.has("coda.home@1", "getSceneFeed"))
            case "bodian":
                #expect(platform.descriptor.homeModules == [
                    .discovery(.init("encounterSongs")), .discovery(.init("similarSongs")),
                    .discovery(.init("personalPlaylists")), .discovery(.init("treasurePlaylists")),
                    .discovery(.init("themePlaylists")),
                ])
                #expect(platform.descriptor.homeDailyTitle == "潮趣日推")
                #expect(platform.has("playback.audio@1", "qualityOptions"))
                #expect(platform.descriptor.endpoints[.audioQualities] != nil)
            default: break
            }
        }
    }
}

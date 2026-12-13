import CryptoKit
import Foundation
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import CodaCore

@Suite("Plugin packages and platforms")
struct PluginPlatformTests {
    private static func folder(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("coda-plugin-pkg-\(UUID())", isDirectory: true)
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        return root
    }

    private static func zip(_ folder: URL, inside top: String? = nil) throws -> Data {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("coda-plugin-\(UUID()).codaplugin")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        if let top {
            process.currentDirectoryURL = folder.deletingLastPathComponent()
            process.arguments = ["-qr", output.path, top]
        } else {
            process.currentDirectoryURL = folder
            process.arguments = ["-qr", output.path, "."]
        }
        try process.run()
        process.waitUntilExit()
        return try Data(contentsOf: output)
    }

    @Test func archivesUnpackAndDigestTheSameWay() throws {
        let source = try Self.folder([
            "plugin.json": #"{"coda":1,"id":"demo","name":"Demo","version":"1.0.0","main":"index.js","sources":[{"id":"demo","name":"Demo","requires":["search@1"]}]}"#,
            "index.js": "module.exports.activate = function () {};\n",
            "lib/util.js": String(repeating: "// padding so deflate is used\n", count: 200),
        ])
        let digest = try PluginArchive.digest(of: source)
        for data in [try Self.zip(source)] {
            let target = FileManager.default.temporaryDirectory.appendingPathComponent("coda-plugin-out-\(UUID())")
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            try PluginArchive.extract(data, to: target)
            #expect(try PluginArchive.digest(of: target) == digest)
            #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent("lib/util.js").path))
        }

        // A package with one top folder unpacks from inside it.
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("coda-plugin-top-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let nested = parent.appendingPathComponent("demo", isDirectory: true)
        try FileManager.default.copyItem(at: source, to: nested)
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("coda-plugin-out-\(UUID())")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try PluginArchive.extract(try Self.zip(nested, inside: "demo"), to: target)
        #expect(try PluginArchive.digest(of: target) == digest)

        #expect(throws: PluginArchive.Failure.self) { try PluginArchive.extract(Data("not a zip".utf8), to: target) }
    }

    @Test func signaturesBindToTheDigest() throws {
        let source = try Self.folder(["plugin.json": "{}", "index.js": "1"])
        let digest = try PluginArchive.digest(of: source)
        let key = Curve25519.Signing.PrivateKey()
        let signature = PluginArchive.Signature(publicKey: key.publicKey.rawRepresentation.base64EncodedString(),
                                                signature: try key.signature(for: Data(digest.utf8)).base64EncodedString())
        try JSONEncoder().encode(signature).write(to: source.appendingPathComponent(PluginArchive.signatureFile))
        // The signature file itself is outside the digest.
        #expect(try PluginArchive.digest(of: source) == digest)
        #expect(PluginArchive.signature(in: source)?.verifies(digest: digest) == true)
        try "2".write(to: source.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)
        #expect(PluginArchive.signature(in: source)?.verifies(digest: try PluginArchive.digest(of: source)) == false)
    }

    /// The SDK sample loads, passes validation and registers what it declares.
    @Test func sdkSampleActivates() async throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("PluginSDK/sample", isDirectory: true)
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(contentsOf: folder.appendingPathComponent("plugin.json")))
        try manifest.validate(hostVersion: "1.0.0")
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("coda-plugin-sample-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let runtime = PluginRuntime(manifest: manifest, directory: folder, dataDirectory: data, legacyKeys: [])
        try await runtime.start()
        defer { runtime.stop() }
        let registration = try #require(runtime.sourceRegistrations["sample-previews"])
        for capability in manifest.sources[0].requires { #expect(registration.capabilities[capability] != nil, "\(capability)") }
        let charts = try await runtime.invoke(source: "sample-previews", capability: "coda.charts@1", member: "getToplists")
        #expect(charts.array?.first?["type"] == "chart")
        #expect(charts.array?.first?["title"]?.string?.isEmpty == false)
    }

    @MainActor
    @Test func scriptPlatformServesSearchStreamsAndLyrics() async throws {
        let manifest = PluginManifest(coda: 1, id: "demo-music", name: .init("Demo Music"), version: "1.0.0", main: "index.js",
                                      permissions: ["storage"], hosts: [],
                                      sources: [.init(id: "demo-music", name: .init("演示音乐"),
                                                      mark: .init(glyph: "演", palette: ["#112233", "#223344", "#334455", "#445566"]),
                                                      requires: ["search@1", "playback.audio@1", "lyrics@1"])])
        let runtime = try PluginRuntimeTests.runtime("""
        module.exports.activate = function (coda) {
          coda.sources.register({
            id: 'demo-music',
            capabilities: {
              'search@1': {
                searchSongs: function (keyword, limit, offset) {
                  return { total: 1, items: [{ id: 'm-1', title: keyword + ' song', artists: [{ id: 'a1', name: '歌手' }],
                                              album: { id: 'al1', name: '专辑' }, durationMs: 180000, data: { mid: 'XYZ' } }] };
                },
              },
              'playback.audio@1': {
                qualities: ['standard', 'exhigh'],
                getAudioSource: function (song, quality) {
                  if (song.data.mid !== 'XYZ') throw coda.sources.error('not-found', 'lost data');
                  return { url: 'https://cdn.example.com/a.mflac', quality: quality, bitrate: 320,
                           encryption: { scheme: 'qmc', key: 'abc' } };
                },
              },
              'lyrics@1': {
                getLyrics: function (song) { return { lrc: '[00:01.00]' + song.title }; },
              },
            },
          });
        };
        """, manifest: manifest)
        try await runtime.start()
        defer { runtime.stop() }
        let registration = try #require(runtime.sourceRegistrations["demo-music"])
        let platform = ScriptPlatform(runtime: runtime, source: manifest.sources[0], registration: registration)

        let descriptor = platform.descriptor
        #expect(descriptor.name == "演示音乐")
        #expect(descriptor.glyph == "演")
        #expect(descriptor.palette.first == 0x112233)
        #expect(descriptor.endpoints[.searchSongs] != nil)
        #expect(descriptor.endpoints[.playback] != nil)
        #expect(descriptor.endpoints[.lyrics] != nil)
        #expect(descriptor.endpoints[.comments] == nil)
        #expect(descriptor.audioSource != nil)

        try await MusicProviderContext.scope(platform.provider) { try await Self.exercise(platform) }
    }

    @MainActor
    private static func exercise(_ platform: ScriptPlatform) async throws {
        let page = try await platform.search("晴天", kind: .songs, limit: 10, offset: 0)
        let track = try #require(page.songs?.first)
        #expect(track.name == "晴天 song")
        #expect(page.songCount == 1)

        let song = try PlatformCatalogStore.shared.song(track.id)
        #expect(song.source == MusicProvider(rawValue: "demo-music"))
        #expect(song.reference.pluginData?["mid"]?.string == "XYZ")

        let stream = try await platform.stream(for: song, quality: .exhigh, level: "exhigh", single: true)
        let url = try #require(stream.url.flatMap(URL.init(string:)))
        #expect(stream.level == "exhigh")
        #expect(stream.bitrate == 320)
        #expect(url.absoluteString != "https://cdn.example.com/a.mflac", "the decryption key travels with the address")

        let options = try await platform.qualityOptions(for: song, id: track.id)
        #expect(options.map(\.quality) == [.standard, .exhigh])

        let lyrics = try await platform.lyric(for: song)
        #expect(lyrics.lrc?.lyric == "[00:01.00]晴天 song")

        await #expect(throws: MusicProviderError.self) { try await platform.toplists() }
    }

    @Test @MainActor func scriptPlatformHomeModulesFeedSongsAndScenes() async throws {
        let manifest = PluginManifest(
            coda: 1, id: "demo-home", name: .init("演示首页"), version: "1.0.0", main: "index.js",
            sources: [.init(id: "demo-home", name: .init("演示首页"),
                            requires: ["catalog@1", "coda.home@1", "coda.browse@1"])])
        let runtime = try PluginRuntimeTests.runtime("""
        module.exports.activate = function (coda) {
          coda.sources.register({
            id: 'demo-home',
            capabilities: {
              'catalog@1': {
                getSimilarSongs: function (song, limit) { return []; },
              },
              'coda.browse@1': {
                getNewAlbums: function (limit, offset) { return []; },
                getTopArtists: function (limit) { return []; },
              },
              'coda.home@1': {
                blocks: [
                  { slot: 'playlists', title: '推荐歌单', layout: 'playlists', optional: false },
                  { slot: 'trending', title: '近期热播', layout: 'songs', optional: false },
                ],
                getHomeFeed: function (refresh) {
                  return {
                    playlists: [
                      { id: 'pl-daily', title: '今日日推', isDaily: true, playCount: 100 },
                      { id: 'pl-1', title: refresh ? '刷新歌单' : '普通歌单', playCount: 12345, copywriter: '编辑推荐', creatorName: '官方' },
                    ],
                  };
                },
                getHomeSongs: function (areaId) {
                  return [{ id: 's-' + areaId, title: '区域 ' + areaId, artists: '歌手', durationMs: 120000 }];
                },
                getListeningScenes: function () {
                  return [{ title: '默认推荐', mode: 'default', sceneId: null }, { title: '夜晚', mode: 'night', sceneId: 9 }];
                },
                getSceneFeed: function (req) {
                  return {
                    songs: [{ id: 'sf-1', title: '场景歌曲 ' + req.scene.mode, artists: '歌手', durationMs: 180000 }],
                    state: { startedAt: req.state.startedAt, requestCount: req.state.requestCount + 1, cursor: 'c2', hasMore: true },
                  };
                },
              },
            },
          });
        };
        """, manifest: manifest)
        try await runtime.start()
        defer { runtime.stop() }
        let registration = try #require(runtime.sourceRegistrations["demo-home"])
        let platform = ScriptPlatform(runtime: runtime, source: manifest.sources[0], registration: registration)

        // Omitting `modules` still surfaces similar, albums and artists when those capabilities exist.
        #expect(platform.descriptor.homeModules == [.similar, .discovery(.playlists), .discovery(.trending), .albums, .artists])
        #expect(platform.descriptor.endpoints[.regionalSongs] != nil)

        try await MusicProviderContext.scope(platform.provider) {
            let feed = try await platform.homeFeed(refresh: true)
            guard case .playlists(let playlists) = feed[.playlists] else {
                Issue.record("Expected playlists in homeFeed")
                return
            }
            #expect(playlists.count == 2)
            #expect(platform.isDailyPlaylist(playlists[0].id))
            #expect(!platform.isDailyPlaylist(playlists[1].id))
            #expect(playlists[1].name == "刷新歌单")
            #expect(playlists[1].playCount == 12345)
            #expect(playlists[1].copywriter == "编辑推荐")
            #expect(playlists[1].creator?.nickname == "官方")

            let regional = try await platform.homeSongs(areaID: 7)
            #expect(regional.first?.name == "区域 7")

            let scenes = try await platform.listeningScenes()
            #expect(scenes.map(\.mode) == ["default", "night"])
            #expect(scenes.last?.sceneID == 9)

            let initial = QishuiFeedState(kind: .scene(scenes[1]), startedAt: 1000)
            let page = try await platform.continueQishuiFeed(initial, excluding: [], played: [])
            #expect(page.songs.first?.name == "场景歌曲 night")
            #expect(page.state.requestCount == 1)
            #expect(page.state.cursor == "c2")
        }
    }

    /// Detail pages show who made a list, the artist's catalog and the album artist's picture.
    @MainActor
    @Test func scriptPlatformCarriesCreatorsCountsAndArtistPictures() async throws {
        let id = "demo-credits"
        let manifest = PluginManifest(coda: 1, id: id, name: .init("Demo Credits"), version: "1.0.0", main: "index.js",
                                      sources: [.init(id: id, name: .init("资料测试"),
                                                      requires: ["search@1", "library@1", "catalog@1"])])
        let runtime = try PluginRuntimeTests.runtime("""
        module.exports.activate = function (coda) {
          const other = { id: 'p-other', title: '别人的歌单', ownerId: '7', creatorName: '小明', creatorAvatarUrl: 'https://cdn.example.com/ming.jpg', playCount: 88 };
          coda.sources.register({
            id: 'demo-credits',
            capabilities: {
              'search@1': {
                searchAlbums: function () { return { items: [{ id: 'al-1', title: '专辑', artists: [{ id: 'a-1', name: '歌手' }], releaseDate: 1700000000000 }] }; },
                searchArtists: function () { return { items: [{ id: 'a-9', name: '歌手九' }] }; },
              },
              'library@1': {
                getUserPlaylists: function () {
                  return [{ id: 'p-mine', title: '我的歌单', ownerId: '42', isOwned: true }, Object.assign({ isOwned: false, isSubscribed: true }, other)];
                },
              },
              'catalog@1': {
                getPlaylistDetail: function (playlist) {
                  // Another listener's 「我喜欢」 is flagged as liked as well.
                  if (playlist.id === 'p-other') return { playlist: Object.assign({ description: '简介' }, other), songs: [], isLiked: true };
                  return { playlist: playlist, songs: [], isOwned: playlist.isOwned };
                },
                getAlbumDetail: function () {
                  return { album: { id: 'al-1', title: '专辑', artists: [{ id: 'a-1', name: '歌手', coverUrl: 'https://cdn.example.com/a1.jpg' }] },
                           songs: [{ id: 's-1', title: '歌', artists: [{ id: 'a-1', name: '歌手' }], durationMs: 1000 }] };
                },
                getArtistDetail: function () {
                  return { artist: { id: 'a-9', name: '歌手九', aliases: ['Nine'], songCount: 591, albumCount: 49 }, songs: [] };
                },
              },
            },
          });
        };
        """, manifest: manifest)
        try await runtime.start()
        defer { runtime.stop() }
        let platform = ScriptPlatform(runtime: runtime, source: manifest.sources[0],
                                      registration: try #require(runtime.sourceRegistrations[id]))
        // The base account is settled before this platform's context is entered.
        try #require(AccountStore.shared.provider != platform.provider)
        PlatformRegistry.register(platform)
        defer { PlatformRegistry.unregister(platform.provider) }
        try platform.restoreSession(MusicAccount(id: "\(id):42", provider: platform.provider, userID: "42", nickname: "本人",
                                                 credentials: ["userid": "42"], avatarURL: "https://cdn.example.com/me.jpg"))

        try await MusicProviderContext.scope(platform.provider) {
            let store = PlatformCatalogStore.shared
            // This platform is not the base one, yet its own lists carry its own account.
            let lists = try await platform.userPlaylists()
            #expect(lists[0].creator?.nickname == "本人")
            #expect(lists[0].creator?.avatarUrl == "https://cdn.example.com/me.jpg")
            #expect(AggregateMode.shared.isCreated(lists[0], on: platform.provider))
            #expect(lists[1].creator?.nickname == "小明")
            #expect(lists[1].creator?.avatarUrl == "https://cdn.example.com/ming.jpg")
            #expect(!AggregateMode.shared.isCreated(lists[1], on: platform.provider))

            let mine = try await store.playlistDetail(id: lists[0].id).playlist
            #expect(mine.creator?.nickname == "本人")
            let other = try await store.playlistDetail(id: lists[1].id).playlist
            #expect(other.creator?.nickname == "小明")
            #expect(other.creator?.avatarUrl == "https://cdn.example.com/ming.jpg")
            #expect(other.playCount == 88)
            #expect(other.description == "简介")

            let found = try #require(try await platform.search("专辑", kind: .albums, limit: 1, offset: 0).albums?.first)
            let album = try await platform.album(id: found.id).album
            #expect(album.artist?.picUrl == "https://cdn.example.com/a1.jpg")
            #expect(album.publishTime == 1_700_000_000_000, "a page without a date keeps the list entry's")
            // Opened again, after its songs registered the artist: the picture stays.
            #expect(try await platform.album(id: found.id).album.artist?.picUrl == "https://cdn.example.com/a1.jpg")

            let artist = try #require(try await platform.search("九", kind: .artists, limit: 1, offset: 0).artists?.first)
            let page = try await platform.artist(id: artist.id).artist
            #expect(page.musicSize == 591)
            #expect(page.albumSize == 49)
            #expect(page.alias == ["Nine"])
        }
    }

    @MainActor
    @Test func packagePickerAllowsAnyFileAndDirectoryStagingCopiesSource() async throws {
        #expect(PluginInstallFlow.packageContentTypes.contains(.item))
        #expect(PluginInstallFlow.packageContentTypes.contains(.codaPlugin))
        #expect(!PluginInstallFlow.packageContentTypes.contains(.folder))

        let source = try Self.folder([
            "plugin.json": #"{"coda":1,"id":"stage-copy-test","name":"Stage Copy","version":"1.0.0","main":"index.js","sources":[{"id":"stage-copy-test","name":"Stage Copy","requires":["search@1"]}]}"#,
            "index.js": "module.exports.activate = function () {};\n",
        ])
        defer { try? FileManager.default.removeItem(at: source) }

        let staged = try await PluginManager.shared.stage(fileAt: source)
        #expect(staged.directory.standardizedFileURL != source.standardizedFileURL)
        PluginManager.shared.discard(staged)
        #expect(FileManager.default.fileExists(atPath: source.appendingPathComponent("plugin.json").path))
        #expect(!FileManager.default.fileExists(atPath: staged.directory.path))
    }

    @MainActor
    @Test func scriptPlatformReadsChartMovementsAndPassesCommentBeforeCursor() async throws {
        let manifest = PluginManifest(coda: 1, id: "demo-charts", name: .init("Demo Charts"), version: "1.0.0", main: "index.js",
                                      permissions: [], hosts: [],
                                      sources: [.init(id: "demo-charts", name: .init("榜单测试"),
                                                      requires: ["coda.charts@1", "coda.comments@1"])])
        let runtime = try PluginRuntimeTests.runtime("""
        module.exports.activate = function (coda) {
          coda.sources.register({
            id: 'demo-charts',
            capabilities: {
              'coda.charts@1': {
                getToplists: function () {
                  return [{ id: 'chart-1', title: '飙升榜', type: 'chart' }];
                },
                getToplistPreview: function () {
                  return [
                    { song: { id: 's-1', title: '新歌', artists: '歌手', durationMs: 180000 }, previousRank: 0, growthRatio: 383 },
                    { song: { id: 's-2', title: '上升', artists: '歌手', durationMs: 180000 }, previousRank: 5 },
                  ];
                },
              },
              'coda.comments@1': {
                needsLogin: true,
                getComments: function (song, sort, offset, limit, before) {
                  return {
                    comments: [{ id: '1', content: 'before=' + before, time: 1700000000000, likedCount: 2, user: { id: 7, nickname: 'U' } }],
                    hasMore: false,
                  };
                },
              },
            },
          });
        };
        """, manifest: manifest)
        try await runtime.start()
        defer { runtime.stop() }
        let registration = try #require(runtime.sourceRegistrations["demo-charts"])
        let platform = ScriptPlatform(runtime: runtime, source: manifest.sources[0], registration: registration)
        #expect(platform.descriptor.commentsNeedLogin)

        PlatformRegistry.register(platform)
        defer { PlatformRegistry.unregister(platform.provider) }

        try await MusicProviderContext.scope(platform.provider) {
            let charts = try await platform.toplistItems()
            let chart = try #require(charts.first)
            let preview = try await platform.toplistPreviewTracks(id: chart.id)
            #expect(preview.tracks.count == 2)
            #expect(preview.previousRanks[preview.tracks[0].id] == 0)
            #expect(preview.growthRatios[preview.tracks[0].id] == 383)
            #expect(preview.previousRanks[preview.tracks[1].id] == 5)
            #expect(preview.growthRatios[preview.tracks[1].id] == nil)

            let page = try await platform.songComments(id: preview.tracks[0].id, sort: .latest, offset: 5000, before: 1_700_000_000_000, limit: 20)
            #expect(page.comments.first?.content == "before=1700000000000")
        }
    }

    /// A mark may be a path or one character; Chinese characters draw too, not just the ring.
    @MainActor
    @Test func marksDrawPathsAndCharacters() async throws {
        func drawing(_ glyph: String?, shortName: String) async throws -> Path {
            let id = "demo-mark-\(UUID().uuidString.lowercased())"
            let manifest = PluginManifest(coda: 1, id: id, name: .init("Mark"), version: "1.0.0", main: "index.js",
                                          sources: [.init(id: id, name: .init(shortName), mark: .init(glyph: glyph), requires: ["search@1"])])
            let runtime = try PluginRuntimeTests.runtime("""
            module.exports.activate = function (coda) {
              coda.sources.register({ id: '\(id)', capabilities: { 'search@1': { searchSongs: function () { return []; } } } });
            };
            """, manifest: manifest)
            try await runtime.start()
            defer { runtime.stop() }
            let platform = ScriptPlatform(runtime: runtime, source: manifest.sources[0],
                                          registration: try #require(runtime.sourceRegistrations[id]))
            PlatformRegistry.register(platform)
            defer { PlatformRegistry.unregister(platform.provider) }
            return PlatformGlyph.drawing(for: platform.provider)
        }
        let ringOnly = try await drawing(nil, shortName: " ")
        let named = try await drawing(nil, shortName: "试听")
        #expect(named.description.count > ringOnly.description.count)
        #expect(try await drawing("试", shortName: "Other").description == named.description)
        #expect(try await drawing("12 2 m 22 22 l 2 22 l h", shortName: "Other").boundingRect == CGRect(x: 2, y: 2, width: 20, height: 20))
        #expect(try await drawing("not a path", shortName: "试听").description == named.description)
    }

    /// Songs known by their ID alone are read through `songs@1.getSongs`; the rest are left alone.
    @MainActor
    @Test func unnamedSongsAreReadFromThePlugin() async throws {
        let manifest = PluginManifest(coda: 1, id: "demo-songs", name: .init("Demo Songs"), version: "1.0.0", main: "index.js",
                                      sources: [.init(id: "netease", name: .init("Demo"), requires: ["songs@1"])])
        let runtime = try PluginRuntimeTests.runtime("""
        module.exports.activate = function (coda) {
          coda.sources.register({ id: 'netease', capabilities: { 'songs@1': {
            getSongs: function (songs) {
              if (songs.some(function (s) { return s.id === '990000000009'; })) throw coda.sources.error('network', 'offline');
              return songs.filter(function (s) { return s.id !== '990000000003'; }).reverse()
                .map(function (s) { return { id: s.id, title: 'asked ' + s.id + ' of ' + songs.length, artists: '歌手', durationMs: 1000 }; });
            },
          } } });
        };
        """, manifest: manifest)
        try await runtime.start()
        defer { runtime.stop() }
        let platform = ScriptPlatform(runtime: runtime, source: manifest.sources[0],
                                      registration: try #require(runtime.sourceRegistrations["netease"]))
        try await MusicProviderContext.scope(.netease) {
            let store = PlatformCatalogStore.shared
            let ids = [990_000_000_001, 990_000_000_002, 990_000_000_003, 990_000_000_009]
            let saved = ids.map { store.catalog.songs[$0] }
            defer { for (id, song) in Swift.zip(ids, saved) { store.catalog.songs[id] = song } }
            for id in ids { store.catalog.songs[id] = nil }
            _ = try store.register(try #require(PluginModels.song(["id": "990000000001", "title": "已知"], provider: .netease)))

            let songs = try await platform.songDetails(ids: Array(ids.prefix(3))).songs
            #expect(songs.map(\.id) == Array(ids.prefix(3)))
            #expect(songs.map(\.name) == ["已知", "asked 990000000002 of 2", ""])
            // A failed read leaves what is known.
            #expect(try await platform.songDetails(ids: [ids[0], ids[3]]).songs.map(\.name) == ["已知", ""])
        }
    }
}

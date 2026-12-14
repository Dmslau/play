import CryptoKit
import Foundation
import Testing
@testable import CodaCore

/// `coda-plugins/spotify` in the real plugin runtime, against a small stand-in
/// for Spotify's services (shapes as read by folia-major, 2026-10-08).
/// Runs under an id of its own, so the tokens of an installed plugin stay untouched.
extension PluginWebPageTests {
    private nonisolated static var spotifyFolder: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("coda-plugins/spotify")
    }
    private nonisolated static var hasSpotify: Bool {
        FileManager.default.fileExists(atPath: spotifyFolder.appendingPathComponent("plugin.json").path)
    }

    private func spotify(_ body: (PluginRuntime) async throws -> Void) async throws {
        FakeSpotify.shared.reset()
        var manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(contentsOf: Self.spotifyFolder.appendingPathComponent("plugin.json")))
        try manifest.validate(hostVersion: "0.1.7")
        manifest.id = "spotify-test-" + UUID().uuidString.lowercased()
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("coda-spotify-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let runtime = PluginRuntime(manifest: manifest, directory: Self.spotifyFolder, dataDirectory: data, legacyKeys: [],
                                    protocolClasses: [SpotifyStub.self])
        let secrets = PluginSecrets(pluginID: manifest.id, slots: ["session"], legacyKeys: [])
        defer {
            runtime.stop()
            try? secrets.set("session", nil)
            try? FileManager.default.removeItem(at: data)
        }
        try await runtime.start()
        try await body(runtime)
    }

    private func call(_ runtime: PluginRuntime, _ capability: String, _ member: String, _ arguments: JSONValue...) async throws -> JSONValue {
        try await runtime.invoke(source: "spotify", capability: capability, member: member, arguments)
    }
    private func errorCode(_ body: () async throws -> JSONValue) async -> String? {
        do { _ = try await body(); return nil } catch { return (error as? PluginError)?.code ?? "\(error)" }
    }
    private static let saved: JSONValue = ["userid": .string(FakeSpotify.userID), "grant": "g-1", "refresh_token": "refresh-1"]

    @Test(.enabled(if: PluginWebPageTests.hasSpotify)) func spotifyRegistersWithoutAudio() async throws {
        try await spotify { runtime in
            let source = runtime.manifest.sources[0]
            let registration = try #require(runtime.sourceRegistrations["spotify"])
            #expect(Set(registration.capabilities.keys) == Set(source.requires))
            let platform = ScriptPlatform(runtime: runtime, source: source, registration: registration)
            for requirement in PlatformCapabilityContract.requirements {
                for feature in requirement.features where platform.descriptor.endpoints[feature] != nil {
                    #expect(requirement.isAdopted(platform), "\(feature)")
                }
            }
            for feature: MusicServiceFeature in [.login, .profile, .searchSongs, .lyrics, .userPlaylists, .likedSongs, .favoriteChanges,
                                                 .playlistTrackAddition, .playlistCreation] {
                #expect(platform.descriptor.endpoints[feature] != nil, "\(feature)")
            }
            #expect(platform.descriptor.endpoints[.playback] == nil)
            #expect(platform.makeQRLogin()?.methods == [.web])
            #expect(await errorCode { try await self.call(runtime, "search@1", "searchSongs", "x", 20, 0) } == "auth-required")
        }
    }

    @Test(.enabled(if: PluginWebPageTests.hasSpotify)) func spotifySignsInWithPKCE() async throws {
        let page = SignInPage()
        let installed = PluginServices.interface
        PluginServices.interface = page
        defer { PluginServices.interface = installed }
        try await spotify { runtime in
            let login = try await self.call(runtime, "auth@1", "webLogin", [:])
            let asked = try #require(page.asked)
            #expect(asked["redirect_uri"] == "http://127.0.0.1:5588/login")
            #expect(asked["code_challenge_method"] == "S256")
            let verifier = try #require(FakeSpotify.shared.lastTokenForm["code_verifier"])
            #expect((43...128).contains(verifier.count))
            let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            #expect(asked["code_challenge"] == challenge)
            #expect(FakeSpotify.shared.lastTokenForm["code"] == "a code/+")
            #expect(login["nickname"] == "听众")
            let credentials = try #require(login["credentials"])
            #expect(credentials["userid"]?.string == FakeSpotify.userID)
            #expect(try await self.call(runtime, "auth@1", "validate", credentials) == "valid")

            page.answer = { _ in "error=access_denied" }
            #expect(await self.errorCode { try await self.call(runtime, "auth@1", "webLogin", [:]) } == "cancelled")
            page.answer = { _ in "code=x&state=another" }
            #expect(await self.errorCode { try await self.call(runtime, "auth@1", "webLogin", [:]) } == "refused" )
        }
    }

    @Test(.enabled(if: PluginWebPageTests.hasSpotify)) func spotifyRenewsItsTokens() async throws {
        try await spotify { runtime in
            _ = try await self.call(runtime, "auth@1", "restoreSession", Self.saved)
            // Requests side by side share one renewal.
            let playlists = try await self.call(runtime, "library@1", "getUserPlaylists").array ?? []
            #expect(playlists.count == 4)
            #expect(FakeSpotify.shared.renewals == 1)
            let kept = try await self.call(runtime, "auth@1", "refreshSession", Self.saved)
            #expect(kept["credentials"]?["refresh_token"] == "refresh-2")
            #expect(kept["credentials"]?["userid"]?.string == FakeSpotify.userID)
            // A token Spotify took back is renewed once.
            FakeSpotify.shared.revokeAccess()
            _ = try await self.call(runtime, "library@1", "getUserAlbums")
            #expect(FakeSpotify.shared.renewals == 2)
            // A dead sign-in says so.
            FakeSpotify.shared.revokeAccess(); FakeSpotify.shared.refresh = "gone"
            #expect(await self.errorCode { try await self.call(runtime, "library@1", "getLikedSongs") } == "auth-required")
            #expect(try await self.call(runtime, "auth@1", "validate", Self.saved) == "invalid")
        }
    }

    @Test(.enabled(if: PluginWebPageTests.hasSpotify)) func spotifyReadsTheLibrary() async throws {
        try await spotify { runtime in
            _ = try await self.call(runtime, "auth@1", "restoreSession", Self.saved)
            let provider = try #require(MusicProvider(rawValue: "spotify"))
            let playlists = PluginModels.playlists(try await self.call(runtime, "library@1", "getUserPlaylists"), provider: provider)
            #expect(playlists.map(\.name) == ["已点赞的歌曲", "Mine", "Theirs", "Big"])
            #expect(playlists.map(\.isOwned) == [true, true, false, true])
            #expect(playlists[0].trackCount == 1203)
            let liked = PluginModels.songs(try await self.call(runtime, "library@1", "getLikedSongs"), provider: provider)
            #expect(liked.count == 1203)
            #expect(Set(liked.map(\.platformHandle)).count == 1203)
            #expect(liked[0].artists == "歌手 A / 歌手 B")
            #expect(liked[0].album == "专辑")
            #expect(liked[0].duration == 200)
            #expect(liked[0].coverURL?.absoluteString == "https://i.scdn.co/image/large")

            let detail = try await self.call(runtime, "catalog@1", "getPlaylistDetail", PluginModels.json(playlists[1]))
            // The podcast episode and the local file are left out.
            #expect(detail["songs"]?.array?.count == 2)
            #expect(detail["isOwned"] == true)
            let album = try await self.call(runtime, "catalog@1", "getAlbumDetail", ["id": .string(FakeSpotify.id("al", 1))])
            #expect(album["songs"]?.array?.first?["album"]?["name"] == "专辑")
            #expect(album["album"]?["trackCount"] == 2)
        }
    }

    @Test(.enabled(if: PluginWebPageTests.hasSpotify)) func spotifySearchDropsRepeatedRows() async throws {
        try await spotify { runtime in
            _ = try await self.call(runtime, "auth@1", "restoreSession", Self.saved)
            var ids: [String] = []
            var more = true
            while more {
                let page = try await self.call(runtime, "search@1", "searchSongs", "晴天", 20, .number(Double(ids.count)))
                ids += page["items"]?.array?.compactMap { $0["id"]?.string } ?? []
                more = page["hasMore"]?.bool == true
                try #require(ids.count <= 400)
            }
            #expect(ids.count == 100)
            #expect(Set(ids).count == ids.count)
            let link = "https://open.spotify.com/playlist/\(FakeSpotify.id("pl", 1))?si=abc"
            #expect(try await self.call(runtime, "search@1", "searchPlaylists", .string(link), 20, 0)["items"]?.array?.first?["title"] == "Mine")
            #expect(try await self.call(runtime, "search@1", "searchPlaylists", "普通文字", 20, 0)["items"]?.array?.isEmpty == true)
        }
    }

    @Test(.enabled(if: PluginWebPageTests.hasSpotify)) func spotifyFillsTheHomePage() async throws {
        try await spotify { runtime in
            #expect(await self.errorCode { try await self.call(runtime, "coda.home@1", "getHomeFeed", false) } == "auth-required")
            _ = try await self.call(runtime, "auth@1", "restoreSession", Self.saved)
            let source = runtime.manifest.sources[0]
            let platform = ScriptPlatform(runtime: runtime, source: source, registration: try #require(runtime.sourceRegistrations["spotify"]))
            #expect(platform.descriptor.homeFeed.map(\.slot.rawValue) == ["madeForYou", "playlists", "similarSongs"])
            #expect(platform.descriptor.homeFeed.allSatisfy { $0.requiresLogin })
            #expect(platform.descriptor.homeContinuousMix == .personalFM)

            func titles(_ value: JSONValue?) -> [String] { PluginModels.items(value).compactMap { $0["title"]?.string } }
            let feed = try await self.call(runtime, "coda.home@1", "getHomeFeed", false)
            #expect(titles(feed["madeForYou"]) == ["Daily Mix 1", "Daily Mix 2", "Weekly"])
            #expect(feed["madeForYou"]?.array?.compactMap { $0["isDaily"]?.bool } == [true])
            // The album and the artist among the home page's entries are no playlists.
            #expect(titles(feed["playlists"]) == ["Hits"])
            #expect(titles(feed["similarSongs"]) == ["歌 501", "歌 502", "歌 503", "歌 504"])
            #expect(titles(try await self.call(runtime, "recommendations@1", "getDailySongs")) == ["歌 1", "歌 2"])
            #expect(titles(try await self.call(runtime, "recommendations@1", "getRecommendedCollections", 10)) == ["Daily Mix 2", "Weekly"])
            #expect(titles(try await self.call(runtime, "coda.browse@1", "getNewAlbums", 30, 0)) == ["新专辑"])

            // Three at a time, none twice.
            let first = titles(try await self.call(runtime, "recommendations@1", "getPersonalFm"))
            let second = titles(try await self.call(runtime, "recommendations@1", "getPersonalFm"))
            #expect(first == ["歌 501", "歌 502", "歌 503"])
            #expect(second == ["歌 504"])

            let shelves = try await self.call(runtime, "explore@1", "getShelves").array ?? []
            #expect(shelves.compactMap { $0["title"]?.string } == ["推荐歌单", "每日", "热门"])
            #expect(titles(try await self.call(runtime, "explore@1", "getSectionItems", "recommended", 0, 50)).count == 4)
            for shelf in shelves.dropFirst() {
                let page = try await self.call(runtime, "explore@1", "getSectionItems", shelf["id"]!, 0, 50)
                #expect(!titles(page).isEmpty)
                #expect(page["hasMore"] == false)
            }
            // One part refused leaves the others; all of them refused is told.
            FakeSpotify.shared.failing = ["home"]
            let partly = try await self.call(runtime, "coda.home@1", "getHomeFeed", true)
            #expect(partly["playlists"] == nil)
            #expect(titles(partly["madeForYou"]).count == 3)
            FakeSpotify.shared.outdated = true
            _ = try await self.call(runtime, "auth@1", "logout")
            _ = try await self.call(runtime, "auth@1", "restoreSession", ["userid": .string(FakeSpotify.userID), "grant": "g-2", "refresh_token": .string(FakeSpotify.shared.refresh)])
            #expect(await self.errorCode { try await self.call(runtime, "coda.home@1", "getHomeFeed", true) } == "outdated")
        }
    }

    @Test(.enabled(if: PluginWebPageTests.hasSpotify)) func spotifyLyricsAreTimedByLineOrAbsent() async throws {
        try await spotify { runtime in
            _ = try await self.call(runtime, "auth@1", "restoreSession", Self.saved)
            func lyrics(_ n: Int) async throws -> JSONValue {
                try await self.call(runtime, "lyrics@1", "getLyrics", ["id": .string(FakeSpotify.id("tr", n))])
            }
            #expect(try await lyrics(1)["lrc"] == "[00:01.23]第一句\n[01:05.00]第二句")
            #expect(try await lyrics(2)["lrc"] == nil)
            #expect(try await lyrics(3)["lrc"] == nil)
        }
    }

    @Test(.enabled(if: PluginWebPageTests.hasSpotify)) func spotifyChangesTheAccount() async throws {
        try await spotify { runtime in
            let spotify = FakeSpotify.shared
            _ = try await self.call(runtime, "auth@1", "restoreSession", Self.saved)
            func song(_ n: Int) -> JSONValue { ["id": .string(FakeSpotify.id("tr", n)), "title": "x"] }
            func list(_ n: Int, owned: Bool) -> JSONValue { ["id": .string(FakeSpotify.id("pl", n)), "type": "playlist", "isOwned": .bool(owned)] }

            _ = try await self.call(runtime, "mutations@1", "likeSong", song(9), true)
            #expect(spotify.changes.last == "addToLibrary spotify:track:\(FakeSpotify.id("tr", 9))")
            // Song 1 is there already; song 9 goes in once.
            _ = try await self.call(runtime, "mutations@1", "updatePlaylistTracks", list(1, owned: true), [song(1), song(9), song(9)], true)
            #expect(spotify.changes.last == "addToPlaylist spotify:track:\(FakeSpotify.id("tr", 9))")
            _ = try await self.call(runtime, "mutations@1", "updatePlaylistTracks", list(1, owned: true), [song(2)], false)
            #expect(spotify.changes.last == "removeFromPlaylist uid-2")
            let made = try await self.call(runtime, "mutations@1", "createPlaylist", "新歌单", false)
            #expect(made["id"]?.string == FakeSpotify.id("pl", 7))
            #expect(spotify.changes.last == "addItemsToRootlist spotify:playlist:\(FakeSpotify.id("pl", 7))")

            // What must not go through: others' playlists, one's own "unfollowed", a refused or partial answer.
            let before = spotify.changes.count
            #expect(await self.errorCode { try await self.call(runtime, "mutations@1", "updatePlaylistTracks", list(2, owned: true), [song(9)], true) } == "read-only")
            #expect(await self.errorCode { try await self.call(runtime, "mutations@1", "subscribePlaylist", list(1, owned: false), false) } == "read-only")
            spotify.partial = true
            #expect(await self.errorCode { try await self.call(runtime, "mutations@1", "updatePlaylistTracks", list(1, owned: true), [song(9)], true) } == "incomplete")
            spotify.partial = false
            #expect(spotify.changes.count == before)
            spotify.refusing = true
            #expect(await self.errorCode { try await self.call(runtime, "mutations@1", "likeSong", song(9), true) } == "refused")
            spotify.refusing = false
            _ = try await self.call(runtime, "mutations@1", "subscribePlaylist", list(2, owned: false), false)
            #expect(spotify.changes.last == "removeItemsFromRootlist spotify:playlist:\(FakeSpotify.id("pl", 2))")
            spotify.outdated = true
            #expect(await self.errorCode { try await self.call(runtime, "library@1", "getLikedSongs") } == "outdated")
        }
    }

    @Test(.enabled(if: PluginWebPageTests.hasSpotify)) func spotifyOpensPublicPlaylistsSignedOut() async throws {
        let page = SignInPage()
        let installed = PluginServices.interface
        PluginServices.interface = page
        defer { PluginServices.interface = installed }
        try await spotify { runtime in
            let link = "https://open.spotify.com/intl-ja/playlist/\(FakeSpotify.id("pl", 5))"
            let found = try await self.call(runtime, "search@1", "searchPlaylists", .string(link), 20, 0)
            let item = try #require(found["items"]?.array?.first)
            #expect(item["title"] == "公开歌单")
            let songs = try await self.call(runtime, "catalog@1", "getPlaylistDetail", item)["songs"]?.array ?? []
            #expect(songs.count == 1)
            #expect(songs[0]["artists"]?.array?.compactMap { $0["name"]?.string } == ["Tyler, The Creator", "B"])
            #expect(FakeSpotify.shared.renewals == 0)
            #expect(page.toasts.isEmpty)
            // Spotify's page stops at a hundred songs: said, not passed over.
            let long = try await self.call(runtime, "catalog@1", "getPlaylistDetail", ["id": .string(FakeSpotify.id("pl", 6))])
            #expect(long["songs"]?.array?.count == 100)
            for _ in 0..<50 where page.toasts.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
            #expect(page.toasts.count == 1)
        }
    }
}

/// Answers the sign-in page as Spotify does after the user agreed.
@MainActor
private final class SignInPage: PluginInterfaceServices {
    var asked: [String: String]?
    var toasts: [String] = []
    var answer: ([String: String]) -> String = { "code=a%20code%2F%2B&state=\($0["state"]!)" }

    func openWebSession(_ request: PluginWebSessionRequest, plugin: PluginManifest) async throws -> PluginWebSessionResult {
        let items = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let values = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
        asked = values
        var query = answer(values)
        if !query.contains("state=") { query += "&state=\(values["state"]!)" }
        let address = "http://127.0.0.1:5588/login?" + query
        #expect(request.finishURLPrefixes.contains { address.hasPrefix($0) })
        return .init(url: address, cookies: [])
    }
    func openPage(_ request: PluginPageRequest, plugin: PluginManifest) -> any PluginPage { fatalError("unused") }
    func openExternal(_ url: URL) {}
    func toast(_ text: String, plugin: PluginManifest) { toasts.append(text) }
    func pickFile(types: [String], plugin: PluginManifest) async throws -> URL? { nil }
}

private final class FakeSpotify: @unchecked Sendable {
    static let shared = FakeSpotify()
    static let userID = String(SHA256.hash(data: Data("coda-spotify:me".utf8)).map { String(format: "%02x", $0) }.joined().prefix(24))
    static func id(_ kind: String, _ n: Int) -> String { kind + String(repeating: "0", count: 20 - String(n).count) + String(n) }

    private let lock = NSLock()
    var access = "", refresh = "refresh-1", renewals = 0, changes: [String] = [], lastTokenForm: [String: String] = [:]
    var refusing = false, partial = false, outdated = false, failing: Set<String> = []

    func reset() {
        lock.withLock {
            access = ""; refresh = "refresh-1"; renewals = 0; changes = []; lastTokenForm = [:]
            refusing = false; partial = false; outdated = false; failing = []
        }
    }
    func revokeAccess() { lock.withLock { access = "" } }

    private func track(_ n: Int) -> [String: Any] {
        ["__typename": "Track", "uri": "spotify:track:" + Self.id("tr", n), "name": "歌 \(n)",
         "artists": ["items": [["uri": "spotify:artist:" + Self.id("ar", 1), "profile": ["name": "歌手 A"]], ["uri": "", "profile": ["name": "歌手 B"]]]],
         "albumOfTrack": ["uri": "spotify:album:" + Self.id("al", 1), "name": "专辑",
                          "coverArt": ["sources": [["url": "https://i.scdn.co/image/small", "width": 64], ["url": "https://i.scdn.co/image/large", "width": 640]]]],
         "duration": ["totalMilliseconds": 200_000]]
    }
    private func playlist(_ n: Int) -> [String: Any] {
        let mine = n != 2
        return ["__typename": "Playlist", "uri": "spotify:playlist:" + Self.id("pl", n), "name": [1: "Mine", 2: "Theirs", 3: "Big"][n] ?? "",
                "ownerV2": ["data": ["name": mine ? "听众" : "别人", "username": mine ? "me" : "other"]],
                "currentUserCapabilities": ["canEditItems": mine, "canAdministratePermissions": mine], "following": true]
    }

    private func card(_ n: Int, _ name: String, _ prefix: String = "pl") -> [String: Any] {
        ["content": ["data": ["__typename": "Playlist", "uri": "spotify:playlist:" + prefix + String(repeating: "0", count: 22 - prefix.count - String(n).count) + String(n),
                              "name": name, "ownerV2": ["data": ["name": "Spotify", "username": "spotify"]]]]]
    }
    private func section(_ id: String, _ title: String, _ items: [[String: Any]]) -> [String: Any] {
        ["uri": "spotify:section:" + id, "data": ["title": ["transformedLabel": title]], "sectionItems": ["totalCount": items.count, "items": items]]
    }

    func respond(_ request: URLRequest, body: Data) -> (Int, Data) {
        lock.withLock {
            let url = request.url!
            func json(_ value: Any, _ status: Int = 200) -> (Int, Data) { (status, try! JSONSerialization.data(withJSONObject: value)) }
            if url.host == "accounts.spotify.com" {
                var parts = URLComponents(); parts.percentEncodedQuery = String(decoding: body, as: UTF8.self).replacingOccurrences(of: "+", with: "%20")
                lastTokenForm = Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
                if lastTokenForm["grant_type"] == "refresh_token" {
                    guard lastTokenForm["refresh_token"] == refresh else { return json(["error": "invalid_grant"], 400) }
                    renewals += 1
                    refresh = "refresh-\(renewals + 1)"
                }
                access = UUID().uuidString
                return json(["access_token": access, "refresh_token": refresh, "expires_in": 3600])
            }
            if url.host == "open.spotify.com" {
                var listed: [[String: Any]] = [
                    ["uri": "spotify:track:" + Self.id("tr", 1), "title": "T", "subtitle": "Tyler, The Creator,\u{a0}B", "duration": 1000],
                    ["uri": "spotify:episode:" + Self.id("ep", 1), "title": "E", "subtitle": "", "duration": 1]]
                if url.path.hasSuffix(Self.id("pl", 6)) {
                    listed = (1...100).map { ["uri": "spotify:track:" + Self.id("tr", $0), "title": "T", "subtitle": "A", "duration": 1000] }
                }
                let entity: [String: Any] = ["name": "公开歌单", "subtitle": "Spotify", "trackList": listed]
                let next = try! JSONSerialization.data(withJSONObject: ["props": ["pageProps": ["state": ["data": ["entity": entity]]]]])
                return (200, Data("<script id=\"__NEXT_DATA__\" type=\"application/json\">".utf8) + next + Data("</script>".utf8))
            }
            guard !access.isEmpty, request.value(forHTTPHeaderField: "Authorization") == "Bearer " + access else { return json([:] as [String: Any], 401) }
            if url.path.hasPrefix("/color-lyrics/") {
                guard request.value(forHTTPHeaderField: "app-platform") == "WebPlayer" else { return json([:] as [String: Any], 400) }
                let lines = [["startTimeMs": "1230", "words": "第一句"], ["startTimeMs": "65000", "words": "第二句"]]
                if url.path.hasSuffix(Self.id("tr", 1)) { return json(["lyrics": ["syncType": "LINE_SYNCED", "lines": lines]]) }
                if url.path.hasSuffix(Self.id("tr", 2)) { return json(["lyrics": ["syncType": "UNSYNCED", "lines": lines]]) }
                return json([:] as [String: Any], 404)
            }
            if url.path.hasPrefix("/inspiredby-mix/v2/seed_to_playlist/spotify:track:") {
                // The list begins with the song it was asked with.
                return json(["mediaItems": [["uri": "spotify:playlist:" + Self.id("ra", Int(url.path.suffix(5))!)]]])
            }
            if url.path == "/playlist/v2/playlist" { return json(["uri": "spotify:playlist:" + Self.id("pl", 7)]) }

            let asked = try! JSONSerialization.jsonObject(with: body) as! [String: Any]
            let name = asked["operationName"] as! String, v = asked["variables"] as! [String: Any]
            if outdated || failing.contains(name) { return json(["errors": [["message": "PersistedQueryNotFound"]]]) }
            let offset = v["offset"] as? Int ?? 0, limit = v["limit"] as? Int ?? 0
            func rows(_ total: Int, cap: Int = 500, _ make: (Int) -> [String: Any]) -> [[String: Any]] {
                (offset..<max(offset, min(total, offset + min(limit, cap)))).map(make)
            }
            func changed(_ key: String) -> (Int, Data) {
                if refusing { return json(["data": [name: NSNull()]]) }
                changes.append(name + " " + (v[key] as! [String]).joined(separator: ","))
                return json(["data": [name: ["__typename": "Done"]]])
            }
            switch name {
            case "profileAttributes": return json(["data": ["me": ["profile": ["username": "me", "name": "听众"]]]])
            case "fetchLibraryTracks":
                return json(["data": ["me": ["library": ["tracks": ["totalCount": 1203, "items": rows(1203) {
                    ["track": ["_uri": "spotify:track:" + Self.id("tr", $0 + 1), "data": self.track($0 + 1)]] }]]]]])
            case "libraryV3":
                let albums = (v["filters"] as? [String]) == ["Albums"]
                let items: [[String: Any]] = albums ? [] : rows(3) { ["item": ["data": self.playlist($0 + 1)]] }
                return json(["data": ["me": ["libraryV3": ["totalCount": albums ? 0 : 3, "items": items]]]])
            case "home":
                return json(["data": ["home": ["sectionContainer": ["sections": ["items": [section("home1", "热门", [card(9, "Hits"),
                    ["content": ["data": ["__typename": "Album", "uri": "spotify:album:" + Self.id("al", 1), "name": "A"]]],
                    ["content": ["data": ["__typename": "Artist", "uri": "spotify:artist:" + Self.id("ar", 1)]]]])]]]]]])
            case "homeSection": return json(["data": ["homeSections": ["sections": [section("home1", "热门", [card(9, "Hits"), card(10, "More")])]]]])
            case "browsePage":
                return json(["data": ["browse": ["sections": ["items": [
                    section("made1", "每日", [card(11, "Daily Mix 1", "37i9dQZF1E3"), card(12, "Daily Mix 2", "37i9dQZF1E3"), card(13, "Weekly")])]]]]])
            case "queryWhatsNewFeed":
                return json(["data": ["whatsNewFeedItems": ["items": [["content": ["data": ["__typename": "Album", "uri": "spotify:album:" + Self.id("al", 2), "name": "新专辑"]]]]]]])
            case "fetchPlaylist" where (v["uri"] as! String).contains(":ra"):
                let all = [Int((v["uri"] as! String).suffix(5))!, 501, 502, 503, 504].map { ["uid": "r-\($0)", "itemV2": ["data": track($0)]] as [String: Any] }
                var found = playlist(8)
                found["content"] = ["totalCount": all.count, "items": Array(all.dropFirst(offset).prefix(limit))]
                return json(["data": ["playlistV2": found]])
            case "fetchPlaylist":
                var found = playlist(Int((v["uri"] as! String).suffix(5))!)
                let all: [[String: Any]] = [
                    ["uid": "uid-1", "itemV2": ["data": track(1)]], ["uid": "uid-2", "itemV2": ["data": track(2)]],
                    ["uid": "uid-3", "itemV2": ["data": ["__typename": "Episode", "uri": "spotify:episode:" + Self.id("ep", 1), "name": "E"]]],
                    ["uid": "uid-4", "itemV2": ["data": ["__typename": "LocalTrack", "uri": "spotify:local:a:b:c:1", "name": "L"]]]]
                found["content"] = ["totalCount": 4, "items": Array(all.dropFirst(offset).prefix(limit))]
                var answer: [String: Any] = ["data": ["playlistV2": found]]
                if partial { answer["errors"] = [["message": "Some rows failed"]] }
                return json(answer)
            case "getAlbum":
                var one = track(1), two = track(2); one["albumOfTrack"] = nil; two["albumOfTrack"] = nil
                return json(["data": ["albumUnion": ["__typename": "Album", "uri": v["uri"]!, "name": "专辑",
                                                     "tracksV2": ["totalCount": 2, "items": [["track": one], ["track": two]]]]]])
            case "searchTracks":
                // Every page begins with the last fifth of the one before; a hundred songs in all.
                let from = max(0, offset - offset / 5)
                let items = (from..<max(from, min(100, from + limit))).map { ["item": ["data": self.track($0 + 1)]] }
                return json(["data": ["searchV2": ["tracksV2": ["totalCount": 24, "items": items]]]])
            case "addToLibrary", "removeFromLibrary": return changed("libraryItemUris")
            case "addToPlaylist": return changed("playlistItemUris")
            case "removeFromPlaylist": return changed("uids")
            case "addItemsToRootlist", "removeItemsFromRootlist": return changed("uris")
            default: return json(["errors": [["message": "unknown \(name)"]]])
            }
        }
    }
}

private final class SpotifyStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 16384)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[0..<count]) }
        }
        let (status, data) = FakeSpotify.shared.respond(request, body: body)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

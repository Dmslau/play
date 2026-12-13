import Foundation
import Testing
@testable import CodaCore

@Suite struct AMLLLyricsTests {
    // Synthetic document in the AMLL TTML layout; no song data.
    private let ttml = """
    <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata" \
    xmlns:itunes="http://music.apple.com/lyric-ttml-internal" xmlns:amll="http://www.example.com/ns/amll">\
    <head><metadata xmlns=""><ttm:agent type="person" xml:id="v1"/><ttm:agent type="other" xml:id="v2"/>\
    <amll:meta key="ncmMusicId" value="42"/><amll:meta key="musicName" value="测试之歌"/>\
    <amll:meta key="artists" value="甲"/><amll:meta key="artists" value="乙"/>\
    <amll:meta key="ttmlAuthorGithubLogin" value="someone"/></metadata></head>\
    <body dur="00:20.000"><div xmlns="" begin="00:01.000" end="00:20.000">\
    <p begin="00:01.000" end="00:03.000" ttm:agent="v1" itunes:key="L1">\
    <span begin="00:01.000" end="00:01.500">Hello</span> <span begin="00:01.500" end="00:03.000">world</span>\
    <span ttm:role="x-translation" xml:lang="zh-CN">你好世界</span>\
    <span ttm:role="x-bg"><span begin="00:02.000" end="00:02.400">(oh</span> <span begin="00:02.400" end="00:02.900">yeah)</span></span></p>\
    <p begin="00:04.000" end="00:06.000" ttm:agent="v2" itunes:key="L2">\
    <span begin="00:04.000" end="00:05.000">第二</span><span begin="00:05.000" end="00:06.000">句</span></p>\
    </div></body></tt>
    """

    private func track(id: Int = 42, name: String = "测试之歌", artist: String = "甲") throws -> Track {
        try JSONDecoder().decode(Track.self, from: Data(
            #"{"id":\#(id),"name":"\#(name)","ar":[{"id":2,"name":"\#(artist)"}],"al":{"id":3,"name":"专辑"},"dt":20000}"#.utf8))
    }

    @Test func parsesWordsTranslationsAgentsAndBackgroundVocals() throws {
        let lines = TTMLLyricParser.parse(ttml)
        #expect(lines.map(\.text) == ["Hello world", "第二句"])
        #expect(lines[0].syllables.map(\.text) == ["Hello ", "world"])
        #expect(lines[0].syllables.map(\.startTime) == [1, 1.5])
        #expect(lines[0].duration == 2)
        #expect(lines[0].translation == "你好世界")
        #expect(lines[0].agent?.alignment == .normal)
        #expect(lines[1].agent?.alignment == .flipped)
        #expect(lines[0].backgroundVocal?.text == "(oh yeah)")
        #expect(lines[0].backgroundVocal?.time == 2)
        #expect(lines[1].backgroundVocal == nil)
    }

    @Test func responseKeepsTTMLAndDerivesRawLyrics() throws {
        let response = try AMLLLyricsAPI.response(ttml: ttml)
        #expect(response.ttml?.lyric == ttml)
        #expect(response.lrc?.lyric == "[00:01.000]Hello world\n[00:04.000]第二句")
        #expect(response.yrc?.lyric?.hasPrefix("[1000,2000](1000,500,0)Hello (1500,1500,0)world") == true)
        #expect(response.tlyric?.lyric == "[00:01.000]你好世界")
        #expect(response.lyricUser?.nickname == "someone")

        let parsed = LyricsParser.parse(response)
        #expect(parsed.lines.map(\.text) == ["Hello world", "第二句"])
        #expect(parsed.lines[0].words?.count == 2)
        #expect(parsed.lines[0].translation == "你好世界")
        #expect(parsed.lines[0].background?.text == "(oh yeah)")
        #expect(parsed.lines[0].background?.words?.map(\.text) == ["(oh ", "yeah)"])
        #expect(parsed.timeline?.first?.id.hasPrefix("ttml:") == true)
    }

    @Test func curatedTTMLOutranksEquallyMatchedPlatformLyrics() throws {
        let track = try track()
        let ttmlResponse = try AMLLLyricsAPI.response(ttml: ttml)
        var plain = ttmlResponse
        plain.ttml = nil
        let candidates = [
            LyricsCandidate(source: .netease, id: "42", title: track.name, artists: ["甲"], album: nil,
                            duration: track.duration, response: plain, matchedByID: true),
            LyricsCandidate(source: .amll, id: "42", title: track.name, artists: ["甲"], album: nil,
                            duration: track.duration, response: ttmlResponse, matchedByID: true),
        ]
        #expect(LyricsMatching.best(candidates, for: track)?.source == .amll)
    }

    @Test func idHitMustAgreeWithEmbeddedNames() throws {
        let own = try track()
        #expect(AMLLLyricsAPI.idMatchAgrees(title: "测试之歌", artists: ["甲", "乙"], track: own))
        #expect(AMLLLyricsAPI.idMatchAgrees(title: "测试之歌 (Live)", artists: ["丙"], track: own))
        #expect(AMLLLyricsAPI.idMatchAgrees(title: "别的歌", artists: ["甲"], track: own))
        #expect(!AMLLLyricsAPI.idMatchAgrees(title: "别的歌", artists: ["丙"], track: own))
        #expect(AMLLLyricsAPI.idMatchAgrees(title: nil, artists: [], track: own))
    }

    @Test func indexKeepsNewestSubmissionAndPrefersPlatformFolders() {
        let jsonl = """
        {"metadata":[["musicName",["A"]],["artists",["X"]],["ncmMusicId",["1"]]],"rawLyricFile":"100-a.ttml"}
        {"metadata":[["musicName",["B"]],["artists",["Y"]],["qqMusicId",["00mid"]]],"rawLyricFile":"200-b.ttml"}
        {"metadata":[["musicName",["A"]],["artists",["X"]],["ncmMusicId",["1"]]],"rawLyricFile":"300-a.ttml"}
        {"metadata":[["musicName",["C"]],["artists",["Z"]]],"rawLyricFile":"400-c.ttml"}
        not json
        """
        let entries = AMLLLyricsIndexEntry.parse(jsonl: jsonl)
        #expect(entries.map(\.rawLyricFile) == ["300-a.ttml", "200-b.ttml", "400-c.ttml"])
        #expect(entries.map(\.path) == ["ncm-lyrics/1.ttml", "qq-lyrics/00mid.ttml", "raw-lyrics/400-c.ttml"])
    }
}

/// Hits the AMLL mirrors and the database index; run with CODA_AMLL_LIVE=1.
@Suite struct AMLLLyricsLiveTests {
    private func track(id: Int, name: String, artist: String, seconds: Int) throws -> Track {
        try JSONDecoder().decode(Track.self, from: Data(
            #"{"id":\#(id),"name":"\#(name)","ar":[{"id":2,"name":"\#(artist)"}],"al":{"id":3,"name":"Idol"},"dt":\#(seconds * 1000)}"#.utf8))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CODA_AMLL_LIVE"] == "1"))
    func findsByNeteaseIDAndByMetadata() async throws {
        let byID = try await AMLLLyricsAPI.candidates(for: track(id: 2048982668, name: "Idol", artist: "YOASOBI", seconds: 210))
        let own = try #require(byID.first)
        #expect(own.matchedByID)
        #expect(LyricsParser.parse(own.response).lines.contains { ($0.words?.count ?? 0) > 1 })

        let start = Date()
        let byName = try await AMLLLyricsAPI.candidates(for: track(id: 7, name: "Idol", artist: "YOASOBI", seconds: 210))
        print("AMLL metadata lookup took \(Date().timeIntervalSince(start))s")
        #expect(byName.first.map { !$0.matchedByID } == true)
    }
}

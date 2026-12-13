import Foundation

/// What a search hit is, independent of the platform that lists it.
///
/// Strict on purpose: a duplicate row is a smaller mistake than hiding another
/// recording, album or artist behind the wrong one.
struct SearchIdentity {
    private enum Kind { case song, album, artist }

    private let kind: Kind
    /// Normalized title; empty for artists.
    private let base: String
    /// Recognised recordings (Live, 伴奏, Remix …) and other named editions.
    private let editions: Set<String>
    /// Every spelling of each credited artist, the main artist first.
    private let artists: [Set<String>]
    private let durationMS: Int
    private let trackCount: Int
    /// The song's normalized album title; empty for albums and artists.
    private let album: String

    /// Songs need their album: platforms list karaoke tracks, uploads and
    /// look-alikes under the very title, singer and length, but without the
    /// album, so a song without one never stands for another platform's.
    static func song(_ track: Track) -> SearchIdentity? {
        let album = albumKey(track.album.name)
        guard !album.isEmpty else { return nil }
        return make(.song, title: track.name, artists: track.artists.map(\.name), durationMS: track.durationMS, album: album)
    }

    /// "叶惠美" and "葉惠美 (Deluxe)" are one album to a song on it.
    private static func albumKey(_ name: String) -> String {
        let parsed = RecordingTitle(name)
        return parsed.base.isEmpty ? RecordingMatcher.normalized(name) : parsed.base
    }

    static func album(_ album: AlbumSummary) -> SearchIdentity? {
        Self.album(named: album.name, artist: album.artistName, trackCount: album.size)
    }

    static func album(named name: String, artist: String, trackCount: Int) -> SearchIdentity? {
        make(.album, title: name, artists: [artist], trackCount: trackCount)
    }

    static func artist(_ artist: ArtistSummary) -> SearchIdentity? {
        // Every platform has its own "周杰伦." and "周杰伦♚"; they are not one person.
        guard !isDecorated(artist.name) else { return nil }
        let spellings = spellings(of: artist.name)
        return spellings.isEmpty ? nil : SearchIdentity(kind: .artist, base: "", editions: [], artists: [spellings],
                                                        durationMS: 0, trackCount: 0, album: "")
    }

    private static func make(_ kind: Kind, title: String, artists: [String],
                             durationMS: Int = 0, trackCount: Int = 0, album: String = "") -> SearchIdentity? {
        let parsed = RecordingTitle(title)
        let base = parsed.base.isEmpty ? RecordingMatcher.normalized(title) : parsed.base
        let credited = artists.flatMap(credits).map(spellings).filter { !$0.isEmpty }
        guard !base.isEmpty, !credited.isEmpty else { return nil }
        let named = parsed.annotations.filter { isEdition($0) && !plainEditions.contains($0) }
        return SearchIdentity(kind: kind, base: base, editions: parsed.versions.union(named), artists: credited,
                              durationMS: durationMS, trackCount: trackCount, album: album)
    }

    /// Two hits can only be the same when they share one of these.
    var buckets: Set<String> { kind == .artist ? artists[0] : [base] }

    func matches(_ other: SearchIdentity) -> Bool {
        guard kind == other.kind, base == other.base, editions == other.editions else { return false }
        switch kind {
        case .artist: return !artists[0].isDisjoint(with: other.artists[0])
        case .song: return album == other.album && sharesMainArtist(with: other) && sameLength(as: other)
        case .album: return sharesMainArtist(with: other) && sameSize(as: other)
        }
    }

    /// Each side's main artist must be credited by the other: a cover that lists
    /// the original singer second is still a cover.
    private func sharesMainArtist(with other: SearchIdentity) -> Bool {
        other.artists.contains { !$0.isDisjoint(with: artists[0]) }
            && artists.contains { !$0.isDisjoint(with: other.artists[0]) }
    }

    private func sameLength(as other: SearchIdentity) -> Bool {
        guard durationMS > 0, other.durationMS > 0 else { return false }
        // Concerts repeat a song at almost the same length.
        return abs(durationMS - other.durationMS) <= (editions.contains("live") ? 1_000 : 3_000)
    }

    /// Platforms miss a few tracks of the same album, but a single is not its album.
    private func sameSize(as other: SearchIdentity) -> Bool {
        guard trackCount > 0, other.trackCount > 0 else { return true }
        let (small, large) = (min(trackCount, other.trackCount), max(trackCount, other.trackCount))
        return large - small <= 2 ? (small > 1 || large == 1) : Double(small) >= Double(large) * 0.7
    }

    private static func credits(_ text: String) -> [String] {
        // "Earth, Wind & Fire" stays one artist when written the same way on both platforms.
        let parts = RecordingMatcher.credits(in: text)
        return parts.count > 1 ? parts + [text] : parts
    }

    /// "Taylor Swift (泰勒·斯威夫特)" answers to both names.
    private static func spellings(of name: String) -> Set<String> {
        if isDecorated(name) { return [name.trimmingCharacters(in: .whitespaces).lowercased()] }
        return RecordingArtistName.spellings(of: name)
    }

    /// A look-alike of another name: a symbol in it, or punctuation after Chinese text.
    private static func isDecorated(_ name: String) -> Bool {
        name.range(of: #"\p{So}|[\p{Han}][.。·,，'~_\-]+\s*$"#, options: .regularExpression) != nil
    }

    private static func isEdition(_ annotation: String) -> Bool {
        annotation.range(of: #"(版|本|ver|version|mix|remaster(ed)?|deluxe|edition)$|^(part|pt|vol|disc)?\d+$|^第.+[集章部季辑期]"#,
                         options: .regularExpression) != nil
    }

    private static let plainEditions: Set<String> = ["原版", "正式版", "完整版", "专辑版", "albumversion", "originalversion"]
}

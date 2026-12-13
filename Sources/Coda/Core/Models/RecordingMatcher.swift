import Foundation

/// The recording being looked for in another catalog, as its own catalog
/// lists it: built once per search and compared with every hit.
struct RecordingTarget: Sendable, Hashable {
    let title: RecordingTitle
    /// The title exactly as written, for the exact-title bonus.
    let rawTitle: String
    /// Every name the song answers to: its base title, its annotations
    /// (often a translation) and the catalog's aliases.
    let names: Set<String>
    /// Every spelling of each credited artist, the main artist first.
    let artists: [Set<String>]
    /// Album title without annotations; empty when unknown.
    let album: String
    /// Seconds; zero when unknown.
    let duration: TimeInterval

    /// `artistAliases[i]` holds the catalog's other names for `artists[i]`.
    init(title: String, artists: [String], album: String, duration: TimeInterval,
         aliases: [String] = [], artistAliases: [Set<String>] = []) {
        self.title = RecordingTitle(title)
        rawTitle = title
        names = self.title.names(aliases: aliases)
        self.artists = RecordingMatcher.targetCredits(artists, aliases: artistAliases)
        self.album = RecordingTitle(album).base
        self.duration = duration.isFinite && duration > 0 ? duration : 0
    }

    init(track: Track) {
        self.init(title: track.name, artists: track.artists.map(\.name), album: track.album.name,
                  duration: track.duration, aliases: track.alias + track.transNames,
                  artistAliases: RecordingArtistAliases.shared.keys(for: track))
    }
}

/// Decides whether a catalog hit is the target's recording, and how close it
/// is. One set of rules for every cross-catalog search: the playback sources
/// (`AudioSourceTrackMatcher`) and the lyric providers (`LyricsMatching`).
///
/// Identity is a gate, not a bonus that something else could outweigh: the
/// same base title (or a name the target answers to), exactly the same
/// version tags (Live, 伴奏, Remix, Cover …), the main artist credited and a
/// length within the policy's bound. Among the hits that pass, the score
/// prefers the exact title, the closest length, the same album and the same
/// set of artists.
enum RecordingMatcher {
    /// What differs between looking for a stream and looking for lyrics.
    struct Policy: Sendable {
        /// The widest length difference, in seconds, still taken for the same
        /// recording; short songs get a tighter bound (4%, at least 3 s).
        var durationCap: TimeInterval
        /// A hit without a known length is rejected instead of trusted.
        var requiresDuration: Bool
        /// An instrumental credited under another name ("Yiruma" / "李闰珉")
        /// may still match on the same title and a near-identical length.
        var allowsUncreditedInstrumental: Bool

        /// The wrong version plays the wrong music: nothing beats it.
        static let playback = Policy(durationCap: 5, requiresDuration: true, allowsUncreditedInstrumental: false)
        /// Lyric catalogs often omit lengths and credit instrumentals loosely;
        /// the lyrics' own timing is checked separately.
        static let lyrics = Policy(durationCap: 12, requiresDuration: false, allowsUncreditedInstrumental: true)
    }

    struct TitleMatch: Equatable {
        /// The titles are the same string after normalisation.
        let exact: Bool
        /// The base titles agree, not just an alias or annotation.
        let sameBase: Bool
        /// The hit drops the target's "(Live)"; only a near-identical length proves it.
        let needsDuration: Bool
    }

    // MARK: Text

    /// Case, width, accents, Traditional/Simplified script and punctuation do
    /// not distinguish two titles or names.
    static func normalized(_ text: String) -> String {
        let simplified = text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text
        return simplified.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                  locale: Locale(identifier: "en_US_POSIX"))
            .filter { $0.isLetter || $0.isNumber }
    }

    /// The artists named in one credit string ("A / B", "A、B", "A & B").
    static func credits(in text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: "/、,，;；&＆"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// The target's credits. A catalog without structured credits names every
    /// artist in one string ("汪苏泷 / BY2"): each is credited on its own, and
    /// each still answers to the whole string, so a band such as
    /// "Simon & Garfunkel" written the same way elsewhere matches in full.
    static func targetCredits(_ names: [String], aliases: [Set<String>]) -> [Set<String>] {
        names.enumerated().flatMap { index, name -> [Set<String>] in
            let extra = index < aliases.count ? aliases[index] : []
            let whole = RecordingArtistName.spellings(of: name)
            let parts = credits(in: name)
            guard parts.count > 1 else { return [whole.union(extra)] }
            return parts.map { RecordingArtistName.spellings(of: $0).union(whole).union(extra) }
        }.filter { !$0.isEmpty }
    }

    /// A hit's credits, split only when the whole string is not already one of
    /// the target's artists (band names may contain '&' or '/').
    static func candidateCredits(_ names: [String], target: RecordingTarget) -> [Set<String>] {
        names.flatMap { name -> [Set<String>] in
            let whole = RecordingArtistName.spellings(of: name)
            if target.artists.contains(where: { !$0.isDisjoint(with: whole) }) { return [whole] }
            return credits(in: name).map(RecordingArtistName.spellings(of:))
        }.filter { !$0.isEmpty }
    }

    // MARK: Identity

    /// Whether a catalog title names the target's song and recording: equal
    /// base titles (or one's annotation or the target's alias naming the
    /// other) and exactly the same version tags. Annotations such as
    /// translations or "电视剧《X》插曲" never decide identity; Live, 伴奏 or
    /// Remix always do.
    ///
    /// Catalogs often drop "(Live)" from a live recording's title (Kugou lists
    /// "出现又离开 (Live)" as "出现又离开"). An untagged title may therefore
    /// name a Live target, but only with near-identical length
    /// (`needsDuration`). The reverse, a Live title for a studio target, and
    /// any other missing tag (伴奏 has the original's exact length) still fail.
    static func titleMatch(_ title: String, target: RecordingTarget) -> TitleMatch? {
        let found = RecordingTitle(title), own = target.title
        let untaggedLive = found.versions.isEmpty && own.versions == ["live"]
        guard !found.base.isEmpty, found.versions == own.versions || untaggedLive else { return nil }
        if found.base == own.base {
            return TitleMatch(exact: normalized(title) == normalized(target.rawTitle), sameBase: true,
                              needsDuration: untaggedLive)
        }
        return found.names().isDisjoint(with: target.names) ? nil
            : TitleMatch(exact: false, sameBase: false, needsDuration: untaggedLive)
    }

    /// Whether the target's main artist is among the hit's credits.
    static func creditsMainArtist(_ artists: [String], target: RecordingTarget) -> Bool {
        guard let main = target.artists.first else { return false }
        return candidateCredits(artists, target: target).contains { !$0.isDisjoint(with: main) }
    }

    /// Nil rejects the hit; a higher score is a closer match. `instrumental`
    /// is nil while a lyric provider pre-filters hits whose lyrics are not yet
    /// known. The uncredited-instrumental path scores well below any artist
    /// match.
    static func score(title: String, artists: [String], album: String?, duration: TimeInterval?,
                      target: RecordingTarget, policy: Policy, instrumental: Bool? = nil) -> Double? {
        guard let match = titleMatch(title, target: target) else { return nil }
        var score: Double = 40 + (match.exact ? 4 : match.sameBase ? 0 : -4)

        var delta: TimeInterval?
        if let duration, duration.isFinite, duration > 0, target.duration > 0 {
            let difference = abs(duration - target.duration)
            guard difference <= min(policy.durationCap, max(3, target.duration * 0.04)) else { return nil }
            delta = difference
            score += max(0, 18 - difference * 2)
        }
        if policy.requiresDuration, delta == nil { return nil }
        if match.needsDuration {
            guard let delta, delta <= 2 else { return nil }
            score -= 6
        }

        // The same album is the strongest sign of the same release, on a par
        // with the closest length; a different album suggests a compilation,
        // a live album or a re-recording.
        let albumKey = album.map { RecordingTitle($0).base } ?? ""
        if !albumKey.isEmpty, !target.album.isEmpty {
            score += albumKey == target.album ? 20 : -10
        }

        let expected = target.artists
        guard !expected.isEmpty else { return nil }
        let found = candidateCredits(artists, target: target)
        let matched = expected.map { spellings in found.contains { !$0.isDisjoint(with: spellings) } }
        if matched[0] {
            let artistScore = 30 * Double(matched.filter { $0 }.count) / Double(expected.count)
            // Extra artists can indicate a different duet or cover recording.
            let extras = found.filter { credit in !expected.contains { !$0.isDisjoint(with: credit) } }.count
            return score + artistScore - min(8, Double(extras) * 4)
        }
        // Sung recordings never take this path, even on the same album:
        // covers reuse titles, lengths and album names.
        guard policy.allowsUncreditedInstrumental, match.sameBase, let delta, delta <= 2,
              instrumental != false else { return nil }
        return score - 15
    }
}

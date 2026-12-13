import Foundation

/// What Coda knows of each quality token an LX script may list: the tier it
/// asks for, what kind of tier that is, and the name the source list shows.
///
/// Scripts name some tiers in their own words — NetEase's level names
/// (jymaster), "24bit". Such an alias stands in for its LX token only where
/// the script does not list that token itself, and the script is always
/// asked in its own word.
struct LXQualityToken: Sendable, Equatable {
    enum Kind: Sendable {
        /// A step on the ladder a request walks down.
        case ladder
        /// A spatial mix: another version of the song, asked for only when wanted.
        case spatial
        /// An effect version (NetEase's 高清臻音), likewise.
        case effect
    }

    let token: String
    let tier: AudioQuality
    let kind: Kind
    /// The LX token this one is another name for.
    let aliasOf: String?
    /// Beside the tier's unified name, to tell tokens of one tier apart.
    let brand: String?

    init(_ token: String, _ tier: AudioQuality, kind: Kind = .ladder, aliasOf: String? = nil, brand: String? = nil) {
        self.token = token
        self.tier = tier
        self.kind = kind
        self.aliasOf = aliasOf
        self.brand = brand
    }

    /// The LX token it stands for: itself, or the one it is an alias of.
    var canonical: String { aliasOf ?? token }
    var title: String { AudioQualityOption.branded(tier.displayName, brand) }

    /// Every token Coda understands, from lowest to highest as the source
    /// list orders them (it shows them highest first).
    static let all: [LXQualityToken] = [
        LXQualityToken("128k", .standard),
        LXQualityToken("192k", .higher),
        LXQualityToken("320k", .exhigh),
        LXQualityToken("flac", .lossless),
        // LX's original top tier: a 24-bit file, beside the later hires.
        LXQualityToken("flac24bit", .hires, brand: "24bit"),
        LXQualityToken("24bit", .hires, aliasOf: "flac24bit", brand: "24bit"),
        LXQualityToken("hires", .hires),
        LXQualityToken("jyeffect", .jyeffect, kind: .effect),
        // Scripts that list these map them to anything from a surround file
        // to plain lossless: the file read decides (`CustomAudioSource.labelled`).
        LXQualityToken("spatial", .sky, kind: .spatial, brand: String(localized: "空间音频")),
        LXQualityToken("sky", .sky, kind: .spatial, brand: String(localized: "沉浸环绕声")),
        LXQualityToken("atmos", .sky, kind: .spatial, brand: String(localized: "杜比全景声")),
        LXQualityToken("atmos_plus", .sky, kind: .spatial, brand: String(localized: "臻品全景声")),
        LXQualityToken("master", .jymaster),
        LXQualityToken("jymaster", .jymaster, aliasOf: "master"),
    ]

    private static let byToken = Dictionary(uniqueKeysWithValues: all.map { ($0.token, $0) })

    static func named(_ token: String) -> LXQualityToken? { byToken[token] }

    /// The tokens a script's list stands for, lowest first: each LX token
    /// once, in the script's own word for it — the token itself when listed,
    /// else an alias it lists. Tokens Coda does not know are left out.
    static func effective(_ declared: [String]) -> [String] {
        all.filter { entry in
            guard declared.contains(entry.token) else { return false }
            guard let target = entry.aliasOf else { return true }
            // An alias only where neither the token nor an earlier alias of it is listed.
            return !declared.contains(target)
                && !all.contains { $0.aliasOf == target && $0.token != entry.token && declared.contains($0.token)
                    && all.firstIndex(of: $0)! < all.firstIndex(of: entry)! }
        }.map(\.token)
    }

    /// The script's word for each LX token it lists, by LX token.
    static func spoken(_ declared: [String]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: effective(declared).map { (named($0)!.canonical, $0) })
    }

    /// Tokens a script lists that Coda does not understand.
    static func unknown(_ declared: [String]) -> [String] {
        declared.filter { byToken[$0] == nil }
    }
}

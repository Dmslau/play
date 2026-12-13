import Foundation

/// Search-page keyword chips: hot or default words for an empty field,
/// input suggestions otherwise, from each platform (`PlatformSearchKeywords`).
enum SearchKeywords {
    static func load(provider: MusicProvider, keyword: String, limit: Int = 8) async throws -> [String] {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let keywords = await provider.platform as? any PlatformSearchKeywords else { return [] }
        return try await MusicProviderContext.scope(provider) { try await keywords.searchKeywords(for: keyword, limit: limit) }
    }

    static func unique(_ values: [String], excluding keyword: String, limit: Int) -> [String] {
        var seen = Set<String>()
        return Array(values.compactMap { value -> String? in
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty || text == keyword || !seen.insert(text).inserted ? nil : text
        }.prefix(limit))
    }
}

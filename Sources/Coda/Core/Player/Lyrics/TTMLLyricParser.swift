// SPDX-License-Identifier: GPL-3.0-only
// Adapted from youshen2/MeloX, commit 8dc1142308582a4e26e11598bd0d26e6418365a9.
// Source: MeloX/Core/Lyrics/TTMLDocument.swift, TTMLLyricParser.swift
// Adapted for integration with Coda. See ThirdPartyNotices/MeloX.md.
import Foundation

final class TTMLNode {
    enum Content {
        case text(String)
        case child(TTMLNode)
    }

    let name: String
    let attributes: [String: String]
    var contents: [Content] = []

    init(name: String, attributes: [String: String]) {
        self.name = name
        self.attributes = attributes
    }

    var localName: String {
        name.split(separator: ":").last.map(String.init) ?? name
    }

    var children: [TTMLNode] {
        contents.compactMap {
            guard case .child(let node) = $0 else { return nil }
            return node
        }
    }

    func attribute(_ names: String...) -> String? {
        for requestedName in names {
            if let value = attributes[requestedName] { return value }
            if let match = attributes.first(where: {
                $0.key.split(separator: ":").last.map(String.init) == requestedName
            }) {
                return match.value
            }
        }
        return nil
    }

    func hasRole(_ role: String) -> Bool {
        attributes.contains { $0.key.split(separator: ":").last == "role" && $0.value == role }
    }

    func descendants(where predicate: (TTMLNode) -> Bool) -> [TTMLNode] {
        var result: [TTMLNode] = []
        if predicate(self) { result.append(self) }
        for child in children {
            result.append(contentsOf: child.descendants(where: predicate))
        }
        return result
    }

    func text(excludingRoles excludedRoles: Set<String> = []) -> String {
        if excludedRoles.contains(where: hasRole) { return "" }
        return contents.map { content in
            switch content {
            case .text(let text): return text
            case .child(let child): return child.text(excludingRoles: excludedRoles)
            }
        }.joined()
    }
}

enum TTMLDocument {
    static func parse(_ source: String) -> TTMLNode? {
        guard let data = source.data(using: .utf8) else { return nil }
        let delegate = TTMLDocumentBuilder()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = true
        guard parser.parse() else { return nil }
        return delegate.root
    }

    /// `<amll:meta key value>` pairs from the document head.
    static func metadata(in root: TTMLNode) -> [String: [String]] {
        var values: [String: [String]] = [:]
        for node in root.descendants(where: { $0.localName == "meta" }) {
            guard let key = node.attribute("key"), let value = node.attribute("value") else { continue }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { values[key, default: []].append(trimmed) }
        }
        return values
    }
}

private final class TTMLDocumentBuilder: NSObject, XMLParserDelegate {
    private(set) var root: TTMLNode?
    private var stack: [TTMLNode] = []

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let node = TTMLNode(name: qName ?? elementName, attributes: attributeDict)
        if let parent = stack.last {
            parent.contents.append(.child(node))
        } else {
            root = node
        }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard let node = stack.last else { return }
        if case .text(let existing)? = node.contents.last {
            node.contents[node.contents.count - 1] = .text(existing + string)
        } else {
            node.contents.append(.text(string))
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        _ = stack.popLast()
    }
}

/// Parses AMLL / Apple Music TTML: word timing, inline or head translations
/// and transliterations, `ttm:agent` vocalists and `x-bg` background vocals.
enum TTMLLyricParser {
    static func parse(_ source: String) -> [TimedLyricLine] {
        guard let root = TTMLDocument.parse(source) else { return [] }
        return parse(root: root)
    }

    static func parse(root: TTMLNode) -> [TimedLyricLine] {
        let agents = parseAgents(in: root)
        let translations = parseAuxiliaryTracks(named: "translation", in: root)
        let transliterations = parseAuxiliaryTracks(named: "transliteration", in: root)

        let lines = root.descendants { $0.localName == "p" }
            .compactMap {
                parseLine($0, agents: agents, translations: translations, transliterations: transliterations)
            }
            .sorted { $0.time < $1.time }

        var occurrenceBySignature: [String: Int] = [:]
        return lines.map { line in
            let signature = "\(line.time.bitPattern):\(TimedLyricLine.stableTextHash(line.text))"
            let occurrence = occurrenceBySignature[signature, default: 0]
            occurrenceBySignature[signature] = occurrence + 1
            return TimedLyricLine(id: "ttml:\(signature):\(occurrence)", copying: line)
        }
    }

    private static func parseLine(_ node: TTMLNode, agents: [String: LyricAgent],
                                  translations: [String: [AuxiliaryTrack]],
                                  transliterations: [String: [AuxiliaryTrack]]) -> TimedLyricLine? {
        guard let start = parseTime(node.attribute("begin")),
              let end = parseTime(node.attribute("end")),
              end >= start else { return nil }

        let syllables = parseTimedSpans(in: node)
        let fallbackText = node.text(excludingRoles: ["x-translation", "x-roman", "x-bg"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let text = syllables.isEmpty
            ? fallbackText
            : syllables.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        let key = node.attribute("key")
        let translation = preferredRoleText(role: "x-translation", in: node)
            ?? key.flatMap { preferredTrack(for: $0, in: translations)?.text }
        let transliteration = key.flatMap { preferredTrack(for: $0, in: transliterations) }
        let romanization = preferredRoleText(role: "x-roman", in: node) ?? transliteration?.text
        let agent = node.attribute("agent").flatMap { agents[$0] }

        return TimedLyricLine(
            time: start,
            duration: end - start,
            timingKind: .precise,
            text: text,
            syllables: syllables,
            romanization: normalized(romanization),
            romanizationSyllables: transliteration?.syllables ?? [],
            translation: normalized(translation),
            agent: agent,
            backgroundVocal: parseBackgroundVocal(in: node, parentStart: start, parentEnd: end)
        )
    }

    private static func parseBackgroundVocal(in node: TTMLNode, parentStart: TimeInterval,
                                             parentEnd: TimeInterval) -> LyricBackgroundVocal? {
        let entries = node.contents.enumerated().compactMap { index, content -> (index: Int, node: TTMLNode)? in
            guard case .child(let child) = content, child.localName == "span", child.hasRole("x-bg") else { return nil }
            return (index, child)
        }
        guard let firstEntry = entries.first else { return nil }

        let syllables = entries.flatMap { parseTimedSpans(in: $0.node) }
        let rawText = syllables.isEmpty
            ? entries.map { $0.node.text(excludingRoles: ["x-translation", "x-roman"]) }.joined()
            : syllables.map(\.text).joined()
        guard let text = normalized(rawText) else { return nil }

        let start = entries.compactMap { parseTime($0.node.attribute("begin")) }.min()
            ?? syllables.first?.startTime ?? parentStart
        let end = entries.compactMap { parseTime($0.node.attribute("end")) }.max()
            ?? syllables.last?.endTime ?? parentEnd
        let firstPrimaryIndex = node.contents.firstIndex { content in
            guard case .child(let child) = content, child.localName == "span" else { return false }
            return !child.hasRole("x-translation") && !child.hasRole("x-roman") && !child.hasRole("x-bg")
        }
        let position: LyricBackgroundVocalsPosition
        if let firstPrimaryIndex, firstEntry.index < firstPrimaryIndex {
            position = .beforePrimary
        } else {
            position = .afterPrimary
        }
        let translation = entries.compactMap { preferredRoleText(role: "x-translation", in: $0.node) }.first

        return LyricBackgroundVocal(time: start, duration: max(end - start, 0), text: text,
                                    syllables: syllables, translation: normalized(translation), position: position)
    }

    private static func parseAgents(in root: TTMLNode) -> [String: LyricAgent] {
        var personIndex = 0
        var result: [String: LyricAgent] = [:]
        for node in root.descendants(where: { $0.localName == "agent" }) {
            guard let identifier = node.attribute("id"), result[identifier] == nil else { continue }
            let kind: LyricAgentKind = node.attribute("type")?.lowercased() == "group" ? .group : .person
            let alignment: LyricAgentAlignment
            if kind == .group {
                alignment = .normal
            } else {
                alignment = personIndex == 0 ? .normal : .flipped
                personIndex += 1
            }
            let name = node.descendants { $0.localName == "name" }.first?.text()
            result[identifier] = LyricAgent(identifier: identifier, displayName: normalized(name) ?? identifier,
                                            kind: kind, alignment: alignment)
        }
        return result
    }

    private static func parseAuxiliaryTracks(named containerName: String,
                                             in root: TTMLNode) -> [String: [AuxiliaryTrack]] {
        var result: [String: [AuxiliaryTrack]] = [:]
        for container in root.descendants(where: { $0.localName == containerName }) {
            let inheritedLanguage = container.attribute("lang")
            for textNode in container.descendants(where: { $0.localName == "text" }) {
                guard let key = textNode.attribute("for") else { continue }
                let syllables = parseTimedSpans(in: textNode)
                let rawText = syllables.isEmpty
                    ? textNode.text(excludingRoles: ["x-bg"])
                    : syllables.map(\.text).joined()
                guard let text = normalized(rawText) else { continue }
                result[key, default: []].append(AuxiliaryTrack(
                    language: textNode.attribute("lang") ?? inheritedLanguage, text: text, syllables: syllables))
            }
        }
        return result
    }

    private static func parseTimedSpans(in parent: TTMLNode) -> [LyricSyllable] {
        var result: [LyricSyllable] = []
        let contents = parent.contents
        for index in contents.indices {
            guard case .child(let span) = contents[index],
                  span.localName == "span",
                  !span.hasRole("x-translation"), !span.hasRole("x-roman"), !span.hasRole("x-bg"),
                  let start = parseTime(span.attribute("begin")),
                  let end = parseTime(span.attribute("end")),
                  end >= start else { continue }

            var text = span.text(excludingRoles: ["x-translation", "x-roman", "x-bg"])
            // Spaces between word spans belong to the preceding word.
            if index + 1 < contents.count, case .text(let separator) = contents[index + 1],
               !separator.contains("\n"), separator.allSatisfy(\.isWhitespace) {
                text += separator
            }
            guard !text.isEmpty else { continue }
            result.append(LyricSyllable(text: text, startTime: start, endTime: end))
        }
        return result
    }

    private static func preferredRoleText(role: String, in node: TTMLNode) -> String? {
        let candidates = node.children
            .filter { $0.localName == "span" && $0.hasRole(role) }
            .map { AuxiliaryTrack(language: $0.attribute("lang"),
                                  text: $0.text().trimmingCharacters(in: .whitespacesAndNewlines), syllables: []) }
            .filter { !$0.text.isEmpty }
        return preferredTrack(in: candidates)?.text
    }

    private static func preferredTrack(for key: String, in tracks: [String: [AuxiliaryTrack]]) -> AuxiliaryTrack? {
        preferredTrack(in: tracks[key] ?? [])
    }

    private static func preferredTrack(in tracks: [AuxiliaryTrack]) -> AuxiliaryTrack? {
        tracks.min { languagePriority($0.language) < languagePriority($1.language) }
    }

    private static func languagePriority(_ language: String?) -> Int {
        let value = language?.lowercased() ?? ""
        if value.contains("zh-hans") || value.contains("zh_cn") || value == "zh-cn" { return 0 }
        if value == "zh" || value.hasPrefix("zh-") { return 1 }
        if value.hasPrefix("en") { return 2 }
        return 3
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func parseTime(_ value: String?) -> TimeInterval? {
        guard let value else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasSuffix("ms"), let milliseconds = Double(normalized.dropLast(2)) {
            return milliseconds / 1_000
        }
        if normalized.hasSuffix("s"), let seconds = Double(normalized.dropLast()) {
            return seconds
        }
        let parts = normalized.split(separator: ":")
        guard !parts.isEmpty else { return nil }
        if parts.count == 1 { return Double(parts[0]) }
        guard let seconds = Double(parts[parts.count - 1]),
              let minutes = Double(parts[parts.count - 2]) else { return nil }
        let hours = parts.count >= 3 ? Double(parts[parts.count - 3]) ?? 0 : 0
        return hours * 3_600 + minutes * 60 + seconds
    }
}

private struct AuxiliaryTrack {
    let language: String?
    let text: String
    let syllables: [LyricSyllable]
}

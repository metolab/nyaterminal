import Foundation

/// Pure-Swift GitHub Flavored Markdown (GFM) AST parser for instant (<2ms) native rendering
/// with zero WebKit/process overhead.
public struct MarkdownDocument: Equatable, Sendable {
    public let blocks: [MarkdownBlock]

    public init(blocks: [MarkdownBlock]) {
        self.blocks = blocks
    }
}

public enum MarkdownCalloutKind: String, Equatable, Sendable {
    case note
    case tip
    case important
    case warning
    case caution

    public var title: String {
        rawValue.uppercased()
    }
}

public enum MarkdownTableAlignment: Equatable, Sendable {
    case leading
    case center
    case trailing
}

public struct MarkdownListItem: Equatable, Sendable, Identifiable {
    public let id: Int
    public let ordinal: Int?
    public let checked: Bool?
    public let text: String
    public let indentLevel: Int

    public init(id: Int, ordinal: Int?, checked: Bool?, text: String, indentLevel: Int) {
        self.id = id
        self.ordinal = ordinal
        self.checked = checked
        self.text = text
        self.indentLevel = indentLevel
    }
}

public enum MarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(text: String)
    case codeBlock(language: String, code: String)
    case blockquote(callout: MarkdownCalloutKind?, lines: [String])
    case list(items: [MarkdownListItem])
    case table(headers: [String], alignments: [MarkdownTableAlignment], rows: [[String]])
    case image(alt: String, source: String)
    case thematicBreak
}

public enum MarkdownParser {
    public static func parse(_ markdown: String) -> MarkdownDocument {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var blocks: [MarkdownBlock] = []
        var i = 0
        let count = lines.count

        while i < count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                i += 1
                continue
            }

            // 1. Fenced code block (``` or ~~~)
            if let fence = parseFenceOpen(trimmed) {
                var codeLines: [String] = []
                i += 1
                while i < count {
                    let curTrimmed = lines[i].trimmingCharacters(in: .whitespaces)
                    if curTrimmed.hasPrefix(fence.marker),
                       curTrimmed.allSatisfy({ $0 == fence.char }) && curTrimmed.count >= fence.marker.count {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                blocks.append(.codeBlock(language: fence.language, code: codeLines.joined(separator: "\n")))
                continue
            }

            // 2. ATX Heading (# .. ######)
            if let heading = parseHeading(trimmed) {
                blocks.append(.heading(level: heading.level, text: heading.text))
                i += 1
                continue
            }

            // 3. Thematic break (---, ***, ___)
            if isThematicBreak(trimmed) {
                blocks.append(.thematicBreak)
                i += 1
                continue
            }

            // 4. Standalone image block `![alt](src)`
            if let img = parseStandaloneImage(trimmed) {
                blocks.append(.image(alt: img.alt, source: img.source))
                i += 1
                continue
            }

            // 5. GFM Table (header row + delimiter row)
            if i + 1 < count,
               let alignments = parseTableDelimiter(lines[i + 1]),
               lines[i].contains("|") {
                let headers = splitTableRow(lines[i])
                if !headers.isEmpty {
                    var rows: [[String]] = []
                    i += 2
                    while i < count {
                        let rowTrimmed = lines[i].trimmingCharacters(in: .whitespaces)
                        if rowTrimmed.isEmpty || !rowTrimmed.contains("|") { break }
                        rows.append(splitTableRow(lines[i]))
                        i += 1
                    }
                    blocks.append(.table(headers: headers, alignments: alignments, rows: rows))
                    continue
                }
            }

            // 6. Blockquote (`> ...`, with GitHub callout detection `[!NOTE]` etc.)
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                var callout: MarkdownCalloutKind? = nil
                while i < count {
                    let qTrim = lines[i].trimmingCharacters(in: .whitespaces)
                    guard qTrim.hasPrefix(">") else { break }
                    var content = String(qTrim.dropFirst())
                    if content.hasPrefix(" ") { content.removeFirst() }
                    if quoteLines.isEmpty && callout == nil, let detected = parseCalloutMarker(content) {
                        callout = detected
                    } else {
                        quoteLines.append(content)
                    }
                    i += 1
                }
                blocks.append(.blockquote(callout: callout, lines: quoteLines))
                continue
            }

            // 7. Unordered / Ordered / Task List
            if parseListLine(line, id: 0) != nil {
                var items: [MarkdownListItem] = []
                var nextId = 0
                while i < count {
                    if let parsed = parseListLine(lines[i], id: nextId) {
                        items.append(parsed)
                        nextId += 1
                        i += 1
                    } else if lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                        // Allow single blank line between loose list items if next line continues the list.
                        if i + 1 < count, parseListLine(lines[i + 1], id: nextId) != nil {
                            i += 1
                            continue
                        }
                        break
                    } else if lines[i].hasPrefix("  ") || lines[i].hasPrefix("\t"), let last = items.popLast() {
                        let continuation = lines[i].trimmingCharacters(in: .whitespaces)
                        items.append(MarkdownListItem(
                            id: last.id,
                            ordinal: last.ordinal,
                            checked: last.checked,
                            text: last.text + " " + continuation,
                            indentLevel: last.indentLevel
                        ))
                        i += 1
                    } else {
                        break
                    }
                }
                blocks.append(.list(items: items))
                continue
            }

            // 8. Setext Heading (`Title\n===` or `Title\n---`)
            if i + 1 < count {
                let nextTrim = lines[i + 1].trimmingCharacters(in: .whitespaces)
                if nextTrim.count >= 3 && nextTrim.allSatisfy({ $0 == "=" }) {
                    blocks.append(.heading(level: 1, text: trimmed))
                    i += 2
                    continue
                }
                if nextTrim.count >= 3 && nextTrim.allSatisfy({ $0 == "-" }) && !trimmed.contains("|") {
                    blocks.append(.heading(level: 2, text: trimmed))
                    i += 2
                    continue
                }
            }

            // 9. Paragraph (merge contiguous plain lines)
            var paraLines: [String] = [trimmed]
            i += 1
            while i < count {
                let next = lines[i]
                let nextTrim = next.trimmingCharacters(in: .whitespaces)
                if nextTrim.isEmpty
                    || parseFenceOpen(nextTrim) != nil
                    || parseHeading(nextTrim) != nil
                    || isThematicBreak(nextTrim)
                    || parseStandaloneImage(nextTrim) != nil
                    || nextTrim.hasPrefix(">")
                    || parseListLine(next, id: 0) != nil {
                    break
                }
                if i + 1 < count && parseTableDelimiter(lines[i + 1]) != nil && nextTrim.contains("|") {
                    break
                }
                paraLines.append(nextTrim)
                i += 1
            }
            blocks.append(.paragraph(text: paraLines.joined(separator: " ")))
        }

        return MarkdownDocument(blocks: blocks)
    }

    // MARK: - Block Parsers

    private static func parseFenceOpen(_ trimmed: String) -> (marker: String, char: Character, language: String)? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        var count = 0
        for ch in trimmed {
            if ch == first { count += 1 } else { break }
        }
        guard count >= 3 else { return nil }
        let rest = String(trimmed.dropFirst(count)).trimmingCharacters(in: .whitespaces)
        if first == "`" && rest.contains("`") { return nil }
        let lang = rest.split(separator: " ").first.map(String.init) ?? ""
        return (String(repeating: first, count: count), first, lang)
    }

    private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        var level = 0
        for ch in trimmed {
            if ch == "#" { level += 1 } else { break }
        }
        guard level >= 1 && level <= 6 else { return nil }
        let rest = trimmed.dropFirst(level)
        guard rest.first == " " || rest.first == "\t" else { return nil }
        var title = String(rest).trimmingCharacters(in: .whitespaces)
        // Strip optional closing `###`
        while title.hasSuffix("#") { title.removeLast() }
        title = title.trimmingCharacters(in: .whitespaces)
        return (level, title)
    }

    private static func isThematicBreak(_ trimmed: String) -> Bool {
        let stripped = trimmed.replacingOccurrences(of: " ", with: "")
        guard stripped.count >= 3, let first = stripped.first,
              first == "-" || first == "*" || first == "_"
        else { return false }
        return stripped.allSatisfy { $0 == first }
    }

    private static func parseStandaloneImage(_ trimmed: String) -> (alt: String, source: String)? {
        guard trimmed.hasPrefix("!["),
              trimmed.hasSuffix(")"),
              let mid = trimmed.range(of: "](")
        else { return nil }
        let alt = String(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)..<mid.lowerBound])
        var src = String(trimmed[mid.upperBound..<trimmed.index(before: trimmed.endIndex)])
            .trimmingCharacters(in: .whitespaces)
        // Strip optional title `"title"` after URL
        if let space = src.firstIndex(of: " "), src[src.index(after: space)...].hasPrefix("\"") {
            src = String(src[..<space])
        }
        guard !src.isEmpty else { return nil }
        return (alt, src)
    }

    private static func parseCalloutMarker(_ content: String) -> MarkdownCalloutKind? {
        let trimmed = content.trimmingCharacters(in: .whitespaces).uppercased()
        switch trimmed {
        case "[!NOTE]": return .note
        case "[!TIP]": return .tip
        case "[!IMPORTANT]": return .important
        case "[!WARNING]": return .warning
        case "[!CAUTION]": return .caution
        default: return nil
        }
    }

    private static func parseListLine(_ line: String, id: Int) -> MarkdownListItem? {
        var spaces = 0
        var idx = line.startIndex
        while idx < line.endIndex {
            if line[idx] == " " { spaces += 1 }
            else if line[idx] == "\t" { spaces += 2 }
            else { break }
            idx = line.index(after: idx)
        }
        let indentLevel = min(spaces / 2, 5)
        let rest = line[idx...]

        // Unordered: `- `, `* `, `+ `
        if let first = rest.first, first == "-" || first == "*" || first == "+" {
            let afterMarker = rest.dropFirst()
            guard afterMarker.first == " " || afterMarker.first == "\t" else { return nil }
            let body = String(afterMarker.dropFirst()).trimmingCharacters(in: .whitespaces)
            if body.hasPrefix("[ ] ") {
                return MarkdownListItem(id: id, ordinal: nil, checked: false, text: String(body.dropFirst(4)), indentLevel: indentLevel)
            }
            if body.hasPrefix("[x] ") || body.hasPrefix("[X] ") {
                return MarkdownListItem(id: id, ordinal: nil, checked: true, text: String(body.dropFirst(4)), indentLevel: indentLevel)
            }
            return MarkdownListItem(id: id, ordinal: nil, checked: nil, text: body, indentLevel: indentLevel)
        }

        // Ordered: `1. ` or `1) `
        var digitsEnd = rest.startIndex
        while digitsEnd < rest.endIndex && rest[digitsEnd].isNumber {
            digitsEnd = rest.index(after: digitsEnd)
        }
        if digitsEnd > rest.startIndex && digitsEnd < rest.endIndex {
            let delim = rest[digitsEnd]
            if delim == "." || delim == ")" {
                let afterDelim = rest.index(after: digitsEnd)
                if afterDelim < rest.endIndex && (rest[afterDelim] == " " || rest[afterDelim] == "\t") {
                    let num = Int(rest[..<digitsEnd]) ?? 1
                    let body = String(rest[rest.index(after: afterDelim)...]).trimmingCharacters(in: .whitespaces)
                    return MarkdownListItem(id: id, ordinal: num, checked: nil, text: body, indentLevel: indentLevel)
                }
            }
        }
        return nil
    }

    private static func parseTableDelimiter(_ line: String) -> [MarkdownTableAlignment]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("-") && trimmed.contains("|") else { return nil }
        let cells = splitTableRow(trimmed)
        guard !cells.isEmpty else { return nil }
        var alignments: [MarkdownTableAlignment] = []
        for cell in cells {
            let c = cell.trimmingCharacters(in: .whitespaces)
            guard !c.isEmpty else { return nil }
            let leftColon = c.hasPrefix(":")
            let rightColon = c.hasSuffix(":")
            let core = c.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            guard !core.isEmpty && core.allSatisfy({ $0 == "-" }) else { return nil }
            if leftColon && rightColon {
                alignments.append(.center)
            } else if rightColon {
                alignments.append(.trailing)
            } else {
                alignments.append(.leading)
            }
        }
        return alignments
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|") { trimmed.removeLast() }
        var cells: [String] = []
        var current = ""
        var escaped = false
        for ch in trimmed {
            if escaped {
                current.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }
}

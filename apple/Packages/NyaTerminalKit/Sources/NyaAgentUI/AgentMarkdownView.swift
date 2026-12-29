import Foundation
import NyaFilesUI
import SwiftUI

/// Native, real-time streaming GFM Markdown renderer engineered for Claude-Code-grade TUI clarity:
/// - **Live streaming formatting**: NEVER degrades to raw unformatted plain text while streaming!
///   All completed prefix blocks hit `AgentRenderCache` (O(1)), while only the single active tail
///   block runs `AgentStreamingMarkdownSanitizer` so unclosed `**bold**`, `` `code` ``, `~~strike~~`,
///   and partial `[label](url` links render smoothly without raw-delimiter flicker.
/// - **Full native GFM block coverage**: H1–H6 typographic hierarchy, structured GFM tables with
///   column alignment & inline formatting, task lists (`✓`/`☐`), nested bullet/ordered lists,
///   blockquotes, live syntax-highlighted code blocks with clean non-overlapping header bars,
///   inline code pills, and clickable `file://` + inline path links.
struct AgentMarkdownView: View {
    let markdown: String
    let cwd: String?
    let isStreaming: Bool
    let onOpenFile: (String, Int?) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.agentIsCompact) private var isCompact

    init(
        markdown: String,
        cwd: String?,
        isStreaming: Bool = false,
        onOpenFile: @escaping (String, Int?) -> Void
    ) {
        self.markdown = markdown
        self.cwd = cwd
        self.isStreaming = isStreaming
        self.onOpenFile = onOpenFile
    }

    private var bodyFontSize: CGFloat { isCompact ? 12.5 : 13 }

    private enum ProseLine: Equatable {
        case paragraph(String)
        case subheading(level: Int, text: String)
        case listItem(marker: String, indent: Int, text: String)
        case taskItem(checked: Bool, indent: Int, text: String)
    }

    private enum RenderChunk {
        case majorHeading(level: Int, text: String)
        case prose([ProseLine])
        case codeBlock(language: String, code: String)
        case table(headers: [String], alignments: [AgentMarkdownTableAlignment], rows: [[String]])
        case blockquote(String)
        case divider
    }

    private func coalescedChunks(from blocks: [AgentMarkdownBlock]) -> [RenderChunk] {
        var chunks: [RenderChunk] = []
        var proseLines: [ProseLine] = []

        func flushProse() {
            guard !proseLines.isEmpty else { return }
            chunks.append(.prose(proseLines))
            proseLines.removeAll(keepingCapacity: true)
        }

        for block in blocks {
            switch block {
            case .paragraph(let text):
                proseLines.append(.paragraph(text))
            case .heading(let level, let text):
                if level <= 2 {
                    flushProse()
                    chunks.append(.majorHeading(level: level, text: text))
                } else {
                    proseLines.append(.subheading(level: level, text: text))
                }
            case .listItem(let marker, let indent, let text):
                proseLines.append(.listItem(marker: marker, indent: indent, text: text))
            case .taskItem(let checked, let indent, let text):
                proseLines.append(.taskItem(checked: checked, indent: indent, text: text))
            case .codeBlock(let language, let code):
                flushProse()
                chunks.append(.codeBlock(language: language, code: code))
            case .table(let headers, let alignments, let rows):
                flushProse()
                chunks.append(.table(headers: headers, alignments: alignments, rows: rows))
            case .blockquote(let text):
                flushProse()
                chunks.append(.blockquote(text))
            case .divider:
                flushProse()
                chunks.append(.divider)
            }
        }
        flushProse()
        return chunks
    }

    var body: some View {
        let blocks = AgentRenderCache.shared.parsedBlocks(for: markdown, isStreaming: isStreaming)
        let chunks = coalescedChunks(from: blocks)
        let lastIndex = chunks.count - 1
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(chunks.enumerated()), id: \.offset) { idx, chunk in
                let chunkIsStreaming = isStreaming && idx == lastIndex
                chunkView(chunk, chunkIsStreaming: chunkIsStreaming, isFirst: idx == 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func chunkView(_ chunk: RenderChunk, chunkIsStreaming: Bool, isFirst: Bool) -> some View {
        switch chunk {
        case .majorHeading(let level, let text):
            majorHeadingView(level: level, text: text, chunkIsStreaming: chunkIsStreaming, isFirst: isFirst)

        case .prose(let lines):
            proseBlockView(lines, chunkIsStreaming: chunkIsStreaming)

        case .codeBlock(let language, let code):
            AgentCodeBlockView(
                language: language,
                code: code,
                isDark: colorScheme == .dark,
                fontSize: isCompact ? 11.5 : 12,
                isStreaming: chunkIsStreaming
            )

        case .table(let headers, let alignments, let rows):
            AgentMarkdownTableView(
                headers: headers,
                alignments: alignments,
                rows: rows,
                fontSize: isCompact ? 11.5 : 12,
                isDark: colorScheme == .dark,
                isCompact: isCompact,
                isStreaming: chunkIsStreaming,
                cwd: cwd,
                onOpenFile: onOpenFile
            )

        case .blockquote(let text):
            HStack(alignment: .top, spacing: 9) {
                Rectangle()
                    .fill(AgentTheme.rail)
                    .frame(width: 2)
                inlineText(text, size: bodyFontSize, foreground: AgentTheme.fgSoft, chunkIsStreaming: chunkIsStreaming)
            }
            .padding(.vertical, 2)

        case .divider:
            Rectangle()
                .fill(AgentTheme.hairline)
                .frame(height: 1)
                .padding(.vertical, 4)
        }
    }

    private func majorHeadingView(level: Int, text: String, chunkIsStreaming: Bool, isFirst: Bool) -> some View {
        let size = level == 1 ? (bodyFontSize + 3.0) : (bodyFontSize + 1.5)
        let rendered = renderInline(text, isStreaming: chunkIsStreaming, fontSize: size, weight: .bold)

        return VStack(alignment: .leading, spacing: 4) {
            Text(rendered)
                .font(AgentTheme.mono(size, weight: .bold))
                .foregroundStyle(AgentTheme.fg)
                .tint(AgentTheme.accent)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.openURL, fileOpenURLAction)

            if level == 1 {
                Rectangle()
                    .fill(AgentTheme.hairline)
                    .frame(height: 1)
            }
        }
        .padding(.top, isFirst ? 0 : (level == 1 ? 6 : 4))
    }

    private func proseBlockView(_ lines: [ProseLine], chunkIsStreaming: Bool) -> some View {
        let rendered: AttributedString = {
            if chunkIsStreaming {
                return buildProseAttributedString(lines, isStreaming: true)
            }
            let cacheKeyText = lines.map { line -> String in
                switch line {
                case .paragraph(let t): return "p:\(t)"
                case .subheading(let l, let t): return "h\(l):\(t)"
                case .listItem(let m, let i, let t): return "l:\(i):\(m):\(t)"
                case .taskItem(let c, let i, let t): return "t:\(i):\(c ? 1 : 0):\(t)"
                }
            }.joined(separator: "\u{1E}")

            return AgentRenderCache.shared.inlineMarkdown(
                text: cacheKeyText,
                isDark: colorScheme == .dark,
                fontSize: bodyFontSize,
                isStreaming: false
            ) {
                buildProseAttributedString(lines, isStreaming: false)
            }
        }()

        return Text(rendered)
            .font(AgentTheme.mono(bodyFontSize))
            .foregroundStyle(AgentTheme.fg)
            .tint(AgentTheme.accent)
            .lineSpacing(3.5)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.openURL, fileOpenURLAction)
    }

    private func buildProseAttributedString(_ lines: [ProseLine], isStreaming: Bool) -> AttributedString {
        var combined = AttributedString()
        let lastIdx = lines.count - 1
        let dark = colorScheme == .dark
        for (idx, line) in lines.enumerated() {
            let lineStreaming = isStreaming && idx == lastIdx
            if idx > 0 {
                switch (lines[idx - 1], line) {
                case (.listItem, .listItem), (.taskItem, .taskItem),
                     (.listItem, .taskItem), (.taskItem, .listItem):
                    combined.append(AttributedString("\n"))
                default:
                    combined.append(AttributedString("\n\n"))
                }
            }
            switch line {
            case .paragraph(let t):
                combined.append(cachedOrLiveInline(t, isStreaming: lineStreaming, isDark: dark, fontSize: bodyFontSize))
            case .subheading(let level, let t):
                let sz = level == 3 ? (bodyFontSize + 0.7) : bodyFontSize
                var h = cachedOrLiveInline(t, isStreaming: lineStreaming, isDark: dark, fontSize: sz)
                h.font = AgentTheme.mono(sz, weight: .semibold)
                if level >= 4 {
                    for run in h.runs where run.link == nil && run.inlinePresentationIntent?.contains(.code) != true {
                        h[run.range].foregroundColor = AgentTheme.fgSoft
                    }
                }
                combined.append(h)
            case .listItem(let marker, let indent, let t):
                let pad = String(repeating: "  ", count: min(indent, 6))
                let bullet = (marker == "•" && indent > 0) ? (indent == 1 ? "◦" : "▪") : marker
                var prefix = AttributedString("\(pad)\(bullet) ")
                prefix.foregroundColor = AgentTheme.fgDim
                combined.append(prefix)
                combined.append(cachedOrLiveInline(t, isStreaming: lineStreaming, isDark: dark, fontSize: bodyFontSize))
            case .taskItem(let checked, let indent, let t):
                let pad = String(repeating: "  ", count: min(indent, 6))
                var prefix = AttributedString("\(pad)\(checked ? "✓" : "☐") ")
                prefix.foregroundColor = checked ? AgentTheme.green : AgentTheme.fgDim
                prefix.font = AgentTheme.mono(bodyFontSize, weight: checked ? .bold : .regular)
                combined.append(prefix)
                var body = cachedOrLiveInline(t, isStreaming: lineStreaming, isDark: dark, fontSize: bodyFontSize)
                if checked {
                    body.foregroundColor = AgentTheme.fgDim
                    body.strikethroughStyle = .single
                }
                combined.append(body)
            }
        }
        return combined
    }

    private func cachedOrLiveInline(_ raw: String, isStreaming: Bool, isDark: Bool, fontSize: CGFloat) -> AttributedString {
        if isStreaming {
            return AgentInlineMarkdownBuilder.build(raw, isStreaming: true, baseFontSize: fontSize)
        }
        return AgentRenderCache.shared.inlineMarkdown(
            text: "ln:\(Int(fontSize * 10)):\(raw)",
            isDark: isDark,
            fontSize: fontSize,
            isStreaming: false
        ) {
            AgentInlineMarkdownBuilder.build(raw, isStreaming: false, baseFontSize: fontSize)
        }
    }

    private func inlineText(
        _ raw: String,
        size: CGFloat,
        foreground: Color,
        chunkIsStreaming: Bool
    ) -> some View {
        let rendered = renderInline(raw, isStreaming: chunkIsStreaming, fontSize: size, weight: .regular)
        return Text(rendered)
            .font(AgentTheme.mono(size))
            .foregroundStyle(foreground)
            .tint(AgentTheme.accent)
            .lineSpacing(3.5)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.openURL, fileOpenURLAction)
    }

    private func renderInline(_ raw: String, isStreaming: Bool, fontSize: CGFloat, weight: Font.Weight) -> AttributedString {
        if isStreaming {
            return AgentInlineMarkdownBuilder.build(raw, isStreaming: true, baseFontSize: fontSize)
        }
        return AgentRenderCache.shared.inlineMarkdown(
            text: "in:\(Int(fontSize * 10)):\(weight == .bold ? 1 : 0):\(raw)",
            isDark: colorScheme == .dark,
            fontSize: fontSize,
            isStreaming: false
        ) {
            AgentInlineMarkdownBuilder.build(raw, isStreaming: false, baseFontSize: fontSize)
        }
    }

    private var fileOpenURLAction: OpenURLAction {
        OpenURLAction { url in
            if let (path, line) = AgentFileLinkParser.extractFileTarget(from: url, cwd: cwd) {
                onOpenFile(path, line)
                return .handled
            }
            return .systemAction
        }
    }
}

// MARK: - Streaming-Safe Inline Markdown Builder & Auto-Closer

enum AgentStreamingMarkdownSanitizer {
    private enum OpenDelimiter: Equatable {
        case bold
        case italic
        case strike
    }

    /// Sanitizes an actively streaming inline Markdown fragment so unclosed delimiters
    /// (`**bold`, `*italic`, `` `code ``, `~~strike`, `[label](partial_url`) render cleanly
    /// without flashing raw Markdown tokens mid-stream.
    static func sanitizeInline(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        var text = raw

        // 1. Suppress an incomplete Markdown link tail `[label](partial_url` ONLY when
        //    the `[` is outside any inline code span.
        if let stripped = stripTrailingIncompleteLinkOutsideCode(text) {
            text = stripped
        }

        // 2. Scan inline spans respecting multi-backtick delimiter lengths, backslash escapes,
        //    and nested bold/italic/strikethrough LIFO order.
        var openTickCount = 0
        var openStack: [OpenDelimiter] = []
        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            if openTickCount == 0 && ch == "\\" {
                let next = text.index(after: i)
                i = next < text.endIndex ? text.index(after: next) : next
                continue
            }
            if ch == "`" {
                var runEnd = i
                var count = 0
                while runEnd < text.endIndex && text[runEnd] == "`" {
                    count += 1
                    runEnd = text.index(after: runEnd)
                }
                if openTickCount == 0 {
                    openTickCount = count
                } else if count == openTickCount {
                    openTickCount = 0
                }
                i = runEnd
                continue
            }
            if openTickCount == 0 {
                let next = text.index(after: i)
                if ch == "*" && next < text.endIndex && text[next] == "*" {
                    if let idx = openStack.lastIndex(of: .bold) {
                        openStack.remove(at: idx)
                    } else {
                        openStack.append(.bold)
                    }
                    i = text.index(after: next)
                    continue
                }
                if ch == "*" {
                    if let idx = openStack.lastIndex(of: .italic) {
                        let prevChar: Character? = i > text.startIndex ? text[text.index(before: i)] : nil
                        if prevChar != nil && !(prevChar!.isWhitespace) {
                            openStack.remove(at: idx)
                        }
                    } else if next < text.endIndex && !text[next].isWhitespace {
                        let prevChar: Character? = i > text.startIndex ? text[text.index(before: i)] : nil
                        if prevChar == nil || prevChar!.isWhitespace || prevChar == "(" || prevChar == "[" {
                            openStack.append(.italic)
                        }
                    }
                    i = next
                    continue
                }
                if ch == "~" && next < text.endIndex && text[next] == "~" {
                    if let idx = openStack.lastIndex(of: .strike) {
                        openStack.remove(at: idx)
                    } else {
                        openStack.append(.strike)
                    }
                    i = text.index(after: next)
                    continue
                }
            }
            i = text.index(after: i)
        }

        if openTickCount > 0 {
            let ticks = String(repeating: "`", count: openTickCount)
            if text.hasSuffix(ticks) {
                text.removeLast(openTickCount)
            } else {
                text.append(ticks)
            }
            return text
        }

        // Snapshot original trailing state before closing nested spans in strict LIFO order
        // so closing an inner `*` never fools an outer `**` into appending only a single `*`.
        var consumedPartialTail = false
        for delim in openStack.reversed() {
            switch delim {
            case .bold:
                if !consumedPartialTail && text.hasSuffix("**") {
                    text.removeLast(2)
                    consumedPartialTail = true
                } else if !consumedPartialTail && text.hasSuffix("*") {
                    text.append("*")
                    consumedPartialTail = true
                } else {
                    text.append("**")
                    consumedPartialTail = true
                }
            case .italic:
                if !consumedPartialTail && text.hasSuffix("*") && !text.hasSuffix("**") {
                    text.removeLast()
                    consumedPartialTail = true
                } else {
                    text.append("*")
                    consumedPartialTail = true
                }
            case .strike:
                if !consumedPartialTail && text.hasSuffix("~~") {
                    text.removeLast(2)
                    consumedPartialTail = true
                } else if !consumedPartialTail && text.hasSuffix("~") {
                    text.append("~")
                    consumedPartialTail = true
                } else {
                    text.append("~~")
                    consumedPartialTail = true
                }
            }
        }
        return text
    }

    private static func stripTrailingIncompleteLinkOutsideCode(_ text: String) -> String? {
        var openTickCount = 0
        var lastLinkOpenOutsideCode: String.Index? = nil
        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            if openTickCount == 0 && ch == "\\" {
                let next = text.index(after: i)
                i = next < text.endIndex ? text.index(after: next) : next
                continue
            }
            if ch == "`" {
                var runEnd = i
                var count = 0
                while runEnd < text.endIndex && text[runEnd] == "`" {
                    count += 1
                    runEnd = text.index(after: runEnd)
                }
                if openTickCount == 0 {
                    openTickCount = count
                } else if count == openTickCount {
                    openTickCount = 0
                }
                i = runEnd
                continue
            }
            if openTickCount == 0 && ch == "[" {
                lastLinkOpenOutsideCode = i
            }
            i = text.index(after: i)
        }
        guard openTickCount == 0,
              let openBracket = lastLinkOpenOutsideCode,
              let closeBracket = text[openBracket...].firstIndex(of: "]") else {
            return nil
        }
        let afterClose = text.index(after: closeBracket)
        guard afterClose < text.endIndex && text[afterClose] == "(" else { return nil }
        let urlPart = text[text.index(after: afterClose)...]
        guard !urlPart.contains(")") && !urlPart.contains("\n") else { return nil }
        let hasImageBang = openBracket > text.startIndex && text[text.index(before: openBracket)] == "!"
        let prefixEnd = hasImageBang ? text.index(before: openBracket) : openBracket
        let label = String(text[text.index(after: openBracket)..<closeBracket])
        return String(text[..<prefixEnd]) + label
    }
}

enum AgentInlineMarkdownBuilder {
    static func build(_ raw: String, isStreaming: Bool, baseFontSize: CGFloat) -> AttributedString {
        let prepared = isStreaming
            ? AgentStreamingMarkdownSanitizer.sanitizeInline(raw)
            : AgentFileLinkParser.linkifyInlineFilePaths(in: raw)
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: true,
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        if var parsed = try? AttributedString(markdown: prepared, options: options) {
            for run in parsed.runs {
                if run.inlinePresentationIntent?.contains(.code) == true {
                    parsed[run.range].backgroundColor = AgentTheme.inlineCodeBackground
                    if run.link == nil {
                        parsed[run.range].foregroundColor = AgentTheme.inlineCodeFg
                    }
                }
                if run.link != nil {
                    parsed[run.range].foregroundColor = AgentTheme.accent
                    parsed[run.range].underlineStyle = .single
                }
            }
            return parsed
        }
        return AttributedString(raw)
    }
}

// MARK: - Native GFM Table Renderer

enum AgentMarkdownTableAlignment: Equatable {
    case leading
    case center
    case trailing

    var swiftUIAlignment: Alignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    var textAlignment: TextAlignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

private struct AgentMarkdownTableView: View {
    let headers: [String]
    let alignments: [AgentMarkdownTableAlignment]
    let rows: [[String]]
    let fontSize: CGFloat
    let isDark: Bool
    let isCompact: Bool
    let isStreaming: Bool
    let cwd: String?
    let onOpenFile: (String, Int?) -> Void

    private static let maxRenderedRows = 120

    var body: some View {
        let colCount = max(headers.count, rows.map(\.count).max() ?? 0)
        let visibleRows = rows.count > Self.maxRenderedRows ? Array(rows.prefix(Self.maxRenderedRows)) : rows
        let cellHPad: CGFloat = isCompact ? 7 : 10
        let cellMinW: CGFloat = isCompact ? 54 : 72
        let cellMaxW: CGFloat = isCompact ? 210 : 340

        VStack(alignment: .leading, spacing: 3) {
            ScrollView(.horizontal, showsIndicators: true) {
                Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                    GridRow {
                        ForEach(0..<colCount, id: \.self) { col in
                            let text = col < headers.count ? headers[col] : ""
                            let align = col < alignments.count ? alignments[col] : .leading
                            cellText(text, isHeader: true, isStreamingCell: isStreaming && visibleRows.isEmpty, align: align)
                                .padding(.horizontal, cellHPad)
                                .padding(.vertical, 6)
                                .frame(minWidth: cellMinW, maxWidth: cellMaxW, alignment: align.swiftUIAlignment)
                        }
                    }
                    .background(AgentTheme.userStripBackground)

                    ForEach(Array(visibleRows.enumerated()), id: \.offset) { rowIdx, row in
                        Rectangle()
                            .fill(AgentTheme.hairline)
                            .frame(height: 1)
                            .gridCellUnsizedAxes(.horizontal)

                        GridRow {
                            ForEach(0..<colCount, id: \.self) { col in
                                let text = col < row.count ? row[col] : ""
                                let align = col < alignments.count ? alignments[col] : .leading
                                let streamingCell = isStreaming && rowIdx == visibleRows.count - 1
                                cellText(text, isHeader: false, isStreamingCell: streamingCell, align: align)
                                    .padding(.horizontal, cellHPad)
                                    .padding(.vertical, 5)
                                    .frame(minWidth: cellMinW, maxWidth: cellMaxW, alignment: align.swiftUIAlignment)
                            }
                        }
                        .background(rowIdx % 2 == 1 ? AgentTheme.codeBackground.opacity(0.6) : Color.clear)
                    }
                }
                .background(AgentTheme.codeBackground.opacity(0.45), in: RoundedRectangle(cornerRadius: 5))
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(AgentTheme.hairline, lineWidth: 1)
                )
            }

            if rows.count > Self.maxRenderedRows {
                Text("… showing \(Self.maxRenderedRows) of \(rows.count) rows")
                    .font(AgentTheme.mono(10.5))
                    .foregroundStyle(AgentTheme.fgMuted)
            }
        }
    }

    private func cellText(_ raw: String, isHeader: Bool, isStreamingCell: Bool, align: AgentMarkdownTableAlignment) -> some View {
        let rendered: AttributedString = {
            if isStreamingCell {
                return AgentInlineMarkdownBuilder.build(raw, isStreaming: true, baseFontSize: fontSize)
            }
            return AgentRenderCache.shared.inlineMarkdown(
                text: "tbl:\(isHeader ? 1 : 0):\(raw)",
                isDark: isDark,
                fontSize: fontSize,
                isStreaming: false
            ) {
                AgentInlineMarkdownBuilder.build(raw, isStreaming: false, baseFontSize: fontSize)
            }
        }()

        return Text(rendered)
            .font(AgentTheme.mono(fontSize, weight: isHeader ? .semibold : .regular))
            .foregroundStyle(isHeader ? AgentTheme.fg : AgentTheme.fgSoft)
            .tint(AgentTheme.accent)
            .multilineTextAlignment(align.textAlignment)
            .lineSpacing(2)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.openURL, OpenURLAction { url in
                if let (path, line) = AgentFileLinkParser.extractFileTarget(from: url, cwd: cwd) {
                    onOpenFile(path, line)
                    return .handled
                }
                return .systemAction
            })
    }
}

// MARK: - Native Streaming Syntax-Highlighted Code Block

private struct AgentCodeBlockView: View {
    let language: String
    let code: String
    let isDark: Bool
    let fontSize: CGFloat
    let isStreaming: Bool

    @State private var copied = false

    private static let maxRenderedCodeChars = 24_000
    private static let maxRenderedCodeLines = 300
    private static let maxStreamingCodeChars = 8_000
    private static let maxStreamingCodeLines = 120
    private static let maxRenderedLineChars = 1_200

    private static func boundedCodeForRender(_ raw: String, isStreaming: Bool) -> String {
        let maxChars = isStreaming ? maxStreamingCodeChars : maxRenderedCodeChars
        let maxLines = isStreaming ? maxStreamingCodeLines : maxRenderedCodeLines
        let lines = raw.components(separatedBy: "\n")
        var out: [String] = []
        out.reserveCapacity(min(lines.count, maxLines))
        var totalChars = 0
        var truncated = false
        for (idx, line) in lines.enumerated() {
            if idx >= maxLines || totalChars >= maxChars {
                truncated = true
                break
            }
            let safeLine = line.count > maxRenderedLineChars
                ? String(line.prefix(maxRenderedLineChars)) + "…"
                : line
            out.append(safeLine)
            totalChars += safeLine.count + 1
        }
        if truncated {
            if isStreaming {
                out.append("… (streaming; full code available on copy)")
            } else {
                out.append("… (truncated for display; click copy for full \(lines.count) lines)")
            }
        }
        return out.joined(separator: "\n")
    }

    var body: some View {
        let displayCode = Self.boundedCodeForRender(code, isStreaming: isStreaming)
        // Live O(N) syntax highlighting even while streaming (tightly bounded to <=8KB / 120 lines
        // while streaming and <=24KB / 300 lines when completed).
        let highlighted = AgentRenderCache.shared.highlightedCode(
            code: displayCode,
            language: language,
            isDark: isDark,
            fontSize: fontSize,
            isStreaming: isStreaming
        )

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language.isEmpty ? "code" : language)
                    .font(AgentTheme.mono(10.5, weight: .medium))
                    .foregroundStyle(AgentTheme.fgDim)

                Spacer(minLength: 4)

                Button {
                    AgentPasteboard.copy(code)
                    copied = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        copied = false
                    }
                } label: {
                    Text(copied ? "copied" : "copy")
                        .font(AgentTheme.mono(10.5))
                        .foregroundStyle(copied ? AgentTheme.green : AgentTheme.fgDim)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(AgentTheme.userStripBackground.opacity(0.65))

            Rectangle()
                .fill(AgentTheme.hairline)
                .frame(height: 1)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(highlighted)
                    .font(AgentTheme.mono(fontSize))
                    .foregroundStyle(AgentTheme.fgSoft)
                    .lineSpacing(2.5)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(AgentTheme.codeBackground, in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(AgentTheme.hairline, lineWidth: 1)
        )
    }
}

// MARK: - Markdown Block Parser (GFM + Tables + Task Lists + Streaming Safe)

enum AgentMarkdownBlock: Equatable {
    case paragraph(String)
    case heading(level: Int, text: String)
    case codeBlock(language: String, code: String)
    case table(headers: [String], alignments: [AgentMarkdownTableAlignment], rows: [[String]])
    case blockquote(String)
    case listItem(marker: String, indent: Int, text: String)
    case taskItem(checked: Bool, indent: Int, text: String)
    case divider
}

enum AgentMarkdownParser {
    static func parse(_ source: String) -> [AgentMarkdownBlock] {
        guard !source.isEmpty else { return [] }
        let lines = source.components(separatedBy: "\n")
        var blocks: [AgentMarkdownBlock] = []
        var paragraphBuffer: [String] = []
        var quoteBuffer: [String] = []
        var inCodeFence = false
        var fenceChar: Character = "`"
        var fenceLen = 3
        var codeLanguage = ""
        var codeBuffer: [String] = []

        func flushParagraph() {
            guard !paragraphBuffer.isEmpty else { return }
            let joined = paragraphBuffer.joined(separator: "\n")
            if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                blocks.append(.paragraph(joined))
            }
            paragraphBuffer.removeAll(keepingCapacity: true)
        }

        func flushQuote() {
            guard !quoteBuffer.isEmpty else { return }
            blocks.append(.blockquote(quoteBuffer.joined(separator: "\n")))
            quoteBuffer.removeAll(keepingCapacity: true)
        }

        var idx = 0
        while idx < lines.count {
            let line = lines[idx]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if inCodeFence {
                if isClosingFence(trimmed, char: fenceChar, minLen: fenceLen) {
                    blocks.append(.codeBlock(language: codeLanguage, code: codeBuffer.joined(separator: "\n")))
                    codeBuffer.removeAll(keepingCapacity: true)
                    codeLanguage = ""
                    inCodeFence = false
                } else {
                    codeBuffer.append(line)
                }
                idx += 1
                continue
            }

            if trimmed.hasPrefix(">") {
                flushParagraph()
                let content = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                quoteBuffer.append(content)
                idx += 1
                continue
            } else {
                flushQuote()
            }

            if let opening = parseOpeningFence(trimmed) {
                flushParagraph()
                inCodeFence = true
                fenceChar = opening.char
                fenceLen = opening.len
                codeLanguage = opening.lang
                codeBuffer.removeAll(keepingCapacity: true)
                idx += 1
                continue
            }

            // Detect GFM Pipe Table (header row + matching separator row `| --- | :---: |`)
            if idx + 1 < lines.count,
               let headers = parseTableRow(trimmed),
               var alignments = parseTableSeparator(lines[idx + 1].trimmingCharacters(in: .whitespaces)),
               !headers.isEmpty,
               (alignments.count == headers.count || (idx + 1 == lines.count - 1 && alignments.count <= headers.count)) {
                while alignments.count < headers.count {
                    alignments.append(.leading)
                }
                flushParagraph()
                var rows: [[String]] = []
                idx += 2
                while idx < lines.count {
                    let rowTrimmed = lines[idx].trimmingCharacters(in: .whitespaces)
                    if rowTrimmed.isEmpty
                        || !rowTrimmed.contains("|")
                        || parseOpeningFence(rowTrimmed) != nil
                        || parseHeading(rowTrimmed) != nil
                        || rowTrimmed.hasPrefix(">") {
                        break
                    }
                    let allowSingle = (idx == lines.count - 1 && rowTrimmed.hasPrefix("|"))
                    if let cells = parseTableRow(rowTrimmed, allowSingleCell: allowSingle) {
                        rows.append(cells)
                        idx += 1
                    } else {
                        break
                    }
                }
                blocks.append(.table(headers: headers, alignments: alignments, rows: rows))
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                idx += 1
                continue
            }

            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                flushParagraph()
                blocks.append(.divider)
                idx += 1
                continue
            }

            if let heading = parseHeading(trimmed) {
                flushParagraph()
                blocks.append(.heading(level: heading.level, text: heading.text))
                idx += 1
                continue
            }

            if let task = parseTaskItem(line) {
                flushParagraph()
                blocks.append(.taskItem(checked: task.checked, indent: task.indent, text: task.text))
                idx += 1
                continue
            }

            if let listItem = parseListItem(line) {
                flushParagraph()
                blocks.append(.listItem(marker: listItem.marker, indent: listItem.indent, text: listItem.text))
                idx += 1
                continue
            }

            paragraphBuffer.append(line)
            idx += 1
        }

        flushQuote()
        if inCodeFence {
            blocks.append(.codeBlock(language: codeLanguage, code: codeBuffer.joined(separator: "\n")))
        } else {
            flushParagraph()
        }

        return blocks
    }

    private static func parseTableRow(_ trimmed: String, allowSingleCell: Bool = false) -> [String]? {
        guard trimmed.contains("|") else { return nil }
        var body = trimmed
        if body.hasPrefix("|") { body.removeFirst() }
        if body.hasSuffix("|") {
            // Only strip trailing pipe when preceded by an even number of backslashes.
            var slashCount = 0
            var probe = body.index(before: body.endIndex)
            while probe > body.startIndex {
                probe = body.index(before: probe)
                if body[probe] == "\\" {
                    slashCount += 1
                } else {
                    break
                }
            }
            if slashCount % 2 == 0 {
                body.removeLast()
            }
        }
        var cells: [String] = []
        var current = ""
        var codeTickLen = 0
        var i = body.startIndex
        while i < body.endIndex {
            let ch = body[i]
            if ch == "`" {
                var runEnd = i
                var count = 0
                while runEnd < body.endIndex && body[runEnd] == "`" {
                    count += 1
                    runEnd = body.index(after: runEnd)
                }
                if codeTickLen == 0 {
                    codeTickLen = count
                } else if count == codeTickLen {
                    codeTickLen = 0
                }
                current.append(contentsOf: body[i..<runEnd])
                i = runEnd
                continue
            }
            if ch == "\\" && codeTickLen == 0 {
                let next = body.index(after: i)
                if next < body.endIndex && body[next] == "|" {
                    current.append("|")
                    i = body.index(after: next)
                    continue
                }
                current.append("\\")
                i = next
                continue
            }
            if ch == "|" && codeTickLen == 0 {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
                i = body.index(after: i)
                continue
            }
            current.append(ch)
            i = body.index(after: i)
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells.count >= (allowSingleCell ? 1 : 2) ? cells : nil
    }

    private static func parseTableSeparator(_ trimmed: String) -> [AgentMarkdownTableAlignment]? {
        guard let cells = parseTableRow(trimmed), !cells.isEmpty else { return nil }
        var alignments: [AgentMarkdownTableAlignment] = []
        alignments.reserveCapacity(cells.count)
        for cell in cells {
            let s = cell.trimmingCharacters(in: .whitespaces)
            guard !s.isEmpty else { return nil }
            let startsColon = s.hasPrefix(":")
            let endsColon = s.hasSuffix(":")
            var core = s[...]
            if startsColon { core = core.dropFirst() }
            if endsColon && !core.isEmpty { core = core.dropLast() }
            guard !core.isEmpty, core.allSatisfy({ $0 == "-" }) else { return nil }
            if startsColon && endsColon {
                alignments.append(.center)
            } else if endsColon {
                alignments.append(.trailing)
            } else {
                alignments.append(.leading)
            }
        }
        return alignments
    }

    private static func parseOpeningFence(_ trimmed: String) -> (char: Character, len: Int, lang: String)? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        var count = 0
        for ch in trimmed {
            if ch == first { count += 1 } else { break }
        }
        guard count >= 3 else { return nil }
        let rest = String(trimmed.dropFirst(count)).trimmingCharacters(in: .whitespaces)
        if first == "`" && rest.contains("`") { return nil }
        let lang = rest.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        return (first, count, lang)
    }

    private static func isClosingFence(_ trimmed: String, char: Character, minLen: Int) -> Bool {
        guard !trimmed.isEmpty else { return false }
        var count = 0
        for ch in trimmed {
            if ch == char { count += 1 } else { return false }
        }
        return count >= minLen
    }

    private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        var level = 0
        for ch in trimmed {
            if ch == "#" { level += 1 } else { break }
        }
        guard level >= 1, level <= 6 else { return nil }
        let after = trimmed.dropFirst(level)
        guard after.first == " " else { return nil }
        let text = after.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return (level, text)
    }

    private static func parseTaskItem(_ line: String) -> (checked: Bool, indent: Int, text: String)? {
        var leadingSpaces = 0
        for ch in line {
            if ch == " " { leadingSpaces += 1 }
            else if ch == "\t" { leadingSpaces += 2 }
            else { break }
        }
        let rest = String(line.dropFirst(line.prefix(while: { $0 == " " || $0 == "\t" }).count))
        let indent = leadingSpaces / 2
        guard rest.hasPrefix("- ") || rest.hasPrefix("* ") || rest.hasPrefix("+ ") else { return nil }
        let afterBullet = String(rest.dropFirst(2))
        if afterBullet.hasPrefix("[x] ") || afterBullet.hasPrefix("[X] ") {
            return (true, indent, String(afterBullet.dropFirst(4)))
        }
        if afterBullet.hasPrefix("[ ] ") {
            return (false, indent, String(afterBullet.dropFirst(4)))
        }
        return nil
    }

    private static func parseListItem(_ line: String) -> (marker: String, indent: Int, text: String)? {
        var leadingSpaces = 0
        for ch in line {
            if ch == " " { leadingSpaces += 1 }
            else if ch == "\t" { leadingSpaces += 2 }
            else { break }
        }
        let rest = String(line.dropFirst(line.prefix(while: { $0 == " " || $0 == "\t" }).count))
        let indent = leadingSpaces / 2

        if rest.hasPrefix("- ") || rest.hasPrefix("* ") || rest.hasPrefix("+ ") {
            return ("•", indent, String(rest.dropFirst(2)))
        }

        if let dotIdx = rest.firstIndex(of: "."), dotIdx > rest.startIndex {
            let digits = rest[..<dotIdx]
            let afterDot = rest.index(after: dotIdx)
            if digits.count <= 4,
               digits.allSatisfy(\.isNumber),
               afterDot < rest.endIndex,
               rest[afterDot] == " " {
                return ("\(digits).", indent, String(rest[rest.index(after: afterDot)...]))
            }
        }
        return nil
    }
}

// MARK: - File Link Parsing

enum AgentFileLinkParser {
    private static let fileRefScheme = "nyafile"

    static func extractFileTarget(from url: URL, cwd: String?) -> (String, Int?)? {
        if url.scheme == "http" || url.scheme == "https" || url.scheme == "mailto" {
            return nil
        }

        if url.scheme == fileRefScheme {
            if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let rawPath = comps.queryItems?.first(where: { $0.name == "path" })?.value,
               !rawPath.isEmpty {
                let resolved = AgentFormatters.resolveFilePath(rawPath, relativeTo: cwd)
                let line = comps.queryItems?.first(where: { $0.name == "line" })?.value.flatMap(Int.init)
                    ?? parseLineFragment(url.fragment)
                return (resolved, line)
            }
            let rawPath = url.path
            guard !rawPath.isEmpty else { return nil }
            let resolved = AgentFormatters.resolveFilePath(rawPath, relativeTo: cwd)
            let line = parseLineFragment(url.fragment)
            return (resolved, line)
        }

        if url.scheme == "file" {
            let path = url.path
            guard !path.isEmpty else { return nil }
            let line = parseLineFragment(url.fragment)
            return (path, line)
        }

        if url.scheme == nil {
            let raw = url.path
            guard !raw.isEmpty else { return nil }
            let resolved = AgentFormatters.resolveFilePath(raw, relativeTo: cwd)
            let line = parseLineFragment(url.fragment)
            return (resolved, line)
        }

        return nil
    }

    private static func parseLineFragment(_ fragment: String?) -> Int? {
        guard let fragment, !fragment.isEmpty else { return nil }
        let cleaned = fragment.hasPrefix("L") || fragment.hasPrefix("l")
            ? String(fragment.dropFirst())
            : fragment
        let prefixDigits = cleaned.prefix(while: \.isNumber)
        return Int(prefixDigits)
    }

    static func linkifyInlineFilePaths(in text: String) -> String {
        guard text.contains("`") else { return text }
        var output = ""
        output.reserveCapacity(text.count)
        var idx = text.startIndex
        while idx < text.endIndex {
            if text[idx] == "`" {
                var runEnd = idx
                var tickCount = 0
                while runEnd < text.endIndex && text[runEnd] == "`" {
                    tickCount += 1
                    runEnd = text.index(after: runEnd)
                }
                if tickCount > 1 {
                    // Preserve multi-backtick spans atomically without corrupting their contents.
                    let delim = String(repeating: "`", count: tickCount)
                    if let closeRange = text.range(of: delim, range: runEnd..<text.endIndex) {
                        output.append(contentsOf: text[idx..<closeRange.upperBound])
                        idx = closeRange.upperBound
                    } else {
                        output.append(contentsOf: text[idx..<runEnd])
                        idx = runEnd
                    }
                    continue
                }
                let nextIdx = runEnd
                if let endTick = text[nextIdx...].firstIndex(of: "`") {
                    let token = String(text[nextIdx..<endTick])
                    let prevIsBracket = output.hasSuffix("[")
                    if !prevIsBracket, let parsed = parsePathWithOptionalLine(token) {
                        var comps = URLComponents()
                        comps.scheme = fileRefScheme
                        comps.host = "open"
                        var items = [URLQueryItem(name: "path", value: parsed.path)]
                        if let line = parsed.line {
                            items.append(URLQueryItem(name: "line", value: String(line)))
                        }
                        comps.queryItems = items
                        if let rawUrl = comps.url?.absoluteString {
                            let safeUrl = rawUrl
                                .replacingOccurrences(of: "(", with: "%28")
                                .replacingOccurrences(of: ")", with: "%29")
                            output.append("[`\(token)`](\(safeUrl))")
                        } else {
                            output.append(contentsOf: text[idx...endTick])
                        }
                    } else {
                        output.append(contentsOf: text[idx...endTick])
                    }
                    idx = text.index(after: endTick)
                    continue
                }
            }
            output.append(text[idx])
            idx = text.index(after: idx)
        }
        return output
    }

    private static let knownExtensions: Set<String> = [
        "swift", "rs", "ts", "tsx", "js", "jsx", "py", "go", "c", "h", "cpp", "hpp",
        "m", "mm", "java", "kt", "rb", "zig", "lua", "json", "yaml", "yml", "toml",
        "md", "sh", "zsh", "bash", "css", "scss", "html", "xml", "sql", "proto",
    ]

    private static func parsePathWithOptionalLine(_ token: String) -> (path: String, line: Int?)? {
        guard !token.isEmpty,
              !token.contains(" "),
              !token.contains("\n"),
              !token.contains("://"),
              token.contains("/") || token.contains(".") else {
            return nil
        }

        var pathPart = token
        var lineNumber: Int?
        if let lastColon = token.lastIndex(of: ":") {
            let suffix = token[token.index(after: lastColon)...]
            if !suffix.isEmpty, suffix.allSatisfy(\.isNumber), let n = Int(suffix) {
                lineNumber = n
                pathPart = String(token[..<lastColon])
                if let secondColon = pathPart.lastIndex(of: ":") {
                    let maybeLine = pathPart[pathPart.index(after: secondColon)...]
                    if !maybeLine.isEmpty, maybeLine.allSatisfy(\.isNumber), let realLine = Int(maybeLine) {
                        lineNumber = realLine
                        pathPart = String(pathPart[..<secondColon])
                    }
                }
            }
        }

        guard let dot = pathPart.lastIndex(of: ".") else { return nil }
        let ext = String(pathPart[pathPart.index(after: dot)...]).lowercased()
        guard knownExtensions.contains(ext) else { return nil }
        return (pathPart, lineNumber)
    }
}

import Foundation
import NyaCore
import SwiftUI

struct AgentDiffRow: Identifiable, Equatable {
    enum Kind: Equatable {
        case hunk
        case added
        case removed
        case context
    }

    let id: Int
    let kind: Kind
    let lineNumber: String
    let sign: String
    let text: String
}

/// Synthesizes unified diff text when only `oldText` / `newText` are available, and renders
/// a single continuous selectable `AttributedString` backed by `AgentRenderCache`.
enum AgentDiffBuilder {
    static func unifiedDiffText(for diff: ToolDiffModel) -> String? {
        if let unified = diff.unifiedDiff?.trimmingCharacters(in: .newlines), !unified.isEmpty {
            return unified
        }
        let oldLines = diff.oldText.map { $0.components(separatedBy: "\n") } ?? []
        let newLines = diff.newText.map { $0.components(separatedBy: "\n") } ?? []
        guard !oldLines.isEmpty || !newLines.isEmpty else { return nil }

        var commonPrefix = 0
        while commonPrefix < oldLines.count,
              commonPrefix < newLines.count,
              oldLines[commonPrefix] == newLines[commonPrefix] {
            commonPrefix += 1
        }

        var oldEnd = oldLines.count
        var newEnd = newLines.count
        while oldEnd > commonPrefix,
              newEnd > commonPrefix,
              oldLines[oldEnd - 1] == newLines[newEnd - 1] {
            oldEnd -= 1
            newEnd -= 1
        }

        let contextBefore = min(commonPrefix, 2)
        let prefixStart = commonPrefix - contextBefore
        let contextAfter = min(oldLines.count - oldEnd, 2)

        var lines: [String] = []
        lines.append("@@ -\(prefixStart + 1),\(oldEnd - prefixStart + contextAfter) +\(prefixStart + 1),\(newEnd - prefixStart + contextAfter) @@")
        for i in prefixStart..<commonPrefix {
            lines.append(" " + oldLines[i])
        }
        for i in commonPrefix..<oldEnd {
            lines.append("-" + oldLines[i])
        }
        for i in commonPrefix..<newEnd {
            lines.append("+" + newLines[i])
        }
        for i in 0..<contextAfter {
            lines.append(" " + oldLines[oldEnd + i])
        }
        return lines.joined(separator: "\n")
    }

    static func stats(for unifiedDiff: String) -> (added: Int, removed: Int) {
        var added = 0
        var removed = 0
        for line in unifiedDiff.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("+") && !line.hasPrefix("+++") {
                added += 1
            } else if line.hasPrefix("-") && !line.hasPrefix("---") {
                removed += 1
            }
        }
        return (added, removed)
    }

    static func parsedRows(from unifiedDiff: String) -> [AgentDiffRow] {
        guard !unifiedDiff.isEmpty else { return [] }
        let rawLines = unifiedDiff.components(separatedBy: "\n")
        var rows: [AgentDiffRow] = []
        rows.reserveCapacity(rawLines.count)

        var oldLine = 1
        var newLine = 1
        var hasLineTracking = false

        for (idx, line) in rawLines.enumerated() {
            if line.hasPrefix("--- ") || line.hasPrefix("+++ ") || line.hasPrefix("diff --git") || line.hasPrefix("index ") {
                continue
            }
            if line.hasPrefix("@@") {
                if let parsed = parseHunkStarts(line) {
                    oldLine = parsed.oldStart
                    newLine = parsed.newStart
                    hasLineTracking = true
                }
                rows.append(AgentDiffRow(id: idx, kind: .hunk, lineNumber: "", sign: "", text: line))
            } else if line.hasPrefix("+") {
                let ln = hasLineTracking ? "\(newLine)" : ""
                newLine += 1
                rows.append(AgentDiffRow(id: idx, kind: .added, lineNumber: ln, sign: "+", text: String(line.dropFirst())))
            } else if line.hasPrefix("-") {
                let ln = hasLineTracking ? "\(oldLine)" : ""
                oldLine += 1
                rows.append(AgentDiffRow(id: idx, kind: .removed, lineNumber: ln, sign: "-", text: String(line.dropFirst())))
            } else {
                let ln = hasLineTracking ? "\(newLine)" : ""
                oldLine += 1
                newLine += 1
                let body = line.hasPrefix(" ") ? String(line.dropFirst()) : line
                rows.append(AgentDiffRow(id: idx, kind: .context, lineNumber: ln, sign: " ", text: body))
            }
        }
        return rows
    }

    private static func parseHunkStarts(_ header: String) -> (oldStart: Int, newStart: Int)? {
        guard let minusIdx = header.firstIndex(of: "-"),
              let plusIdx = header[minusIdx...].firstIndex(of: "+") else {
            return nil
        }
        let oldPart = header[header.index(after: minusIdx)..<plusIdx]
        let oldNumStr = oldPart.prefix(while: \.isNumber)
        let afterPlus = header[header.index(after: plusIdx)...]
        let newNumStr = afterPlus.prefix(while: \.isNumber)
        guard let oldStart = Int(oldNumStr), let newStart = Int(newNumStr) else {
            return nil
        }
        return (oldStart, newStart)
    }

    static func buildUnifiedAttributedDiff(
        rows: [AgentDiffRow],
        isCompact: Bool
    ) -> AttributedString {
        let maxLnDigits = rows.reduce(isCompact ? 3 : 4) { max($0, $1.lineNumber.count) }
        let fontSize: CGFloat = isCompact ? 11.5 : 12
        let baseFont = AgentTheme.mono(fontSize)
        var result = AttributedString()

        for (idx, row) in rows.enumerated() {
            let lnPadded: String = {
                if row.lineNumber.isEmpty {
                    return String(repeating: " ", count: maxLnDigits)
                }
                if row.lineNumber.count >= maxLnDigits {
                    return row.lineNumber
                }
                return String(repeating: " ", count: maxLnDigits - row.lineNumber.count) + row.lineNumber
            }()

            let fgColor: Color
            let bgColor: Color?
            switch row.kind {
            case .hunk:
                fgColor = AgentTheme.diffHunkFg
                bgColor = nil
            case .added:
                fgColor = AgentTheme.diffAddFg
                bgColor = AgentTheme.diffAddBg
            case .removed:
                fgColor = AgentTheme.diffDelFg
                bgColor = AgentTheme.diffDelBg
            case .context:
                fgColor = AgentTheme.fgSoft
                bgColor = nil
            }

            var lnPart = AttributedString(lnPadded + " ")
            lnPart.font = AgentTheme.mono(fontSize - 0.5)
            lnPart.foregroundColor = AgentTheme.fgMuted
            if let bgColor { lnPart.backgroundColor = bgColor }

            let signPrefix = row.kind == .hunk ? "  " : "\(row.sign) "
            let clampedText = row.text.count > 1_000 ? String(row.text.prefix(1_000)) + "…" : row.text
            var codePart = AttributedString(signPrefix + clampedText + (idx < rows.count - 1 ? "\n" : ""))
            codePart.font = baseFont
            codePart.foregroundColor = fgColor
            if let bgColor { codePart.backgroundColor = bgColor }

            result.append(lnPart)
            result.append(codePart)
        }
        return result
    }
}

struct AgentDiffView: View {
    let diff: ToolDiffModel
    let cwd: String?
    let maxHeight: CGFloat
    let maxInitialLines: Int
    let showFileHeader: Bool
    let allowVerticalScroll: Bool
    let onOpenFile: (String, Int?) -> Void

    @Environment(\.agentIsCompact) private var isCompact
    @Environment(\.colorScheme) private var colorScheme
    @State private var showAllLines: Bool = false
    @State private var copied: Bool = false

    init(
        diff: ToolDiffModel,
        cwd: String?,
        maxHeight: CGFloat = 240,
        showFileHeader: Bool = false,
        allowVerticalScroll: Bool = false,
        onOpenFile: @escaping (String, Int?) -> Void
    ) {
        self.diff = diff
        self.cwd = cwd
        self.maxHeight = maxHeight
        self.maxInitialLines = max(8, Int(maxHeight / 14))
        self.showFileHeader = showFileHeader
        self.allowVerticalScroll = allowVerticalScroll
        self.onOpenFile = onOpenFile
    }

    private static let hardMaxRenderedDiffLines = 250

    var body: some View {
        let meta = AgentRenderCache.shared.diffMetadata(for: diff)
        let resolvedPath = AgentFormatters.resolveFilePath(diff.path, relativeTo: cwd)
        let displayPath = isCompact
            ? AgentFormatters.shortFileName(diff.path)
            : AgentFormatters.displayRelativePath(diff.path, cwd: cwd)

        let requestedLimit = (showAllLines || allowVerticalScroll) ? meta.rows.count : min(meta.rows.count, maxInitialLines)
        let limit = min(requestedLimit, Self.hardMaxRenderedDiffLines)
        let isHardTruncated = meta.rows.count > Self.hardMaxRenderedDiffLines && (showAllLines || allowVerticalScroll)
        let visibleRows = limit == meta.rows.count ? meta.rows : Array(meta.rows.prefix(limit))
        let rendered = AgentRenderCache.shared.unifiedDiff(
            diffText: meta.unifiedText,
            isDark: colorScheme == .dark,
            isCompact: isCompact,
            maxLines: limit
        ) {
            AgentDiffBuilder.buildUnifiedAttributedDiff(rows: visibleRows, isCompact: isCompact)
        }

        VStack(alignment: .leading, spacing: 3) {
            if showFileHeader {
                HStack(spacing: 6) {
                    Button {
                        onOpenFile(resolvedPath, nil)
                    } label: {
                        Text(displayPath)
                            .font(AgentTheme.mono(isCompact ? 11 : 11.5, weight: .medium))
                            .foregroundStyle(AgentTheme.accent)
                            .underline(color: AgentTheme.accent.opacity(0.45))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(.plain)

                    if meta.added > 0 {
                        Text("+\(meta.added)")
                            .font(AgentTheme.mono(10.5, weight: .semibold))
                            .foregroundStyle(AgentTheme.diffAddFg)
                    }
                    if meta.removed > 0 {
                        Text("-\(meta.removed)")
                            .font(AgentTheme.mono(10.5, weight: .semibold))
                            .foregroundStyle(AgentTheme.diffDelFg)
                    }

                    Spacer(minLength: 4)

                    if !meta.unifiedText.isEmpty {
                        Button {
                            AgentPasteboard.copy(meta.unifiedText)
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
                }
            }

            if !visibleRows.isEmpty {
                if allowVerticalScroll {
                    ScrollView([.horizontal, .vertical], showsIndicators: true) {
                        Text(rendered)
                            .lineSpacing(2)
                            .fixedSize(horizontal: true, vertical: true)
                            .textSelection(.enabled)
                            .padding(.vertical, 2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(maxHeight: maxHeight)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(rendered)
                            .lineSpacing(2)
                            .fixedSize(horizontal: true, vertical: true)
                            .textSelection(.enabled)
                            .padding(.vertical, 2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if isHardTruncated {
                Text("… showing first \(Self.hardMaxRenderedDiffLines) of \(meta.rows.count) diff lines (use copy for full diff)")
                    .font(AgentTheme.mono(10.5))
                    .foregroundStyle(AgentTheme.fgMuted)
            }

            if !allowVerticalScroll && meta.rows.count > maxInitialLines {
                Button {
                    showAllLines.toggle()
                } label: {
                    let capLabel = min(meta.rows.count, Self.hardMaxRenderedDiffLines)
                    Text(showAllLines ? "show less" : (meta.rows.count > Self.hardMaxRenderedDiffLines ? "show \(capLabel) of \(meta.rows.count) lines" : "show all \(meta.rows.count) lines"))
                        .font(AgentTheme.mono(10.5))
                        .foregroundStyle(AgentTheme.accent)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

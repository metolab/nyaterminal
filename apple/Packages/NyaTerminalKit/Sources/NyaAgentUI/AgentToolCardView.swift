import Foundation
import NyaCore
import NyaFilesUI
import SwiftUI

/// Ultra-dense 1-line TUI tool call row with a 1px left rail when expanded.
/// - Collapsed by default (auto-expands if `.failed` or transitioning into `.failed`).
/// - Exposes 1-click `inspect →` directly on the header row for subagent calls.
/// - Shows selectable `$ <command>` above output for `.shell` tools.
/// - Zero nested vertical `ScrollView`: bounded inline lines + horizontal scroll + full selection.
struct AgentToolCardView: View {
    let payload: AgentTimelineItem.ToolCallPayload
    let controller: AgentSessionController
    let onOpenFile: (String, Int?) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.agentIsCompact) private var isCompact
    @State private var isExpanded: Bool
    @State private var showFullOutput: Bool = false
    @State private var copiedOutput: Bool = false
    @State private var isHovered: Bool = false

    init(
        payload: AgentTimelineItem.ToolCallPayload,
        controller: AgentSessionController,
        initiallyExpanded: Bool? = nil,
        onOpenFile: @escaping (String, Int?) -> Void
    ) {
        self.payload = payload
        self.controller = controller
        self.onOpenFile = onOpenFile
        _isExpanded = State(initialValue: initiallyExpanded ?? (payload.status == .failed))
    }

    private var linkedSubagent: SubagentInfoModel? {
        guard let childId = payload.childNodeId else { return nil }
        return controller.cachedSubagents.first(where: { $0.nodeId == childId })
    }

    private var extractedFilePath: String? {
        AgentFormatters.extractFilePath(from: payload)
    }

    private var extractedCommand: String? {
        guard payload.category == .shell else { return nil }
        return AgentFormatters.extractPrimaryCommand(from: payload.inputJson)
    }

    private var diffStats: (added: Int, removed: Int)? {
        guard let diff = payload.diff else { return nil }
        let meta = AgentRenderCache.shared.diffMetadata(for: diff, callId: payload.callId, updatedAt: payload.updatedAt)
        return (meta.added, meta.removed)
    }

    private var outputLineCount: Int? {
        guard let output = payload.output, !output.isEmpty else { return nil }
        return output.utf8.reduce(1) { $1 == 0x0A ? $0 + 1 : $0 }
    }

    private var hasExpandableBody: Bool {
        if payload.diff != nil || payload.childNodeId != nil || extractedCommand != nil { return true }
        let hasOutput = !(payload.output?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasInput = !(payload.inputJson?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return hasOutput || hasInput
    }

    private var verbLabel: String {
        AgentFormatters.compactToolVerb(for: payload)
    }

    private var primaryArgumentText: String {
        if let sub = linkedSubagent {
            return "\(sub.role) · \(sub.status.rawValue)"
        }
        if let cmd = AgentFormatters.extractPrimaryCommand(from: payload.inputJson),
           payload.category == .shell || payload.category == .search || payload.category == .web {
            return cmd.replacingOccurrences(of: "\n", with: " ")
        }
        let title = payload.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? payload.name : title
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            headerRow

            if isExpanded && hasExpandableBody {
                expandedBody
            }
        }
        .onChange(of: payload.status) { _, newStatus in
            if newStatus == .failed && !isExpanded {
                withAnimation(.easeOut(duration: 0.12)) {
                    isExpanded = true
                }
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: isCompact ? 5 : 6) {
            // Claude Code `● Verb(arg)` compact header style
            HStack(spacing: isCompact ? 5 : 6) {
                Text(statusGlyph.symbol)
                    .font(AgentTheme.mono(11, weight: .bold))
                    .foregroundStyle(statusGlyph.color)
                    .frame(width: 11, alignment: .center)

                Text(verbLabel)
                    .font(AgentTheme.mono(isCompact ? 12 : 12.5, weight: .semibold))
                    .foregroundStyle(AgentTheme.fg)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: toggleExpand)

            argumentView
                .frame(maxWidth: .infinity, alignment: .leading)

            if let childId = payload.childNodeId {
                Button {
                    controller.selectedNodeId = childId
                } label: {
                    Text("inspect →")
                        .font(AgentTheme.mono(isCompact ? 10.5 : 11, weight: .semibold))
                        .foregroundStyle(AgentTheme.accent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(AgentTheme.activeAgentBackground, in: RoundedRectangle(cornerRadius: 3))
                }
                .buttonStyle(.plain)
            }

            metaView
                .contentShape(Rectangle())
                .onTapGesture(perform: toggleExpand)
        }
        .padding(.horizontal, isCompact ? 6 : 4)
        .padding(.vertical, isCompact ? 4 : 2)
        .frame(minHeight: isCompact ? 30 : 22)
        .background(
            isHovered ? AgentTheme.rowHover : Color.clear,
            in: RoundedRectangle(cornerRadius: 3)
        )
        #if os(macOS)
        .onHover { hovering in
            isHovered = hovering
        }
        #endif
    }

    private func toggleExpand() {
        guard hasExpandableBody else { return }
        withAnimation(.easeOut(duration: 0.12)) {
            isExpanded.toggle()
        }
    }

    @ViewBuilder
    private var argumentView: some View {
        if let rawPath = extractedFilePath {
            let cwd = controller.cachedCwd
            let resolved = AgentFormatters.resolveFilePath(rawPath, relativeTo: cwd)
            let display = isCompact
                ? AgentFormatters.shortFileName(rawPath)
                : AgentFormatters.displayRelativePath(rawPath, cwd: cwd)

            HStack(spacing: 0) {
                Button {
                    onOpenFile(resolved, nil)
                } label: {
                    Text(display)
                        .font(AgentTheme.mono(isCompact ? 12 : 12.5))
                        .foregroundStyle(AgentTheme.accent)
                        .underline(color: AgentTheme.accent.opacity(0.45))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .help(resolved)

                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(perform: toggleExpand)
            }
        } else {
            Text(primaryArgumentText)
                .font(AgentTheme.mono(isCompact ? 12 : 12.5))
                .foregroundStyle(AgentTheme.fgSoft)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(perform: toggleExpand)
        }
    }

    private var metaView: some View {
        HStack(spacing: isCompact ? 5 : 6) {
            if let stats = diffStats {
                if stats.added > 0 {
                    Text("+\(stats.added)")
                        .font(AgentTheme.mono(isCompact ? 11 : 11.5, weight: .semibold))
                        .foregroundStyle(AgentTheme.diffAddFg)
                }
                if stats.removed > 0 {
                    Text("-\(stats.removed)")
                        .font(AgentTheme.mono(isCompact ? 11 : 11.5, weight: .semibold))
                        .foregroundStyle(AgentTheme.diffDelFg)
                }
            } else if let sub = linkedSubagent {
                if let usage = sub.usage, usage.totalTokens > 0 {
                    Text(AgentFormatters.tokens(usage.totalTokens))
                        .font(AgentTheme.mono(isCompact ? 11 : 11.5))
                        .foregroundStyle(AgentTheme.fgDim)
                } else if sub.toolUses > 0 {
                    Text("\(sub.toolUses)t")
                        .font(AgentTheme.mono(isCompact ? 11 : 11.5))
                        .foregroundStyle(AgentTheme.fgDim)
                }
            } else if payload.status == .waitingApproval {
                Text("approval")
                    .font(AgentTheme.mono(isCompact ? 10.5 : 11, weight: .semibold))
                    .foregroundStyle(AgentTheme.amber)
            } else if payload.status == .running {
                Text("running")
                    .font(AgentTheme.mono(isCompact ? 10.5 : 11))
                    .foregroundStyle(AgentTheme.orange)
            } else if payload.status == .failed {
                Text("err")
                    .font(AgentTheme.mono(isCompact ? 10.5 : 11, weight: .semibold))
                    .foregroundStyle(AgentTheme.red)
            } else if let lines = outputLineCount {
                Text("\(lines)L")
                    .font(AgentTheme.mono(isCompact ? 11 : 11.5))
                    .foregroundStyle(AgentTheme.fgDim)
            }

            if hasExpandableBody {
                Text(isExpanded ? "▾" : "▸")
                    .font(AgentTheme.mono(11))
                    .foregroundStyle(AgentTheme.fgMuted)
                    .frame(width: 10, alignment: .center)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var statusGlyph: (symbol: String, color: Color) {
        if payload.category == .subagent || payload.childNodeId != nil {
            switch payload.status {
            case .running, .pending:
                return ("◌", AgentTheme.orange)
            case .failed:
                return ("✕", AgentTheme.red)
            case .waitingApproval:
                return ("!", AgentTheme.amber)
            case .completed, .cancelled:
                return ("✦", AgentTheme.purple)
            }
        }
        switch payload.status {
        case .completed: return ("●", AgentTheme.green)
        case .running: return ("◌", AgentTheme.claudeWarm)
        case .waitingApproval: return ("!", AgentTheme.amber)
        case .failed: return ("●", AgentTheme.red)
        case .cancelled: return ("⊘", AgentTheme.fgDim)
        case .pending: return ("·", AgentTheme.fgDim)
        }
    }

    private var expandedBody: some View {
        VStack(alignment: .leading, spacing: 5) {
            if isCompact, let rawPath = extractedFilePath {
                let rel = AgentFormatters.displayRelativePath(rawPath, cwd: controller.cachedCwd)
                let resolved = AgentFormatters.resolveFilePath(rawPath, relativeTo: controller.cachedCwd)
                Button {
                    onOpenFile(resolved, nil)
                } label: {
                    Text(rel)
                        .font(AgentTheme.mono(10.5))
                        .foregroundStyle(AgentTheme.fgDim)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
            }

            // Always show full selectable command for shell tools even when output exists.
            if let cmd = extractedCommand {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text("$ \(cmd)")
                        .font(AgentTheme.mono(isCompact ? 11 : 11.5, weight: .medium))
                        .foregroundStyle(AgentTheme.fg)
                        .fixedSize(horizontal: true, vertical: true)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let childId = payload.childNodeId,
               let sub = linkedSubagent,
               let summary = sub.summary,
               !summary.isEmpty {
                HStack(spacing: 6) {
                    Text(summary)
                        .font(AgentTheme.mono(isCompact ? 11.5 : 12))
                        .foregroundStyle(AgentTheme.fgSoft)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        controller.selectedNodeId = childId
                    } label: {
                        Text("open →")
                            .font(AgentTheme.mono(11, weight: .semibold))
                            .foregroundStyle(AgentTheme.accent)
                    }
                    .buttonStyle(.plain)
                }
            }

            if let diff = payload.diff {
                AgentDiffView(
                    diff: diff,
                    cwd: controller.cachedCwd,
                    maxHeight: isCompact ? 200 : 280,
                    showFileHeader: false,
                    allowVerticalScroll: false,
                    onOpenFile: onOpenFile
                )
            }

            if let output = payload.output?.trimmingCharacters(in: .newlines), !output.isEmpty {
                outputBlock(output)
            } else if payload.diff == nil,
                      payload.childNodeId == nil,
                      extractedCommand == nil,
                      let rawInput = payload.inputJson?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawInput.isEmpty {
                inputBlock(rawInput)
            }
        }
        .padding(.leading, isCompact ? 9 : 11)
        .padding(.vertical, 3)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(AgentTheme.rail)
                .frame(width: 1)
        }
        .padding(.leading, isCompact ? 11 : 9.5)
        .padding(.bottom, 3)
    }

    private static let hardMaxOutputLines = 250
    private static let hardMaxOutputChars = 24_000
    private static let hardMaxLineChars = 1_200

    private static func boundMultilineText(_ raw: String, maxLines: Int, maxChars: Int) -> (text: String, clipped: Bool, totalLines: Int) {
        let lines = raw.components(separatedBy: "\n")
        var out: [String] = []
        out.reserveCapacity(min(lines.count, maxLines))
        var chars = 0
        var clipped = false
        for (idx, line) in lines.enumerated() {
            if idx >= maxLines || chars >= maxChars {
                clipped = true
                break
            }
            let safe = line.count > hardMaxLineChars ? String(line.prefix(hardMaxLineChars)) + "…" : line
            out.append(safe)
            chars += safe.count + 1
        }
        return (out.joined(separator: "\n"), clipped, lines.count)
    }

    private func outputBlock(_ output: String) -> some View {
        let maxInlineLines = isCompact ? 12 : 16
        let lineLimit = showFullOutput ? Self.hardMaxOutputLines : maxInlineLines
        let charLimit = showFullOutput ? Self.hardMaxOutputChars : 4_000
        let bounded = Self.boundMultilineText(output, maxLines: lineLimit, maxChars: charLimit)
        let display = bounded.clipped
            ? bounded.text + "\n… (\(showFullOutput ? "display capped; click copy for full \(bounded.totalLines) lines" : "truncated"))"
            : bounded.text

        return VStack(alignment: .leading, spacing: 3) {
            ScrollView(.horizontal, showsIndicators: false) {
                Text(display)
                    .font(AgentTheme.mono(isCompact ? 11.5 : 12))
                    .foregroundStyle(payload.status == .failed ? AgentTheme.diffDelFg : AgentTheme.fgSoft)
                    .lineSpacing(2)
                    .fixedSize(horizontal: true, vertical: true)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 10) {
                if bounded.totalLines > maxInlineLines || output.count > 4_000 {
                    Button(showFullOutput ? "show less" : "show all (\(bounded.totalLines) lines)") {
                        showFullOutput.toggle()
                    }
                    .font(AgentTheme.mono(10.5))
                    .foregroundStyle(AgentTheme.accent)
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
                Button {
                    AgentPasteboard.copy(output)
                    copiedOutput = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        copiedOutput = false
                    }
                } label: {
                    Text(copiedOutput ? "copied" : "copy")
                        .font(AgentTheme.mono(10.5))
                        .foregroundStyle(copiedOutput ? AgentTheme.green : AgentTheme.fgDim)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func inputBlock(_ rawInput: String) -> some View {
        let formatted: String = {
            if rawInput.utf8.count > 16_000 {
                return String(rawInput.prefix(16_000)) + "\n… (truncated)"
            }
            if let pretty = JSONPrettyFormatter.formatIfBeneficial(rawInput, fileExtension: "json") {
                return pretty.formattedText
            }
            return AgentFormatters.prettyJSON(rawInput)
        }()
        let lineLimit = showFullOutput ? 200 : 12
        let bounded = Self.boundMultilineText(formatted, maxLines: lineLimit, maxChars: showFullOutput ? 16_000 : 3_000)
        let visible = bounded.clipped ? bounded.text + "\n… (truncated)" : bounded.text
        let highlighted = AgentRenderCache.shared.highlightedCode(
            code: visible,
            language: "json",
            isDark: colorScheme == .dark,
            fontSize: isCompact ? 11 : 11.5
        )

        return VStack(alignment: .leading, spacing: 3) {
            ScrollView(.horizontal, showsIndicators: false) {
                Text(highlighted)
                    .font(AgentTheme.mono(isCompact ? 11 : 11.5))
                    .lineSpacing(2)
                    .fixedSize(horizontal: true, vertical: true)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if bounded.totalLines > 12 {
                Button(showFullOutput ? "show less" : "show all (\(bounded.totalLines) lines)") {
                    showFullOutput.toggle()
                }
                .font(AgentTheme.mono(10.5))
                .foregroundStyle(AgentTheme.accent)
                .buttonStyle(.plain)
            }
        }
    }
}

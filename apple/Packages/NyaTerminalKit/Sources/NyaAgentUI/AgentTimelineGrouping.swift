import Foundation
import NyaCore
import NyaFilesUI
import SwiftUI

// MARK: - Turn Activity Folding & Grouping

struct AgentActivityGroup: Identifiable, Equatable {
    let id: String
    let items: [AgentTimelineItem]
    let thinkingCount: Int
    let toolCalls: [AgentTimelineItem.ToolCallPayload]
    let latestThoughtSnippet: String?
    let activeTool: AgentTimelineItem.ToolCallPayload?
    /// Tools requiring immediate visibility even when the group is collapsed (waitingApproval, failed, running subagent).
    let attentionTools: [AgentTimelineItem.ToolCallPayload]
    let failedCount: Int
    let runningCount: Int
    let totalAdded: Int
    let totalRemoved: Int
    let durationSeconds: Int?
    let isActiveTail: Bool

    var hasVisibleContent: Bool {
        thinkingCount > 0 || !toolCalls.isEmpty
    }

    var summaryLabel: String {
        var readCount = 0
        var editCount = 0
        var shellCount = 0
        var searchCount = 0
        var subagentCount = 0
        var otherCount = 0

        for tool in toolCalls {
            switch tool.category {
            case .fileRead: readCount += 1
            case .fileEdit: editCount += 1
            case .shell: shellCount += 1
            case .search: searchCount += 1
            case .subagent: subagentCount += 1
            case .web, .mcp, .plan, .question, .other:
                if tool.childNodeId != nil {
                    subagentCount += 1
                } else {
                    otherCount += 1
                }
            }
        }

        var parts: [String] = []
        if thinkingCount > 0 {
            parts.append("Thought")
        }
        if readCount > 0 {
            parts.append("Read \(readCount) \(readCount == 1 ? "file" : "files")")
        }
        if searchCount > 0 {
            parts.append("Searched \(searchCount) \(searchCount == 1 ? "query" : "queries")")
        }
        if editCount > 0 {
            var editStr = "Edited \(editCount) \(editCount == 1 ? "file" : "files")"
            if totalAdded > 0 || totalRemoved > 0 {
                editStr += " (+\(totalAdded) -\(totalRemoved))"
            }
            parts.append(editStr)
        }
        if shellCount > 0 {
            parts.append("Ran \(shellCount) \(shellCount == 1 ? "cmd" : "cmds")")
        }
        if subagentCount > 0 {
            parts.append("\(subagentCount) \(subagentCount == 1 ? "agent" : "agents")")
        }
        if otherCount > 0 {
            parts.append("\(otherCount) \(otherCount == 1 ? "tool" : "tools")")
        }

        return parts.isEmpty ? "Worked" : parts.joined(separator: " · ")
    }

    /// Calm, non-duplicating header label while this group is the live tail of an active turn.
    var activeStepHeader: String {
        let count = stepCount
        if count <= 1 {
            return summaryLabel
        }
        return "\(count) steps · \(summaryLabel)"
    }

    var stepCount: Int {
        toolCalls.count + (thinkingCount > 0 ? 1 : 0)
    }
}

enum AgentTimelineSegment: Identifiable, Equatable {
    case userPrompt(AgentTimelineItem.MessagePayload)
    case optimisticUserPrompt(id: String, text: String)
    case activityGroup(AgentActivityGroup)
    case assistantProse(AgentTimelineItem.MessagePayload)
    case notice(AgentTimelineItem.NoticePayload)

    var id: String {
        switch self {
        case .userPrompt(let m): return "u:\(m.itemId)"
        case .optimisticUserPrompt(let id, _): return "opt:\(id)"
        case .activityGroup(let g): return "act:\(g.id)"
        case .assistantProse(let m): return "a:\(m.itemId)"
        case .notice(let n): return "n:\(n.itemId)"
        }
    }
}

enum AgentTimelineGrouper {
    /// Groups raw timeline items into commercial-grade conversation turns where consecutive
    /// thinking blocks and tool calls are folded into a single collapsible `AgentActivityGroup`.
    /// Controller owns optimistic prompt clearing via monotonic watermark, so `optimisticPrompt`
    /// is appended directly whenever non-nil (supporting identical consecutive user prompts).
    @MainActor
    static func buildSegments(
        items: [AgentTimelineItem],
        optimisticPrompt: (id: String, text: String)?,
        isWorking: Bool
    ) -> [AgentTimelineSegment] {
        var segments: [AgentTimelineSegment] = []
        segments.reserveCapacity(items.count)

        var pendingActivity: [AgentTimelineItem] = []

        func flushActivity(isTail: Bool) {
            guard !pendingActivity.isEmpty else { return }
            let group = makeGroup(from: pendingActivity, isActiveTail: isTail && isWorking)
            if group.hasVisibleContent {
                segments.append(.activityGroup(group))
            }
            pendingActivity.removeAll(keepingCapacity: true)
        }

        for item in items {
            switch item {
            case .message(let payload):
                if payload.kind == .thinking {
                    pendingActivity.append(item)
                } else if payload.role == .user {
                    flushActivity(isTail: false)
                    segments.append(.userPrompt(payload))
                } else {
                    flushActivity(isTail: false)
                    segments.append(.assistantProse(payload))
                }

            case .toolCall:
                pendingActivity.append(item)

            case .plan:
                // Latest plan lives expanded in the pinned bottom TASKS dock.
                continue

            case .notice(let payload):
                flushActivity(isTail: false)
                segments.append(.notice(payload))
            }
        }

        flushActivity(isTail: optimisticPrompt == nil)

        if let opt = optimisticPrompt, !opt.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            segments.append(.optimisticUserPrompt(id: opt.id, text: opt.text))
        }

        return segments
    }

    @MainActor
    private static func makeGroup(from items: [AgentTimelineItem], isActiveTail: Bool) -> AgentActivityGroup {
        let firstId = items.first?.id ?? UUID().uuidString
        var thinkingCount = 0
        var toolCalls: [AgentTimelineItem.ToolCallPayload] = []
        var latestThought: String? = nil
        var waitingTool: AgentTimelineItem.ToolCallPayload? = nil
        var runningTool: AgentTimelineItem.ToolCallPayload? = nil
        var pendingTool: AgentTimelineItem.ToolCallPayload? = nil
        var attentionTools: [AgentTimelineItem.ToolCallPayload] = []
        var failedCount = 0
        var runningCount = 0
        var totalAdded = 0
        var totalRemoved = 0
        var earliestTs: Int64 = Int64.max
        var latestTs: Int64 = 0

        for item in items {
            switch item {
            case .message(let m) where m.kind == .thinking:
                thinkingCount += 1
                if m.createdAt > 0 {
                    earliestTs = min(earliestTs, m.createdAt)
                    latestTs = max(latestTs, m.createdAt)
                }
                if let snippet = extractLastMeaningfulLine(from: m.text) {
                    latestThought = snippet
                }

            case .toolCall(let t):
                toolCalls.append(t)
                if t.startedAt > 0 { earliestTs = min(earliestTs, t.startedAt) }
                if t.updatedAt > 0 { latestTs = max(latestTs, t.updatedAt) }
                if t.status == .failed {
                    failedCount += 1
                    attentionTools.append(t)
                } else if t.status == .waitingApproval {
                    runningCount += 1
                    waitingTool = t
                    attentionTools.append(t)
                } else if t.status == .running {
                    runningCount += 1
                    runningTool = t
                    if t.childNodeId != nil {
                        attentionTools.append(t)
                    }
                } else if t.status == .pending {
                    pendingTool = t
                }
                if let diff = t.diff {
                    let cached = AgentRenderCache.shared.diffMetadata(for: diff, callId: t.callId, updatedAt: t.updatedAt)
                    totalAdded += cached.added
                    totalRemoved += cached.removed
                }

            default:
                break
            }
        }

        let activeTool = waitingTool ?? runningTool ?? pendingTool
        let duration: Int? = (earliestTs < Int64.max && latestTs > earliestTs)
            ? Int(latestTs - earliestTs)
            : nil

        return AgentActivityGroup(
            id: firstId,
            items: items,
            thinkingCount: thinkingCount,
            toolCalls: toolCalls,
            latestThoughtSnippet: latestThought,
            activeTool: activeTool,
            attentionTools: attentionTools,
            failedCount: failedCount,
            runningCount: runningCount,
            totalAdded: totalAdded,
            totalRemoved: totalRemoved,
            durationSeconds: duration,
            isActiveTail: isActiveTail
        )
    }

    static func extractLastMeaningfulLine(from raw: String) -> String? {
        let lines = raw.components(separatedBy: .newlines)
        for line in lines.reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if trimmed.count > 120 {
                    return String(trimmed.prefix(120)) + "…"
                }
                return trimmed
            }
        }
        return nil
    }
}

// MARK: - NSCache-Backed Bounded Render Cache (Collision-Free, Memory-Pressure Aware)

struct CachedDiffMetadata {
    let unifiedText: String
    let rows: [AgentDiffRow]
    let added: Int
    let removed: Int
}

@MainActor
final class AgentRenderCache {
    static let shared = AgentRenderCache()

    private final class BlocksBox: NSObject {
        let blocks: [AgentMarkdownBlock]
        init(_ blocks: [AgentMarkdownBlock]) { self.blocks = blocks }
    }

    private final class AttributedBox: NSObject {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private final class DiffMetaBox: NSObject {
        let value: CachedDiffMetadata
        init(_ value: CachedDiffMetadata) { self.value = value }
    }

    private let blocksCache = NSCache<NSString, BlocksBox>()
    private let attributedCache = NSCache<NSString, AttributedBox>()
    private let diffMetaCache = NSCache<NSString, DiffMetaBox>()

    private init() {
        blocksCache.countLimit = 256
        blocksCache.totalCostLimit = 2 * 1024 * 1024
        attributedCache.countLimit = 256
        attributedCache.totalCostLimit = 4 * 1024 * 1024
        diffMetaCache.countLimit = 128
        diffMetaCache.totalCostLimit = 2 * 1024 * 1024
    }

    func parsedBlocks(for markdown: String, isStreaming: Bool = false) -> [AgentMarkdownBlock] {
        if isStreaming {
            return AgentMarkdownParser.parse(markdown)
        }
        let key = markdown as NSString
        if let hit = blocksCache.object(forKey: key) {
            return hit.blocks
        }
        let parsed = AgentMarkdownParser.parse(markdown)
        blocksCache.setObject(BlocksBox(parsed), forKey: key, cost: max(1, markdown.utf8.count))
        return parsed
    }

    func highlightedCode(code: String, language: String, isDark: Bool, fontSize: CGFloat, isStreaming: Bool = false) -> AttributedString {
        if isStreaming {
            return Self.highlightLinear(code: code, language: language, isDark: isDark)
        }
        let key = "code:\(isDark ? 1 : 0):\(Int(fontSize * 10)):\(language):\(code)" as NSString
        if let hit = attributedCache.object(forKey: key) {
            return hit.value
        }
        let rendered = Self.highlightLinear(code: code, language: language, isDark: isDark)
        attributedCache.setObject(AttributedBox(rendered), forKey: key, cost: max(1, code.utf8.count * 2))
        return rendered
    }

    /// Strict O(N) UTF-16 monotonic syntax highlighter using `SyntaxHighlighter.computeHighlightRuns`,
    /// avoiding O(N²) `Range(nsRange, in:)` scans on non-ASCII/CJK/ellipsis code blocks during 30Hz streaming.
    private static func highlightLinear(code: String, language: String, isDark: Bool) -> AttributedString {
        guard !code.isEmpty else { return AttributedString() }
        var runs = SyntaxHighlighter.computeHighlightRuns(code, fileExtension: language)
        if runs.isEmpty {
            var plain = AttributedString(code)
            plain.foregroundColor = syntaxColor(nil, isDark: isDark)
            return plain
        }

        // Ensure runs are monotonically ordered (linear O(K) check; only sorts if needed).
        var isSorted = true
        for i in 1..<runs.count where runs[i].location < runs[i - 1].location {
            isSorted = false
            break
        }
        if !isSorted {
            runs.sort { $0.location < $1.location }
        }

        let utf16 = code.utf16
        let totalU16 = utf16.count
        let plainColor = syntaxColor(nil, isDark: isDark)

        var out = AttributedString()
        var cursorU16 = 0
        var cursorIdx = utf16.startIndex

        for run in runs {
            let startU16 = max(run.location, cursorU16)
            let endU16 = min(run.location + run.length, totalU16)
            guard endU16 > startU16 else { continue }

            if startU16 > cursorU16 {
                let nextStart = utf16.index(cursorIdx, offsetBy: startU16 - cursorU16)
                if let lo = cursorIdx.samePosition(in: code), let hi = nextStart.samePosition(in: code) {
                    var seg = AttributedString(code[lo..<hi])
                    seg.foregroundColor = plainColor
                    out.append(seg)
                }
                cursorIdx = nextStart
                cursorU16 = startU16
            }

            let nextEnd = utf16.index(cursorIdx, offsetBy: endU16 - cursorU16)
            if let lo = cursorIdx.samePosition(in: code), let hi = nextEnd.samePosition(in: code) {
                var seg = AttributedString(code[lo..<hi])
                seg.foregroundColor = syntaxColor(run.kind, isDark: isDark)
                out.append(seg)
            }
            cursorIdx = nextEnd
            cursorU16 = endU16
        }

        if cursorU16 < totalU16, let lo = cursorIdx.samePosition(in: code) {
            var tail = AttributedString(code[lo..<code.endIndex])
            tail.foregroundColor = plainColor
            out.append(tail)
        }
        return out
    }

    private static func syntaxColor(_ kind: SyntaxHighlighter.TokenKind?, isDark: Bool) -> Color {
        if isDark {
            switch kind {
            case nil: return Color(red: 0xD8 / 255.0, green: 0xDA / 255.0, blue: 0xDD / 255.0)
            case .keyword: return Color(red: 0xC7 / 255.0, green: 0x92 / 255.0, blue: 0xEA / 255.0)
            case .string: return Color(red: 0x98 / 255.0, green: 0xDB / 255.0, blue: 0x98 / 255.0)
            case .comment: return Color(red: 0x7C / 255.0, green: 0x85 / 255.0, blue: 0x94 / 255.0)
            case .number: return Color(red: 0xF2 / 255.0, green: 0xB8 / 255.0, blue: 0x80 / 255.0)
            case .type: return Color(red: 0x6C / 255.0, green: 0xCF / 255.0, blue: 0xD8 / 255.0)
            case .property: return Color(red: 0x82 / 255.0, green: 0xB8 / 255.0, blue: 0xF8 / 255.0)
            case .attribute: return Color(red: 0xE5 / 255.0, green: 0xC0 / 255.0, blue: 0x7B / 255.0)
            case .diffAdded: return Color(red: 0x7F / 255.0, green: 0xC9 / 255.0, blue: 0x7F / 255.0)
            case .diffRemoved: return Color(red: 0xF0 / 255.0, green: 0x71 / 255.0, blue: 0x6B / 255.0)
            case .diffHunk, .heading: return Color(red: 0x6C / 255.0, green: 0xB0 / 255.0, blue: 0xF2 / 255.0)
            }
        } else {
            switch kind {
            case nil: return Color(red: 0x1F / 255.0, green: 0x23 / 255.0, blue: 0x28 / 255.0)
            case .keyword: return Color(red: 0x82 / 255.0, green: 0x38 / 255.0, blue: 0xB5 / 255.0)
            case .string: return Color(red: 0x11 / 255.0, green: 0x63 / 255.0, blue: 0x29 / 255.0)
            case .comment: return Color(red: 0x6E / 255.0, green: 0x77 / 255.0, blue: 0x81 / 255.0)
            case .number: return Color(red: 0x9A / 255.0, green: 0x4A / 255.0, blue: 0x00 / 255.0)
            case .type: return Color(red: 0x0A / 255.0, green: 0x6E / 255.0, blue: 0x7D / 255.0)
            case .property: return Color(red: 0x05 / 255.0, green: 0x50 / 255.0, blue: 0xAE / 255.0)
            case .attribute: return Color(red: 0x95 / 255.0, green: 0x38 / 255.0, blue: 0x00 / 255.0)
            case .diffAdded: return Color(red: 0x1A / 255.0, green: 0x7F / 255.0, blue: 0x37 / 255.0)
            case .diffRemoved: return Color(red: 0xCF / 255.0, green: 0x22 / 255.0, blue: 0x2E / 255.0)
            case .diffHunk, .heading: return Color(red: 0x09 / 255.0, green: 0x69 / 255.0, blue: 0xDA / 255.0)
            }
        }
    }

    func inlineMarkdown(text: String, isDark: Bool, fontSize: CGFloat, isStreaming: Bool = false, builder: () -> AttributedString) -> AttributedString {
        if isStreaming {
            return builder()
        }
        let key = "md:\(isDark ? 1 : 0):\(Int(fontSize * 10)):\(text)" as NSString
        if let hit = attributedCache.object(forKey: key) {
            return hit.value
        }
        let built = builder()
        attributedCache.setObject(AttributedBox(built), forKey: key, cost: max(1, text.utf8.count * 2))
        return built
    }

    /// Computes a fast O(1) cache key without concatenating entire multi-kilobyte diff texts
    /// on every render pass. When `callId` & `updatedAt` are available, uses them directly plus
    /// byte counts; otherwise computes a lightweight FNV-1a fingerprint over UTF-8 bytes.
    func diffMetadata(for diff: ToolDiffModel, callId: String? = nil, updatedAt: Int64 = 0) -> CachedDiffMetadata {
        let uLen = diff.unifiedDiff?.utf8.count ?? 0
        let oLen = diff.oldText?.utf8.count ?? 0
        let nLen = diff.newText?.utf8.count ?? 0
        let key: NSString
        if let callId, !callId.isEmpty {
            key = "dm:\(callId):\(updatedAt):\(diff.path):\(uLen):\(oLen):\(nLen)" as NSString
        } else {
            let h = Self.fastFingerprint(diff.path, diff.unifiedDiff, diff.oldText, diff.newText)
            key = "dmh:\(diff.path):\(uLen):\(oLen):\(nLen):\(h)" as NSString
        }
        if let hit = diffMetaCache.object(forKey: key) {
            return hit.value
        }
        let unified = AgentDiffBuilder.unifiedDiffText(for: diff) ?? ""
        let rows = AgentDiffBuilder.parsedRows(from: unified)
        let stats = AgentDiffBuilder.stats(for: unified)
        let meta = CachedDiffMetadata(unifiedText: unified, rows: rows, added: stats.added, removed: stats.removed)
        diffMetaCache.setObject(DiffMetaBox(meta), forKey: key, cost: max(1, unified.utf8.count * 2))
        return meta
    }

    func unifiedDiff(diffText: String, isDark: Bool, isCompact: Bool, maxLines: Int, builder: () -> AttributedString) -> AttributedString {
        let h = Self.fastFingerprint(diffText, nil, nil, nil)
        let key = "diff:\(isDark ? 1 : 0):\(isCompact ? 1 : 0):\(maxLines):\(diffText.utf8.count):\(h)" as NSString
        if let hit = attributedCache.object(forKey: key) {
            return hit.value
        }
        let built = builder()
        attributedCache.setObject(AttributedBox(built), forKey: key, cost: max(1, diffText.utf8.count * 2))
        return built
    }

    private static func fastFingerprint(_ a: String, _ b: String?, _ c: String?, _ d: String?) -> UInt64 {
        var h: UInt64 = 14695981039346656037
        @inline(__always) func feed(_ s: String?) {
            guard let s else {
                h = (h ^ 0xFF) &* 1099511628211
                return
            }
            for byte in s.utf8 {
                h = (h ^ UInt64(byte)) &* 1099511628211
            }
            h = (h ^ 0xFE) &* 1099511628211
        }
        feed(a)
        feed(b)
        feed(c)
        feed(d)
        return h
    }
}

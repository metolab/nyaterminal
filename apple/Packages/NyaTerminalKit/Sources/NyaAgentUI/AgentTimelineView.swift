import Foundation
import NyaCore
import Observation
import SwiftUI

#if os(macOS)
import AppKit
#endif

/// High-performance, commercial-grade TUI timeline:
/// - Folds consecutive thinking & tool calls into calm 1-line collapsible summaries while keeping
///   attention items (`waitingApproval`, `failed`, running subagents) visibly surfaced.
/// - Shows immediate 0ms turn progress (Sending -> Waiting -> Thinking -> Tool -> Responding)
///   with an isolated constant-anchor timer (zero streaming redraw thrash).
/// - Zero nested vertical scroll views + user-scroll-only unpinning (streaming growth and
///   `↓ latest` animations NEVER un-pin auto-scroll!) + zero observation of `controller.draftText`.
/// Isolated scroll tracker so scroll-phase transitions and pin-state updates NEVER trigger
/// full `AgentTimelineView.body` recomputation mid-scroll on macOS 15+/26.
@MainActor
@Observable
private final class AgentTimelineScrollState {
    @ObservationIgnored var pinnedToBottom: Bool = true
    @ObservationIgnored var isUserScrolling: Bool = false
    @ObservationIgnored var needsFollowupScroll: Bool = false
    var showJumpButton: Bool = false

    func updatePinned(_ pinned: Bool, hasSegments: Bool) {
        pinnedToBottom = pinned
        let nextShow = !pinned && hasSegments
        if showJumpButton != nextShow {
            showJumpButton = nextShow
        }
    }

    func syncHasSegments(_ hasSegments: Bool) {
        let nextShow = !pinnedToBottom && hasSegments
        if showJumpButton != nextShow {
            showJumpButton = nextShow
        }
    }
}

private struct AgentJumpToLatestOverlay: View {
    let scrollState: AgentTimelineScrollState
    let onTap: () -> Void

    var body: some View {
        if scrollState.showJumpButton {
            Button(action: onTap) {
                Text("↓ latest")
                    .font(AgentTheme.mono(11, weight: .semibold))
                    .foregroundStyle(AgentTheme.fg)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(AgentTheme.panelBackground, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(AgentTheme.hairlineStrong, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .padding(12)
        }
    }
}

struct AgentTimelineView: View {
    let controller: AgentSessionController
    let store: FleetStore
    let onOpenFile: (String, Int?) -> Void

    @Environment(\.agentIsCompact) private var isCompact
    @State private var scrollState = AgentTimelineScrollState()
    @State private var expandedGroupIds: Set<String> = []
    @State private var jumpToBottomNonce: Int = 0
    @State private var forcePinNonce: Int = 0
    @State private var visibleSegmentLimit: Int = 120
    @State private var scheduledScrollTask: Task<Void, Never>? = nil
    #if os(macOS)
    @State private var hoveredTimelineToken: (item: AgentComposerItem, rect: CGRect)? = nil
    @State private var timelineViewportSize: CGSize = .zero
    #endif

    private var bannerLine: String? {
        guard controller.selectedNodeId == "root", let info = controller.state.info else {
            return nil
        }
        var parts: [String] = [info.provider.rawValue]
        if !info.cwd.isEmpty {
            parts.append(AgentFormatters.compactPath(info.cwd))
        }
        let sid = info.externalSessionId?.isEmpty == false ? info.externalSessionId! : info.sessionId
        if !sid.isEmpty {
            parts.append(String(sid.prefix(8)))
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        // Compute derived view inputs ONCE per body pass (never 6× redundantly).
        let visibleItems = controller.state.items(forNode: controller.selectedNodeId)
        let optimisticPair: (id: String, text: String)? = {
            guard controller.selectedNodeId == "root",
                  let id = controller.optimisticPromptId,
                  let text = controller.optimisticPromptText,
                  !text.isEmpty else {
                return nil
            }
            return (id, text)
        }()
        let nodeActive: Bool = {
            if controller.selectedNodeId == "root" {
                return controller.isWorking || controller.isWaiting || controller.isSending || controller.isInterrupting
            }
            let st = controller.selectedSubagent?.status
            return st == .running || st == .waiting
        }()
        let segments = AgentTimelineGrouper.buildSegments(
            items: visibleItems,
            optimisticPrompt: optimisticPair,
            isWorking: nodeActive
        )
        let livePhase = controller.liveTurnPhase
        let scrollSig = computeScrollSignature(
            visibleItems: visibleItems,
            segments: segments,
            liveActive: livePhase.isActive
        )
        let tailShowsThoughtPreview: Bool = {
            if case .activityGroup(let g) = segments.last,
               g.isActiveTail,
               !expandedGroupIds.contains(g.id),
               g.activeTool == nil,
               g.latestThoughtSnippet != nil {
                return true
            }
            return false
        }()

        return ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                timelineScrollView(
                    proxy: proxy,
                    segments: segments,
                    livePhase: livePhase,
                    tailShowsThoughtPreview: tailShowsThoughtPreview
                )
                .background(AgentTheme.canvasBackground)
                .onChange(of: scrollSig) { _, _ in
                    scrollState.syncHasSegments(!segments.isEmpty)
                    #if !os(macOS)
                    guard scrollState.pinnedToBottom else { return }
                    scheduleCoalescedBottomPin(proxy: proxy)
                    #endif
                }
                .onChange(of: controller.selectedNodeId) { _, _ in
                    visibleSegmentLimit = 120
                    scrollState.isUserScrolling = false
                    scrollState.updatePinned(true, hasSegments: !segments.isEmpty)
                    #if os(macOS)
                    forcePinNonce &+= 1
                    #else
                    pinToTrueBottomImmediatelyAndSettle(proxy: proxy)
                    #endif
                }
                .onChange(of: controller.optimisticPromptId) { _, newId in
                    if newId != nil {
                        scrollState.isUserScrolling = false
                        scrollState.updatePinned(true, hasSegments: true)
                        #if os(macOS)
                        forcePinNonce &+= 1
                        #else
                        pinToTrueBottomImmediatelyAndSettle(proxy: proxy)
                        #endif
                    }
                }
                .onChange(of: jumpToBottomNonce) { _, _ in
                    scrollState.isUserScrolling = false
                    scrollState.updatePinned(true, hasSegments: !segments.isEmpty)
                    #if os(macOS)
                    forcePinNonce &+= 1
                    #else
                    pinToTrueBottomImmediatelyAndSettle(proxy: proxy)
                    #endif
                }
                .onDisappear {
                    scheduledScrollTask?.cancel()
                }

                AgentJumpToLatestOverlay(scrollState: scrollState) {
                    jumpToBottomNonce &+= 1
                }
            }
            #if os(macOS)
            .coordinateSpace(name: "agent-timeline-viewport")
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear { timelineViewportSize = geo.size }
                        .onChange(of: geo.size) { _, sz in timelineViewportSize = sz }
                }
            )
            .overlay(alignment: .topLeading) {
                if let hovered = hoveredTimelineToken {
                    let placeBelow = hovered.rect.minY < 250
                    let cardMaxW = min(410, max(240, timelineViewportSize.width - 24))
                    let clampedX = max(12, min(hovered.rect.minX, max(12, timelineViewportSize.width - cardMaxW - 12)))
                    Color.clear
                        .frame(width: 1, height: 0)
                        .overlay(alignment: placeBelow ? .topLeading : .bottomLeading) {
                            AgentTokenHoverPreviewCard(
                                item: hovered.item,
                                nodeId: controller.nodeId,
                                cwd: controller.cachedCwd,
                                store: store,
                                hintText: hovered.item.isPastedText
                                    ? "Click to expand pasted text"
                                    : "Click to expand · ↗ to open",
                                maxWidth: cardMaxW
                            )
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(placeBelow ? .top : .bottom, 8)
                        }
                        .offset(x: clampedX, y: placeBelow ? hovered.rect.maxY : hovered.rect.minY)
                        .transition(.opacity)
                        .zIndex(90)
                }
            }
            #endif
        }
    }

    private func computeScrollSignature(
        visibleItems: [AgentTimelineItem],
        segments: [AgentTimelineSegment],
        liveActive: Bool
    ) -> String {
        let lastSegId = segments.last?.id ?? "empty"
        let tailState: String = {
            guard let last = visibleItems.last else { return "0" }
            switch last {
            case .message(let m): return "m:\(m.text.count):\(m.streaming ? 1 : 0)"
            case .toolCall(let t): return "t:\(t.output?.count ?? 0):\(t.status.rawValue):\(t.updatedAt)"
            case .plan(let p): return "p:\(p.entries.count):\(p.updatedAt)"
            case .notice(let n): return "n:\(n.text.count)"
            }
        }()
        return "\(controller.selectedNodeId):\(segments.count):\(lastSegId):\(tailState):\(liveActive ? 1 : 0)"
    }

    @ViewBuilder
    private func timelineScrollView(
        proxy: ScrollViewProxy,
        segments: [AgentTimelineSegment],
        livePhase: AgentTurnLivePhase,
        tailShowsThoughtPreview: Bool
    ) -> some View {
        let inset = AgentTheme.horizontalInset(isCompact: isCompact)
        let hiddenCount = max(0, segments.count - visibleSegmentLimit)
        let visibleSlice = hiddenCount > 0 ? Array(segments.suffix(visibleSegmentLimit)) : segments

        // Windowed eager VStack (NOT LazyVStack): eliminates macOS 26 LazyVStack estimated-height
        // blank-screen & runaway-scroll bugs while keeping very long transcripts bounded via
        // "Show earlier messages".
        let scrollContent = ScrollView(.vertical, showsIndicators: true) {
            if segments.isEmpty && !livePhase.isActive {
                emptyStateView
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, inset)
                    .padding(.top, isCompact ? 16 : 20)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    if let banner = bannerLine {
                        Text(banner)
                            .font(AgentTheme.mono(isCompact ? 11 : 11.5))
                            .foregroundStyle(AgentTheme.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.bottom, 8)
                    }

                    if hiddenCount > 0 {
                        Button {
                            visibleSegmentLimit += 120
                        } label: {
                            Text("↑ Show earlier messages (\(hiddenCount) hidden)")
                                .font(AgentTheme.mono(11, weight: .medium))
                                .foregroundStyle(AgentTheme.accent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(AgentTheme.codeBackground, in: RoundedRectangle(cornerRadius: 4))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4)
                                        .stroke(AgentTheme.hairline, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, 10)
                    }

                    ForEach(Array(visibleSlice.enumerated()), id: \.element.id) { idx, seg in
                        let topGap: CGFloat = idx == 0 ? 0 : (isCompact ? 9 : 11)
                        segmentRow(seg)
                            .padding(.top, topGap)
                            .id(seg.id)
                    }

                    if livePhase.isActive {
                        AgentLiveTurnStatusRow(
                            phase: livePhase,
                            startedAt: controller.activeTurnStartDate,
                            suppressThoughtPreview: tailShowsThoughtPreview,
                            showInterruptHint: canShowDesktopEscHint(phase: livePhase),
                            onInterrupt: {
                                let target = controller.selectedNodeId == "root" ? nil : controller.selectedNodeId
                                controller.requestInterrupt(store: store, subagentNodeId: target)
                            }
                        )
                        .padding(.top, visibleSlice.isEmpty ? 0 : 10)
                        .id("timeline-live-status")
                    }

                    Color.clear
                        .frame(height: 14)
                        .id("timeline-bottom-anchor")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, inset)
                .padding(.top, isCompact ? 10 : 16)
                #if os(macOS)
                .background(
                    AgentMacScrollPinBridge(
                        forcePinNonce: forcePinNonce,
                        hasSegments: !segments.isEmpty,
                        onPinnedChange: { pinned in
                            scrollState.updatePinned(pinned, hasSegments: !segments.isEmpty)
                        },
                        onScrollActivity: {
                            if hoveredTimelineToken != nil {
                                hoveredTimelineToken = nil
                            }
                        }
                    )
                )
                #endif
            }
        }

        #if os(macOS)
        scrollContent
        #else
        if #available(iOS 18.0, *) {
            let hasSegments = !segments.isEmpty
            scrollContent
                .onScrollPhaseChange { _, newPhase in
                    scrollState.isUserScrolling = (newPhase == .interacting || newPhase == .decelerating)
                }
                .onScrollGeometryChange(for: Int.self) { geo in
                    let distance = (geo.contentSize.height + geo.contentInsets.bottom) - geo.visibleRect.maxY
                    if distance <= 20 { return 0 }
                    if distance > 56 { return 2 }
                    return 1
                } action: { _, band in
                    if band == 0 {
                        if !scrollState.pinnedToBottom {
                            scrollState.updatePinned(true, hasSegments: hasSegments)
                        }
                    } else if band == 2 && scrollState.isUserScrolling {
                        if scrollState.pinnedToBottom {
                            scrollState.updatePinned(false, hasSegments: hasSegments)
                        }
                    }
                }
        } else {
            scrollContent
        }
        #endif
    }

    private func canShowDesktopEscHint(phase: AgentTurnLivePhase) -> Bool {
        #if os(macOS)
        return !isCompact && controller.canInterruptCurrentNode && phase != .interrupting
        #else
        return false
        #endif
    }

    #if !os(macOS)
    private func pinToTrueBottomImmediatelyAndSettle(proxy: ScrollViewProxy) {
        proxy.scrollTo("timeline-bottom-anchor", anchor: .bottom)
        DispatchQueue.main.async {
            guard scrollState.pinnedToBottom, !scrollState.isUserScrolling else { return }
            proxy.scrollTo("timeline-bottom-anchor", anchor: .bottom)
        }
    }

    private func scheduleCoalescedBottomPin(proxy: ScrollViewProxy) {
        if scheduledScrollTask != nil {
            scrollState.needsFollowupScroll = true
            return
        }
        scheduledScrollTask = Task { @MainActor in
            while true {
                scrollState.needsFollowupScroll = false
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard !Task.isCancelled else { break }
                guard scrollState.pinnedToBottom, !scrollState.isUserScrolling else { break }
                proxy.scrollTo("timeline-bottom-anchor", anchor: .bottom)
                if !scrollState.needsFollowupScroll {
                    break
                }
            }
            scheduledScrollTask = nil
        }
    }
    #endif

    @ViewBuilder
    private func segmentRow(_ segment: AgentTimelineSegment) -> some View {
        switch segment {
        case .userPrompt(let payload):
            AgentUserStripView(
                itemId: payload.itemId,
                text: payload.text,
                isOptimistic: false,
                controller: controller,
                store: store,
                onOpenFile: onOpenFile,
                onHoverTokenChange: { tokenId, item, rect in
                    #if os(macOS)
                    if let item, let rect {
                        withAnimation(.easeOut(duration: 0.1)) {
                            hoveredTimelineToken = (item, rect)
                        }
                    } else if let tokenId, hoveredTimelineToken?.item.id == tokenId {
                        withAnimation(.easeOut(duration: 0.08)) {
                            hoveredTimelineToken = nil
                        }
                    }
                    #endif
                }
            )

        case .optimisticUserPrompt(let optId, let text):
            AgentUserStripView(
                itemId: "opt:\(optId)",
                text: text,
                isOptimistic: true,
                controller: controller,
                store: store,
                onOpenFile: onOpenFile,
                onHoverTokenChange: { tokenId, item, rect in
                    #if os(macOS)
                    if let item, let rect {
                        withAnimation(.easeOut(duration: 0.1)) {
                            hoveredTimelineToken = (item, rect)
                        }
                    } else if let tokenId, hoveredTimelineToken?.item.id == tokenId {
                        withAnimation(.easeOut(duration: 0.08)) {
                            hoveredTimelineToken = nil
                        }
                    }
                    #endif
                }
            )

        case .activityGroup(let group):
            AgentActivityGroupRow(
                group: group,
                isExpanded: expandedGroupIds.contains(group.id),
                onToggleExpand: {
                    withAnimation(.easeOut(duration: 0.12)) {
                        if expandedGroupIds.contains(group.id) {
                            expandedGroupIds.remove(group.id)
                        } else {
                            expandedGroupIds.insert(group.id)
                        }
                    }
                },
                controller: controller,
                onOpenFile: onOpenFile
            )

        case .assistantProse(let payload):
            AgentAssistantStreamView(
                payload: payload,
                cwd: controller.state.info?.cwd,
                onOpenFile: onOpenFile
            )

        case .notice(let payload):
            AgentNoticeRowView(payload: payload)
        }
    }

    private var emptyStateView: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let sub = controller.selectedSubagent {
                Text("\(sub.role) · \(sub.status.rawValue)")
                    .font(AgentTheme.mono(12.5, weight: .semibold))
                    .foregroundStyle(AgentTheme.fg)
                if let summary = sub.summary, !summary.isEmpty {
                    Text(summary)
                        .font(AgentTheme.mono(12))
                        .foregroundStyle(AgentTheme.fgSoft)
                } else {
                    Text("Waiting for subagent output…")
                        .font(AgentTheme.mono(12))
                        .foregroundStyle(AgentTheme.fgDim)
                }
            } else {
                if let banner = bannerLine {
                    Text(banner)
                        .font(AgentTheme.mono(11.5))
                        .foregroundStyle(AgentTheme.fgDim)
                }
                if controller.isAttaching {
                    HStack(spacing: 6) {
                        Text("◌")
                            .font(AgentTheme.mono(12, weight: .bold))
                            .foregroundStyle(AgentTheme.orange)
                        Text("Connecting to agent session…")
                            .font(AgentTheme.mono(12.5))
                            .foregroundStyle(AgentTheme.fgSoft)
                    }
                } else {
                    Text("Ready. Type a message below or `/` for commands.")
                        .font(AgentTheme.mono(12.5))
                        .foregroundStyle(AgentTheme.fgDim)
                }
            }
        }
    }
}

// MARK: - Folded Collapsible Activity Group (Claude Code / Codex Style)

private struct AgentActivityGroupRow: View {
    let group: AgentActivityGroup
    let isExpanded: Bool
    let onToggleExpand: () -> Void
    let controller: AgentSessionController
    let onOpenFile: (String, Int?) -> Void

    @Environment(\.agentIsCompact) private var isCompact
    @State private var isHovered: Bool = false

    /// Tools that must remain visible directly under a collapsed summary (waitingApproval, failed, running subagent).
    private var pinnedAttentionTools: [AgentTimelineItem.ToolCallPayload] {
        guard !isExpanded else { return [] }
        if group.isActiveTail {
            // Avoid duplicating `group.activeTool` when already shown as compactLivePreview.
            return group.attentionTools.filter { $0.callId != group.activeTool?.callId }
        }
        return group.attentionTools
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            headerButton

            if !isExpanded && group.isActiveTail {
                compactLivePreview
            }

            if !pinnedAttentionTools.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(pinnedAttentionTools, id: \.callId) { tool in
                        AgentToolCardView(
                            payload: tool,
                            controller: controller,
                            initiallyExpanded: tool.status == .failed,
                            onOpenFile: onOpenFile
                        )
                    }
                }
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(AgentTheme.rail)
                        .frame(width: 1)
                }
                .padding(.leading, 9)
            }

            if isExpanded {
                expandedTrace
            }
        }
    }

    private var headerButton: some View {
        Button(action: onToggleExpand) {
            HStack(spacing: 6) {
                Text(isExpanded ? "▾" : "▸")
                    .font(AgentTheme.mono(11, weight: .semibold))
                    .foregroundStyle(group.isActiveTail ? AgentTheme.orange : AgentTheme.fgDim)
                    .frame(width: 11, alignment: .center)

                Text(group.isActiveTail ? group.activeStepHeader : group.summaryLabel)
                    .font(AgentTheme.mono(isCompact ? 11.5 : 12, weight: group.isActiveTail ? .medium : .regular))
                    .foregroundStyle(group.isActiveTail ? AgentTheme.fgSoft : AgentTheme.fgDim)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if group.failedCount > 0 {
                    Text("· \(group.failedCount) failed")
                        .font(AgentTheme.mono(11, weight: .semibold))
                        .foregroundStyle(AgentTheme.red)
                        .fixedSize()
                }

                if !group.isActiveTail, let secs = group.durationSeconds, secs > 0 {
                    Text("\(secs)s")
                        .font(AgentTheme.mono(11))
                        .foregroundStyle(AgentTheme.fgMuted)
                        .fixedSize()
                }

                Spacer(minLength: 4)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, isCompact ? 4 : 2)
            .frame(minHeight: isCompact ? 28 : 21, alignment: .leading)
            .background(isHovered ? AgentTheme.rowHover : Color.clear, in: RoundedRectangle(cornerRadius: 3))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .onHover { hovering in
            isHovered = hovering
        }
        #endif
    }

    @ViewBuilder
    private var compactLivePreview: some View {
        if let active = group.activeTool {
            HStack(alignment: .top, spacing: 5) {
                Text("⎿")
                    .font(AgentTheme.mono(11.5))
                    .foregroundStyle(AgentTheme.fgMuted)
                    .padding(.top, 2)
                AgentToolCardView(
                    payload: active,
                    controller: controller,
                    initiallyExpanded: false,
                    onOpenFile: onOpenFile
                )
            }
            .padding(.leading, 8)
        } else if let snippet = group.latestThoughtSnippet, !snippet.isEmpty {
            HStack(alignment: .top, spacing: 6) {
                Text("⎿")
                    .font(AgentTheme.mono(11.5))
                    .foregroundStyle(AgentTheme.fgMuted)
                Text(snippet)
                    .font(AgentTheme.mono(isCompact ? 11 : 11.5))
                    .foregroundStyle(AgentTheme.fgMuted)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
            .padding(.leading, 8)
            .padding(.vertical, 1)
        }
    }

    private var expandedTrace: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(group.items) { item in
                switch item {
                case .message(let payload) where payload.kind == .thinking:
                    AgentThinkingRowView(payload: payload)
                case .toolCall(let payload):
                    AgentToolCardView(
                        payload: payload,
                        controller: controller,
                        initiallyExpanded: payload.status == .failed,
                        onOpenFile: onOpenFile
                    )
                default:
                    EmptyView()
                }
            }
        }
        .padding(.leading, 10)
        .padding(.vertical, 2)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(AgentTheme.rail)
                .frame(width: 1)
        }
        .padding(.leading, 9)
    }
}

// MARK: - Immediate Live Turn Progress Row (Claude Code Animated Spark Style)

private struct AgentLiveTurnStatusRow: View {
    let phase: AgentTurnLivePhase
    let startedAt: Date?
    let suppressThoughtPreview: Bool
    let showInterruptHint: Bool
    let onInterrupt: () -> Void

    @Environment(\.agentIsCompact) private var isCompact
    /// Iconic Claude Code pulsing spark frames.
    private static let spinnerFrames = ["·", "✢", "✳", "✶", "✻", "✽", "✻", "✶", "✳", "✢"]

    private var isStaticGlyph: Bool {
        if case .waitingApproval = phase { return true }
        if case .interrupting = phase { return true }
        return false
    }

    var body: some View {
        let cadence: TimeInterval = isStaticGlyph ? 1.0 : 0.14
        TimelineView(.animation(minimumInterval: cadence, paused: false)) { context in
            let tick = Int(floor(context.date.timeIntervalSinceReferenceDate / 0.14))
            let glyph = spinnerGlyph(tick: tick)
            let elapsedText = formattedElapsed(now: context.date)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text(glyph)
                        .font(AgentTheme.mono(isCompact ? 12.5 : 13, weight: .bold))
                        .foregroundStyle(accentColor)
                        .frame(width: 12, alignment: .center)

                    Text(phase.shortLabel)
                        .font(AgentTheme.mono(isCompact ? 11.5 : 12, weight: .medium))
                        .foregroundStyle(accentColor)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if elapsedText != nil || showInterruptHint {
                        HStack(spacing: 0) {
                            Text("(")
                            if let elapsedText {
                                Text(elapsedText)
                                    .monospacedDigit()
                            }
                            if elapsedText != nil && showInterruptHint {
                                Text(" · ")
                            }
                            if showInterruptHint {
                                Button(action: onInterrupt) {
                                    Text("esc to interrupt")
                                }
                                .buttonStyle(.plain)
                            }
                            Text(")")
                        }
                        .font(AgentTheme.mono(11))
                        .foregroundStyle(AgentTheme.fgMuted)
                        .fixedSize()
                    }

                    Spacer(minLength: 4)
                }

                if !suppressThoughtPreview,
                   case .thinking(let preview) = phase,
                   let preview,
                   !preview.isEmpty {
                    HStack(alignment: .top, spacing: 6) {
                        Text("⎿")
                            .font(AgentTheme.mono(11))
                            .foregroundStyle(AgentTheme.fgMuted)
                        Text(preview)
                            .font(AgentTheme.mono(11))
                            .foregroundStyle(AgentTheme.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.leading, 18)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func spinnerGlyph(tick: Int) -> String {
        switch phase {
        case .waitingApproval: return "!"
        case .interrupting: return "◌"
        default:
            return Self.spinnerFrames[abs(tick) % Self.spinnerFrames.count]
        }
    }

    private var accentColor: Color {
        switch phase {
        case .waitingApproval: return AgentTheme.amber
        case .interrupting: return AgentTheme.red
        case .sending, .waitingResponse, .thinking, .runningTool, .responding:
            return AgentTheme.claudeWarm
        case .idle:
            return AgentTheme.fgDim
        }
    }

    private func formattedElapsed(now: Date) -> String? {
        guard let startedAt else { return nil }
        let secs = max(0, now.timeIntervalSince(startedAt))
        if secs < 60 {
            return String(format: "%.1fs", secs)
        }
        let mins = Int(secs) / 60
        let rem = Int(secs) % 60
        return "\(mins)m\(rem)s"
    }
}

// MARK: - Claude Code Style TUI User Prompt Strip (With Interactive Inline Files / Images / Paste)

private struct AgentUserStripView: View {
    let itemId: String
    let text: String
    let isOptimistic: Bool
    let controller: AgentSessionController
    let store: FleetStore
    let onOpenFile: (String, Int?) -> Void
    let onHoverTokenChange: (UUID?, AgentComposerItem?, CGRect?) -> Void

    @Environment(\.agentIsCompact) private var isCompact
    @State private var expandedItemId: UUID? = nil
    #if os(macOS)
    @State private var hoveredItemId: UUID? = nil
    @State private var hoverTask: Task<Void, Never>? = nil
    @State private var pillFrames: [UUID: CGRect] = [:]
    #endif

    private var matchedRecord: AgentSentPromptRecord? {
        controller.sentRecord(forUserMessageItemId: itemId, text: text)
    }

    private var referencedItems: [AgentComposerItem] {
        if let rec = matchedRecord, !rec.items.isEmpty {
            return rec.items
        }
        return Self.parseFallbackItems(from: text, messageKey: itemId)
    }

    private var visibleText: String {
        if let rec = matchedRecord {
            return rec.displayText
        }
        return text
    }

    /// True when the entire prompt consists solely of inline token markers (e.g. `[Image #1]`).
    private var isOnlyInlineTokens: Bool {
        guard !referencedItems.isEmpty else { return false }
        var remainder = visibleText
        for item in referencedItems {
            remainder = remainder.replacingOccurrences(of: item.promptInlineMarker, with: "")
        }
        return remainder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let items = referencedItems
        let styledBody = Self.buildHighlightedPromptText(
            visibleText,
            items: items,
            isOptimistic: isOptimistic
        )

        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: isCompact ? 7 : 8) {
                Text("❯")
                    .font(AgentTheme.mono(isCompact ? 12.5 : 13, weight: .bold))
                    .foregroundStyle(AgentTheme.fgDim)

                if isOnlyInlineTokens {
                    sentTokensFlow(items: items)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(styledBody)
                            .font(AgentTheme.mono(isCompact ? 12.5 : 13))
                            .foregroundStyle(isOptimistic ? AgentTheme.fgSoft : AgentTheme.fg)
                            .lineSpacing(3.5)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if !items.isEmpty {
                            sentTokensFlow(items: items)
                        }
                    }
                }
            }

            if let expandedId = expandedItemId,
               let expanded = items.first(where: { $0.id == expandedId }) {
                AgentTokenExpandedInspector(
                    item: expanded,
                    nodeId: controller.nodeId,
                    cwd: controller.cachedCwd,
                    store: store,
                    allowInlineUnpack: false,
                    allowRemove: false,
                    onInlineUnpack: {},
                    onOpenFile: onOpenFile,
                    onRemove: {},
                    onDismiss: {
                        withAnimation(.easeOut(duration: 0.12)) {
                            expandedItemId = nil
                        }
                    }
                )
                .id(expandedId)
                .padding(.leading, isCompact ? 18 : 20)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(AgentTheme.userStripBackground, in: RoundedRectangle(cornerRadius: 5))
        #if os(macOS)
        .onDisappear {
            clearHover()
        }
        #endif
        .contextMenu {
            Button {
                AgentPasteboard.copy(text)
            } label: {
                Label("Copy Prompt", systemImage: "doc.on.doc")
            }
        }
    }

    private func sentTokensFlow(items: [AgentComposerItem]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(items) { item in
                    sentTokenPill(item)
                }
            }
        }
    }

    private func sentTokenPill(_ item: AgentComposerItem) -> some View {
        let isExpanded = expandedItemId == item.id
        let accent: Color = item.isImage
            ? AgentTheme.teal
            : (item.isFile ? AgentTheme.accent : AgentTheme.claudeWarm)

        return Button {
            #if os(macOS)
            clearHover()
            #endif
            withAnimation(.easeOut(duration: 0.12)) {
                expandedItemId = (expandedItemId == item.id) ? nil : item.id
            }
        } label: {
            HStack(spacing: 5) {
                switch item.kind {
                case .image(let path, _, _, let localPath, let thumbData, _, _, _):
                    let data = thumbData ?? (path.isEmpty ? nil : AgentAttachmentPreviewCache.shared.thumbnail(for: controller.nodeId, path: path))
                    if let img = AgentPlatformImage.swiftUIImage(from: data) {
                        img
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 15, height: 15)
                            .clipShape(RoundedRectangle(cornerRadius: 2.5))
                    } else {
                        Text("▣")
                            .font(AgentTheme.mono(10.5, weight: .semibold))
                            .foregroundStyle(accent)
                            .task(id: "\(controller.nodeId)::\(path)") {
                                if !path.isEmpty {
                                    AgentAttachmentPreviewCache.shared.loadImageThumbnailIfNeeded(
                                        nodeId: controller.nodeId,
                                        path: path,
                                        localPreviewPath: localPath,
                                        store: store
                                    )
                                }
                            }
                    }
                case .file(_, _, _, let isDir):
                    Text(isDir ? "▸" : "@")
                        .font(AgentTheme.mono(10.5, weight: .bold))
                        .foregroundStyle(accent)
                case .pastedText:
                    Text("¶")
                        .font(AgentTheme.mono(10.5, weight: .bold))
                        .foregroundStyle(accent)
                }

                Text(item.chipTitle)
                    .font(AgentTheme.mono(11, weight: .medium))
                    .foregroundStyle(AgentTheme.fg)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let meta = item.secondaryMeta {
                    Text(meta)
                        .font(AgentTheme.mono(10))
                        .foregroundStyle(AgentTheme.fgDim)
                }

                Text(isExpanded ? "▾" : "▸")
                    .font(AgentTheme.mono(9.5))
                    .foregroundStyle(AgentTheme.fgMuted)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(
                isExpanded ? accent.opacity(0.18) : accent.opacity(0.11),
                in: RoundedRectangle(cornerRadius: 4)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .stroke(accent.opacity(isExpanded ? 0.75 : 0.4), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .background(
            GeometryReader { geo in
                let rect = geo.frame(in: .named("agent-timeline-viewport"))
                Color.clear
                    .onAppear { pillFrames[item.id] = rect }
                    .onChange(of: rect) { _, newRect in pillFrames[item.id] = newRect }
            }
        )
        .onHover { hovering in
            handlePillHover(item: item, hovering: hovering)
        }
        #endif
    }

    #if os(macOS)
    private func clearHover() {
        hoverTask?.cancel()
        hoverTask = nil
        let prev = hoveredItemId
        hoveredItemId = nil
        if let prev {
            onHoverTokenChange(prev, nil, nil)
        }
    }

    private func handlePillHover(item: AgentComposerItem, hovering: Bool) {
        if hovering && expandedItemId == nil {
            hoveredItemId = item.id
            hoverTask?.cancel()
            let targetId = item.id
            hoverTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled, hoveredItemId == targetId, expandedItemId == nil else { return }
                if let rect = pillFrames[targetId] {
                    onHoverTokenChange(targetId, item, rect)
                }
            }
        } else if !hovering && hoveredItemId == item.id {
            clearHover()
        }
    }
    #endif

    private static func buildHighlightedPromptText(
        _ raw: String,
        items: [AgentComposerItem],
        isOptimistic: Bool
    ) -> AttributedString {
        var attr = AttributedString(raw)
        guard !items.isEmpty else { return attr }
        for item in items {
            let marker = item.promptInlineMarker
            guard !marker.isEmpty else { continue }
            let accent: Color = item.isImage
                ? AgentTheme.teal
                : (item.isFile ? AgentTheme.accent : AgentTheme.claudeWarm)
            var searchStart = attr.startIndex
            while searchStart < attr.endIndex,
                  let range = attr[searchStart..<attr.endIndex].range(of: marker) {
                attr[range].foregroundColor = isOptimistic ? accent.opacity(0.85) : accent
                attr[range].backgroundColor = accent.opacity(0.12)
                searchStart = range.upperBound
            }
        }
        return attr
    }

    /// Fallback parser for `[Attached image: /path]`, `[Attached file: /path]`, and Codex
    /// `[image: /path]` using deterministic UUIDs so pills stay expandable/hoverable across re-renders.
    private static func parseFallbackItems(from text: String, messageKey: String) -> [AgentComposerItem] {
        guard text.contains("[Attached image: ")
            || text.contains("[Attached file: ")
            || text.contains("[image: ") else {
            return []
        }
        var out: [AgentComposerItem] = []
        for (lineIdx, line) in text.components(separatedBy: "\n").enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if (trimmed.hasPrefix("[Attached image: ") || trimmed.hasPrefix("[image: ")) && trimmed.hasSuffix("]") {
                let prefixLen = trimmed.hasPrefix("[Attached image: ") ? "[Attached image: ".count : "[image: ".count
                let path = String(trimmed.dropFirst(prefixLen).dropLast())
                let name = AgentFormatters.shortFileName(path)
                let id = deterministicUUID(seed: "\(messageKey):img:\(lineIdx):\(path)")
                out.append(AgentComposerItem(id: id, kind: .image(
                    path: path,
                    displayName: name,
                    mimeType: AgentComposerItem.guessImageMime(for: name),
                    localPreviewPath: nil,
                    thumbnailData: nil,
                    pixelWidth: nil,
                    pixelHeight: nil,
                    sizeBytes: nil
                )))
            } else if trimmed.hasPrefix("[Attached file: ") && trimmed.hasSuffix("]") {
                let path = String(trimmed.dropFirst("[Attached file: ".count).dropLast())
                let name = AgentFormatters.shortFileName(path)
                let id = deterministicUUID(seed: "\(messageKey):file:\(lineIdx):\(path)")
                out.append(AgentComposerItem(id: id, kind: .file(
                    path: path,
                    displayName: name,
                    sizeBytes: nil,
                    isDirectory: false
                )))
            }
        }
        return out
    }

    private static func deterministicUUID(seed: String) -> UUID {
        var h1: UInt64 = 14695981039346656037
        var h2: UInt64 = 1099511628211
        for byte in seed.utf8 {
            h1 = (h1 ^ UInt64(byte)) &* 1099511628211
            h2 = (h2 &* 31) &+ UInt64(byte) &+ 0x9e3779b97f4a7c15
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        withUnsafeBytes(of: h1.bigEndian) { buf in
            for i in 0..<8 { bytes[i] = buf[i] }
        }
        withUnsafeBytes(of: h2.bigEndian) { buf in
            for i in 0..<8 { bytes[8 + i] = buf[i] }
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

// MARK: - TUI Assistant Prose (Isolated Copy Control, Non-Overlapping Selection)

private struct AgentAssistantStreamView: View {
    let payload: AgentTimelineItem.MessagePayload
    let cwd: String?
    let onOpenFile: (String, Int?) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Text(payload.streaming ? "◌" : "●")
                .font(AgentTheme.mono(10.5, weight: .bold))
                .foregroundStyle(payload.streaming ? AgentTheme.orange : AgentTheme.fgDim)
                .frame(width: 10, alignment: .center)
                .padding(.top, 3)

            VStack(alignment: .leading, spacing: 4) {
                if payload.role == .system {
                    Text("[system]")
                        .font(AgentTheme.mono(11, weight: .semibold))
                        .foregroundStyle(AgentTheme.fgDim)
                }

                AgentMarkdownView(
                    markdown: payload.text,
                    cwd: cwd,
                    isStreaming: payload.streaming,
                    onOpenFile: onOpenFile
                )
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            #if os(macOS)
            if !payload.streaming && !payload.text.isEmpty {
                AgentIsolatedCopyButton(textToCopy: payload.text)
                    .padding(.top, 2)
            }
            #endif
        }
        .padding(.top, 1)
        .contextMenu {
            if !payload.text.isEmpty {
                Button {
                    AgentPasteboard.copy(payload.text)
                } label: {
                    Label("Copy Response", systemImage: "doc.on.doc")
                }
            }
        }
    }
}

#if os(macOS)
private struct AgentIsolatedCopyButton: View {
    let textToCopy: String
    @State private var isHovered: Bool = false
    @State private var copied: Bool = false

    var body: some View {
        Button {
            AgentPasteboard.copy(textToCopy)
            copied = true
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                copied = false
            }
        } label: {
            Text(copied ? "copied" : "copy")
                .font(AgentTheme.mono(10))
                .foregroundStyle(copied ? AgentTheme.green : (isHovered ? AgentTheme.fg : AgentTheme.fgMuted))
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .opacity(isHovered || copied ? 1.0 : 0.35)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .help("Copy response")
    }
}
#endif

// MARK: - Collapsible Thinking Row (inside expanded Activity Group)

private struct AgentThinkingRowView: View {
    let payload: AgentTimelineItem.MessagePayload
    @Environment(\.agentIsCompact) private var isCompact
    @State private var isExpanded: Bool = false

    private var label: String {
        if payload.streaming {
            return "∴ Thinking…"
        }
        let words = payload.text.split(whereSeparator: \.isWhitespace).count
        return words > 0 ? "∴ Thought (\(words)w)" : "∴ Thought"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button {
                withAnimation(.easeOut(duration: 0.12)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Text(label)
                        .font(AgentTheme.mono(isCompact ? 11.5 : 12))
                        .foregroundStyle(payload.streaming ? AgentTheme.orange : AgentTheme.fgDim)
                    Text(isExpanded ? "▾" : "▸")
                        .font(AgentTheme.mono(11))
                        .foregroundStyle(AgentTheme.fgMuted)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: isCompact ? 26 : 20, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded && !payload.text.isEmpty {
                Text(payload.text)
                    .font(AgentTheme.mono(isCompact ? 11.5 : 12))
                    .foregroundStyle(AgentTheme.fgSoft)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 10)
                    .padding(.vertical, 2)
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(AgentTheme.rail)
                            .frame(width: 1)
                    }
                    .padding(.leading, 6)
            }
        }
    }
}

// MARK: - Compact TUI Notice Row

private struct AgentNoticeRowView: View {
    let payload: AgentTimelineItem.NoticePayload
    @Environment(\.agentIsCompact) private var isCompact

    private var accentColor: Color {
        switch payload.level {
        case .info: return AgentTheme.accent
        case .warning: return AgentTheme.amber
        case .error: return AgentTheme.red
        }
    }

    private var prefixGlyph: String {
        switch payload.level {
        case .info: return "i"
        case .warning: return "!"
        case .error: return "✕"
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(prefixGlyph)
                .font(AgentTheme.mono(11.5, weight: .bold))
                .foregroundStyle(accentColor)
                .frame(width: 12, alignment: .center)

            Text(payload.text)
                .font(AgentTheme.mono(isCompact ? 11.5 : 12))
                .foregroundStyle(AgentTheme.fgSoft)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(accentColor.opacity(0.08))
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(accentColor)
                .frame(width: 2)
        }
    }
}

// MARK: - macOS Direct NSScrollView Exact-Bottom Pin Bridge (Zero Blank Void, 0.0px Accuracy)

#if os(macOS)
private struct AgentMacScrollPinBridge: NSViewRepresentable {
    let forcePinNonce: Int
    let hasSegments: Bool
    let onPinnedChange: (Bool) -> Void
    let onScrollActivity: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPinnedChange: onPinnedChange, onScrollActivity: onScrollActivity)
    }

    func makeNSView(context: Context) -> BridgeAnchorView {
        let view = BridgeAnchorView()
        context.coordinator.lastForcePinNonce = forcePinNonce
        view.onAttach = { [weak coord = context.coordinator, weak view] scrollView in
            coord?.attach(to: scrollView, anchorView: view)
        }
        return view
    }

    func updateNSView(_ nsView: BridgeAnchorView, context: Context) {
        let coord = context.coordinator
        coord.onPinnedChange = onPinnedChange
        coord.onScrollActivity = onScrollActivity
        coord.hasSegments = hasSegments
        if let sv = nsView.enclosingScrollView {
            coord.attach(to: sv, anchorView: nsView)
        }
        if forcePinNonce != coord.lastForcePinNonce {
            coord.lastForcePinNonce = forcePinNonce
            coord.forcePinToBottomNow()
        } else if coord.pinnedToBottom && !coord.isUserActivelyScrolling() {
            coord.schedulePinPass()
        }
    }

    static func dismantleNSView(_ nsView: BridgeAnchorView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class BridgeAnchorView: NSView {
        var onAttach: ((NSScrollView) -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            if let sv = enclosingScrollView { onAttach?(sv) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let sv = enclosingScrollView { onAttach?(sv) }
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var onPinnedChange: (Bool) -> Void
        var onScrollActivity: () -> Void
        var hasSegments: Bool = false
        var lastForcePinNonce: Int = 0
        var pinnedToBottom: Bool = true
        var isLiveScrolling: Bool = false

        private weak var observedScrollView: NSScrollView?
        private weak var observedDocumentView: NSView?
        private weak var observedAnchorView: NSView?
        private var observers: [NSObjectProtocol] = []
        private var isApplyingProgrammaticScroll: Bool = false
        private var lastDistanceFromBottom: CGFloat = 0
        private var lastDocHeight: CGFloat = 0
        private var lastClipHeight: CGFloat = 0
        private var pinScheduled: Bool = false

        init(onPinnedChange: @escaping (Bool) -> Void, onScrollActivity: @escaping () -> Void) {
            self.onPinnedChange = onPinnedChange
            self.onScrollActivity = onScrollActivity
        }

        func isUserActivelyScrolling() -> Bool {
            if isLiveScrolling { return true }
            // Also detect scrollbar thumb drag where `willStartLiveScrollNotification` doesn't fire.
            if NSEvent.pressedMouseButtons & 1 != 0,
               let sv = observedScrollView,
               let win = sv.window {
                let pt = win.mouseLocationOutsideOfEventStream
                if let scroller = sv.verticalScroller,
                   !scroller.isHidden,
                   scroller.bounds.contains(scroller.convert(pt, from: nil)) {
                    return true
                }
            }
            return false
        }

        func attach(to scrollView: NSScrollView, anchorView: NSView?) {
            let currentDoc = scrollView.documentView
            guard observedScrollView !== scrollView
                || observedDocumentView !== currentDoc
                || observedAnchorView !== anchorView else {
                return
            }
            detach()
            observedScrollView = scrollView
            observedDocumentView = currentDoc
            observedAnchorView = anchorView

            let clip = scrollView.contentView
            clip.postsBoundsChangedNotifications = true
            clip.postsFrameChangedNotifications = true
            if let doc = currentDoc {
                doc.postsFrameChangedNotifications = true
                lastDocHeight = doc.frame.height
            }
            if let anchorView {
                anchorView.postsFrameChangedNotifications = true
            }
            lastClipHeight = clip.bounds.height

            // Execute synchronously on main queue (`MainActor.assumeIsolated`) so
            // `isApplyingProgrammaticScroll` and `isLiveScrolling` NEVER race async Tasks!
            let nc = NotificationCenter.default
            observers.append(nc.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: scrollView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isLiveScrolling = true
                    self?.onScrollActivity()
                }
            })
            observers.append(nc.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: scrollView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isLiveScrolling = false
                    self.handleBoundsDidChange()
                }
            })
            observers.append(nc.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleBoundsDidChange()
                }
            })
            observers.append(nc.addObserver(forName: NSView.frameDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleGeometryDidChange()
                }
            })
            if let doc = currentDoc {
                observers.append(nc.addObserver(forName: NSView.frameDidChangeNotification, object: doc, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.handleGeometryDidChange()
                    }
                })
            }
            if let anchorView, anchorView !== currentDoc {
                observers.append(nc.addObserver(forName: NSView.frameDidChangeNotification, object: anchorView, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.handleGeometryDidChange()
                    }
                })
            }

            if pinnedToBottom {
                schedulePinPass()
            }
        }

        func detach() {
            let nc = NotificationCenter.default
            for obs in observers { nc.removeObserver(obs) }
            observers.removeAll()
            observedScrollView = nil
            observedDocumentView = nil
            observedAnchorView = nil
            isLiveScrolling = false
            pinScheduled = false
        }

        func forcePinToBottomNow() {
            isLiveScrolling = false
            setPinned(true)
            scrollToExactBottom()
            schedulePinPass()
        }

        func schedulePinPass() {
            guard !pinScheduled else { return }
            pinScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pinScheduled = false
                guard self.pinnedToBottom, !self.isUserActivelyScrolling() else { return }
                self.scrollToExactBottom()
            }
        }

        private func setPinned(_ next: Bool) {
            guard pinnedToBottom != next else { return }
            pinnedToBottom = next
            onPinnedChange(next)
        }

        private func computeScrollTargets(scrollView: NSScrollView) -> (fitsInViewport: Bool, topY: CGFloat, bottomY: CGFloat, currentDistFromBottom: CGFloat)? {
            guard let doc = scrollView.documentView else { return nil }
            let clip = scrollView.contentView
            let insets = clip.contentInsets
            let clipH = clip.bounds.height
            let effectiveClipH = max(0, clipH - insets.top - insets.bottom)
            guard effectiveClipH > 1 else { return nil }

            let docFrame = doc.frame
            let docH = docFrame.height
            let fits = docH <= effectiveClipH + 0.5

            let topY: CGFloat
            let bottomY: CGFloat
            let distFromBottom: CGFloat
            if doc.isFlipped {
                topY = docFrame.minY - insets.top
                bottomY = docFrame.maxY + insets.bottom - clipH
                let visibleMaxY = clip.bounds.maxY - insets.bottom
                distFromBottom = fits ? 0 : max(0, docFrame.maxY - visibleMaxY)
            } else {
                topY = docFrame.maxY + insets.top - clipH
                bottomY = docFrame.minY - insets.bottom
                let visibleMinY = clip.bounds.minY + insets.bottom
                distFromBottom = fits ? 0 : max(0, visibleMinY - docFrame.minY)
            }
            return (fits, topY, bottomY, distFromBottom)
        }

        private func handleGeometryDidChange() {
            guard let sv = observedScrollView, let doc = sv.documentView else { return }
            let docH = doc.frame.height
            let clipH = sv.contentView.bounds.height
            let changed = abs(docH - lastDocHeight) > 0.5 || abs(clipH - lastClipHeight) > 0.5
            lastDocHeight = docH
            lastClipHeight = clipH
            guard changed else { return }
            if pinnedToBottom && !isUserActivelyScrolling() {
                scrollToExactBottom()
            }
        }

        private func handleBoundsDidChange() {
            guard !isApplyingProgrammaticScroll, let sv = observedScrollView, let doc = sv.documentView else {
                return
            }
            onScrollActivity()

            let docH = doc.frame.height
            let clipH = sv.contentView.bounds.height
            let layoutChanged = abs(docH - lastDocHeight) > 0.5 || abs(clipH - lastClipHeight) > 0.5
            if layoutChanged {
                lastDocHeight = docH
                lastClipHeight = clipH
                if pinnedToBottom && !isUserActivelyScrolling() {
                    scrollToExactBottom()
                    return
                }
            }

            guard let metrics = computeScrollTargets(scrollView: sv) else { return }
            let dist = metrics.currentDistFromBottom
            let movedUp = dist > lastDistanceFromBottom + 1.0
            lastDistanceFromBottom = dist

            if dist <= 16 {
                setPinned(true)
            } else if dist > 24 && (isUserActivelyScrolling() || movedUp) {
                setPinned(false)
            }
        }

        /// Scrolls the AppKit `NSScrollView` to mathematically exact 0.0px from the bottom
        /// (or top-flush when content fits inside the viewport, clamped via `constrainBoundsRect`).
        func scrollToExactBottom() {
            guard let sv = observedScrollView,
                  let metrics = computeScrollTargets(scrollView: sv) else { return }
            let clip = sv.contentView
            let desiredY = metrics.fitsInViewport ? metrics.topY : metrics.bottomY
            let constrained = clip.constrainBoundsRect(
                NSRect(origin: NSPoint(x: clip.bounds.origin.x, y: desiredY), size: clip.bounds.size)
            ).origin

            guard abs(clip.bounds.origin.y - constrained.y) > 0.5 else {
                lastDistanceFromBottom = 0
                return
            }

            isApplyingProgrammaticScroll = true
            clip.scroll(to: constrained)
            sv.reflectScrolledClipView(clip)
            isApplyingProgrammaticScroll = false
            onScrollActivity()
            lastDistanceFromBottom = 0
        }
    }
}
#endif

import Foundation
import NyaCore
import SwiftUI

enum AgentCompactDockMode: Equatable {
    case both
    case tasks
    case agents
    case collapsed
}

/// Pinned bottom dock rendering expanded `TASKS` (latest plan entries) and `AGENTS`
/// (root + recursive subagent tree) directly beneath the scrollable TUI transcript.
///
/// - Desktop / regular width: both sections are stacked and expanded with individual collapse toggles.
/// - Mobile / compact width: a single 32pt segmented bar (`All | Tasks | Agents | ▾`) prevents
///   starving the transcript, and automatically collapses when the keyboard, an approval prompt,
///   or the `/usage` drawer opens.
struct AgentBottomDockView: View {
    let controller: AgentSessionController
    let store: FleetStore
    @Binding var compactMode: AgentCompactDockMode
    var onUserSelectMode: ((AgentCompactDockMode) -> Void)? = nil

    @Environment(\.agentIsCompact) private var isCompact
    @State private var desktopTasksCollapsed: Bool = false
    @State private var desktopAgentsCollapsed: Bool = false

    private struct FlattenedSubagent: Identifiable {
        let id: String
        let subagent: SubagentInfoModel
        let prefix: String
    }

    private var planEntries: [PlanEntryModel] {
        controller.latestPlan?.entries ?? []
    }

    private var hasTasks: Bool { !planEntries.isEmpty }
    private var hasAgents: Bool { !controller.cachedSubagents.isEmpty }

    private var flattenedTree: [FlattenedSubagent] {
        let allSubagents = controller.cachedSubagents
        var result: [FlattenedSubagent] = []
        var visited: Set<String> = ["root"]

        func walk(parentId: String, ancestorPrefix: String) {
            let children = allSubagents
                .filter { $0.parentNodeId == parentId }
                .sorted { lhs, rhs in
                    if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
                    return lhs.nodeId < rhs.nodeId
                }
            for (idx, child) in children.enumerated() where !visited.contains(child.nodeId) {
                visited.insert(child.nodeId)
                let isLast = idx == children.count - 1
                let branch = isLast ? "└─" : "├─"
                result.append(FlattenedSubagent(id: child.nodeId, subagent: child, prefix: ancestorPrefix + branch))
                let nextPrefix = ancestorPrefix + (isLast ? "  " : "│ ")
                walk(parentId: child.nodeId, ancestorPrefix: nextPrefix)
            }
        }

        walk(parentId: "root", ancestorPrefix: "")

        let orphans = allSubagents.filter { !visited.contains($0.nodeId) }
        for (idx, sub) in orphans.enumerated() {
            visited.insert(sub.nodeId)
            let branch = idx == orphans.count - 1 ? "└─" : "├─"
            result.append(FlattenedSubagent(id: sub.nodeId, subagent: sub, prefix: branch))
            walk(parentId: sub.nodeId, ancestorPrefix: idx == orphans.count - 1 ? "  " : "│ ")
        }
        return result
    }

    var body: some View {
        if hasTasks || hasAgents {
            let inset = AgentTheme.horizontalInset(isCompact: isCompact)
            VStack(alignment: .leading, spacing: 0) {
                Rectangle()
                    .fill(AgentTheme.hairline)
                    .frame(height: 1)
                    .padding(.horizontal, inset)

                if isCompact {
                    compactBody
                } else {
                    desktopBody
                }
            }
            .background(AgentTheme.canvasBackground)
        }
    }

    // MARK: - Desktop Stacked Expanded Layout

    private var desktopBody: some View {
        let inset = AgentTheme.horizontalInset(isCompact: false)
        return VStack(alignment: .leading, spacing: 0) {
            if hasTasks {
                desktopTasksSection
            }
            if hasTasks && hasAgents {
                Rectangle()
                    .fill(AgentTheme.hairline)
                    .frame(height: 1)
                    .padding(.horizontal, inset)
            }
            if hasAgents {
                desktopAgentsSection
            }
        }
    }

    private var desktopTasksSection: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button {
                withAnimation(.easeOut(duration: 0.12)) {
                    desktopTasksCollapsed.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    Text("TASKS")
                        .font(AgentTheme.mono(10.5, weight: .semibold))
                        .tracking(0.5)
                        .foregroundStyle(AgentTheme.fgDim)
                    Text("\(controller.planCompletedCount) / \(planEntries.count)")
                        .font(AgentTheme.mono(10.5, weight: .medium))
                        .foregroundStyle(AgentTheme.fgMuted)
                    Spacer(minLength: 4)
                    Text(desktopTasksCollapsed ? "▸" : "▾")
                        .font(AgentTheme.mono(11))
                        .foregroundStyle(AgentTheme.fgMuted)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !desktopTasksCollapsed {
                tasksScrollList(maxHeight: 118)
            }
        }
        .padding(.horizontal, AgentTheme.horizontalInset(isCompact: false))
        .padding(.vertical, 6)
    }

    private var desktopAgentsSection: some View {
        let active = controller.activeSubagentCount
        let total = controller.cachedSubagents.count

        return VStack(alignment: .leading, spacing: 3) {
            Button {
                withAnimation(.easeOut(duration: 0.12)) {
                    desktopAgentsCollapsed.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    Text("AGENTS")
                        .font(AgentTheme.mono(10.5, weight: .semibold))
                        .tracking(0.5)
                        .foregroundStyle(AgentTheme.fgDim)
                    if active > 0 {
                        Text("\(active) running")
                            .font(AgentTheme.mono(10.5, weight: .medium))
                            .foregroundStyle(AgentTheme.claudeWarm)
                        Text("·")
                            .font(AgentTheme.mono(10.5))
                            .foregroundStyle(AgentTheme.fgMuted)
                    }
                    Text("\(total) \(total == 1 ? "subagent" : "subagents")")
                        .font(AgentTheme.mono(10.5, weight: .medium))
                        .foregroundStyle(AgentTheme.fgMuted)
                    Spacer(minLength: 4)
                    Text(desktopAgentsCollapsed ? "▸" : "▾")
                        .font(AgentTheme.mono(11))
                        .foregroundStyle(AgentTheme.fgMuted)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !desktopAgentsCollapsed {
                agentsScrollList(maxHeight: 118)
            }
        }
        .padding(.horizontal, AgentTheme.horizontalInset(isCompact: false))
        .padding(.vertical, 6)
    }

    // MARK: - Compact / iOS Smart Segmented Dock

    private var effectiveCompactMode: AgentCompactDockMode {
        switch compactMode {
        case .collapsed:
            return .collapsed
        case .both:
            if hasTasks && hasAgents { return .both }
            return hasTasks ? .tasks : .agents
        case .tasks:
            return hasTasks ? .tasks : (hasAgents ? .agents : .collapsed)
        case .agents:
            return hasAgents ? .agents : (hasTasks ? .tasks : .collapsed)
        }
    }

    private var compactBody: some View {
        let mode = effectiveCompactMode

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        if hasTasks && hasAgents {
                            compactTabButton(isActive: mode == .both) {
                                Text("All")
                            } action: {
                                selectCompactMode(.both)
                            }
                        }

                        if hasTasks {
                            compactTabButton(isActive: mode == .tasks) {
                                HStack(spacing: 4) {
                                    Text("▸")
                                        .foregroundStyle(AgentTheme.accent)
                                    Text("Tasks \(controller.planCompletedCount)/\(planEntries.count)")
                                }
                            } action: {
                                selectCompactMode(.tasks)
                            }
                        }

                        if hasAgents {
                            let active = controller.activeSubagentCount
                            compactTabButton(isActive: mode == .agents) {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(active > 0 ? AgentTheme.orange : AgentTheme.teal)
                                        .frame(width: 5.5, height: 5.5)
                                    Text("Agents \(active)/\(controller.cachedSubagents.count)")
                                }
                            } action: {
                                selectCompactMode(.agents)
                            }
                        }
                    }
                }

                Button {
                    if mode == .collapsed {
                        selectCompactMode(hasTasks && hasAgents ? .both : (hasTasks ? .tasks : .agents))
                    } else {
                        selectCompactMode(.collapsed)
                    }
                } label: {
                    Text(mode == .collapsed ? "▴" : "▾")
                        .font(AgentTheme.mono(12, weight: .semibold))
                        .foregroundStyle(AgentTheme.fgDim)
                        .frame(width: 28, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 8)
            .frame(height: 32)

            if mode != .collapsed {
                let inset = AgentTheme.horizontalInset(isCompact: true)
                Rectangle()
                    .fill(AgentTheme.hairline)
                    .frame(height: 1)
                    .padding(.horizontal, inset)

                if mode == .both || mode == .tasks {
                    tasksScrollList(maxHeight: mode == .both ? 88 : 128)
                        .padding(.horizontal, inset)
                        .padding(.vertical, 4)
                }

                if mode == .both {
                    Rectangle()
                        .fill(AgentTheme.hairline)
                        .frame(height: 1)
                        .padding(.horizontal, inset)
                }

                if mode == .both || mode == .agents {
                    agentsScrollList(maxHeight: mode == .both ? 98 : 128)
                        .padding(.horizontal, inset)
                        .padding(.vertical, 4)
                }
            }
        }
    }

    private func selectCompactMode(_ next: AgentCompactDockMode) {
        withAnimation(.easeOut(duration: 0.12)) {
            compactMode = next
        }
        onUserSelectMode?(next)
    }

    private func compactTabButton<Label: View>(
        isActive: Bool,
        @ViewBuilder label: () -> Label,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            label()
                .font(AgentTheme.mono(11.5, weight: isActive ? .semibold : .regular))
                .foregroundStyle(isActive ? AgentTheme.fg : AgentTheme.fgDim)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(
                    isActive ? AgentTheme.rowSelected : Color.clear,
                    in: RoundedRectangle(cornerRadius: 4)
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Tasks List

    private func tasksScrollList(maxHeight: CGFloat) -> some View {
        let content = VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(planEntries.enumerated()), id: \.offset) { _, entry in
                taskRow(entry)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        return ViewThatFits(in: .vertical) {
            content
            ScrollView(.vertical, showsIndicators: true) {
                content
            }
            .frame(height: maxHeight)
        }
        .frame(maxHeight: maxHeight)
    }

    private func taskRow(_ entry: PlanEntryModel) -> some View {
        let lower = entry.status.lowercased()
        let isDone = lower == "completed" || lower == "done"
        let isActive = lower == "in_progress" || lower == "running" || lower == "active"
        let isFailed = lower == "failed" || lower == "blocked"

        let icon: String = isDone ? "✓" : (isActive ? "▸" : (isFailed ? "!" : "☐"))
        let iconColor: Color = isDone ? AgentTheme.green : (isActive ? AgentTheme.accent : (isFailed ? AgentTheme.red : AgentTheme.fgDim))
        let textColor: Color = isDone ? AgentTheme.fgDim : (isActive ? AgentTheme.fg : AgentTheme.fgSoft)

        return HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(icon)
                .font(AgentTheme.mono(isCompact ? 11.5 : 12, weight: .bold))
                .foregroundStyle(iconColor)
                .frame(width: 12, alignment: .center)

            Text(entry.content)
                .font(AgentTheme.mono(isCompact ? 11.5 : 12, weight: isActive ? .semibold : .regular))
                .foregroundStyle(textColor)
                .strikethrough(isDone, color: AgentTheme.fgDim)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 2)
        .padding(.vertical, isCompact ? 1.5 : 1.5)
    }

    // MARK: - Agents Tree List

    private func agentsScrollList(maxHeight: CGFloat) -> some View {
        let content = VStack(alignment: .leading, spacing: 1) {
            rootAgentRow
            ForEach(flattenedTree) { item in
                subagentRow(item)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        return ViewThatFits(in: .vertical) {
            content
            ScrollView(.vertical, showsIndicators: true) {
                content
            }
            .frame(height: maxHeight)
        }
        .frame(maxHeight: maxHeight)
    }

    private var rootAgentRow: some View {
        let isSelected = controller.selectedNodeId == "root"
        let status = controller.cachedAgentStatus
        let totalTokens = controller.cachedUsage.cumulative.totalTokens > 0
            ? controller.cachedUsage.cumulative.totalTokens
            : controller.cachedUsage.contextUsed
        let metrics: String = {
            var parts: [String] = []
            if controller.rootToolCount > 0 { parts.append("\(controller.rootToolCount)t") }
            if totalTokens > 0 { parts.append(AgentFormatters.tokens(totalTokens)) }
            return parts.joined(separator: "·")
        }()
        let summaryText = "\(AgentTheme.agentStatusLabel(status))"
            + (totalTokens > 0 ? " · \(AgentFormatters.tokens(totalTokens)) tok" : "")

        return agentRowContainer(isSelected: isSelected) {
            Circle()
                .fill(AgentTheme.agentStatusColor(status))
                .frame(width: 6.5, height: 6.5)

            Text("main")
                .font(AgentTheme.mono(isCompact ? 11.5 : 12, weight: .semibold))
                .foregroundStyle(AgentTheme.fg)
                .fixedSize(horizontal: true, vertical: false)

            Text("coordinator")
                .font(AgentTheme.mono(11))
                .foregroundStyle(AgentTheme.fgDim)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: isCompact ? .infinity : nil, alignment: .leading)

            if !isCompact {
                Text(summaryText)
                    .font(AgentTheme.mono(11.5))
                    .foregroundStyle(AgentTheme.fgDim)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !metrics.isEmpty {
                Text(metrics)
                    .font(AgentTheme.mono(11))
                    .foregroundStyle(AgentTheme.fgSoft)
                    .fixedSize(horizontal: true, vertical: false)
            }
        } onTap: {
            controller.selectedNodeId = "root"
        }
    }

    private func subagentRow(_ item: FlattenedSubagent) -> some View {
        let sub = item.subagent
        let isSelected = controller.selectedNodeId == sub.nodeId
        let isRunning = sub.status == .running || sub.status == .waiting
        let tokenCount = sub.usage.map { $0.totalTokens > 0 ? $0.totalTokens : ($0.inputTokens + $0.outputTokens) } ?? 0
        let metrics: String = {
            var parts: [String] = []
            if sub.toolUses > 0 { parts.append("\(sub.toolUses)t") }
            if tokenCount > 0 { parts.append(AgentFormatters.tokens(tokenCount)) }
            return parts.joined(separator: "·")
        }()
        let summaryText: String = {
            if let s = sub.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return "\(sub.status.rawValue) · \(s)"
            }
            return sub.status.rawValue
        }()

        return agentRowContainer(isSelected: isSelected) {
            Text(item.prefix)
                .font(AgentTheme.mono(isCompact ? 11 : 11.5))
                .foregroundStyle(AgentTheme.fgMuted)
                .fixedSize(horizontal: true, vertical: false)

            Circle()
                .fill(AgentTheme.subagentStatusColor(sub.status))
                .frame(width: 6.5, height: 6.5)

            Text(sub.role)
                .font(AgentTheme.mono(isCompact ? 11.5 : 12, weight: .semibold))
                .foregroundStyle(AgentTheme.fg)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)

            if let type = sub.agentType, !type.isEmpty {
                Text(type)
                    .font(AgentTheme.mono(11))
                    .foregroundStyle(AgentTheme.fgDim)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: isCompact ? .infinity : nil, alignment: .leading)
            } else if isCompact {
                Spacer(minLength: 4)
            }

            if !isCompact {
                Text(summaryText)
                    .font(AgentTheme.mono(11.5))
                    .foregroundStyle(AgentTheme.fgDim)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !metrics.isEmpty {
                Text(metrics)
                    .font(AgentTheme.mono(11))
                    .foregroundStyle(AgentTheme.fgSoft)
                    .fixedSize(horizontal: true, vertical: false)
            }

            if isRunning {
                Button {
                    controller.requestInterrupt(store: store, subagentNodeId: sub.nodeId)
                } label: {
                    Text("stop")
                        .font(AgentTheme.mono(11, weight: .medium))
                        .foregroundStyle(AgentTheme.red)
                        .padding(.horizontal, isCompact ? 8 : 6)
                        .padding(.vertical, isCompact ? 3 : 1)
                        .overlay(
                            RoundedRectangle(cornerRadius: 3)
                                .stroke(AgentTheme.red.opacity(0.5), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
            }
        } onTap: {
            controller.selectedNodeId = sub.nodeId
        }
    }

    private func agentRowContainer<Content: View>(
        isSelected: Bool,
        @ViewBuilder content: () -> Content,
        onTap: @escaping () -> Void
    ) -> some View {
        HStack(spacing: isCompact ? 6 : 7) {
            content()
        }
        .padding(.horizontal, 6)
        .padding(.vertical, isCompact ? 3 : 3)
        .frame(minHeight: isCompact ? 29 : 24, alignment: .leading)
        .background(
            isSelected ? AgentTheme.activeAgentBackground : Color.clear,
            in: RoundedRectangle(cornerRadius: 3)
        )
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(isSelected ? AgentTheme.accent : Color.clear)
                .frame(width: 2)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
    }
}

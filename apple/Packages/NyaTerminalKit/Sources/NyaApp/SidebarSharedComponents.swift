import NyaCore
import SwiftUI

/// Shared machine connection indicator dot rendered identically in both macOS and iOS sidebars.
struct SidebarMachineStatusDot: View {
    let connected: Bool
    let online: Bool

    var body: some View {
        if connected {
            Circle()
                .fill(Color.green.opacity(0.9))
                .frame(width: 6.5, height: 6.5)
        } else if online {
            Circle()
                .fill(Color.orange)
                .frame(width: 6.5, height: 6.5)
        } else {
            Image(systemName: "minus.circle")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
    }
}

/// Shared 1..3-line window row body (directory, branch, title, status dot, pin badge, and
/// micro progress bar) reused across `MacSidebarView` and `IOSSidebarView` so visual hierarchy
/// stays identical across platforms without duplicated layout trees.
struct SidebarWindowRowContent: View {
    enum PlatformStyle {
        case macOS
        case iOS
    }

    let lines: SidebarWindowLines
    let isSelected: Bool
    let isPinned: Bool
    let progressSpec: SidebarProgressSpec?
    let style: PlatformStyle

    private var dirFont: Font {
        switch style {
        case .macOS: return .body.weight(.medium)
        case .iOS: return .callout.weight(isSelected ? .semibold : .medium)
        }
    }

    private var titleFont: Font {
        switch style {
        case .macOS: return .subheadline
        case .iOS: return .footnote.weight(isSelected ? .semibold : .regular)
        }
    }

    private var secondaryTitleFont: Font {
        switch style {
        case .macOS: return .subheadline
        case .iOS: return .footnote
        }
    }

    private var pinIconSize: CGFloat {
        style == .macOS ? 8 : 9
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1.5) {
            if let dirLine = lines.directoryLine {
                HStack(spacing: 0) {
                    leadingDot
                    Text(dirLine)
                        .font(dirFont)
                        .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(style == .macOS ? 0.84 : 0.86))
                        .lineLimit(1)
                    if isPinned {
                        pinBadge
                    }
                }

                if let branch = lines.branchLine {
                    branchLabel(branch)
                        .padding(.leading, 15)
                }

                if let title = lines.titleLine {
                    Text(title)
                        .font(secondaryTitleFont)
                        .foregroundStyle(isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.leading, 15)
                }
            } else if let branch = lines.branchLine {
                HStack(spacing: 0) {
                    leadingDot
                    branchLabel(branch)
                    if isPinned {
                        pinBadge
                    }
                }

                if let title = lines.titleLine {
                    Text(title)
                        .font(secondaryTitleFont)
                        .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(style == .macOS ? 0.78 : 0.80))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.leading, 15)
                }
            } else if let title = lines.titleLine {
                HStack(spacing: 0) {
                    leadingDot
                    Text(title)
                        .font(titleFont)
                        .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(style == .macOS ? 0.78 : 0.82))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if isPinned {
                        pinBadge
                    }
                }
            }

            if let bar = progressSpec {
                SidebarMicroProgressBar(spec: bar)
                    .padding(.leading, 15)
                    .padding(.top, style == .macOS ? 2 : 1)
            }
        }
    }

    private var leadingDot: some View {
        Circle()
            .fill(sidebarDotColor(for: lines.dotState))
            .frame(width: 7, height: 7)
            .frame(width: 15, alignment: .leading)
    }

    private var pinBadge: some View {
        Group {
            Spacer(minLength: 4)
            Image(systemName: "pin.fill")
                .font(.system(size: pinIconSize))
                .foregroundStyle(.tertiary)
        }
    }

    private func branchLabel(_ branch: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 9, weight: .medium))
            Text(branch)
                .font(.caption.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .foregroundStyle(.secondary.opacity(0.85))
    }
}

/// Shared host upgrade menu descriptor ensuring macOS and iOS sidebars expose consistent
/// daemon update labels and semantics.
enum SidebarHostUpgradeMenuLabels {
    static let updateDaemon = "Update Daemon"
    static let cancelUpgrade = "Cancel Daemon Upgrade"
    static let advancedTitle = "Advanced Upgrade…"
    static let forceReinstall = "Force Reinstall"
    #if os(macOS)
    static let relayViaThisDevice = "Relay via This Mac (E2EE)"
    static let pushLocalBinary = "Push Local Binary / Archive…"
    #else
    static let relayViaThisDevice = "Relay via This Device (E2EE)"
    #endif
}

// MARK: - Native Agent Session Sidebar Presentation

func highestPriorityDotState(
    windows: [CoreWindowInfo],
    agentSessions: [CoreAgentSessionInfo]
) -> SidebarAgentDotState? {
    var best = highestPriorityDotState(in: windows)
    if best == .error { return .error }
    for session in agentSessions {
        let st = sidebarDotState(for: session)
        switch st {
        case .error:
            return .error
        case .waiting:
            best = .waiting
        case .done:
            if best != .waiting { best = .done }
        case .working:
            if best == nil { best = .working }
        case .idle:
            break
        }
    }
    return best
}

func agentSessionDisplayTitle(_ session: CoreAgentSessionInfo) -> String {
    if let custom = session.labels[LabelKey.name]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !custom.isEmpty {
        return custom
    }
    let trimmed = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty {
        return trimmed
    }
    if let agentTitle = session.agent.title?.trimmingCharacters(in: .whitespacesAndNewlines),
       !agentTitle.isEmpty {
        return agentTitle
    }
    return "\(session.providerKind.displayName) Session"
}

func agentSessionSubtitle(_ session: CoreAgentSessionInfo) -> String {
    var parts: [String] = []
    if !session.cwd.isEmpty {
        let compact = compactDisplayPath(session.cwd) ?? session.cwd
        let leaf = (compact as NSString).lastPathComponent
        parts.append(leaf.isEmpty || leaf == "/" ? compact : leaf)
    }
    parts.append(session.providerKind.shortLabel)
    return parts.joined(separator: " · ")
}

func agentSessionTooltip(_ session: CoreAgentSessionInfo) -> String {
    var parts: [String] = []
    let provider = session.providerKind.displayName
    let stateLabel: String = switch sidebarDotState(for: session) {
    case .error: "Error"
    case .waiting: "Waiting"
    case .done: "Done"
    case .working: "Working"
    case .idle: "Ready"
    }
    parts.append("\(provider) · \(stateLabel)")
    if let model = session.currentModel?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
        parts.append("Model: \(model)")
    }
    if session.pendingInteractions > 0 {
        parts.append("\(session.pendingInteractions) pending interaction(s)")
    }
    if session.activeSubagents > 0 {
        parts.append("\(session.activeSubagents) active subagent(s)")
    }
    if !session.cwd.isEmpty, let path = compactDisplayPath(session.cwd) {
        parts.append(path)
    }
    return parts.joined(separator: "\n")
}

struct SidebarAgentSessionRowContent: View {
    enum PlatformStyle {
        case macOS
        case iOS
    }

    let session: CoreAgentSessionInfo
    let isSelected: Bool
    let style: PlatformStyle

    private var dotState: SidebarAgentDotState {
        sidebarDotState(for: session)
    }

    private var titleFont: Font {
        switch style {
        case .macOS: return .body.weight(.medium)
        case .iOS: return .callout.weight(isSelected ? .semibold : .medium)
        }
    }

    private var subtitleFont: Font {
        switch style {
        case .macOS: return .subheadline
        case .iOS: return .footnote
        }
    }

    var body: some View {
        let isPinned = session.labels[LabelKey.pinned] == "true"

        VStack(alignment: .leading, spacing: 1.5) {
            HStack(spacing: 0) {
                Circle()
                    .fill(sidebarDotColor(for: dotState))
                    .frame(width: 7, height: 7)
                    .frame(width: 15, alignment: .leading)

                Image(systemName: session.providerKind.systemImage)
                    .font(.system(size: style == .macOS ? 10 : 11, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .padding(.trailing, 5)

                Text(agentSessionDisplayTitle(session))
                    .font(titleFont)
                    .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(style == .macOS ? 0.84 : 0.86))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if session.pendingInteractions > 0 {
                    HStack(spacing: 2) {
                        Image(systemName: "hand.raised.fill")
                            .font(.system(size: 8, weight: .semibold))
                        Text("\(session.pendingInteractions)")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                    }
                    .foregroundStyle(NyaTheme.agentWaiting)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(NyaTheme.agentWaiting.opacity(0.14), in: Capsule())
                }

                if session.activeSubagents > 0 {
                    HStack(spacing: 2) {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                            .font(.system(size: 8, weight: .semibold))
                        Text("\(session.activeSubagents)")
                            .font(.caption2.monospacedDigit().weight(.medium))
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                    .padding(.leading, session.pendingInteractions > 0 ? 3 : 0)
                }

                if isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: style == .macOS ? 8 : 9))
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 4)
                }
            }

            Text(agentSessionSubtitle(session))
                .font(subtitleFont)
                .foregroundStyle(isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.leading, 15)
        }
    }
}

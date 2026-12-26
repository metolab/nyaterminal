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

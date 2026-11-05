import DesignSystem
import Domain
import MachineRuntime
import Navigation
import SwiftUI

/// What Settings chose for the sidebar's look, handed to each row.
struct SidebarLook: Equatable {
    var status: SidebarStatusStyle
    var font: SidebarFontStyle
    var connectionWords: Bool

    var body: Font { font == .monospaced ? .body.monospaced() : .body }
    var detail: Font { font == .monospaced ? .callout.monospaced() : .callout }
    /// A workspace's second line: a size down on a Mac, where the two lines of a row are close, as Mail's are. A finger's rows keep
    /// theirs.
    var workspaceDetail: Font {
        guard PlatformTraits.isMac else { return detail }
        return font == .monospaced ? .subheadline.monospaced() : .subheadline
    }
}

/// A workspace's state at the start of its row, in the style chosen. Always the same width, so that names line up.
struct WorkspaceStatusIndicator: View {
    let status: AgentStatus
    let style: SidebarStatusStyle
    static let width: CGFloat = 16

    var body: some View {
        content
            .foregroundStyle(status.color.opacity(status == .unknown ? 0.5 : 1))
            .frame(width: Self.width, alignment: .leading)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var content: some View {
        switch style {
        case .dots:
            Image(systemName: status == .idle || status == .unknown ? "circle" : "circle.fill")
                .font(.system(size: status == .unknown ? 5 : 8, weight: .semibold))
        case .glyphs:
            Text(verbatim: Self.glyph(status)).font(.body.monospaced())
        case .icons:
            Image(systemName: Self.icon(status)).font(.callout).symbolRenderingMode(.hierarchical)
        }
    }

    /// herdr's own characters.
    static func glyph(_ status: AgentStatus) -> String {
        switch status {
        case .working, .blocked, .done: "●"
        case .idle: "○"
        case .unknown: "·"
        }
    }

    static func icon(_ status: AgentStatus) -> String {
        switch status {
        case .working: "ellipsis.circle.fill"
        case .blocked: "exclamationmark.circle.fill"
        case .done: "checkmark.circle.fill"
        case .idle: "circle"
        case .unknown: "minus.circle"
        }
    }
}

/// A machine's connection at the end of its line: a small green dot when it is up, else a mark and, if chosen, herdr's word for what
/// it is doing. The tooltip says more.
struct MachineStatusBadge: View {
    let machine: MachineSnapshot
    let look: SidebarLook

    private struct Mark {
        let symbol: String
        let glyph: String
        let word: String?
        let color: Color

        init(_ symbol: String, _ glyph: String, _ word: String?, _ color: Color) {
            self.symbol = symbol
            self.glyph = glyph
            self.word = word
            self.color = color
        }
    }

    private var mark: Mark {
        let half = "circle.lefthalf.filled"
        let reconnecting = L10n.text("sidebar.state.reconnecting")
        switch machine.connection {
        case .online where machine.refreshIsFailing: return Mark(half, "◐", reconnecting, .orange)
        case .online: return Mark("circle.fill", "●", nil, .green)
        case .connecting, .syncing: return Mark(half, "◐", L10n.text("sidebar.state.connecting"), .orange)
        case .backoff: return Mark(half, "◐", reconnecting, .orange)
        case .attention: return Mark("exclamationmark.circle.fill", "!", L10n.text("sidebar.state.attention"), .red)
        case .offline: return Mark("minus.circle", "·", L10n.text("sidebar.state.off"), .secondary)
        }
    }

    var body: some View {
        HStack(spacing: Spacing.small) {
            if look.connectionWords, let word = mark.word {
                Text(verbatim: word).font(look.detail).lineLimit(1)
            }
            if look.status == .glyphs {
                Text(verbatim: mark.glyph).font(.body.monospaced())
            } else {
                Image(systemName: mark.symbol).font(.system(size: mark.word == nil ? 7 : 11, weight: .semibold))
            }
        }
        .foregroundStyle(mark.color)
        .help(machine.stateLine)
        .accessibilityHidden(true)
    }
}

/// A machine, one line: its name in bold and its connection at the end. The chevron is a control of its own on iOS, with its own
/// name, so the row's label goes on the content only. A Mac's list draws a disclosure triangle.
struct MachineRow: View {
    let machine: MachineSnapshot
    let model: WorkspaceModel
    let look: SidebarLook
    let showsChevron: Bool

    private var isSelected: Bool { model.selection.route == .machine(machine.machine) }

    var body: some View {
        HStack(spacing: Spacing.small) {
            if showsChevron { chevron }
            HStack(spacing: Spacing.medium) {
                Text(verbatim: machine.name).font(look.body.weight(.semibold)).lineLimit(1)
                Spacer(minLength: Spacing.small)
                MachineStatusBadge(machine: machine, look: look)
            }
            .padding(.vertical, SidebarSpacing.machine)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: machine.name))
            .accessibilityValue(Text(verbatim: machine.stateLine))
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("machines.row.\(machine.name)")
            .nyaRecordsFrame("machines.row.\(machine.name)")
        }
        .nyaSidebarRow(AppRoute.machine(machine.machine), isSelected: isSelected) {
            model.open(machine: machine.machine)
        }
        .contextMenu { MachineMenuItems(machine: machine, model: model) }
    }

    /// Narrow, so that the rows under it are not pushed far in, with a finger's room around it all the same.
    nonisolated static let chevronWidth: CGFloat = 20

    private var chevron: some View {
        Button {
            withAnimation(.snappy) { model.toggleExpanded(machine.machine) }
        } label: {
            Image(systemName: model.isExpanded(machine.machine) ? "chevron.down" : "chevron.right")
                .font(Typeface.caption.weight(.semibold))
                .frame(width: Self.chevronWidth, height: 32)
                .contentShape(Rectangle().inset(by: -12))
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text(verbatim: model.isExpanded(machine.machine)
            ? L10n.text("sidebar.collapse") : L10n.text("sidebar.expand")))
        .accessibilityIdentifier("machines.toggle.\(machine.name)")
    }
}

/// The same room above and below every row, whatever its lines, so that a one-line row and a two-line one sit evenly. A Mac's source
/// list already puts 4 points above and below each row, and a workspace's two lines sit closer there: 41 points a row was too tall.
enum SidebarSpacing {
    static let machine: CGFloat = 1
    static let workspace: CGFloat = PlatformTraits.isMac ? 0 : 1
    /// Between a workspace's name and its second line.
    static let workspaceLines: CGFloat = PlatformTraits.isMac ? -2 : 0
}

/// A workspace: its state and name, semibold while it is the one shown, and the chosen second line under the name, in the accent
/// colour while shown.
struct WorkspaceRow: View {
    let workspace: Workspace
    let machine: MachineSnapshot
    let model: WorkspaceModel
    let line: WorkspaceDetailLine
    let look: SidebarLook

    private var isShown: Bool {
        guard let position = model.position else { return false }
        return position.machine.machine == machine.machine && position.workspace?.id == workspace.id
    }

    var body: some View {
        let detail = model.detail(line, of: workspace, on: machine)
        VStack(alignment: .leading, spacing: SidebarSpacing.workspaceLines) {
            HStack(spacing: 0) {
                WorkspaceStatusIndicator(status: workspace.agentStatus, style: look.status)
                Text(verbatim: workspace.label)
                    .font(look.body.weight(isShown ? .semibold : .regular))
                    .lineLimit(1)
            }
            if let detail {
                Text(verbatim: detail)
                    .font(look.workspaceDetail)
                    .foregroundStyle(isShown ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.leading, WorkspaceStatusIndicator.width)
            }
        }
        .padding(.vertical, SidebarSpacing.workspace)
        .padding(.leading, SidebarIndent.child)
        .opacity(machine.isStale ? 0.55 : 1)
        .nyaSidebarRow(AppRoute.workspace(machine.machine, workspace.id), isSelected: isShown) {
            model.open(workspace: workspace.id, on: machine.machine)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: workspace.label))
        .accessibilityValue(Text(verbatim: [workspace.agentStatus.title, detail, machine.name].compactMap { $0 }
            .joined(separator: ", ")))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("workspaces.row.\(workspace.label)")
        .nyaRecordsFrame("sidebar.workspace.\(workspace.label)")
        .contextMenu { WorkspaceMenuItems(workspace: workspace, machine: machine, model: model) }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            DestructiveSwipeButton(L10n.text("action.close"), identifier: "workspaces.swipe.close") {
                model.requestClose(.workspace(workspace, on: machine))
            }
            .disabled(!machine.acceptsCommands)
            Button(L10n.text("action.rename")) { model.beginRename(workspace, on: machine.machine) }
                .disabled(!machine.acceptsCommands)
                .accessibilityIdentifier("workspaces.swipe.rename")
        }
    }
}

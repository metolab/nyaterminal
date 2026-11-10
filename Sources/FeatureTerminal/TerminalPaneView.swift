import DesignSystem
import Domain
import SwiftUI
import TerminalBackend

/// A pane's terminal, for `PaneSurfaceBuilder`: the surface, and on top of it what it has to say.
public struct TerminalPaneView: View {
    private let hub: TerminalHub
    private let context: TerminalPaneContext
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme

    public init(hub: TerminalHub, context: TerminalPaneContext) {
        self.hub = hub
        self.context = context
    }

    public var body: some View {
        let session = hub.session(for: context.key)
        ZStack(alignment: .top) {
            PlatformViewHost(view: session.surfaceView(named: context.pane.id.rawValue), hold: hub.heightHold)
                .accessibilityIdentifier("terminal.surface.\(context.pane.id.rawValue)")
            TerminalStatusOverlay(session: session) { hub.reattach(context.key) }
            TerminalAttachmentOverlay(session: session)
            TerminalScrollIndicator(session: session)
            TerminalMouseNoticeView(gate: session.mouse)
            TerminalDebugText(session: session, pane: context.pane.id)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("pane.surface.\(context.pane.id.rawValue)")
        .onAppear {
            hub.openURL = { openURL($0) }
            hub.setDark(colorScheme == .dark)
            hub.paneAppeared(context)
            if context.isSelected { session.focus() }
        }
        .onDisappear { hub.paneDisappeared(context.key) }
        .onChange(of: context) { _, new in hub.contextChanged(new) }
        .onChange(of: colorScheme) { _, scheme in hub.setDark(scheme == .dark) }
        .onChange(of: context.isSelected) { _, selected in
            if selected { session.focus() }
        }
        // Another pane in the same place is another view: it appears, and this one disappears, so that the hub counts both.
        .id(context.key)
    }
}

/// Says what is going on when the screen is not simply live. It lies over the last frame without hiding it, since the last
/// frame is often what someone wants to read.
struct TerminalStatusOverlay: View {
    let session: TerminalPaneSession
    let reattach: () -> Void

    var body: some View {
        if let notice = TerminalNotice(status: session.status, droppedInput: session.droppedInput) {
            HStack(spacing: Spacing.small) {
                if notice.isWorking { ProgressView().controlSize(.small) }
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: notice.title).font(Typeface.caption.bold())
                    if let detail = notice.detail {
                        Text(verbatim: detail).font(Typeface.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("terminal.status.\(notice.identifier)")
                if let action = notice.action {
                    Button(action, action: reattach)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .accessibilityIdentifier("terminal.reattach")
                }
            }
            .padding(.horizontal, Spacing.medium)
            .padding(.vertical, Spacing.small)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Radius.small))
            .padding(Spacing.small)
        }
    }
}

/// The words for a status. Separate from the view, so that a test can hold every state to having some.
struct TerminalNotice: Equatable {
    let identifier: String
    let title: String
    var detail: String?
    var action: String?
    var isWorking = false

    init?(status: TerminalPaneStatus, droppedInput: Bool = false) {
        guard let notice = Self.saying(status) ?? Self.asking(status) else {
            guard droppedInput else { return nil }
            self.init(identifier: "dropped", title: L10n.text("status.dropped"))
            return
        }
        self = notice
    }

    /// What needs nothing from anyone.
    private static func saying(_ status: TerminalPaneStatus) -> TerminalNotice? {
        switch status {
        case .connecting:
            return TerminalNotice(identifier: "connecting", title: L10n.text("status.connecting"), isWorking: true)
        case .offline:
            return TerminalNotice(
                identifier: "offline", title: L10n.text("status.offline"), detail: L10n.text("status.offline.detail")
            )
        case .reconnecting(let attempt):
            let text = String(attempt)
            return TerminalNotice(
                identifier: "reconnecting", title: L10n.text("status.reconnecting \(text)"), isWorking: true
            )
        case .serverStopped:
            return TerminalNotice(
                identifier: "serverStopped", title: L10n.text("status.serverStopped"),
                detail: L10n.text("status.serverStopped.detail")
            )
        case .paneClosed:
            return TerminalNotice(identifier: "paneClosed", title: L10n.text("status.paneClosed"))
        case .processExited:
            return TerminalNotice(identifier: "processExited", title: L10n.text("status.processExited"))
        default:
            return nil
        }
    }

    /// What waits for a person.
    private static func asking(_ status: TerminalPaneStatus) -> TerminalNotice? {
        switch status {
        case .waitingForSlot:
            return TerminalNotice(
                identifier: "waitingForSlot", title: L10n.text("status.waitingForSlot"),
                detail: L10n.text("status.waitingForSlot.detail"), action: L10n.text("action.attachHere")
            )
        case .takenOver:
            return TerminalNotice(
                identifier: "takenOver", title: L10n.text("status.takenOver"),
                detail: L10n.text("status.takenOver.detail"), action: L10n.text("action.takeBack")
            )
        case .failed(let reason):
            return TerminalNotice(
                identifier: "failed", title: L10n.text("status.failed"), detail: reason,
                action: L10n.text("action.reattach")
            )
        default:
            return nil
        }
    }

    private init(
        identifier: String, title: String, detail: String? = nil, action: String? = nil, isWorking: Bool = false
    ) {
        self.identifier = identifier
        self.title = title
        self.detail = detail
        self.action = action
        self.isWorking = isWorking
    }
}

/// Where the server's scrollback is, and the way back to the end. Only there when scrolled up: position comes from the
/// server, since frames say nothing about it.
struct TerminalScrollIndicator: View {
    let session: TerminalPaneSession

    var body: some View {
        if let scroll = session.scroll, scroll.offsetFromBottom > 0 {
            let lines = String(scroll.offsetFromBottom)
            Button {
                session.jumpToBottom()
            } label: {
                Label {
                    Text(verbatim: L10n.text("scroll.linesBelow \(lines)"))
                } icon: {
                    Image(systemName: "arrow.down.to.line")
                }
                .font(Typeface.caption)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(L10n.text("scroll.jumpToBottom"))
            .accessibilityIdentifier("terminal.scroll.indicator")
            .accessibilityValue(Text(verbatim: lines))
            .padding(Spacing.small)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        }
    }
}

/// A click that could not reach the application, said where it happened, and gone by itself. Pressing it dismisses it.
struct TerminalMouseNoticeView: View {
    let gate: TerminalMouseGate

    var body: some View {
        if let notice = gate.notice {
            Button {
                gate.dismiss()
            } label: {
                Label {
                    Text(verbatim: L10n.text("mouse.unavailable \(notice.serverVersion) \(notice.minimumVersion)"))
                        .multilineTextAlignment(.leading)
                } icon: {
                    Image(systemName: "cursorarrow.slash")
                }
                .font(Typeface.caption)
                .padding(.horizontal, Spacing.medium)
                .padding(.vertical, Spacing.small)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Radius.small))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("terminal.mouseUnavailable")
            .padding(Spacing.small)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        }
    }
}

/// In Debug builds, what the screen says, where a UI test can read it. A Metal view has no text of its own to look at.
struct TerminalDebugText: View {
    let session: TerminalPaneSession
    let pane: PaneID
    #if DEBUG
    @State private var text = ""
    @State private var place = ""
    #endif

    var body: some View {
        #if DEBUG
        Color.clear
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityIdentifier("terminal.text.\(pane.rawValue)")
            .accessibilityLabel(Text(verbatim: "\(statusLine) \(place)"))
            .accessibilityValue(Text(verbatim: text))
            .task {
                while !Task.isCancelled {
                    text = session.viewportText() ?? ""
                    place = surfacePlace
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
        #else
        EmptyView()
        #endif
    }

    #if DEBUG
    private var statusLine: String {
        let grid = session.currentGrid.map { "\($0.columns)x\($0.rows)" } ?? "none"
        return "\(session.status) grid=\(grid) scroll=\(session.scroll?.offsetFromBottom ?? 0)"
    }

    /// Where the surface sits in its container, top and height, and the container's height: a held one is taller than its room,
    /// with its bottom at the room's, which is what a person sees of it.
    private var surfacePlace: String {
        guard session.hasRenderer else { return "" }
        let view = session.ensureRenderer().platformView
        let room = view.superview?.bounds.height ?? 0
        return "place=\(Int(view.frame.minY.rounded())),\(Int(view.frame.height.rounded())),\(Int(room.rounded()))"
    }
    #endif
}

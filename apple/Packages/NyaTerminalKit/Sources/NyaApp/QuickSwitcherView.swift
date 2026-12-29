import NyaCore
import SwiftUI

#if canImport(AppKit)
import AppKit
#endif

public struct QuickSwitcherItem: Identifiable {
    public enum Kind {
        case window(node: CoreNodeInfo, window: CoreWindowInfo)
        case agentSession(node: CoreNodeInfo, session: CoreAgentSessionInfo)
        case newWindowOnNode(node: CoreNodeInfo)
        case newAgentSessionOnNode(node: CoreNodeInfo)
        case action(id: String)
    }

    public let id: String
    public let title: String
    public let subtitle: String
    public let icon: String
    public let tint: Color
    public let badge: String?
    public let kind: Kind
}

public struct QuickSwitcherView: View {
    @Bindable var store: FleetStore
    let onOpenSettings: () -> Void
    let onCreateWindow: ((String) -> Void)?
    let onCreateAgentSession: ((String) -> Void)?
    let onDismiss: () -> Void

    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @State private var items: [QuickSwitcherItem] = []
    @FocusState private var searchFocused: Bool
    #if canImport(AppKit)
    @State private var keyMonitor: Any?
    @State private var hostWindow: NSWindow?
    #endif

    public init(
        store: FleetStore,
        onOpenSettings: @escaping () -> Void,
        onCreateWindow: ((String) -> Void)? = nil,
        onCreateAgentSession: ((String) -> Void)? = nil,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.onOpenSettings = onOpenSettings
        self.onCreateWindow = onCreateWindow
        self.onCreateAgentSession = onCreateAgentSession
        self.onDismiss = onDismiss
    }

    private func rebuildItems() {
        items = Self.buildItems(store: store, query: query)
    }

    public static func buildItems(store: FleetStore, query: String) -> [QuickSwitcherItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var results: [QuickSwitcherItem] = []

        // 1. Native Agent Sessions & Terminal Windows across all host nodes
        for node in store.orderedHostNodes() {
            for session in store.orderedAgentSessions(for: node) {
                let title = agentSessionDisplayTitle(session)
                let subtitleParts = [
                    node.displayName,
                    session.providerKind.displayName,
                    session.currentModel,
                    compactDisplayPath(session.cwd),
                ].compactMap { value -> String? in
                    guard let value, !value.isEmpty else { return nil }
                    return value
                }
                let subtitle = subtitleParts.joined(separator: " · ")

                if !q.isEmpty {
                    let hay = "\(title) \(subtitle) \(session.provider) \(session.agent.summary ?? "") agent native".lowercased()
                    if !hay.contains(q) { continue }
                }

                let badge: String? = if session.pendingInteractions > 0 {
                    "Action (\(session.pendingInteractions))"
                } else {
                    switch session.agent.status {
                    case "error": "Error"
                    case "working":
                        session.activeSubagents > 0 ? "Working · \(session.activeSubagents)" : "Working"
                    case "waiting": "Waiting"
                    case "done" where session.agent.unread: "Done"
                    default:
                        session.activeSubagents > 0 ? "\(session.activeSubagents) subagents" : "Agent"
                    }
                }
                let dotState = sidebarDotState(for: session)
                let tint: Color = dotState == .idle ? .accentColor : sidebarDotColor(for: dotState)
                results.append(
                    QuickSwitcherItem(
                        id: "agent:\(node.nodeId):\(session.sessionId)",
                        title: title,
                        subtitle: subtitle,
                        icon: session.providerKind.systemImage,
                        tint: tint,
                        badge: badge,
                        kind: .agentSession(node: node, session: session)
                    )
                )
            }

            let orderedWins: [CoreWindowInfo] = store.sidebarDirectoryEntries(for: node).flatMap { entry in
                switch entry {
                case .single(let w): return [w]
                case .directoryGroup(_, _, _, let ws): return ws
                }
            }
            for win in orderedWins {
                let dirName = directoryDisplayName(for: win)
                let convOrTerm = sidebarConversationOrTerminalTitle(for: win)
                let branch = sidebarBranch(for: win)
                let title = (convOrTerm != dirName) ? "\(dirName) — \(convOrTerm)" : dirName
                let subtitleParts = [
                    node.displayName,
                    branch,
                    compactDisplayPath(win.cwd) ?? win.foregroundProcess,
                ].compactMap { $0 }
                let subtitle = subtitleParts.joined(separator: " · ")

                if !q.isEmpty {
                    let hay = "\(title) \(win.title) \(subtitle) \(win.foregroundProcess ?? "")".lowercased()
                    if !hay.contains(q) { continue }
                }

                let badge: String? = switch win.agent.status {
                case "error": "Error"
                case "working":
                    win.agent.progress.map { "Working \($0)%" } ?? "Working"
                case "waiting":
                    switch win.agent.blockedKind {
                    case "permission": "Permission"
                    case "question": "Question"
                    case "auth": "Auth"
                    default: "Waiting"
                    }
                case "done" where win.agent.unread: "Done"
                default:
                    win.progressPercent.map { "\($0)%" }
                }
                let dotState = sidebarDotState(for: win)
                let tint: Color = dotState == .idle ? .secondary : sidebarDotColor(for: dotState)
                results.append(
                    QuickSwitcherItem(
                        id: "win:\(node.nodeId):\(win.windowId)",
                        title: title,
                        subtitle: subtitle,
                        icon: win.labels[LabelKey.pinned] == "true" ? "pin.fill" : "terminal",
                        tint: tint,
                        badge: badge,
                        kind: .window(node: node, window: win)
                    )
                )
            }
        }

        // 2. Online hosts → Quick New Window & New Native Agent
        for node in store.orderedHostNodes() where node.connected {
            let winTitle = "New Window on \(node.displayName)"
            let winSubtitle = "Terminal (TUI)"
            if q.isEmpty || winTitle.lowercased().contains(q) || node.displayName.lowercased().contains(q) || "terminal tui".contains(q) {
                results.append(
                    QuickSwitcherItem(
                        id: "new:\(node.nodeId)",
                        title: winTitle,
                        subtitle: winSubtitle,
                        icon: "plus.rectangle.on.rectangle",
                        tint: .secondary,
                        badge: nil,
                        kind: .newWindowOnNode(node: node)
                    )
                )
            }

            let agentTitle = "New Native Agent on \(node.displayName)…"
            let agentSubtitle = "Structured Native Agent session"
            if q.isEmpty
                || agentTitle.lowercased().contains(q)
                || agentSubtitle.lowercased().contains(q)
                || node.displayName.lowercased().contains(q)
            {
                results.append(
                    QuickSwitcherItem(
                        id: "new-agent:\(node.nodeId)",
                        title: agentTitle,
                        subtitle: agentSubtitle,
                        icon: "sparkles",
                        tint: .accentColor,
                        badge: nil,
                        kind: .newAgentSessionOnNode(node: node)
                    )
                )
            }
        }

        // 3. Built-in workspace actions
        #if os(macOS)
        let actions: [(String, String, String, String)] = [
            ("toggle_files", "Toggle Files Browser", "Show or hide right-hand remote file browser (⌥⌘F)", "folder"),
            ("toggle_sidebar", "Toggle Sidebar", "Show or hide machine and window sidebar (⌃⌘S)", "sidebar.left"),
            ("open_settings", "Open Settings", "Configure Relay, Passkey, Terminal font, and Workspace (⌘,)", "gearshape"),
        ]
        #else
        let actions: [(String, String, String, String)] = [
            ("toggle_files", "Browse Files", "Open remote file browser & previewer", "folder"),
            ("open_settings", "Open Settings", "Configure Relay, Passkey, Terminal font, and Workspace", "gearshape"),
        ]
        #endif

        for (id, title, subtitle, icon) in actions {
            if q.isEmpty || title.lowercased().contains(q) || subtitle.lowercased().contains(q) {
                results.append(
                    QuickSwitcherItem(
                        id: "act:\(id)",
                        title: title,
                        subtitle: subtitle,
                        icon: icon,
                        tint: .secondary,
                        badge: nil,
                        kind: .action(id: id)
                    )
                )
            }
        }

        return results
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Search input header
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.title3)
                TextField("Go anywhere — agents, windows, machines, actions…", text: $query)
                    .textFieldStyle(.plain)
                    #if os(macOS)
                    .font(.title3)
                    #else
                    .font(.body)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                    .focused($searchFocused)
                    .onSubmit { activateSelected() }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                #if !os(macOS)
                Button("Cancel", action: onDismiss)
                    .font(.callout)
                #endif
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)

            Divider()

            // Result rows
            if items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("No matches for \"\(query)\"")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                                #if os(macOS)
                                let isRowSelected = (idx == selectedIndex)
                                #else
                                let isRowSelected = false
                                #endif
                                row(item, selected: isRowSelected)
                                    .id(item.id)
                                    .onTapGesture {
                                        selectedIndex = idx
                                        activate(item)
                                    }
                            }
                        }
                        .padding(8)
                    }
                    #if !os(macOS)
                    .scrollDismissesKeyboard(.interactively)
                    #endif
                    .onChange(of: selectedIndex) { _, next in
                        if items.indices.contains(next) {
                            proxy.scrollTo(items[next].id, anchor: .center)
                        }
                    }
                }
            }

            #if os(macOS)
            Divider()

            // Key hint bar
            HStack(spacing: 14) {
                Label("Navigate", systemImage: "arrow.up.arrow.down")
                Label("Select", systemImage: "return")
                Label("Close", systemImage: "escape")
                Spacer()
                Text("\(items.count) items")
                    .monospacedDigit()
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.bar)
            #endif
        }
        #if os(macOS)
        .frame(width: 560, height: 420)
        .background(QuickSwitcherWindowObserver { win in
            if hostWindow !== win {
                hostWindow = win
            }
        })
        #endif
        .onAppear {
            selectedIndex = 0
            rebuildItems()
            searchFocused = true
            #if canImport(AppKit)
            installKeyMonitor()
            #endif
        }
        .onDisappear {
            #if canImport(AppKit)
            removeKeyMonitor()
            hostWindow = nil
            #endif
        }
        .onChange(of: query) { _, _ in
            selectedIndex = 0
            rebuildItems()
        }
        .onChange(of: store.nodes) { _, _ in
            rebuildItems()
        }
        .onChange(of: items.count) { _, newCount in
            if newCount == 0 {
                selectedIndex = 0
            } else if selectedIndex >= newCount {
                selectedIndex = newCount - 1
            }
        }
    }

    #if canImport(AppKit)
    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Fail-closed: only intercept keys directed at the Quick Switcher's own attached key window,
            // and never hijack Escape / Arrow keys while any IME input client has active marked text.
            guard let keyWin = NSApp.keyWindow,
                  let expected = hostWindow,
                  keyWin === expected,
                  event.window === keyWin
            else { return event }
            if let inputClient = keyWin.firstResponder as? any NSTextInputClient,
               inputClient.hasMarkedText() {
                return event
            }
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard mods.isEmpty else { return event }
            switch event.keyCode {
            case 126: // Up arrow
                let count = items.count
                if count > 0 {
                    selectedIndex = (selectedIndex - 1 + count) % count
                }
                return nil
            case 125: // Down arrow
                let count = items.count
                if count > 0 {
                    selectedIndex = (selectedIndex + 1) % count
                }
                return nil
            case 53: // Escape
                onDismiss()
                return nil
            default:
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }
    #endif

    private func row(_ item: QuickSwitcherItem, selected: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: item.icon)
                .foregroundStyle(selected ? .white : item.tint)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(selected ? .white : .primary)
                    .lineLimit(1)
                Text(item.subtitle)
                    .font(.caption)
                    .foregroundStyle(selected ? .white.opacity(0.8) : .secondary)
                    .lineLimit(1)
            }
            Spacer()
            if let badge = item.badge {
                Text(badge)
                    .font(.caption2.monospaced())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        selected ? Color.white.opacity(0.22) : Color.secondary.opacity(0.14),
                        in: Capsule()
                    )
                    .foregroundStyle(selected ? .white : .secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(selected ? Color.accentColor : Color.clear)
        )
        .contentShape(Rectangle())
    }

    private func activateSelected() {
        guard items.indices.contains(selectedIndex) else { return }
        activate(items[selectedIndex])
    }

    private func activate(_ item: QuickSwitcherItem) {
        onDismiss()
        switch item.kind {
        case .window(let node, let win):
            store.selectWindow(WindowSelection(nodeId: node.nodeId, windowId: win.windowId))
        case .agentSession(let node, let session):
            store.selectAgentSession(AgentSessionSelection(nodeId: node.nodeId, sessionId: session.sessionId))
        case .newWindowOnNode(let node):
            if let onCreateWindow {
                onCreateWindow(node.nodeId)
            } else {
                Task { _ = try? await store.createWindow(on: node.nodeId) }
            }
        case .newAgentSessionOnNode(let node):
            if let onCreateAgentSession {
                #if os(macOS)
                onCreateAgentSession(node.nodeId)
                #else
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) {
                    onCreateAgentSession(node.nodeId)
                }
                #endif
            }
        case .action(let id):
            switch id {
            case "toggle_files":
                #if os(macOS)
                store.filesShown.toggle()
                #else
                // Allow Quick Switcher sheet dismissal to finish cleanly before presenting Files sheet.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) {
                    store.filesShown.toggle()
                }
                #endif
            case "toggle_sidebar":
                store.sidebarShown.toggle()
            case "open_settings":
                #if os(macOS)
                onOpenSettings()
                #else
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) {
                    onOpenSettings()
                }
                #endif
            default:
                break
            }
        }
    }
}

#if canImport(AppKit)
private final class QuickSwitcherWindowObserverNSView: NSView {
    var onWindow: ((NSWindow?) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindow?(window)
    }
}

private struct QuickSwitcherWindowObserver: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> QuickSwitcherWindowObserverNSView {
        let view = QuickSwitcherWindowObserverNSView(frame: .zero)
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: QuickSwitcherWindowObserverNSView, context: Context) {
        nsView.onWindow = onWindow
        if let win = nsView.window {
            onWindow(win)
        }
    }
}
#endif

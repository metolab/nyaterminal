import DesignSystem
import Domain
import MachineRuntime
import Navigation
import SwiftUI
import TerminalBackend

/// Says what state a connection is in and what can be done about it. Everything that shows a machine has this
/// at its top. It is empty for a healthy machine.
struct MachineStateNotice: View {
    let machine: MachineSnapshot
    let model: WorkspaceModel

    var body: some View {
        switch machine.connection {
        case .online:
            if machine.refreshIsFailing {
                InlineNotice(severity: .warning, title: L10n.text("stale.refreshing"))
                    .accessibilityIdentifier("machine.stale")
            }
        case .offline:
            InlineNotice(
                severity: .info, title: L10n.text("state.offline"), message: L10n.text("state.offline.detail")
            ) {
                settingsButton
            }
            .accessibilityIdentifier("machine.offline")
        case .connecting, .syncing:
            HStack(spacing: Spacing.medium) {
                ProgressView().controlSize(.small)
                Text(verbatim: machine.stateLine).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("machine.connecting")
        case .backoff(let info):
            backoff(info)
        case .attention(let failure):
            attention(failure)
        }
    }

    private var lastSeen: String? {
        guard machine.isStale, let date = machine.lastSynced else { return nil }
        let when = date.formatted(date: .omitted, time: .standard)
        return L10n.text("stale.lastSeen \(when)")
    }

    private func backoff(_ info: BackoffInfo) -> some View {
        let text = MachineFailureText(info.failure)
        let message = joined(text.advice, text.detail, lastSeen)
        return InlineNotice(severity: .warning, title: text.summary, message: message) {
            // On one line where they fit, else one under the other: a phone squeezed them into broken words.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.medium) { backoffActions(info) }
                VStack(alignment: .leading, spacing: Spacing.medium) { backoffActions(info) }
            }
        }
        .accessibilityIdentifier("machine.backoff")
    }

    @ViewBuilder private func backoffActions(_ info: BackoffInfo) -> some View {
        Button(L10n.text("action.retryNow")) { model.retry(machine.machine) }
            .fixedSize()
            .accessibilityIdentifier("machine.retry")
        if info.failure == .serverNotRunning {
            Button(L10n.text("action.startServer")) { Task { await model.startServer(machine.machine) } }
                .fixedSize()
                .accessibilityIdentifier("machine.startServer")
        }
        Text(info.retryAt, style: .timer)
            .font(Typeface.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .fixedSize()
    }

    private func attention(_ failure: MachineFailure) -> some View {
        let text = MachineFailureText(failure)
        let message = joined(text.advice, text.detail, lastSeen)
        return InlineNotice(severity: .failure, title: text.summary, message: message) {
            HStack(spacing: Spacing.medium) {
                Button(L10n.text("action.retry")) { model.retry(machine.machine) }
                    .accessibilityIdentifier("machine.retry")
                settingsButton
            }
        }
        .accessibilityIdentifier("machine.attention")
    }

    private var settingsButton: some View {
        Button(L10n.text("action.hostSettings")) { model.openHostSettings(machine.machine) }
            .accessibilityIdentifier("machine.settings")
    }

    private func joined(_ parts: String?...) -> String? {
        let present = parts.compactMap { $0 }
        return present.isEmpty ? nil : present.joined(separator: "\n")
    }
}

/// One machine: its connection, workspaces and agents.
struct MachineDetailView: View {
    let machine: MachineSnapshot
    let model: WorkspaceModel

    var body: some View {
        Form {
            Section { stateRows }
            // iOS: one action per row, as a settings page has them. Side by side they were squeezed into each other on a phone.
            if !PlatformTraits.isMac {
                Section { actionButtons }
            }
            workspacesSection
            agentsSection
        }
        .nyaForm()
        .navigationTitle(machine.name)
        .nyaDetailTitle()
        // A Mac's window has no toolbar: these are in the page's row of actions there.
        .toolbar {
            if !PlatformTraits.isMac {
                ToolbarItem {
                    Button {
                        model.beginCreateWorkspace(on: machine.machine)
                    } label: {
                        Label { Text(verbatim: L10n.text("action.newWorkspace")) } icon: { Image(systemName: "plus") }
                    }
                    .disabled(!machine.acceptsCommands)
                    .accessibilityIdentifier("machine.newWorkspace")
                }
                ToolbarItem {
                    FilesToggleButton(selection: model.selection)
                }
            }
        }
        .accessibilityIdentifier("machine.detail")
        .task(id: machine.onlineEpoch) {
            if machine.connection == .online { await model.refreshBinaryVersion(of: machine.machine) }
        }
    }

    @ViewBuilder private var stateRows: some View {
        MachineStateNotice(machine: machine, model: model)
        LabeledContent {
            Text(verbatim: machine.stateLine)
                .accessibilityIdentifier("machine.state")
                .accessibilityValue(Text(verbatim: machine.stateIdentifier))
        } label: {
            Text(verbatim: L10n.text("machine.connection"))
        }
        if let server = machine.server {
            LabeledContent {
                Text(verbatim: server.versionText).accessibilityIdentifier("machine.version")
            } label: {
                Text(verbatim: L10n.text("machine.version"))
            }
            mouseRow(server)
            if let installed = model.serverIsBehind(machine) { serverBehindNotice(installed, running: server) }
        }
        LabeledContent {
            Text(verbatim: machine.sessionName ?? L10n.text("machine.defaultSession"))
                .accessibilityIdentifier("machine.session")
        } label: {
            Text(verbatim: L10n.text("machine.session"))
        }
        // A Mac's window has no toolbar, so what the toolbar held on this page is here, in one row.
        if PlatformTraits.isMac {
            HStack(spacing: Spacing.large) {
                Button(L10n.text("action.newWorkspace")) { model.beginCreateWorkspace(on: machine.machine) }
                    .disabled(!machine.acceptsCommands)
                FilesToggleButton(selection: model.selection).labelStyle(.titleOnly)
                actionButtons
            }
            .buttonStyle(.borderless)
        }
    }

    @ViewBuilder private var actionButtons: some View {
        Button(L10n.text("action.reload")) { model.reload(machine.machine) }
            .accessibilityIdentifier("machine.reload")
        Button(L10n.text("action.restartServer")) { model.requestRestart(machine.machine) }
            .disabled(!machine.acceptsCommands)
            .accessibilityIdentifier("machine.restartServer")
        UpdateBackendButton(machine: machine, model: model)
        Button(L10n.text("action.hostSettings")) { model.openHostSettings(machine.machine) }
            .accessibilityIdentifier("machine.openSettings")
    }

    /// herdr was updated on the machine, and its server still runs the old one: what happened to the owner's Mac, whose mouse did not
    /// work for it.
    private func serverBehindNotice(_ installed: BackendVersion, running: BackendInfo) -> some View {
        let newer = installed.description
        let older = running.versionText
        return InlineNotice(
            severity: .warning, title: L10n.text("machine.serverBehind \(newer) \(older)"),
            message: L10n.text("machine.serverBehind.detail")
        ) {
            Button(L10n.text("action.restartServer")) { model.requestRestart(machine.machine) }
                .accessibilityIdentifier("machine.serverBehind.restart")
        }
        .accessibilityIdentifier("machine.serverBehind")
    }

    /// Whether a click in a terminal can reach a program here. A server without `terminal.mouse` ignores it, and the panes say so
    /// when it happens. This says it before.
    private func mouseRow(_ server: BackendInfo) -> some View {
        let minimum = server.terminalMouseMinimum?.description ?? ""
        let style = server.supportsTerminalMouse ? AnyShapeStyle(.secondary) : AnyShapeStyle(Palette.warning)
        return LabeledContent {
            Text(verbatim: server.supportsTerminalMouse
                ? L10n.text("machine.mouse.available") : L10n.text("machine.mouse.unavailable \(minimum)"))
                .foregroundStyle(style)
                .accessibilityIdentifier("machine.mouse")
        } label: {
            Text(verbatim: L10n.text("machine.mouse"))
        }
    }

    @ViewBuilder private var workspacesSection: some View {
        Section(L10n.text("machine.workspaces")) {
            if let session = machine.session {
                if session.workspaces.isEmpty {
                    emptyWorkspaces
                }
                ForEach(session.workspaces) { workspace in
                    workspaceButton(workspace)
                }
            } else {
                Text(verbatim: L10n.text("machine.noData"))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("machine.noData")
            }
        }
    }

    private var emptyWorkspaces: some View {
        VStack(alignment: .leading, spacing: Spacing.medium) {
            Text(verbatim: L10n.text("machine.noWorkspaces")).foregroundStyle(.secondary)
            Button(L10n.text("action.newWorkspace")) { model.beginCreateWorkspace(on: machine.machine) }
                .disabled(!machine.acceptsCommands)
                .accessibilityIdentifier("machine.empty.newWorkspace")
        }
        .accessibilityIdentifier("machine.noWorkspaces")
    }

    private func workspaceButton(_ workspace: Workspace) -> some View {
        Button {
            model.open(workspace: workspace.id, on: machine.machine)
        } label: {
            HStack(spacing: Spacing.medium) {
                Text(verbatim: workspace.label)
                Spacer(minLength: Spacing.small)
                AgentStatusGlyph(status: workspace.agentStatus)
                Image(systemName: "chevron.right").font(Typeface.caption).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(machine.isStale ? 0.55 : 1)
        .accessibilityValue(Text(verbatim: workspace.agentStatus.title))
        .accessibilityIdentifier("machine.workspace.\(workspace.label)")
        .contextMenu { WorkspaceMenuItems(workspace: workspace, machine: machine, model: model) }
    }

    @ViewBuilder private var agentsSection: some View {
        let agents = machine.session?.agents ?? []
        if !agents.isEmpty {
            Section(L10n.text("sidebar.agents")) {
                ForEach(agents) { agent in
                    Button {
                        model.open(pane: agent.paneID, on: machine.machine)
                    } label: {
                        TwoLineRow(title: agent.title ?? agent.name, subtitle: agent.status.title) {
                            AgentStatusGlyph(status: agent.status)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .opacity(machine.isStale ? 0.55 : 1)
                    .accessibilityIdentifier("machine.agent.\(agent.paneID.rawValue)")
                }
            }
        }
    }
}

/// `herdr update` on the machine, asked first, with a spinner while it runs. A machine whose binary was not found has nothing to update.
struct UpdateBackendButton: View {
    let machine: MachineSnapshot
    let model: WorkspaceModel

    var body: some View {
        let isUpdating = model.updatingBackend.contains(machine.machine)
        HStack(spacing: Spacing.small) {
            Button(L10n.text("action.updateHerdr")) { model.requestUpdate(machine.machine) }
                .disabled(isUpdating || machine.location?.binaryPath == nil)
                .accessibilityIdentifier("machine.updateHerdr")
            if isUpdating {
                ProgressView().controlSize(.small)
                Text(verbatim: L10n.text("machine.updating")).font(Typeface.caption).foregroundStyle(.secondary)
            }
        }
    }
}

import DesignSystem
import Domain
import HostCatalog
import Navigation
import SwiftUI

/// The machines in iOS's Settings list. Rows are tagged with their `AppRoute`.
public struct HostsSettingsSection: View {
    @Bindable private var model: HostsModel

    public init(model: HostsModel) {
        self.model = model
    }

    public var body: some View {
        Section {
            if case .failed(let error) = model.catalog.loadState {
                Text(verbatim: L10n.text("list.loadFailed"))
                    .foregroundStyle(Palette.failure)
                    .help(String(describing: error))
                    .accessibilityIdentifier("hosts.loadFailed")
            } else if model.catalog.hosts.isEmpty {
                Text(verbatim: L10n.text("list.empty"))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("hosts.empty")
            }
            ForEach(model.catalog.hosts) { host in
                HostRow(host: host, model: model)
                    .tag(AppRoute.host(host.id))
            }
            .onMove { source, destination in
                Task { try? await model.catalog.move(fromOffsets: source, toOffset: destination) }
            }
        } header: {
            SidebarHeader(title: L10n.text("list.title")) {
                SidebarAddButton(label: L10n.text("list.add"), identifier: "hosts.add") { model.beginAdd() }
            }
        }
    }
}

/// The hosts as rows and nothing else, for a list that brings its own add and remove buttons, as a Mac's Settings does.
public struct HostRows: View {
    private let model: HostsModel

    public init(model: HostsModel) {
        self.model = model
    }

    public var body: some View {
        ForEach(model.catalog.hosts) { host in
            HostRow(host: host, model: model).tag(AppRoute.host(host.id))
        }
        .onMove { source, destination in
            Task { try? await model.catalog.move(fromOffsets: source, toOffset: destination) }
        }
    }
}

struct HostRow: View {
    let host: Domain.Host
    let model: HostsModel

    private var statusColor: Color {
        switch model.lastOutcome(for: host.id) {
        case .passed: Palette.success
        case .failed: Palette.failure
        case .running: Palette.warning
        case .idle, nil: Palette.inactive.opacity(0.4)
        }
    }

    private var statusText: String {
        switch model.lastOutcome(for: host.id) {
        case .passed: L10n.text("row.status.passed")
        case .failed: L10n.text("row.status.failed")
        case .running: L10n.text("row.status.running")
        case .idle, nil: L10n.text("row.status.untested")
        }
    }

    var body: some View {
        let subtitle = host.isLocal ? host.connectionSummary : "\(host.connectionSummary) · SSH"
        return TwoLineRow(title: host.name, subtitle: subtitle) {
            if !host.enabled { Tag(L10n.text("row.disabled")) }
            if model.isKeyMissing(host) { Tag(L10n.text("row.keyMissing")) }
            StatusDot(color: statusColor)
        }
        .opacity(host.enabled ? 1 : 0.6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: host.name))
        .accessibilityValue(Text(verbatim: "\(host.connectionSummary), \(statusText)"))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("hosts.row.\(host.name)")
        .contextMenu {
            Button(L10n.text("action.edit")) { model.beginEdit(host) }
                .accessibilityIdentifier("hosts.menu.edit")
            Button(L10n.text("action.test")) { model.startTest(host) }
                .accessibilityIdentifier("hosts.menu.test")
            Divider()
            Button(L10n.text("action.delete"), role: .destructive) { model.requestDelete(host) }
                .accessibilityIdentifier("hosts.menu.delete")
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            DestructiveSwipeButton(L10n.text("action.delete"), identifier: "hosts.swipe.delete") {
                model.requestDelete(host)
            }
        }
    }
}

public extension View {
    /// The sheets and dialogs of the hosts feature, for attaching at the root of a window. Each shows in the window it was started
    /// from: two windows with the same sheet would both present it.
    func hostsPresentations(model: HostsModel, on surface: HostsSurface) -> some View {
        modifier(HostsPresentations(model: model, surface: surface))
    }
}

struct HostsPresentations: ViewModifier {
    @Bindable var model: HostsModel
    let surface: HostsSurface

    private var isHere: Bool { model.formSurface == surface }

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { isHere ? model.form : nil }, set: { model.form = $0 })) { form in
                HostFormView(model: form)
            }
            .confirmationDialog(
                deletionTitle,
                isPresented: Binding(
                    get: { surface == .settings && model.pendingDeletion != nil },
                    set: { if !$0 { model.pendingDeletion = nil } }
                ),
                titleVisibility: .visible,
                presenting: model.pendingDeletion
            ) { host in
                Button(L10n.text("action.delete"), role: .destructive) {
                    Task { await model.delete(host) }
                }
                .accessibilityIdentifier("hosts.delete.confirm")
                Button(L10n.text("common.cancel"), role: .cancel) { model.pendingDeletion = nil }
                    .accessibilityIdentifier("hosts.delete.cancel")
            } message: { _ in
                Text(verbatim: L10n.text("delete.message"))
            }
            .alert(item: Binding(get: { isHere ? model.alert : nil }, set: { model.alert = $0 })) { alert in
                Alert(title: Text(verbatim: alert.title), message: Text(verbatim: alert.message))
            }
    }

    private var deletionTitle: String {
        let name = model.pendingDeletion?.name ?? ""
        return L10n.text("delete.title \(name)")
    }
}

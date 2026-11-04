import DesignSystem
import Domain
import HostCatalog
import Navigation
import SwiftUI

/// Settings › Machines: every machine, each a link to its own page, and the button that adds one. The page it links to is pushed
/// onto Settings' detail column, whose path is Settings' selection.
public struct HostsSettingsPage: View {
    @Bindable private var model: HostsModel

    public init(model: HostsModel) {
        self.model = model
    }

    public var body: some View {
        // A grouped form on both: System Settings' list of things on a Mac, cards of rows on iOS.
        Form {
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
                    NavigationLink(value: AppRoute.host(host.id)) {
                        HostRow(host: host, model: model)
                    }
                    .modifier(HostRowActions(host: host, model: model))
                    // A Mac's: the link takes the press a list's own move needs.
                    .nyaReorderRow(host.id, in: model.catalog.hosts.map(\.id)) { source, destination in
                        Task { try? await model.catalog.move(fromOffsets: source, toOffset: destination) }
                    }
                    .nyaRecordsFrame("hosts.row.\(host.name)")
                }
                .onMove(perform: PlatformTraits.isMac ? nil : { source, destination in
                    Task { try? await model.catalog.move(fromOffsets: source, toOffset: destination) }
                })
            } footer: {
                // A Mac's Settings window keeps its toolbar for the title: an item there made the toolbar taller on this page
                // alone, so the sidebar moved from page to page, and squeezed the plus. Under the list, as System Settings has it.
                if PlatformTraits.isMac {
                    HStack {
                        Spacer()
                        Button(L10n.text("list.add.mac")) { model.beginAdd() }
                            .accessibilityIdentifier("hosts.add")
                            .nyaRecordsFrame("hosts.add")
                    }
                }
            }
        }
        .nyaReorderContainer()
        .nyaForm()
        .accessibilityIdentifier("hosts.list")
        .navigationTitle(L10n.text("list.title"))
        .nyaDetailTitle()
        .toolbar {
            if !PlatformTraits.isMac {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        model.beginAdd()
                    } label: {
                        Label { Text(verbatim: L10n.text("list.add")) } icon: { Image(systemName: "plus") }
                    }
                    .help(L10n.text("list.add"))
                    .accessibilityIdentifier("hosts.add")
                }
            }
        }
        .navigationDestination(for: AppRoute.self) { route in
            if case .host(let id) = route, let host = model.catalog.host(id: id) {
                HostDetailView(model: model, host: host).id(host.id)
            }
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
            if !host.syncsToCloud, !host.isLocal { Tag(L10n.text("row.deviceOnly")) }
            if model.isKeyMissing(host) { Tag(L10n.text("row.keyMissing")) }
            StatusDot(color: statusColor)
        }
        .opacity(host.enabled ? 1 : 0.6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: host.name))
        .accessibilityValue(Text(verbatim: "\(host.connectionSummary), \(statusText)"))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("hosts.row.\(host.name)")
    }
}

/// A machine's row's menu and swipe, on the row itself: inside a link they would be on its label, where a swipe does nothing.
struct HostRowActions: ViewModifier {
    let host: Domain.Host
    let model: HostsModel

    func body(content: Content) -> some View {
        content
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

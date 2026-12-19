import NyaCore
import NyaTerminalUI
import SwiftUI
import UserNotifications

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

public enum SettingsSection: String, CaseIterable, Identifiable, Hashable {
    case relay
    case terminal
    case sidebar
    case notifications
    case about

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .relay: return "Relay & Nodes"
        case .terminal: return "Terminal"
        case .sidebar: return "Files & Workspace"
        case .notifications: return "Notifications"
        case .about: return "About"
        }
    }

    public var icon: String {
        switch self {
        case .relay: return "network"
        case .terminal: return "terminal.fill"
        case .sidebar: return "sidebar.left"
        case .notifications: return "bell.badge.fill"
        case .about: return "info.circle.fill"
        }
    }

    public var tileColor: Color {
        switch self {
        case .relay: return .blue
        case .terminal: return Color(red: 0.16, green: 0.18, blue: 0.23)
        case .sidebar: return .indigo
        case .notifications: return .red
        case .about: return .gray
        }
    }
}

/// Dedicated System Settings-style window view (`760×580`) on macOS, and a
/// native `NavigationStack` drill-down settings sheet on iOS/iPadOS.
public struct SettingsWindowView: View {
    @Bindable var store: FleetStore
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss

    #if os(macOS)
    @State private var section: SettingsSection?
    #else
    @State private var path: [SettingsSection]
    #endif
    @State private var deviceName: String = {
        #if os(macOS)
        return FleetStore.localMachineDisplayName
        #else
        return UIDevice.current.name
        #endif
    }()
    @State private var enrollBusy: Bool = false
    @State private var enrollError: String?
    @State private var upgradeBusy: Bool = false
    @State private var upgradeMessage: String?
    @State private var testNotificationSent: Bool = false
    @State private var copiedAddCommand: Bool = false
    @State private var systemMonoFonts: [String] = []
    @State private var useCustomFontField: Bool = false
    @State private var useCustomCJKField: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    public init(store: FleetStore, initialSection: SettingsSection? = nil) {
        self.store = store
        #if os(macOS)
        self._section = State(initialValue: initialSection ?? .relay)
        #else
        self._path = State(initialValue: initialSection.map { [$0] } ?? [])
        #endif
    }

    public var body: some View {
        settingsContainer
            .task {
                BundledFonts.register()
                let bundledSet = Set(TerminalFontPreset.allCases.map(\.family))
                let scanned = await BundledFonts.loadSystemMonospaceFamilies(excluding: bundledSet)
                systemMonoFonts = scanned
                let knownPrimary = bundledSet.union(scanned)
                useCustomFontField = !knownPrimary.contains(store.preferences.fontFamily)
                let knownCJK = Set(TerminalCJKFontPreset.allCases.map(\.family))
                useCustomCJKField = !knownCJK.contains(store.preferences.cjkFontFamily)
                #if os(macOS)
                store.refreshLocalDaemonStatus()
                #endif
                store.refreshRelayVersionInfo()
            }
    }

    @ViewBuilder
    private var settingsContainer: some View {
        #if os(macOS)
        NavigationSplitView {
            List(SettingsSection.allCases, selection: $section) { item in
                sectionRowLabel(item)
                    .padding(.vertical, 2)
                    .tag(item)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 200, ideal: 215, max: 240)
        } detail: {
            let activeSection = section ?? .relay
            sectionDetailView(for: activeSection)
                .navigationTitle(activeSection.title)
        }
        .frame(minWidth: 700, minHeight: 500)
        #else
        NavigationStack(path: $path) {
            List(SettingsSection.allCases) { item in
                NavigationLink(value: item) {
                    HStack(spacing: 10) {
                        sectionRowLabel(item)
                        Spacer()
                        if item == .relay {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(store.relayConnected ? Color.green : Color.orange)
                                    .frame(width: 8, height: 8)
                                Text(store.relayConnected ? "Connected" : "Offline")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .navigationDestination(for: SettingsSection.self) { activeSection in
                sectionDetailView(for: activeSection)
                    .navigationTitle(activeSection.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { dismiss() }
                        }
                    }
            }
        }
        #endif
    }

    private func sectionRowLabel(_ item: SettingsSection) -> some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(item.tileColor.gradient)
                    .frame(width: 24, height: 24)
                Image(systemName: item.icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
            }
            Text(item.title)
                .font(.body)
        }
    }

    private func sectionDetailView(for activeSection: SettingsSection) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                switch activeSection {
                case .relay:
                    relayAndNodesPane
                case .terminal:
                    terminalPane
                case .sidebar:
                    sidebarPane
                case .notifications:
                    notificationsPane
                case .about:
                    aboutPane
                }
            }
            #if os(macOS)
            .padding(24)
            #else
            .padding(16)
            #endif
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        .background(Color(uiColor: .systemGroupedBackground))
        #endif
    }

    // MARK: - Relay & Nodes

    private var relayAdminURL: URL? {
        let trimmed = store.relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(string: trimmed)
    }

    private var upgradeRemoteCommand: String {
        let base = store.relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlArg = (base.isEmpty ? "https://your-relay:8443" : base).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let curlFlags = store.allowInsecureTLS ? "-fsSLk" : "-fsSL"
        return "curl \(curlFlags) \(urlArg)/install.sh | sh -s -- --upgrade"
    }

    private var relayAndNodesPane: some View {
        let ordered = store.orderedNodes()
        return VStack(alignment: .leading, spacing: 16) {
            settingsCard("Relay Server (WSS Blind Relay)") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(store.relayConnected ? Color.green : Color.orange)
                            .frame(width: 9, height: 9)
                        Text(store.relayConnected ? "Connected via WSS" : "Disconnected")
                            .font(.callout.weight(.medium))
                        Spacer()
                        if let carrier = store.relayCarrier {
                            Text(carrier.uppercased())
                                .font(.caption2.monospaced())
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(.secondary.opacity(0.15), in: Capsule())
                        }
                    }

                    adaptiveField("Relay URL") {
                        TextField("", text: $store.relayURL, prompt: Text(verbatim: "https://relay.example.com"))
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            #if os(macOS)
                            .frame(maxWidth: 320)
                            #else
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            .textContentType(.URL)
                            #endif
                    }
                    adaptiveField("Device Name") {
                        #if os(macOS)
                        TextField("My Mac", text: $deviceName)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 320)
                        #else
                        TextField("Device Name", text: $deviceName)
                            .textFieldStyle(.roundedBorder)
                        #endif
                    }
                    Toggle("Allow Self-Signed TLS Certificate (LAN / Dev)", isOn: $store.allowInsecureTLS)

                    #if os(macOS)
                    HStack(spacing: 10) {
                        Button(enrollBusy ? "Requesting…" : "Authorize via Passkey Web UI") {
                            beginEnroll()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(enrollBusy || relayAdminURL == nil)

                        Button("Reconnect") {
                            store.connectRelay()
                        }
                        .buttonStyle(.bordered)
                        .disabled(relayAdminURL == nil)

                        if let url = relayAdminURL {
                            Button("Open Relay Admin UI") {
                                openURL(url)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    #else
                    VStack(spacing: 8) {
                        Button {
                            beginEnroll()
                        } label: {
                            Text(enrollBusy ? "Requesting…" : "Authorize via Passkey Web UI")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(enrollBusy || relayAdminURL == nil)

                        HStack(spacing: 8) {
                            Button {
                                store.connectRelay()
                            } label: {
                                Text("Reconnect")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .disabled(relayAdminURL == nil)

                            if let url = relayAdminURL {
                                Button {
                                    openURL(url)
                                } label: {
                                    Text("Relay Admin UI")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                    #endif

                    if let ticket = store.pendingEnrollment {
                        Divider()
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Pending Passkey Approval")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            HStack {
                                Text("Verification Code:")
                                    .font(.callout)
                                Text(ticket.verificationCode)
                                    .font(.title3.monospaced().weight(.bold))
                                Spacer()
                                Text(store.enrollmentStatus ?? "pending")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.orange)
                            }
                            if let url = URL(string: ticket.approveUrl) {
                                Button("Open Passkey Approval Page") {
                                    openURL(url)
                                }
                                #if os(macOS)
                                .buttonStyle(.link)
                                #else
                                .buttonStyle(.bordered)
                                #endif
                            }
                        }
                    }

                    if let err = enrollError ?? store.relayError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }

            settingsCard("Add or Upgrade a Remote Server") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Hosts are installed and pre-authorized via a one-line curl script generated in the Relay Admin UI. Already-connected hosts can be zero-downtime upgraded directly from the fleet list below (GitHub Pull or Client E2EE Push), or manually via:")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Text(upgradeRemoteCommand)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.primary.opacity(0.05))
                        )

                    adaptiveField("GitHub Mirror") {
                        TextField(
                            "",
                            text: $store.upgradeMirrorURL,
                            prompt: Text(verbatim: "Optional URL prefix (e.g. https://gh-proxy.com)")
                        )
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        #endif
                    }
                    #if os(macOS)
                    .font(.caption)
                    #endif

                    #if os(macOS)
                    HStack(spacing: 10) {
                        if let url = relayAdminURL {
                            Button("Generate Install Script in Relay UI") {
                                openURL(url)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }

                        Button(copiedAddCommand ? "Copied!" : "Copy Upgrade Command") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(upgradeRemoteCommand, forType: .string)
                            copiedAddCommand = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                copiedAddCommand = false
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    #else
                    VStack(spacing: 8) {
                        if let url = relayAdminURL {
                            Button {
                                openURL(url)
                            } label: {
                                Text("Generate Install Script in Relay UI")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                        }

                        Button {
                            UIPasteboard.general.string = upgradeRemoteCommand
                            copiedAddCommand = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                copiedAddCommand = false
                            }
                        } label: {
                            Text(copiedAddCommand ? "Copied!" : "Copy Upgrade Command")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                    #endif
                }
            }

            #if os(macOS)
            settingsCard("Local nyaterminald Host") {
                VStack(alignment: .leading, spacing: 10) {
                    if let st = store.localDaemonStatus {
                        LabeledContent("Status") {
                            HStack(spacing: 6) {
                                Circle().fill(.green).frame(width: 8, height: 8)
                                Text("Running (PID \(st.pid))").monospacedDigit()
                            }
                        }
                        LabeledContent("Generation") {
                            Text("v\(st.version) · gen \(st.generation)")
                                .font(.callout.monospaced())
                        }
                        LabeledContent("Persistent Windows") {
                            Text("\(st.windowCount)")
                                .monospacedDigit()
                        }
                    } else {
                        Text("Local nyaterminald is not connected yet.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    if let sock = store.localSocketPath {
                        LabeledContent("Socket") {
                            Text(sock)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }

                    HStack(spacing: 10) {
                        Button(upgradeBusy ? "Upgrading…" : "Hot Upgrade Local Daemon (Zero Downtime)") {
                            triggerHotUpgrade()
                        }
                        .buttonStyle(.bordered)
                        .disabled(upgradeBusy || store.localSocketPath == nil)

                        Button("Refresh Status") {
                            store.refreshLocalDaemonStatus()
                        }
                        .buttonStyle(.borderless)
                    }

                    if let msg = upgradeMessage {
                        Text(msg)
                            .font(.caption)
                            .foregroundStyle(msg.hasPrefix("Failed") ? .red : .green)
                    }
                }
            }
            #endif

            settingsCard("Approved Fleet Nodes (\(ordered.count))") {
                let outdated = store.outdatedOnlineHostNodes()
                if let recVer = store.recommendedDaemonVersion {
                    #if os(macOS)
                    HStack(spacing: 8) {
                        Text("Target daemon: v\(recVer)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !outdated.isEmpty {
                            Button("Upgrade Outdated (\(outdated.count))") {
                                Task { await store.upgradeAllOutdatedHosts(push: false) }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)

                            Button("Push All (E2EE)") {
                                Task { await store.upgradeAllOutdatedHosts(push: true) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    #else
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Target daemon: v\(recVer)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        if !outdated.isEmpty {
                            HStack(spacing: 8) {
                                Button("Upgrade Outdated (\(outdated.count))") {
                                    Task { await store.upgradeAllOutdatedHosts(push: false) }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)

                                Button("Push All (E2EE)") {
                                    Task { await store.upgradeAllOutdatedHosts(push: true) }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                    #endif
                    if !ordered.isEmpty {
                        Divider()
                    }
                }

                if ordered.isEmpty {
                    Text("No nodes connected yet.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 8) {
                        ForEach(ordered, id: \.nodeId) { node in
                            let isHostNode = node.isHost || node.nodeId == "local"
                            let isRemoteHost = node.isHost && node.nodeId != "local"
                            let upgrading = store.isNodeUpgrading(node)
                            let outdatedNode = store.isNodeOutdated(node)
                            let statusNote = store.nodeUpgradeMessages[node.nodeId] ?? node.upgrade?.message
                            let dotColor: Color = if !node.online {
                                Color.gray
                            } else if isHostNode {
                                node.connected ? Color.green : Color.yellow
                            } else {
                                Color.green
                            }
                            let subtitleText: String = if isHostNode {
                                "\(node.platform) · \(node.windows.count) window(s) · \(node.activeCarrier ?? (node.online ? "standby" : "offline"))"
                            } else {
                                "\(node.platform) · Client device · \(node.online ? "online" : "offline")"
                            }

                            let nodeInfo = HStack(spacing: 10) {
                                Circle()
                                    .fill(dotColor)
                                    .frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(node.displayName)
                                            .font(.callout.weight(.medium))
                                            .lineLimit(1)
                                        if !isHostNode {
                                            Text("Client")
                                                .font(.caption2)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.blue.opacity(0.14), in: Capsule())
                                                .foregroundStyle(.blue)
                                        }
                                        if let ver = node.version, !ver.isEmpty {
                                            let norm = FleetStore.normalizeVersion(ver)
                                            Text("v\(norm)")
                                                .font(.caption2.monospaced())
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(
                                                    (outdatedNode ? Color.orange : Color.secondary).opacity(0.16),
                                                    in: Capsule()
                                                )
                                                .foregroundStyle(outdatedNode ? .orange : .secondary)
                                        }
                                        if let grp = node.labels[LabelKey.group], !grp.isEmpty {
                                            Text(grp)
                                                .font(.caption2)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(.secondary.opacity(0.14), in: Capsule())
                                        }
                                    }
                                    Text(subtitleText)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                    if let note = statusNote, !note.isEmpty {
                                        Text(note)
                                            .font(.caption2)
                                            .foregroundStyle(note.hasPrefix("Failed") ? .red : .secondary)
                                            .lineLimit(2)
                                    }
                                }
                            }

                            let nodeActions = HStack(spacing: 8) {
                                if isRemoteHost && node.connected {
                                    if upgrading {
                                        HStack(spacing: 6) {
                                            ProgressView()
                                                .controlSize(.small)
                                            Button("Cancel") {
                                                Task { await store.cancelRemoteNodeUpgrade(node.nodeId) }
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                        }
                                    } else {
                                        Menu(outdatedNode ? "Upgrade" : "Upgrade…") {
                                            Button("Pull from GitHub Releases") {
                                                Task { await store.upgradeRemoteNodePull(node.nodeId) }
                                            }
                                            Button("Push from This Device (E2EE)") {
                                                Task { await store.upgradeRemoteNodePush(node.nodeId) }
                                            }
                                            #if os(macOS)
                                            Button("Push Local Binary / Archive…") {
                                                pickAndPushBinary(to: node.nodeId)
                                            }
                                            #endif
                                            Divider()
                                            Button("Force Reinstall (Pull)") {
                                                Task { await store.upgradeRemoteNodePull(node.nodeId, force: true) }
                                            }
                                            Button("Force Push Release (E2EE)") {
                                                Task { await store.upgradeRemoteNodePush(node.nodeId, force: true) }
                                            }
                                        }
                                        .controlSize(.small)
                                    }
                                }
                                if isHostNode {
                                    Button("Reload") {
                                        store.reloadNode(node.nodeId)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }

                            #if os(macOS)
                            HStack(spacing: 10) {
                                nodeInfo
                                Spacer()
                                nodeActions
                            }
                            #else
                            VStack(alignment: .leading, spacing: 8) {
                                nodeInfo
                                nodeActions
                                    .padding(.leading, 18)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            #endif
                            if node.nodeId != ordered.last?.nodeId {
                                Divider()
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Terminal Preferences

    private var terminalPane: some View {
        let prefs = store.preferences
        let bundledFamilies = TerminalFontPreset.allCases.map(\.family)
        let knownPrimary = Set(bundledFamilies + systemMonoFonts)
        let primaryPickerTag = useCustomFontField || !knownPrimary.contains(prefs.fontFamily) ? "__custom__" : prefs.fontFamily
        let primaryValid = BundledFonts.fontFamilyExists(prefs.fontFamily)
        let resolvedPrimary = BundledFonts.resolvedPrimaryFamily(prefs.fontFamily)

        let knownCJK = Set(TerminalCJKFontPreset.allCases.map(\.family))
        let cjkPickerTag = useCustomCJKField || !knownCJK.contains(prefs.cjkFontFamily) ? "__custom__" : prefs.cjkFontFamily
        let cjkValid = prefs.cjkFontFamily.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || BundledFonts.fontFamilyExists(prefs.cjkFontFamily)
        let resolvedCJK = BundledFonts.resolvedCJKFamily(prefs.cjkFontFamily) ?? "PingFang SC"

        let previewDark = (prefs.appearance == .dark) || (prefs.appearance == .system && colorScheme == .dark)
        let previewBg = previewDark
            ? Color(red: 0x1C / 255.0, green: 0x1E / 255.0, blue: 0x22 / 255.0)
            : Color(red: 0xFB / 255.0, green: 0xFB / 255.0, blue: 0xFA / 255.0)
        let previewFg = previewDark
            ? Color(red: 0xD8 / 255.0, green: 0xDA / 255.0, blue: 0xDD / 255.0)
            : Color(red: 0x1F / 255.0, green: 0x23 / 255.0, blue: 0x28 / 255.0)
        let previewSize = CGFloat(prefs.fontSize.rounded())

        return VStack(alignment: .leading, spacing: 16) {
            settingsCard("Font & Live Preview") {
                VStack(alignment: .leading, spacing: 12) {
                    LabeledContent("Font") {
                        Picker("", selection: Binding(
                            get: { primaryPickerTag },
                            set: { picked in
                                if picked == "__custom__" {
                                    useCustomFontField = true
                                } else {
                                    useCustomFontField = false
                                    prefs.fontFamily = picked
                                }
                            }
                        )) {
                            Section("Bundled Code Fonts") {
                                ForEach(TerminalFontPreset.allCases) { f in
                                    Text(f.family).tag(f.family)
                                }
                            }
                            if !systemMonoFonts.isEmpty {
                                Section("System Monospace Fonts") {
                                    ForEach(systemMonoFonts, id: \.self) { fam in
                                        Text(fam).tag(fam)
                                    }
                                }
                            }
                            Divider()
                            Text("Custom Font Family…").tag("__custom__")
                        }
                        .labelsHidden()
                        #if os(macOS)
                        .frame(width: 240)
                        #else
                        .multilineTextAlignment(.trailing)
                        #endif
                    }

                    if useCustomFontField || !knownPrimary.contains(prefs.fontFamily) {
                        adaptiveField("Custom Font Name") {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    TextField("e.g. Maple Mono NF, MesloLGS NF, Iosevka", text: Binding(
                                        get: { prefs.fontFamily },
                                        set: { prefs.fontFamily = $0 }
                                    ))
                                    .textFieldStyle(.roundedBorder)
                                    .autocorrectionDisabled()
                                    #if os(macOS)
                                    .frame(width: 240)
                                    #else
                                    .textInputAutocapitalization(.never)
                                    #endif
                                    Image(systemName: primaryValid ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                        .foregroundStyle(primaryValid ? .green : .orange)
                                        .help(primaryValid ? "Font found in CoreText" : "Not found — falling back to \(resolvedPrimary)")
                                }
                                #if os(iOS)
                                if !primaryValid {
                                    Text("Not found — falling back to \(resolvedPrimary)")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                                #endif
                            }
                        }
                    }

                    LabeledContent("CJK Fallback Font") {
                        Picker("", selection: Binding(
                            get: { cjkPickerTag },
                            set: { picked in
                                if picked == "__custom__" {
                                    useCustomCJKField = true
                                } else {
                                    useCustomCJKField = false
                                    prefs.cjkFontFamily = picked
                                }
                            }
                        )) {
                            ForEach(TerminalCJKFontPreset.allCases) { f in
                                Text(f.displayName).tag(f.family)
                            }
                            Divider()
                            Text("Custom CJK Font…").tag("__custom__")
                        }
                        .labelsHidden()
                        #if os(macOS)
                        .frame(width: 240)
                        #else
                        .multilineTextAlignment(.trailing)
                        #endif
                    }

                    if useCustomCJKField || !knownCJK.contains(prefs.cjkFontFamily) {
                        adaptiveField("Custom CJK Name") {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    TextField("e.g. Sarasa Mono SC, LXGW WenKai Mono", text: Binding(
                                        get: { prefs.cjkFontFamily },
                                        set: { prefs.cjkFontFamily = $0 }
                                    ))
                                    .textFieldStyle(.roundedBorder)
                                    .autocorrectionDisabled()
                                    #if os(macOS)
                                    .frame(width: 240)
                                    #else
                                    .textInputAutocapitalization(.never)
                                    #endif
                                    Image(systemName: cjkValid ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                        .foregroundStyle(cjkValid ? .green : .orange)
                                        .help(cjkValid ? "Font found in CoreText" : "Not found — falling back to \(resolvedCJK)")
                                }
                                #if os(iOS)
                                if !cjkValid {
                                    Text("Not found — falling back to \(resolvedCJK)")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                                #endif
                            }
                        }
                    }

                    // Live ASCII + CJK preview matching legacy NyaTerminal
                    ScrollView(.horizontal, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: previewSize * 0.3) {
                            Text("~/code ❯ git log --oneline  0O 1lI {}")
                                .font(.custom(resolvedPrimary, fixedSize: previewSize))
                            HStack(alignment: .firstTextBaseline, spacing: 0) {
                                Text("❯ echo ")
                                    .font(.custom(resolvedPrimary, fixedSize: previewSize))
                                Text("你好，世界。こんにちは")
                                    .font(.custom(resolvedCJK, fixedSize: previewSize))
                            }
                        }
                        .lineLimit(1)
                        .foregroundStyle(previewFg)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(previewBg)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(.separator.opacity(0.4), lineWidth: 0.5)
                    )

                    #if os(macOS)
                    LabeledContent("Font Size") {
                        HStack(spacing: 10) {
                            Stepper(
                                "\(Int(prefs.fontSize.rounded())) pt",
                                value: Binding(
                                    get: { prefs.fontSize.rounded() },
                                    set: { prefs.fontSize = $0.rounded() }
                                ),
                                in: AppPreferences.fontSizeRange,
                                step: 1
                            )
                            .monospacedDigit()
                            if prefs.fontSize != AppPreferences.defaultFontSize {
                                Button("Reset") {
                                    prefs.resetFontSize()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                    #else
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            Text("Font Size")
                            Spacer()
                            Text("\(Int(prefs.fontSize.rounded())) pt")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                            Stepper(
                                "",
                                value: Binding(
                                    get: { prefs.fontSize.rounded() },
                                    set: { prefs.fontSize = $0.rounded() }
                                ),
                                in: AppPreferences.fontSizeRange,
                                step: 1
                            )
                            .labelsHidden()
                        }
                        if prefs.fontSize != AppPreferences.defaultFontSize {
                            Button("Reset Font Size") {
                                prefs.resetFontSize()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    #endif
                }
            }

            settingsCard("Input & Appearance") {
                VStack(alignment: .leading, spacing: 14) {
                    LabeledContent("Option Key") {
                        Picker("", selection: Binding(
                            get: { prefs.optionKey },
                            set: { prefs.optionKey = $0 }
                        )) {
                            ForEach(OptionKeyPolicy.allCases) { p in
                                Text(p.title).tag(p)
                            }
                        }
                        .labelsHidden()
                        #if os(macOS)
                        .frame(width: 240)
                        #else
                        .multilineTextAlignment(.trailing)
                        #endif
                    }

                    #if os(iOS)
                    Divider()
                    #endif

                    Toggle("Copy Selection to Clipboard Automatically", isOn: Binding(
                        get: { prefs.copyOnSelect },
                        set: { prefs.copyOnSelect = $0 }
                    ))

                    #if os(iOS)
                    Divider()
                    #endif

                    LabeledContent("OSC 52 Clipboard Read") {
                        Picker("", selection: Binding(
                            get: { prefs.clipboardRead },
                            set: { prefs.clipboardRead = $0 }
                        )) {
                            ForEach(ClipboardPolicy.allCases) { p in
                                Text(p.title).tag(p)
                            }
                        }
                        .labelsHidden()
                        #if os(macOS)
                        .frame(width: 240)
                        #else
                        .multilineTextAlignment(.trailing)
                        #endif
                    }

                    #if os(iOS)
                    Divider()
                    #endif

                    LabeledContent("OSC 52 Clipboard Write") {
                        Picker("", selection: Binding(
                            get: { prefs.clipboardWrite },
                            set: { prefs.clipboardWrite = $0 }
                        )) {
                            ForEach(ClipboardPolicy.allCases) { p in
                                Text(p.title).tag(p)
                            }
                        }
                        .labelsHidden()
                        #if os(macOS)
                        .frame(width: 240)
                        #else
                        .multilineTextAlignment(.trailing)
                        #endif
                    }

                    #if os(iOS)
                    Divider()
                    #endif

                    #if os(iOS)
                    Divider()

                    Toggle("Show Command Compose Bar", isOn: Binding(
                        get: { prefs.showIOSComposeBar },
                        set: { prefs.showIOSComposeBar = $0 }
                    ))
                    #endif

                    #if os(macOS)
                    LabeledContent("Appearance") {
                        Picker("", selection: Binding(
                            get: { prefs.appearance },
                            set: { prefs.appearance = $0 }
                        )) {
                            ForEach(AppearanceMode.allCases) { m in
                                Text(m.title).tag(m)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 240)
                    }
                    #else
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Appearance")
                        Picker("", selection: Binding(
                            get: { prefs.appearance },
                            set: { prefs.appearance = $0 }
                        )) {
                            ForEach(AppearanceMode.allCases) { m in
                                Text(m.title).tag(m)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                    #endif
                }
            }
        }
    }

    // MARK: - Files & Workspace Preferences

    private var sidebarPane: some View {
        let prefs = store.preferences
        return settingsCard("Files & Workspace") {
            VStack(alignment: .leading, spacing: 14) {
                Toggle("Show Hidden Files in Files Browser", isOn: Binding(
                    get: { prefs.showHiddenFiles },
                    set: { prefs.showHiddenFiles = $0 }
                ))

                #if os(iOS)
                Divider()

                Toggle("Show Command Compose Bar in Terminal", isOn: Binding(
                    get: { prefs.showIOSComposeBar },
                    set: { prefs.showIOSComposeBar = $0 }
                ))
                #endif

                Text("Multi-device terminals follow Last-Input-Wins: viewing or reconnecting from another screen never steals ownership or resizes the active shell until you type or tap Fit.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Notifications

    private var notificationsPane: some View {
        let prefs = store.preferences
        return settingsCard("Agent Activity Notifications") {
            VStack(alignment: .leading, spacing: 12) {
                Toggle("Enable Agent Notifications", isOn: Binding(
                    get: { prefs.notificationsEnabled },
                    set: { prefs.notificationsEnabled = $0 }
                ))
                Toggle("Notify When Agent Needs Input (Waiting)", isOn: Binding(
                    get: { prefs.notifyOnWaiting },
                    set: { prefs.notifyOnWaiting = $0 }
                ))
                .disabled(!prefs.notificationsEnabled)

                Toggle("Notify When Agent Completes Task (Done)", isOn: Binding(
                    get: { prefs.notifyOnDone },
                    set: { prefs.notifyOnDone = $0 }
                ))
                .disabled(!prefs.notificationsEnabled)

                Toggle("Notify When Agent Reports Error (Error)", isOn: Binding(
                    get: { prefs.notifyOnError },
                    set: { prefs.notifyOnError = $0 }
                ))
                .disabled(!prefs.notificationsEnabled)

                Toggle("Play Notification Sound", isOn: Binding(
                    get: { prefs.notificationSound },
                    set: { prefs.notificationSound = $0 }
                ))
                .disabled(!prefs.notificationsEnabled)

                Divider()

                HStack {
                    Button("Send Test Notification") {
                        let center = UNUserNotificationCenter.current()
                        let soundEnabled = prefs.notificationSound
                        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in
                            let content = UNMutableNotificationContent()
                            content.title = "NyaTerminal Next"
                            content.body = "Agent notifications are configured and working."
                            if soundEnabled {
                                content.sound = .default
                            }
                            let req = UNNotificationRequest(
                                identifier: "nyaterminal.test.\(UUID().uuidString)",
                                content: content,
                                trigger: nil
                            )
                            center.add(req)
                            DispatchQueue.main.async {
                                testNotificationSent = true
                            }
                        }
                    }
                    .buttonStyle(.bordered)

                    if testNotificationSent {
                        Text("Sent!")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }
            }
        }
    }

    // MARK: - About

    private var aboutPane: some View {
        settingsCard("NyaTerminal Next") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.accentColor.gradient)
                            .frame(width: 48, height: 48)
                        Image(systemName: "terminal.fill")
                            .font(.title2)
                            .foregroundStyle(.white)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("NyaTerminal Next")
                            .font(.headline)
                        Text("Rust nyaterminald + E2EE WSS/Direct + libghostty Metal")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                let shortVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.2.4"
                let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
                let versionDisplay = buildNumber.map { "\(shortVersion) (\($0))" } ?? shortVersion
                LabeledContent("Version", value: versionDisplay)
                adaptiveDetailRow("Bundle Identifier") {
                    Text(Bundle.main.bundleIdentifier ?? "moe.lyn.nyaterminal.v2")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                adaptiveDetailRow("Local Node ID") {
                    Text(store.localNodeId)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                adaptiveDetailRow("Key Fingerprint") {
                    Text(store.fingerprint)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                adaptiveDetailRow("Data Folder") {
                    Text(store.dataDirectory.path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                #if canImport(AppKit)
                Button("Reveal Data Folder in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([store.dataDirectory])
                }
                .buttonStyle(.bordered)
                #endif
            }
        }
    }

    // MARK: - Card Helper & Actions

    @ViewBuilder
    private func adaptiveField<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        #if os(macOS)
        LabeledContent(title) {
            content()
        }
        #else
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            content()
        }
        #endif
    }

    @ViewBuilder
    private func adaptiveDetailRow<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        #if os(macOS)
        LabeledContent(title) {
            content()
        }
        #else
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            content()
                .fixedSize(horizontal: false, vertical: true)
        }
        #endif
    }

    private func settingsCard<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
            VStack(alignment: .leading, spacing: 8) {
                content()
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    #if os(macOS)
                    .fill(.quaternary.opacity(0.45))
                    #else
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
                    #endif
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(.separator.opacity(0.45), lineWidth: 0.5)
            )
        }
    }

    private func beginEnroll() {
        enrollBusy = true
        enrollError = nil
        Task {
            do {
                let ticket = try await store.startEnrollment(displayName: deviceName)
                await MainActor.run {
                    enrollBusy = false
                    if let url = URL(string: ticket.approveUrl) {
                        openURL(url)
                    }
                }
            } catch {
                await MainActor.run {
                    enrollBusy = false
                    enrollError = error.localizedDescription
                }
            }
        }
    }

    #if os(macOS)
    private func pickAndPushBinary(to nodeId: String) {
        let panel = NSOpenPanel()
        panel.title = "Select nyaterminald binary or .tar.gz release archive"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            Task {
                await store.upgradeRemoteNodePushFile(nodeId, fileURL: url, force: true)
            }
        }
    }

    private func triggerHotUpgrade() {
        upgradeBusy = true
        upgradeMessage = nil
        Task {
            do {
                let beforeGen = store.localDaemonStatus?.generation ?? 0
                try await store.upgradeLocalDaemon()
                let afterGen = store.localDaemonStatus?.generation ?? beforeGen
                await MainActor.run {
                    upgradeBusy = false
                    upgradeMessage = "Upgraded cleanly (generation \(beforeGen) → \(afterGen)), all shells preserved."
                }
            } catch {
                await MainActor.run {
                    upgradeBusy = false
                    upgradeMessage = "Failed: \(error.localizedDescription)"
                }
            }
        }
    }
    #endif
}

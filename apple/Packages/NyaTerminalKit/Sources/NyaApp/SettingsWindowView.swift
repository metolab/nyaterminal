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

/// Optional bridge supplied by the macOS host app (`NyaTerminalMac`) to drive Sparkle 2 updates
/// without coupling cross-platform `NyaTerminalKit` directly to Sparkle.
@MainActor
public final class AppUpdateBridge: ObservableObject {
    @Published public var canCheckForUpdates: Bool
    @Published public var automaticallyChecksForUpdates: Bool {
        didSet {
            if automaticallyChecksForUpdates != oldValue {
                onSetAutoCheck?(automaticallyChecksForUpdates)
            }
        }
    }
    @Published public var activeFeedSummary: String

    private let onCheckNow: () -> Void
    private let onSetAutoCheck: ((Bool) -> Void)?

    public init(
        canCheckForUpdates: Bool = false,
        automaticallyChecksForUpdates: Bool = true,
        activeFeedSummary: String = "Auto",
        onCheckNow: @escaping () -> Void,
        onSetAutoCheck: ((Bool) -> Void)? = nil
    ) {
        self.canCheckForUpdates = canCheckForUpdates
        self.automaticallyChecksForUpdates = automaticallyChecksForUpdates
        self.activeFeedSummary = activeFeedSummary
        self.onCheckNow = onCheckNow
        self.onSetAutoCheck = onSetAutoCheck
    }

    public func checkForUpdates() {
        onCheckNow()
    }
}

/// Dedicated System Settings-style window view (`760×580`) on macOS, and a
/// native `NavigationStack` drill-down settings sheet on iOS/iPadOS.
public struct SettingsWindowView: View {
    @Bindable var store: FleetStore
    private let appUpdater: AppUpdateBridge?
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
    @State private var diagnosticsFeedback: (message: String, isError: Bool)?
    @State private var notificationStatus: SystemNotificationStatus = .unknown
    @State private var testNotificationFeedback: (message: String, isError: Bool)?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    public init(
        store: FleetStore,
        initialSection: SettingsSection? = nil,
        appUpdater: AppUpdateBridge? = nil
    ) {
        self.store = store
        self.appUpdater = appUpdater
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
        Self.normalizedRelayWebURL(store.relayURL)
    }

    /// Normalizes a configured Relay URL (`wss`→`https`, `ws`→`http`) into a safe browser URL,
    /// rejecting non-HTTP(S) schemes, empty hosts, and embedded credentials.
    public static func normalizedRelayWebURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var comps = URLComponents(string: trimmed),
              comps.user == nil,
              comps.password == nil,
              let host = comps.host,
              !host.isEmpty
        else {
            return nil
        }
        switch comps.scheme?.lowercased() {
        case "wss", "https": comps.scheme = "https"
        case "ws", "http": comps.scheme = "http"
        default: return nil
        }
        return comps.url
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

                    DisclosureGroup("Advanced TLS Trust (Pinning / Custom CA)") {
                        VStack(alignment: .leading, spacing: 8) {
                            adaptiveField("Pinned Leaf Cert SHA-256") {
                                TextField(
                                    "",
                                    text: $store.relayPinnedCertSHA256,
                                    prompt: Text(verbatim: "Optional 64-hex SHA-256 fingerprint")
                                )
                                .textFieldStyle(.roundedBorder)
                                .font(.caption.monospaced())
                                .autocorrectionDisabled()
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Custom Root CA PEM (Optional)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                TextEditor(text: $store.relayCustomCAPem)
                                    .font(.caption2.monospaced())
                                    .frame(minHeight: 72, maxHeight: 110)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(.separator.opacity(0.5), lineWidth: 0.5)
                                    )
                            }
                        }
                        .padding(.top, 6)
                    }
                    .font(.callout)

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
                            if let url = Self.validatedSameOriginApproveURL(ticket.approveUrl, relayURL: store.relayURL) {
                                Button("Open Passkey Approval Page") {
                                    openURL(url)
                                }
                                #if os(macOS)
                                .buttonStyle(.link)
                                #else
                                .buttonStyle(.bordered)
                                #endif
                            } else {
                                Text("Approval URL origin mismatch — open your Relay Admin UI directly.")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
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

            settingsCard("Updates & Host Onboarding") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Hosts are added via a pre-authorized install script in the Relay Admin UI. Existing hosts update with one click below (automatically falling back to Client E2EE relay if a host cannot reach the internet).")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    adaptiveField("Update Source") {
                        Picker("", selection: $store.updateSourceMode) {
                            ForEach(UpdateSourceMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .labelsHidden()
                        #if os(macOS)
                        .frame(maxWidth: 240)
                        #endif
                    }

                    if store.updateSourceMode == .custom {
                        adaptiveField("Custom Mirror URL") {
                            TextField(
                                "",
                                text: $store.customUpdateMirrorURL,
                                prompt: Text(verbatim: "https://mirror.example.com/nyaterminal")
                            )
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            .textContentType(.URL)
                            #endif
                        }
                    }

                    adaptiveField("Host Channel") {
                        Picker("", selection: $store.updateChannel) {
                            ForEach(UpdateChannelMode.allCases) { ch in
                                Text(ch.title).tag(ch)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        #if os(macOS)
                        .frame(maxWidth: 200)
                        #endif
                    }

                    HStack(spacing: 10) {
                        if let url = relayAdminURL {
                            Button("Generate Install Script in Relay UI") {
                                openURL(url)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }

                        Button("Check Host Channel") {
                            store.refreshHostChannelManifest()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if let err = store.hostManifestError {
                        Text("Channel check: \(err)")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
            }

            settingsCard("Approved Fleet Nodes (\(ordered.count))") {
                let outdated = store.outdatedOnlineHostNodes()
                if let manifest = store.hostChannelManifest {
                    #if os(macOS)
                    HStack(spacing: 8) {
                        Text("Latest host (\(manifest.channel)): v\(manifest.version) via \(manifest.resolvedMirror)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !manifest.protocolCompatible {
                            Text("Update App Required (proto v\(manifest.minProtocolVersion)+)")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.orange)
                        } else if !outdated.isEmpty {
                            Button(store.isUpgradingAllHosts ? "Updating…" : "Update All (\(outdated.count))") {
                                Task { await store.upgradeAllOutdatedHosts() }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(store.isUpgradingAllHosts)
                        }
                    }
                    #else
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Latest host (\(manifest.channel)): v\(manifest.version) via \(manifest.resolvedMirror)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        if !manifest.protocolCompatible {
                            Text("Host v\(manifest.version) requires a newer client app (proto v\(manifest.minProtocolVersion)+).")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        } else if !outdated.isEmpty {
                            Button(store.isUpgradingAllHosts ? "Updating…" : "Update All (\(outdated.count))") {
                                Task { await store.upgradeAllOutdatedHosts() }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(store.isUpgradingAllHosts)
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
                            let isHostNode = node.isHost
                            let isRemoteHost = node.isHost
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
                                        if outdatedNode && store.isHostUpdateProtocolCompatible {
                                            Button(store.latestHostVersion.map { "Update to v\($0)" } ?? "Update") {
                                                Task { await store.upgradeRemoteNode(node.nodeId) }
                                            }
                                            .buttonStyle(.borderedProminent)
                                            .controlSize(.small)
                                        }
                                        Menu("…") {
                                            Button("Update Host") {
                                                Task { await store.upgradeRemoteNode(node.nodeId) }
                                            }
                                            .disabled(!store.isHostUpdateProtocolCompatible)
                                            Button("Force Reinstall") {
                                                Task { await store.upgradeRemoteNode(node.nodeId, force: true) }
                                            }
                                            Button("Relay via This Device (E2EE)") {
                                                Task { await store.upgradeRemoteNodePush(node.nodeId) }
                                            }
                                            #if os(macOS)
                                            Divider()
                                            Button("Push Local Binary / Archive…") {
                                                pickAndPushBinary(to: node.nodeId)
                                            }
                                            #endif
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
        let resolvedPrimary = BundledFonts.resolvedPrimaryFamily(prefs.fontFamily)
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
            settingsCard("Font Size & Preview") {
                VStack(alignment: .leading, spacing: 12) {
                    // Live ASCII + CJK preview using the fixed default fonts (JetBrains Mono + PingFang SC)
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

                    LabeledContent("Remote Browser Links") {
                        Picker("", selection: Binding(
                            get: { prefs.remoteOpenURL },
                            set: { prefs.remoteOpenURL = $0 }
                        )) {
                            ForEach(RemoteOpenURLPolicy.allCases) { p in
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
        return VStack(alignment: .leading, spacing: 16) {
            settingsCard("Session Launch Mode") {
                VStack(alignment: .leading, spacing: 14) {
                    #if os(macOS)
                    LabeledContent("Default Launch Mode") {
                        Picker("", selection: Binding(
                            get: { prefs.defaultSessionLaunchMode },
                            set: { prefs.defaultSessionLaunchMode = $0 }
                        )) {
                            ForEach(SessionLaunchMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 240)
                    }

                    LabeledContent("Default Agent Provider") {
                        Picker("", selection: Binding(
                            get: { prefs.defaultAgentProvider },
                            set: { prefs.defaultAgentProvider = $0 }
                        )) {
                            ForEach(AgentProviderKind.allCases) { provider in
                                Text(provider.displayName).tag(provider)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 240)
                    }
                    #else
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Default Launch Mode")
                        Picker("", selection: Binding(
                            get: { prefs.defaultSessionLaunchMode },
                            set: { prefs.defaultSessionLaunchMode = $0 }
                        )) {
                            ForEach(SessionLaunchMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }

                    Divider()

                    LabeledContent("Default Agent Provider") {
                        Picker("", selection: Binding(
                            get: { prefs.defaultAgentProvider },
                            set: { prefs.defaultAgentProvider = $0 }
                        )) {
                            ForEach(AgentProviderKind.allCases) { provider in
                                Text(provider.displayName).tag(provider)
                            }
                        }
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                    }
                    #endif

                    Text("\(prefs.defaultAgentProvider.displayName): \(prefs.defaultAgentProvider.protocolSummary). Choose Terminal (TUI) for classic PTY windows or Native Agent for structured conversations, diffs, subagents, and approvals at session launch.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            settingsCard("Files & Workspace") {
                VStack(alignment: .leading, spacing: 14) {
                    Toggle("Show Hidden Files in Files Browser", isOn: Binding(
                        get: { prefs.showHiddenFiles },
                        set: { prefs.showHiddenFiles = $0 }
                    ))

                    Text("Multi-device terminals automatically follow your latest interaction: clicking, switching windows, or typing on a device immediately takes over and fits the terminal to that screen, while idle or reconnecting devices never steal control.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Notifications

    private var notificationsPane: some View {
        let prefs = store.preferences
        return VStack(alignment: .leading, spacing: 16) {
            settingsCard("System Permission") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 10) {
                        notificationPermissionBadge
                        Spacer()
                        notificationPermissionAction
                    }

                    Text(notificationPermissionDescription)
                        .font(.caption)
                        .foregroundStyle(
                            (notificationStatus == .denied || notificationStatus == .allowedNoBanners)
                                ? .orange
                                : .secondary
                        )
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            settingsCard("Agent Activity Notifications") {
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

                    HStack(spacing: 10) {
                        Button("Send Test Notification") {
                            sendTestNotification(soundEnabled: prefs.notificationSound)
                        }
                        .buttonStyle(.bordered)

                        if let feedback = testNotificationFeedback {
                            Text(feedback.message)
                                .font(.caption)
                                .foregroundStyle(feedback.isError ? .orange : .green)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .task {
            refreshNotificationStatus()
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshNotificationStatus()
        }
        #else
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                refreshNotificationStatus()
            }
        }
        #endif
    }

    @ViewBuilder
    private var notificationPermissionBadge: some View {
        switch notificationStatus {
        case .allowed:
            Label("Allowed", systemImage: "checkmark.circle.fill")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.green)
        case .allowedNoBanners:
            Label("Banners Disabled", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.orange)
        case .denied:
            Label("Turned Off in System Settings", systemImage: "bell.slash.fill")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.orange)
        case .notDetermined:
            Label("Not Yet Enabled", systemImage: "bell.badge")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
        case .unknown:
            Label("Unavailable", systemImage: "questionmark.circle")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var notificationPermissionAction: some View {
        switch notificationStatus {
        case .notDetermined:
            Button("Allow Notifications…") {
                requestNotificationPermission()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        case .denied, .allowedNoBanners:
            Button("Open System Settings…") {
                openSystemNotificationSettings()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        case .allowed:
            Button("System Settings…") {
                openSystemNotificationSettings()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        case .unknown:
            EmptyView()
        }
    }

    private var notificationPermissionDescription: String {
        switch notificationStatus {
        case .allowed:
            return "System notifications are enabled for NyaTerminal Next."
        case .allowedNoBanners:
            return "Notifications are allowed, but Banners/Alerts are set to None in System Settings. Change the alert style to Banners or Alerts to see popups."
        case .denied:
            return "Notifications for NyaTerminal Next are disabled in System Settings. Enable Allow Notifications there so agent alerts can appear."
        case .notDetermined:
            return "Grant system notification permission so NyaTerminal Next can alert you when an agent finishes or waits for input."
        case .unknown:
            return "Notification status is only available when running as a bundled app."
        }
    }

    private var canAccessUserNotificationCenter: Bool {
        #if os(macOS)
        return Bundle.main.bundleURL.pathExtension == "app"
        #else
        return true
        #endif
    }

    private func refreshNotificationStatus() {
        guard canAccessUserNotificationCenter else {
            notificationStatus = .unknown
            return
        }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let next = SystemNotificationStatus.from(
                authorizationStatus: settings.authorizationStatus,
                alertSetting: settings.alertSetting
            )
            DispatchQueue.main.async {
                notificationStatus = next
            }
        }
    }

    private func requestNotificationPermission() {
        guard canAccessUserNotificationCenter else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in
            refreshNotificationStatus()
        }
    }

    private func openSystemNotificationSettings() {
        #if os(macOS)
        if let url = SystemNotificationStatus.macSystemSettingsURL() {
            openURL(url)
        }
        #else
        if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
            openURL(url)
        }
        #endif
    }

    private func sendTestNotification(soundEnabled: Bool) {
        guard canAccessUserNotificationCenter else {
            testNotificationFeedback = ("Notifications require a bundled app.", true)
            return
        }
        let center = UNUserNotificationCenter.current()
        testNotificationFeedback = nil

        func deliverIfAllowed(_ settings: UNNotificationSettings) {
            let status = SystemNotificationStatus.from(
                authorizationStatus: settings.authorizationStatus,
                alertSetting: settings.alertSetting
            )
            DispatchQueue.main.async {
                notificationStatus = status
            }
            if status == .denied {
                DispatchQueue.main.async {
                    testNotificationFeedback = ("Blocked: enable Allow Notifications in System Settings.", true)
                }
                return
            }

            let content = UNMutableNotificationContent()
            content.title = "NyaTerminal Next"
            content.body = "Agent notifications are configured and working."
            content.interruptionLevel = .active
            if soundEnabled {
                content.sound = .default
            }
            let req = UNNotificationRequest(
                identifier: "nyaterminal.test.\(UUID().uuidString)",
                content: content,
                trigger: nil
            )
            center.add(req) { error in
                DispatchQueue.main.async {
                    if let error {
                        testNotificationFeedback = ("Failed: \(error.localizedDescription)", true)
                    } else if status == .allowedNoBanners {
                        testNotificationFeedback = ("Sent, but Banners are set to None in System Settings.", true)
                    } else {
                        testNotificationFeedback = ("Sent!", false)
                    }
                }
            }
        }

        center.getNotificationSettings { settings in
            if settings.authorizationStatus == .notDetermined {
                center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
                    if let error {
                        DispatchQueue.main.async {
                            testNotificationFeedback = ("Failed: \(error.localizedDescription)", true)
                        }
                        refreshNotificationStatus()
                        return
                    }
                    guard granted else {
                        refreshNotificationStatus()
                        DispatchQueue.main.async {
                            testNotificationFeedback = ("Permission declined. Enable Allow Notifications in System Settings.", true)
                        }
                        return
                    }
                    center.getNotificationSettings { updated in
                        deliverIfAllowed(updated)
                    }
                }
            } else {
                deliverIfAllowed(settings)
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

                let shortVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.4.0"
                let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
                let versionDisplay = buildNumber.map { "\(shortVersion) (\($0))" } ?? shortVersion
                LabeledContent("App Version", value: versionDisplay)
                LabeledContent("Protocol Version", value: "v\(store.protocolVersion)")
                if let relayVer = store.relayVersionInfo {
                    LabeledContent("Relay Version", value: "v\(FleetStore.normalizeVersion(relayVer.relayVersion))")
                }

                #if os(macOS)
                if let updater = appUpdater {
                    Divider()
                    MacAboutUpdaterSection(store: store, updater: updater)
                }
                #endif

                Divider()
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

                HStack(spacing: 10) {
                    #if canImport(AppKit)
                    Button("Reveal Data Folder in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([store.dataDirectory])
                    }
                    .buttonStyle(.bordered)
                    #endif

                    Button("Export Diagnostics Logs…") {
                        exportDiagnosticsLogs()
                    }
                    .buttonStyle(.bordered)
                }

                if let diag = diagnosticsFeedback {
                    Text(diag.message)
                        .font(.caption)
                        .foregroundStyle(diag.isError ? .orange : .green)
                }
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

    /// Validates that an enrollment `approveUrl` returned by the relay server is strictly same-origin
    /// with the user's configured `relayURL` (`wss`→`https`, `ws`→`http`, normalized default ports,
    /// `http`/`https` scheme allowlist, no embedded userinfo).
    public static func validatedSameOriginApproveURL(_ raw: String, relayURL: String) -> URL? {
        let trimmedApprove = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRelay = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedApprove.isEmpty,
              !trimmedRelay.isEmpty,
              let approveComps = URLComponents(string: trimmedApprove),
              let relayComps = URLComponents(string: trimmedRelay),
              approveComps.user == nil,
              approveComps.password == nil,
              let approveScheme = approveComps.scheme?.lowercased(),
              approveScheme == "http" || approveScheme == "https",
              let approveHost = approveComps.host?.lowercased(),
              !approveHost.isEmpty,
              let relayHost = relayComps.host?.lowercased(),
              !relayHost.isEmpty
        else {
            return nil
        }

        let normalizedRelayScheme: String
        switch relayComps.scheme?.lowercased() {
        case "wss", "https": normalizedRelayScheme = "https"
        case "ws", "http": normalizedRelayScheme = "http"
        default: return nil
        }

        guard approveScheme == normalizedRelayScheme, approveHost == relayHost else {
            return nil
        }

        let defaultPort = (normalizedRelayScheme == "https") ? 443 : 80
        let approvePort = approveComps.port ?? defaultPort
        let relayPort = relayComps.port ?? defaultPort
        guard approvePort == relayPort else {
            return nil
        }

        return approveComps.url
    }

    private func exportDiagnosticsLogs() {
        let logs = store.exportCoreLogs()
        let content = logs.isEmpty
            ? "# NyaTerminal Diagnostics\n(No buffered core logs yet)\n"
            : logs
        #if canImport(AppKit)
        let panel = NSSavePanel()
        panel.title = "Export NyaTerminal Diagnostics Logs"
        panel.nameFieldStringValue = "nyaterminal-diagnostics.log"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try Data(content.utf8).write(to: url, options: .atomic)
                diagnosticsFeedback = ("Saved diagnostics to \(url.lastPathComponent)", false)
            } catch {
                diagnosticsFeedback = ("Export failed: \(error.localizedDescription)", true)
            }
        }
        #elseif canImport(UIKit)
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("nyaterminal-diagnostics-\(Int(Date().timeIntervalSince1970)).log")
        do {
            try Data(content.utf8).write(to: tmpURL, options: .atomic)
            let activity = UIActivityViewController(activityItems: [tmpURL], applicationActivities: nil)
            activity.completionWithItemsHandler = { _, _, _, _ in
                try? FileManager.default.removeItem(at: tmpURL)
            }
            if let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
               var top = scene.windows.first(where: \.isKeyWindow)?.rootViewController {
                while let presented = top.presentedViewController {
                    top = presented
                }
                if let pop = activity.popoverPresentationController {
                    pop.sourceView = top.view
                    pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
                }
                top.present(activity, animated: true)
                diagnosticsFeedback = ("Diagnostics ready to share.", false)
            } else {
                try? FileManager.default.removeItem(at: tmpURL)
                UIPasteboard.general.string = content
                diagnosticsFeedback = ("Copied diagnostics logs to clipboard.", false)
            }
        } catch {
            diagnosticsFeedback = ("Export failed: \(error.localizedDescription)", true)
        }
        #endif
    }

    private func beginEnroll() {
        enrollBusy = true
        enrollError = nil
        Task {
            do {
                let ticket = try await store.startEnrollment(displayName: deviceName)
                await MainActor.run {
                    enrollBusy = false
                    if let url = Self.validatedSameOriginApproveURL(ticket.approveUrl, relayURL: store.relayURL) {
                        openURL(url)
                    } else {
                        enrollError = "Rejected enrollment URL: origin does not match configured Relay server."
                    }
                }
            } catch {
                await MainActor.run {
                    enrollBusy = false
                    enrollError = error.nyaDisplayMessage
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
    #endif
}

#if os(macOS)
private struct MacAboutUpdaterSection: View {
    @Bindable var store: FleetStore
    @ObservedObject var updater: AppUpdateBridge

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LabeledContent("Update Source") {
                Picker("", selection: $store.updateSourceMode) {
                    ForEach(UpdateSourceMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()
                .frame(width: 200)
            }
            Toggle("Automatically Check for App Updates", isOn: $updater.automaticallyChecksForUpdates)
            HStack(spacing: 10) {
                Button("Check for Updates…") {
                    updater.checkForUpdates()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!updater.canCheckForUpdates)

                Text("Feed: \(updater.activeFeedSummary)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
    }
}
#endif

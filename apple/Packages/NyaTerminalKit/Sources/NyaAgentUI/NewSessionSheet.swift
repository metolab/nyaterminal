import Foundation
import NyaCore
import SwiftUI

public struct NewSessionSheet: View {
    public let store: FleetStore
    public let initialNodeId: String?
    public let initialCwd: String?
    public let initialMode: SessionLaunchMode
    public let onCreateTerminal: (_ nodeId: String, _ cwd: String?) -> Void
    public let onCreateAgent: (
        _ nodeId: String,
        _ provider: AgentProviderKind,
        _ cwd: String?,
        _ model: String?,
        _ mode: String?,
        _ effort: String?
    ) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var launchMode: SessionLaunchMode
    @State private var selectedNodeId: String
    @State private var cwdText: String
    @State private var lastAutoFilledCwd: String
    @State private var userEditedCwd: Bool = false
    @State private var selectedProvider: AgentProviderKind
    @State private var showOverrides: Bool = false
    @State private var modelOverride: String = ""
    @State private var modeOverride: String = ""
    @State private var effortOverride: String = ""
    @State private var rememberDefault: Bool = false
    @State private var isLoadingProviders: Bool = false
    @State private var providerLoadError: String?

    private static let effortPresets = ["", "low", "medium", "high", "max"]

    public init(
        store: FleetStore,
        initialNodeId: String?,
        initialCwd: String?,
        initialMode: SessionLaunchMode,
        onCreateTerminal: @escaping (_ nodeId: String, _ cwd: String?) -> Void,
        onCreateAgent: @escaping (
            _ nodeId: String,
            _ provider: AgentProviderKind,
            _ cwd: String?,
            _ model: String?,
            _ mode: String?,
            _ effort: String?
        ) -> Void
    ) {
        self.store = store
        self.initialNodeId = initialNodeId
        self.initialCwd = initialCwd
        self.initialMode = initialMode
        self.onCreateTerminal = onCreateTerminal
        self.onCreateAgent = onCreateAgent

        let hostNodes = store.orderedHostNodes()
        let resolvedNodeId: String = {
            if let initialNodeId, hostNodes.contains(where: { $0.nodeId == initialNodeId }) {
                return initialNodeId
            }
            if let connected = hostNodes.first(where: { $0.connected }) {
                return connected.nodeId
            }
            return hostNodes.first?.nodeId ?? initialNodeId ?? ""
        }()

        _launchMode = State(initialValue: initialMode)
        _selectedNodeId = State(initialValue: resolvedNodeId)
        let seedCwd = initialCwd ?? ""
        _cwdText = State(initialValue: seedCwd)
        _lastAutoFilledCwd = State(initialValue: seedCwd)
        _selectedProvider = State(initialValue: store.preferences.defaultAgentProvider)
    }

    private var hostNodes: [CoreNodeInfo] {
        store.orderedHostNodes()
    }

    private var selectedHost: CoreNodeInfo? {
        hostNodes.first(where: { $0.nodeId == selectedNodeId })
    }

    private var cachedProviders: [CoreProviderAvailability] {
        store.agentProvidersByNode[selectedNodeId] ?? []
    }

    private var hostRecentDirectories: [String] {
        guard let host = selectedHost else { return [] }
        var seen: Set<String> = []
        var result: [String] = []
        func appendDir(_ raw: String?) {
            guard let raw else { return }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return }
            result.append(trimmed)
        }
        // Prioritize the currently active session/window on this host first.
        if let agent = store.selectedAgentSession(), agent.nodeId == host.nodeId {
            appendDir(agent.cwd)
        }
        if let win = store.selectedWindow(), win.nodeId == host.nodeId {
            appendDir(normalizedDirectoryKey(for: win))
        }
        for session in store.orderedAgentSessions(for: host) {
            appendDir(session.cwd)
        }
        for win in store.orderedWindows(for: host) {
            appendDir(normalizedDirectoryKey(for: win))
        }
        return Array(result.prefix(5))
    }

    private var canSubmit: Bool {
        guard let host = selectedHost else { return false }
        return host.connected
    }

    public var body: some View {
        VStack(spacing: 0) {
            sheetHeader

            Divider()
                .overlay(AgentTheme.hairline)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    launchModeSection
                    hostAndDirectorySection

                    if launchMode == .nativeAgent {
                        providerSelectorSection
                        overridesSection
                    }

                    Toggle("Remember launch mode as default", isOn: $rememberDefault)
                        .font(.system(size: 12.5))
                }
                .padding(18)
            }

            Divider()
                .overlay(AgentTheme.hairline)

            sheetFooter
        }
        .background(AgentTheme.canvasBackground)
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 520, minHeight: 420, idealHeight: launchMode == .nativeAgent ? 580 : 360)
        #endif
        .task(id: "\(launchMode.rawValue):\(selectedNodeId)") {
            guard launchMode == .nativeAgent, !selectedNodeId.isEmpty else { return }
            await loadProviders(for: selectedNodeId)
        }
        .onChange(of: selectedNodeId) { _, nextNodeId in
            guard !userEditedCwd else { return }
            let nextAuto: String
            if nextNodeId == initialNodeId, let initialCwd, !initialCwd.isEmpty {
                nextAuto = initialCwd
            } else if let firstRecent = hostRecentDirectories.first {
                nextAuto = firstRecent
            } else {
                nextAuto = ""
            }
            lastAutoFilledCwd = nextAuto
            cwdText = nextAuto
        }
    }

    // MARK: - Header & Footer

    private var sheetHeader: some View {
        HStack {
            Label("New Session", systemImage: launchMode.systemImage)
                .font(.system(size: 14.5, weight: .semibold))
            Spacer()
            Button("Cancel") {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(AgentTheme.chromeBackground)
    }

    private var sheetFooter: some View {
        HStack(spacing: 10) {
            if let host = selectedHost, !host.connected {
                Label("Selected host is offline", systemImage: "wifi.slash")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.orange)
            }
            Spacer()
            Button {
                launch()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: launchMode == .tui ? "terminal" : selectedProvider.systemImage)
                        .font(.system(size: 12))
                    Text(launchMode == .tui ? "Launch Terminal" : "Launch \(selectedProvider.displayName)")
                        .font(.system(size: 13, weight: .semibold))
                }
                .padding(.horizontal, 6)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!canSubmit)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(AgentTheme.chromeBackground)
    }

    // MARK: - Sections

    private var launchModeSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Session Mode")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)

            Picker("Session Mode", selection: $launchMode) {
                ForEach(SessionLaunchMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    private var hostAndDirectorySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Host")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                if hostNodes.isEmpty {
                    Text("No connected hosts available.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(AgentTheme.cardBackground, in: RoundedRectangle(cornerRadius: 7))
                } else {
                    Picker("Host", selection: $selectedNodeId) {
                        ForEach(hostNodes, id: \.nodeId) { node in
                            HStack {
                                Text(node.displayName)
                                if !node.connected {
                                    Text("(Offline)")
                                }
                            }
                            .tag(node.nodeId)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Working Directory")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if !cwdText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button("Reset (~)") {
                            userEditedCwd = true
                            cwdText = ""
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(AgentTheme.accent)
                    }
                }

                TextField("~/project or absolute path (default: ~)", text: $cwdText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12.5, design: .monospaced))
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .onChange(of: cwdText) { _, newValue in
                        if newValue != lastAutoFilledCwd {
                            userEditedCwd = true
                        }
                    }

                let quickDirs = hostRecentDirectories
                if !quickDirs.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(quickDirs, id: \.self) { dir in
                                let isSelected = cwdText.trimmingCharacters(in: .whitespacesAndNewlines) == dir
                                Button {
                                    userEditedCwd = true
                                    cwdText = dir
                                } label: {
                                    Text(AgentFormatters.compactPath(dir))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(isSelected ? AgentTheme.accent : AgentTheme.fgSoft)
                                        .lineLimit(1)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(
                                            isSelected ? AgentTheme.activeAgentBackground : AgentTheme.cardBackground,
                                            in: RoundedRectangle(cornerRadius: 4)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 4)
                                                .stroke(isSelected ? AgentTheme.accent : AgentTheme.hairline, lineWidth: 1)
                                        )
                                }
                                .buttonStyle(.plain)
                                .help(dir)
                            }
                        }
                    }
                }
            }
        }
    }

    private var providerSelectorSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Agent Provider")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if isLoadingProviders {
                    ProgressView()
                        .controlSize(.mini)
                } else if !selectedNodeId.isEmpty {
                    Button {
                        Task { await loadProviders(for: selectedNodeId) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Re-probe installed providers on host")
                }
            }

            if let err = providerLoadError, !err.isEmpty {
                Text(err)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
            }

            VStack(spacing: 8) {
                ForEach(AgentProviderKind.allCases) { provider in
                    providerCard(provider)
                }
            }
        }
    }

    private func providerCard(_ provider: AgentProviderKind) -> some View {
        let isSelected = selectedProvider == provider
        let availability = cachedProviders.first(where: { $0.provider.lowercased() == provider.rawValue })

        return Button {
            selectedProvider = provider
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: provider.systemImage)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .frame(width: 28, height: 28)
                    .background(
                        (isSelected ? Color.accentColor : Color.secondary).opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 7)
                    )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(provider.displayName)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary)

                        Text(provider.rawValue)
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(AgentTheme.subtleFill, in: Capsule())

                        Spacer(minLength: 4)

                        availabilityBadge(availability)
                    }

                    Text(provider.protocolSummary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)

                    if let version = availability?.version, !version.isEmpty {
                        Text(version)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    } else if let detail = availability?.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.45))
                    .padding(.top, 2)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                isSelected ? Color.accentColor.opacity(0.08) : AgentTheme.cardBackground,
                in: RoundedRectangle(cornerRadius: 9)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .stroke(isSelected ? Color.accentColor : AgentTheme.hairline, lineWidth: isSelected ? 1.5 : 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func availabilityBadge(_ availability: CoreProviderAvailability?) -> some View {
        if let availability {
            if availability.installed {
                Text("Installed")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(AgentTheme.statusDone)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(AgentTheme.statusDone.opacity(0.14), in: Capsule())
            } else {
                Text("Not Found")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.14), in: Capsule())
            }
        } else if isLoadingProviders {
            Text("Checking…")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(AgentTheme.subtleFill, in: Capsule())
        }
    }

    private var overridesSection: some View {
        DisclosureGroup("Initial Overrides (Optional)", isExpanded: $showOverrides) {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Model")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    TextField("Provider default", text: $modelOverride)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                }

                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Mode")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        TextField("Provider default", text: $modeOverride)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Reasoning Effort")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Picker("Effort", selection: $effortOverride) {
                            ForEach(Self.effortPresets, id: \.self) { level in
                                Text(level.isEmpty ? "Default" : level.capitalized).tag(level)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                }
            }
            .padding(.top, 8)
        }
        .font(.system(size: 12, weight: .semibold))
        .padding(10)
        .background(AgentTheme.cardBackground, in: RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .stroke(AgentTheme.hairline, lineWidth: 1)
        )
    }

    // MARK: - Actions

    private func loadProviders(for nodeId: String) async {
        guard let host = hostNodes.first(where: { $0.nodeId == nodeId }), host.connected else {
            providerLoadError = nil
            return
        }
        isLoadingProviders = true
        providerLoadError = nil
        defer { isLoadingProviders = false }
        do {
            _ = try await store.refreshAgentProviders(on: nodeId)
        } catch {
            providerLoadError = error.nyaDisplayMessage
        }
    }

    private func launch() {
        guard !selectedNodeId.isEmpty else { return }
        if rememberDefault {
            store.preferences.defaultSessionLaunchMode = launchMode
            if launchMode == .nativeAgent {
                store.preferences.defaultAgentProvider = selectedProvider
            }
        }

        let trimmedCwd = cwdText.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCwd = trimmedCwd.isEmpty ? nil : trimmedCwd

        switch launchMode {
        case .tui:
            onCreateTerminal(selectedNodeId, normalizedCwd)
        case .nativeAgent:
            let model = modelOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            let mode = modeOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            let effort = effortOverride.trimmingCharacters(in: .whitespacesAndNewlines)
            onCreateAgent(
                selectedNodeId,
                selectedProvider,
                normalizedCwd,
                model.isEmpty ? nil : model,
                mode.isEmpty ? nil : mode,
                effort.isEmpty ? nil : effort
            )
        }
        dismiss()
    }
}

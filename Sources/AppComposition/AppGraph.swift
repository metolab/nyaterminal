import CloudSync
import DesignSystem
import Domain
import FeatureFiles
import FeatureHosts
import FeatureKeys
import FeatureNotifications
import FeatureTerminal
import FeatureWorkspace
import Fleet
import Foundation
import HerdrClient
import HostCatalog
import Navigation
import Observation
import SSHHostLink
import SwiftUI
import Transfers
import Vault

/// The dependency graph: built once by the app, and injected. Nothing else creates these objects.
@MainActor
@Observable
public final class AppGraph {
    public let selection: SelectionStore
    /// What Settings shows: hosts and keys live there, with a selection of their own, so that choosing one never changes what the
    /// main window shows.
    public let settings: SelectionStore
    /// Grows each time something asks for Settings. Each shell opens it its own way: a window on a Mac, a sheet on iOS.
    public private(set) var settingsRequests = 0
    /// Whether a Mac's window shows its sidebar. The header's button and View › Toggle Sidebar change it.
    public var sidebarShown = true
    public let catalog: HostCatalog
    public let hosts: HostsModel
    public let keys: KeysModel
    public let workspace: WorkspaceModel
    public let workspaceMenuState = WorkspaceMenuState()
    public let terminals: TerminalHub
    public let files: FilesHub
    public let secrets: SecretsBackend
    public let cloud: CloudSyncController
    /// A Mac's notifications of agents that finish or wait. `nil` where the app gave no way to post them: on iOS.
    public let notices: AgentNotifier?
    public let dataDirectory: URL
    #if DEBUG
    /// Where the controls that report it are, for scripted runs to press them. See `FrameRecorder`.
    public let frameRecorder = FrameRecorder()
    /// The page of Settings a scripted run asks for. Otherwise Settings keeps its page itself.
    var automationSettingsPage: SettingsPage?
    #endif

    @ObservationIgnored private var startup: Task<Void, Never>?
    @ObservationIgnored let vault: KeyVault
    @ObservationIgnored let knownHosts: KnownHostsStore
    @ObservationIgnored let fleet: Fleet
    @ObservationIgnored private let connectivity = ConnectivityMonitor()
    @ObservationIgnored let transfers: TransferCenter
    @ObservationIgnored private var machineFollower: Task<Void, Never>?
    @ObservationIgnored private let backgroundKeeper = TransferBackgroundKeeper(time: SystemBackgroundTime())
    @ObservationIgnored private var transferFollower: Task<Void, Never>?

    /// `notices` is the system's notification center, which only the Mac app gives.
    public convenience init(notices: (any AgentNoticePosting)? = nil) {
        self.init(launch: .current(), notices: notices)
    }

    init(launch: LaunchSettings, notices poster: (any AgentNoticePosting)? = nil) {
        dataDirectory = launch.dataDirectory
        let backend = SecretsBackend.make(directory: launch.dataDirectory)
        secrets = backend
        let vault = KeyVault(store: backend.store)
        let knownHosts = KnownHostsStore(store: backend.store)
        self.vault = vault
        self.knownHosts = knownHosts
        let selection = SelectionStore()
        let settings = SelectionStore()
        let catalog = HostCatalog(directory: launch.dataDirectory)
        self.selection = selection
        self.settings = settings
        self.catalog = catalog
        let probe = ConnectionProbe(keys: vault, secrets: backend.store, knownHosts: knownHosts)
        hosts = HostsModel(dependencies: HostsDependencies(
            catalog: catalog, selection: settings, keys: vault, secrets: backend.store,
            knownHosts: knownHosts, tester: AppConnectionTester(probe: probe),
            supportsLocalMachine: LocalMachine.isSupported
        ))
        let installer = KeyInstaller(keys: vault, secrets: backend.store, knownHosts: knownHosts)
        keys = KeysModel(dependencies: KeysDependencies(
            vault: vault, catalog: catalog, selection: settings, knownHosts: knownHosts,
            installer: SSHPublicKeyInstaller(installer: installer)
        ))
        keys.onKeysChanged = { [hosts] in await hosts.refreshKeys() }
        let fleet = Fleet(
            hosts: catalog.updates(), backend: HerdrBackend(terminals: Self.herdrTerminals),
            links: AppMachineLinkFactory(keys: vault, secrets: backend.store, knownHosts: knownHosts)
        )
        self.fleet = fleet
        workspace = WorkspaceModel(dependencies: WorkspaceDependencies(
            fleet: fleet, selection: selection,
            moveMachines: { ids, target in try? await catalog.move(ids, before: target) },
            newPaneEnvironment: { TerminalLaunchEnvironment.forNewPane(dark: SystemAppearance.isDark()) }
        ))
        let preferences = TerminalPreferences(directory: launch.dataDirectory)
        let cloud = CloudSyncController(catalog: catalog, secrets: backend.observed, directory: launch.dataDirectory)
        cloud.preferences = SyncedPreferences.standard(terminal: preferences)
        self.cloud = cloud
        terminals = TerminalHub(
            fleet: fleet, renderers: GhosttyRendererFactory(preferences: preferences), preferences: preferences
        )
        let fileSystems = FleetFileSystems(fleet: fleet)
        let transfers = TransferCenter(provider: fileSystems)
        self.transfers = transfers
        files = FilesHub(dependencies: LaunchSettings.filesDependencies(fileSystems, transfers, launch: launch))
        terminals.pasteUploader = PasteUploader(provider: fileSystems)
        notices = Self.agentNotifier(poster: poster, fleet: fleet, workspace: workspace)
        wireModels()
    }

    /// Follows the fleet, and asks the workspace what a person is looking at. A scripted run gets a stand-in that reaches nothing.
    private static func agentNotifier(
        poster: (any AgentNoticePosting)?, fleet: Fleet, workspace: WorkspaceModel
    ) -> AgentNotifier? {
        guard var poster else { return nil }
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if environment[TestHookEnvironment.dataDirectory] != nil { poster = SilentNoticePoster() }
        #endif
        return AgentNotifier(dependencies: AgentNotifierDependencies(
            updates: { await fleet.updates() }, poster: poster,
            isShown: { [workspace] machine, tab in workspace.isShowing(tab: tab, on: machine) }
        ))
    }

    /// A notice a person opened: the pane its agent is in.
    private func openNotice(_ route: AppRoute) {
        if case .pane(let machine, let pane) = route {
            workspace.open(pane: pane, on: machine)
        } else {
            selection.show(route)
        }
    }

    /// Tabs closed and machines removed take their Files panels with them: open or not, and the browser with its folder.
    func forgetGoneFilesPlaces() {
        let workspace = workspace
        files.keepBrowsers { workspace.filesPlaceIsThere($0) }
        let open = selection.filesPanel.openPlaces
        let kept = open.filter { workspace.filesPlaceIsThere($0) }
        if kept != open { selection.filesPanel.openPlaces = kept }
    }

    /// What one model tells another, once all of them exist.
    private func wireModels() {
        let (workspace, fleet, selection, files) = (workspace, fleet, selection, files)
        // A surface that took the keyboard from a click: the selection in the workspace follows it.
        terminals.focusGained = { [workspace] key in workspace.selectPane(key.pane, on: key.machine) }
        // A path followed in a terminal: that machine's browser finds it, and the panel shows the browser.
        terminals.openPath = { [files] request in
            // The panel first, at the place it shows: the tab whose terminal the path was in. Its browser finds it.
            selection.showFollowedFiles(on: request.machine)
            files.browser(for: selection.filesPlace ?? .machine(request.machine)).reveal(
                FileReveal(path: request.link.path, directory: request.directory, line: request.link.line)
            )
        }
        // A key accepted in the connection test is the answer a machine in `attention` was waiting for.
        hosts.onConnectionTestPassed = { id in Task { await fleet.retry(id) } }
        // A machine added from the main window is where that window goes next.
        hosts.onSaved = { [selection] id, surface in
            if surface == .window { selection.route = .machine(id) }
        }
        selection.onSettingsRoute = { [weak self] route in self?.showSettings(route) }
        notices?.onOpen = { [weak self] route in self?.openNotice(route) }
    }

    /// Opens Settings, at a host or key if given.
    public func showSettings(_ route: AppRoute? = nil) {
        if let route { settings.route = route }
        settingsRequests += 1
    }

    /// herdr's endpoint protocol for terminals, unless `herdrControlStreams` is set in the app's defaults: the way back to one
    /// control stream per pane, kept while the endpoint is new.
    static var herdrTerminals: HerdrBackend.Terminals {
        UserDefaults.standard.bool(forKey: "herdrControlStreams") ? .controlStreams : .endpointWhereAvailable
    }

    @ObservationIgnored private var scenes = SceneActivity()

    /// One window's phase, `nil` once it is gone. Streams go only when no window can be seen, and a transfer in progress gets
    /// what time the system gives once every window has left the screen. See `SceneActivity`.
    public func scene(_ scene: UUID, changedTo phase: ScenePhase?) {
        scenes.set(scene, phase)
        terminals.setSceneActive(scenes.anyVisible)
        workspace.isLookedAt = scenes.anyDetailInFront
        terminals.setLookedAt(scenes.anyDetailInFront)
        backgroundKeeper.sceneChanged(inBackground: scenes.allInBackground)
    }

    /// A sheet over one window's detail, or none. What is under it is not being seen.
    public func scene(_ scene: UUID, covered: Bool) {
        scenes.set(scene, covered: covered)
        workspace.isLookedAt = scenes.anyDetailInFront
        terminals.setLookedAt(scenes.anyDetailInFront)
    }

    private func followTransfers() {
        guard transferFollower == nil else { return }
        let (transfers, keeper) = (transfers, backgroundKeeper)
        transferFollower = Task {
            for await records in await transfers.updates() {
                keeper.transfersChanged(active: records.contains { !$0.state.isFinal })
            }
        }
    }

    /// Transfers that wait for a machine hear about it coming back as soon as anything does.
    private func followMachines() {
        guard machineFollower == nil else { return }
        let (fleet, transfers) = (fleet, transfers)
        machineFollower = Task {
            var epochs: [MachineID: UInt64] = [:]
            for await snapshot in await fleet.updates() {
                for machine in snapshot.machines where epochs[machine.machine] != machine.onlineEpoch {
                    epochs[machine.machine] = machine.onlineEpoch
                    await transfers.connectivityChanged(on: machine.machine)
                }
            }
        }
    }

    /// Loads everything from disk. Runs once, when the first window appears.
    public func start() async {
        if startup == nil {
            startup = Task {
                await catalog.load()
                await addLocalMachineOnFirstRun()
                await runTestHooks()
                await keys.refresh()
                await hosts.start()
                // Not over a catalog that could not be read: what iCloud brings could not be written, and the engine would not
                // bring it again.
                if catalog.loadState == .loaded {
                    await cloud.start { [weak self] event in await self?.cloudChanged(event) }
                }
                workspace.start()
                notices?.start()
                terminals.start()
                files.start()
                followMachines()
                followTransfers()
                await fleet.start()
                connectivity.start { [fleet] in await fleet.retryBackingOff() }
            }
        }
        await startup?.value
    }

    /// A Mac's own herdr is in the list from the start, once. If a person deletes it, it stays deleted. It only looks: connecting reads
    /// the server's state and attaches nothing until a pane is opened.
    private func addLocalMachineOnFirstRun() async {
        guard catalog.isFirstRun, catalog.loadState == .loaded, let host = LocalMachine.firstRunHost() else { return }
        try? await catalog.upsert(host)
    }

    /// What iCloud brought in that a model keeps a copy of. Machines need nothing: the fleet and the lists follow the catalog.
    private func cloudChanged(_ event: SyncEvent) async {
        switch event {
        case .keysChanged:
            await keys.refresh()
            await hosts.refreshKeys()
        case .knownHostsChanged:
            // A machine that stopped at an unknown host key may have had it accepted on another device.
            for machine in await fleet.currentSnapshot().machines {
                if case .attention = machine.connection { await fleet.retry(machine.machine) }
            }
        case .status:
            break
        }
    }

    /// Foreground, Mac wake: no need to sit out a backoff from before, and pushes may have been missed.
    public func connectivityMayHaveChanged() {
        cloud.syncNow()
        let (fleet, transfers) = (fleet, transfers)
        Task {
            await fleet.retryBackingOff()
            for machine in await fleet.currentSnapshot().machines {
                await transfers.connectivityChanged(on: machine.machine)
            }
        }
    }

    public var commands: AppCommandActions {
        AppCommandActions(graph: self)
    }
}

/// What the app's menus and shortcuts do. A host's commands act on the one Settings shows, or else on the machine the main
/// window shows, and open Settings, where their answers appear.
@MainActor
public struct AppCommandActions {
    fileprivate let graph: AppGraph

    private var host: Domain.Host? {
        graph.hosts.selectedHost ?? graph.selection.route?.liveMachine.flatMap(graph.catalog.host(id:))
    }

    public var hasSelectedHost: Bool { host != nil }
    public var hasSelectedKey: Bool { graph.keys.selectedKey != nil }

    /// What a Mac's Delete (⌘⌫) sends along the responder chain first: a Files list with the keyboard deletes its selected files, as
    /// the Finder's ⌘⌫ does, and only otherwise is it the host's or key's (`deleteSelection`).
    public static let deleteSelectedFiles = FileListActions.deleteSelectedFiles

    public func newHost() { graph.hosts.beginAdd(on: .window) }

    public func generateKey() {
        graph.showSettings()
        graph.keys.beginGenerate()
    }

    public func importKey() {
        graph.showSettings()
        graph.keys.beginImport()
    }

    public func testSelectedHost() {
        guard let host else { return }
        graph.showSettings(.host(host.id))
        graph.hosts.startTest(host)
    }

    public func editSelectedHost() {
        guard let host else { return }
        graph.showSettings(.host(host.id))
        graph.hosts.beginEdit(host)
    }

    public func deleteSelection() {
        if let host = graph.hosts.selectedHost {
            graph.showSettings()
            graph.hosts.requestDelete(host)
        } else if let key = graph.keys.selectedKey {
            graph.showSettings()
            graph.keys.requestDelete(key)
        }
    }
}

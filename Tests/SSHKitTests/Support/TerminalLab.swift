import AppKit
import Darwin
import Domain
@testable import FeatureTerminal
import Fleet
import Foundation
import HerdrClient
import HostLink
import MachineRuntime
import SSHHostLink
import SwiftUI
import Testing
import Vault

// The real stack for terminals: real SSH, real herdr, real libghostty surfaces in real windows, rendered text read back with
// `readViewportText`. Runs against a fixture on this Mac, or lyn when `NYA_E2E_HOST` is set. Both only ever in session `nyatest`.

/// Refuses anything that is not explicitly about session `nyatest`, and counts what goes through. Every link the lab uses is
/// wrapped in this, so a mistake here fails a test instead of reaching a real session. M3 is where such a mistake could take a
/// person's live pane: `--takeover` on a default-session pane does exactly that.
final class GuardedLink: HostLink, Sendable {
    let inner: any HostLink
    let log: LinkLog
    /// The only place its file system may touch.
    let fileRoot: String

    init(inner: any HostLink, log: LinkLog, fileRoot: String = "/tmp/nyatest") {
        self.inner = inner
        self.log = log
        self.fileRoot = fileRoot
    }

    func openSocket(_ path: RemotePath) async throws -> any ByteStream {
        guard path.description.contains("/herdr/sessions/nyatest/") else {
            await log.refuse("socket \(path)")
            throw HostLinkError.protocolFailure("refused socket outside session nyatest: \(path)")
        }
        let stream = try await inner.openSocket(path)
        guard path.description.hasSuffix("-client.sock") else { return stream }
        // A tab's viewer on herdr's endpoint: counted and checked for closing, as control streams are.
        await log.endpointOpened()
        return CountingStream(inner: stream, log: log)
    }

    func exec(_ command: RemoteCommand) async throws -> any ByteStream {
        let line = command.commandLine
        // Discovery is a fixed `sh -c` that gets the session as an argument. Anything that runs herdr names the session.
        if line.contains("herdr"), !line.contains("herdr-locate"), !line.contains("--session' 'nyatest'") {
            await log.refuse(line)
            throw HostLinkError.protocolFailure("refused command outside session nyatest: \(line)")
        }
        await log.exec(line)
        let stream = try await inner.exec(command)
        guard line.contains("'terminal' 'session' 'control'") else { return stream }
        return CountingStream(inner: stream, log: log)
    }

    func fileSystem() async throws -> any RemoteFileSystem {
        GuardedFileSystem(inner: try await inner.fileSystem(), roots: [fileRoot], log: log)
    }
}

/// Counts control streams, and what was written on them.
final class CountingStream: ByteStream, Sendable {
    let inner: any ByteStream
    let log: LinkLog
    private let id = UUID()

    init(inner: any ByteStream, log: LinkLog) {
        self.inner = inner
        self.log = log
        Task { await log.opened(id) }
    }

    func read() async throws -> Data? { try await inner.read() }

    func write(_ data: Data) async throws {
        await log.wrote(data)
        try await inner.write(data)
    }

    func closeWrite() async throws { try await inner.closeWrite() }

    func close() async {
        await inner.close()
        await log.closed(id)
    }

    func exitStatus() async throws -> RemoteExitStatus? { try await inner.exitStatus() }
    func stderrTail() async -> Data { await inner.stderrTail() }
}

actor LinkLog {
    private(set) var refused: [String] = []
    private(set) var controls: [String] = []
    /// Connections to herdr's client socket, one per tab shown.
    private(set) var endpoints = 0
    private(set) var written: [String] = []
    private var open = Set<UUID>()

    func refuse(_ what: String) { refused.append(what) }
    func endpointOpened() { endpoints += 1 }

    func exec(_ line: String) {
        if line.contains("'terminal' 'session' 'control'") { controls.append(line) }
    }

    func opened(_ id: UUID) { open.insert(id) }
    func closed(_ id: UUID) { open.remove(id) }
    func wrote(_ data: Data) { written.append(String(decoding: data, as: UTF8.self)) }
    var openCount: Int { open.count }
    func writes(containing text: String) -> Int { written.filter { $0.contains(text) }.count }
}

struct GuardedLinks: MachineLinkFactory {
    let vault: KeyVault
    let secrets: any SecretStore
    let knownHosts: KnownHostsStore
    let log: LinkLog
    var fileRoot = "/tmp/nyatest"

    func makeLink(for host: Domain.Host) async -> MachineLinkHandle {
        let link = SSHHostLink.forMachineRuntime(host: host, keys: vault, secrets: secrets, knownHosts: knownHosts)
        return MachineLinkHandle(link: GuardedLink(inner: link, log: log, fileRoot: fileRoot)) { await link.close() }
    }
}

struct LabTimeout: Error, CustomStringConvertible {
    let description: String
}

/// Off every screen, so that a test run does not flash in front of the person at this Mac. The window is real and ordered in, so a
/// surface gets its size and draws. `NYA_TERMINAL_ONSCREEN=1` brings them back, for watching a run.
private let labOriginX: CGFloat = ProcessInfo.processInfo.environment["NYA_TERMINAL_ONSCREEN"] == nil ? -30_000 : 40

/// One pane on screen, in its own window, through the same view the app uses.
@MainActor
final class LabPane {
    let window: NSWindow
    let key: TerminalPaneKey
    let hub: TerminalHub
    private let host: NSHostingView<AnyView>

    init(
        hub: TerminalHub, machine: MachineID, pane: Pane, size: CGSize, offset: CGFloat = 0, showsWholeTab: Bool = true
    ) {
        self.hub = hub
        key = TerminalPaneKey(machine: machine, pane: pane.id)
        let context = TerminalPaneContext(
            machine: machine, pane: pane, isSelected: true, isLive: true, showsWholeTab: showsWholeTab
        )
        host = NSHostingView(rootView: AnyView(TerminalPaneView(hub: hub, context: context)))
        window = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: labOriginX + offset, y: 40 + offset), size: size),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        // An off-screen window's own animation in or out never ends: AppKit keeps a global queue thread waiting on it for good,
        // and at the process's 70 (kern.wq_max_constrained_threads) nothing sent to a global queue runs, a dial included. It is
        // why check.sh hung on November 7 and 10, with every end-to-end test waiting.
        window.animationBehavior = .none
        window.contentView = host
        window.orderFrontRegardless()
    }

    var session: TerminalPaneSession { hub.session(for: key) }

    func close() {
        window.contentView = nil
        window.close()
    }

    func resize(to size: CGSize) {
        window.setContentSize(size)
    }

    /// As a person types, through libghostty's key handling where it has one, and as bytes for the rest.
    func type(_ text: String) {
        session.sendInput(Data(text.utf8))
    }

    /// The rendered screen, with the parser caught up, and trailing blanks gone.
    var screen: String {
        session.waitUntilParsed()
        return (session.viewportText() ?? "").components(separatedBy: "\n")
            .map { line in
                var line = line
                while line.last == " " { line.removeLast() }
                return line
            }
            .joined(separator: "\n")
    }

    func waitForScreen(
        _ what: String, within limit: Duration = .seconds(20), _ condition: (String) -> Bool
    ) async throws {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < limit {
            if condition(screen) { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        throw LabTimeout(description: "timed out waiting for \(what). Status \(session.status). Screen:\n\(screen)")
    }

    func waitForStatus(
        _ what: String, within limit: Duration = .seconds(30), _ condition: (TerminalPaneStatus) -> Bool
    ) async throws {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < limit {
            if condition(session.status) { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        throw LabTimeout(description: "timed out waiting for \(what). Status \(session.status). Screen:\n\(screen)")
    }

    func waitForPrompt() async throws {
        try await waitForStatus("live") { $0 == .live }
        try await waitForScreen("a prompt") { $0.contains("$") || $0.contains("%") || $0.contains("#") }
    }
}

/// A machine, its fleet and hub.
@MainActor
final class TerminalLab {
    let host: Domain.Host
    let log: LinkLog
    let fleet: Fleet
    let hub: TerminalHub
    let outside: any HostLink
    private let outsideClose: @Sendable () async -> Void
    /// Where the socket must be, for the check before any `--takeover`.
    let socketPrefix: String?
    private var panes: [LabPane] = []

    convenience init(
        host: Domain.Host, keys: KeyVault, secrets: any SecretStore, knownHosts: KnownHostsStore, socketPrefix: String?,
        limits: TerminalLimits = .standard, fileRoot: String = "/tmp/nyatest", terminals: HerdrBackend.Terminals = .controlStreams
    ) {
        let log = LinkLog()
        let outsideLink = SSHHostLink.forMachineRuntime(host: host, keys: keys, secrets: secrets, knownHosts: knownHosts)
        self.init(
            host: host, log: log,
            links: GuardedLinks(vault: keys, secrets: secrets, knownHosts: knownHosts, log: log, fileRoot: fileRoot),
            outside: GuardedLink(inner: outsideLink, log: LinkLog(), fileRoot: fileRoot),
            outsideClose: { await outsideLink.close() },
            socketPrefix: socketPrefix, limits: limits, terminals: terminals
        )
    }

    /// - Parameter outside: how the test itself asks the machine things, as another client would. Guarded as well.
    init(
        host: Domain.Host, log: LinkLog, links: any MachineLinkFactory, outside: any HostLink,
        outsideClose: @escaping @Sendable () async -> Void, socketPrefix: String?, limits: TerminalLimits,
        terminals: HerdrBackend.Terminals = .controlStreams
    ) {
        _ = NSApplication.shared
        // No Dock icon and no menu bar for a test run.
        NSApp.setActivationPolicy(.prohibited)
        self.host = host
        self.log = log
        self.socketPrefix = socketPrefix
        var configuration = RuntimeConfiguration()
        configuration.backoffPolicy = BackoffPolicy(base: .milliseconds(500), maximum: .seconds(3))
        let (hosts, continuation) = AsyncStream.makeStream(of: [Domain.Host].self)
        continuation.yield([host])
        fleet = Fleet(hosts: hosts, backend: HerdrBackend(terminals: terminals), links: links, configuration: configuration)
        let preferences = TerminalPreferences(directory: nil)
        hub = TerminalHub(
            fleet: fleet, renderers: GhosttyRendererFactory(preferences: preferences), preferences: preferences,
            limits: limits
        )
        self.outside = outside
        self.outsideClose = outsideClose
    }

    var machine: MachineID { host.id }

    func snapshot() async -> MachineSnapshot? {
        await fleet.currentSnapshot().machine(machine)
    }

    func start() async {
        await fleet.start()
        hub.start()
    }

    func waitForMachine(
        _ what: String, within limit: Duration = .seconds(45), _ condition: (MachineSnapshot) -> Bool
    ) async throws {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < limit {
            if let machine = await snapshot(), condition(machine) { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw LabTimeout(description: "timed out waiting for \(what): \(String(describing: await snapshot()?.connection))")
    }

    /// Asks `herdr --session nyatest` something from outside the app, as another client would.
    @discardableResult
    func herdr(_ arguments: String, herdrPath: String) async throws -> String {
        let stream = try await outside.exec(RemoteCommand(loginShellLine: "\(herdrPath) '--session' 'nyatest' \(arguments)"))
        let output = try await stream.readToEnd()
        await stream.close()
        return String(decoding: output, as: UTF8.self)
    }

    /// The fixture's socket, if this machine is a fixture. A local `--takeover` anywhere else could be a person's live pane.
    func confirmSafeToControl() async throws {
        let socket = await snapshot()?.location?.serverAddress ?? ""
        #expect(socket.contains("/herdr/sessions/nyatest/"), "socket \(socket)")
        if let socketPrefix { try #require(socket.hasPrefix(socketPrefix), "socket \(socket) is outside the fixture") }
    }

    func show(
        _ pane: Pane, size: CGSize = CGSize(width: 900, height: 560), offset: CGFloat = 0, showsWholeTab: Bool = true
    ) -> LabPane {
        let shown = LabPane(hub: hub, machine: machine, pane: pane, size: size, offset: offset, showsWholeTab: showsWholeTab)
        panes.append(shown)
        return shown
    }

    func hide(_ pane: LabPane) {
        pane.close()
        panes.removeAll { $0 === pane }
    }

    func finish() async {
        for pane in panes { pane.close() }
        panes = []
        await hub.stop()
        await fleet.stop()
        await outsideClose()
        #expect(await log.refused == [], "something tried to leave session nyatest")
        #expect(await log.openCount == 0, "control streams left open")
    }
}

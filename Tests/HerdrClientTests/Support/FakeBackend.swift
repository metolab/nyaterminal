import Domain
import Foundation
import HostLink
import MachineRuntime
import TerminalBackend

/// A backend in the test's hand, with nothing of herdr in it: the second implementation that keeps `TerminalBackend` honest.
/// What it does next is `FakeBackendScript`'s.
struct FakeBackend: TerminalBackend {
    let script: FakeBackendScript

    var kind: BackendKind { FakeBackendScript.kind }

    func machine(for host: Domain.Host, timing: SessionTiming, continuing shown: SessionSnapshot?) -> any BackendMachine {
        FakeBackendMachine(script: script)
    }
}

/// What the fake backend does, and what was asked of it.
actor FakeBackendScript {
    static let kind = BackendKind(rawValue: "fake")

    /// Thrown by the next connects, one each, before they succeed.
    var connectFailures: [MachineFailure] = []
    var session = SessionSnapshot()
    let info = BackendInfo(
        kind: FakeBackendScript.kind, versionText: "1.2.3", protocolVersion: 1, supportsTerminalMouse: true
    )
    let location = BackendLocation(binaryPath: "/opt/fake/bin/fake", serverAddress: "fake://box")
    private(set) var connects = 0
    private(set) var closes = 0
    private(set) var performed: [WorkspaceOperation] = []
    private(set) var serverStarts = 0
    private var sink: (any BackendSink)?
    private var generation: UInt64 = 0
    private var followEnds = false
    /// While set, `start` waits: the runtime stays in `syncing` for a test to see.
    private var holdsStart = false

    func setSession(_ session: SessionSnapshot) {
        self.session = session
    }

    func failNextConnects(_ failures: [MachineFailure]) {
        connectFailures = failures
    }

    fileprivate func connect(_ sink: any BackendSink) async throws {
        connects += 1
        self.sink = sink
        await sink.located(location)
        if !connectFailures.isEmpty { throw connectFailures.removeFirst() }
        followEnds = false
        await sink.reached(info)
    }

    func holdStart(_ hold: Bool) {
        holdsStart = hold
    }

    fileprivate func startIsHeld() -> Bool {
        holdsStart
    }

    fileprivate func start() async {
        await publish(session, synced: true)
    }

    /// Hands the runtime a session, as a backend that moved it would. `generation` is the next one unless given.
    func publish(_ session: SessionSnapshot, synced: Bool = false, generation chosen: UInt64? = nil) async {
        self.session = session
        let generation = chosen ?? self.generation + 1
        self.generation = max(self.generation, generation)
        await sink?.sessionChanged(session, synced: synced, generation: generation)
    }

    /// Ends the connection that is following, as a server going away would.
    func endFollow() {
        followEnds = true
    }

    fileprivate func shouldEndFollow() -> Bool {
        followEnds
    }

    fileprivate func perform(_ operation: WorkspaceOperation) -> WorkspaceOperationOutcome {
        performed.append(operation)
        return WorkspaceOperationOutcome(workspace: WorkspaceID("made"))
    }

    fileprivate func noteClose() {
        closes += 1
    }

    fileprivate func noteServerStart() {
        serverStarts += 1
    }
}

private struct FakeBackendMachine: BackendMachine {
    let script: FakeBackendScript

    func connect(over link: any HostLink, sink: any BackendSink) async throws -> any BackendConnection {
        try await script.connect(sink)
        return FakeBackendConnection(script: script)
    }

    func classify(_ error: any Error) -> MachineFailure {
        error as? MachineFailure ?? .protocolError("\(error)")
    }

    func startServer(over link: any HostLink) async {
        await script.noteServerStart()
    }

    func handOffServer(over link: any HostLink) async throws {}

    func binaryVersion(over link: any HostLink) async -> String? { "1.2.4" }

    func update(over link: any HostLink) async throws -> BackendUpdateOutcome {
        BackendUpdateOutcome(version: "1.2.4", output: "updated")
    }
}

private struct FakeBackendConnection: BackendConnection {
    let script: FakeBackendScript

    func start() async throws {
        while await script.startIsHeld() {
            try await Task.sleep(for: .milliseconds(5))
        }
        await script.start()
    }

    /// Until the script ends it, or the runtime cancels it.
    func follow() async throws {
        while await !script.shouldEndFollow() {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func perform(_ operation: WorkspaceOperation) async throws -> WorkspaceOperationOutcome {
        await script.perform(operation)
    }

    func terminalAccess(machine: MachineID) throws -> TerminalAccess {
        throw MachineCommandError.notApplicable
    }

    func close() async {
        await script.noteClose()
    }
}

/// A link with nothing behind it: the fake backend never uses one.
struct NoLinkFactory: MachineLinkFactory {
    func makeLink(for host: Domain.Host) async -> MachineLinkHandle {
        MachineLinkHandle(link: NoLink(), close: {})
    }
}

private struct NoLink: HostLink {
    func openSocket(_ path: RemotePath) async throws -> any ByteStream { throw HostLinkError.closed }
    func exec(_ command: RemoteCommand) async throws -> any ByteStream { throw HostLinkError.closed }
    func fileSystem() async throws -> any RemoteFileSystem { throw HostLinkError.closed }
}

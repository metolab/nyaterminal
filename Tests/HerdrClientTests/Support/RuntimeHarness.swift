import Domain
import Foundation
import HostLink
import MachineRuntime

struct FakeLinkFactory: MachineLinkFactory {
    let server: FakeHerdr
    let closes: CloseCounter

    func makeLink(for host: Domain.Host) async -> MachineLinkHandle {
        MachineLinkHandle(link: FakeLink(server: server)) { await closes.note() }
    }
}

actor CloseCounter {
    private(set) var count = 0
    func note() { count += 1 }
}

/// Short timings, so that tests are about behavior and not about waiting.
func quickConfiguration() -> RuntimeConfiguration {
    var configuration = RuntimeConfiguration()
    configuration.backoffPolicy = BackoffPolicy(base: .milliseconds(10), maximum: .milliseconds(50), jitter: 0)
    configuration.refreshDebounce = .milliseconds(5)
    configuration.paneSubscriptionDebounce = .milliseconds(5)
    configuration.periodicResync = .seconds(600)
    configuration.refreshRetryDelay = .milliseconds(5)
    configuration.limits.requestTimeout = .seconds(2)
    configuration.limits.subscribeTimeout = .seconds(2)
    configuration.locateTimeout = .seconds(2)
    return configuration
}

func testHost(name: String = "box", session: String? = "nyatest", id: MachineID = MachineID()) -> Domain.Host {
    Domain.Host(
        id: id, name: name, address: "\(name).example", user: "me", auth: .password(secretID: "x"), herdrSession: session
    )
}

/// A small session, as a `session.snapshot` result.
func snapshotJSON(workspaces: [String] = ["w1"], panesPerWorkspace: Int = 1, status: String = "idle") -> String {
    var workspaceRecords: [String] = []
    var tabs: [String] = []
    var panes: [String] = []
    for workspace in workspaces {
        workspaceRecords.append(
            #"{"workspace_id":"\#(workspace)","number":1,"label":"\#(workspace)","focused":false,"pane_count":\#(panesPerWorkspace),"tab_count":1,"active_tab_id":"\#(workspace):t1","agent_status":"\#(status)"}"#
        )
        tabs.append(
            #"{"tab_id":"\#(workspace):t1","workspace_id":"\#(workspace)","number":1,"label":"1","focused":false,"pane_count":\#(panesPerWorkspace),"agent_status":"\#(status)"}"#
        )
        for pane in 1...panesPerWorkspace {
            panes.append(
                #"{"pane_id":"\#(workspace):p\#(pane)","terminal_id":"term_\#(workspace)\#(pane)","workspace_id":"\#(workspace)","tab_id":"\#(workspace):t1","focused":false,"agent_status":"\#(status)","revision":1}"#
            )
        }
    }
    return #"{"type":"session_snapshot","snapshot":{"version":"0.9.0","protocol":22,"workspaces":[\#(workspaceRecords.joined(separator: ","))],"tabs":[\#(tabs.joined(separator: ","))],"panes":[\#(panes.joined(separator: ","))],"layouts":[],"agents":[]}}"#
}

/// Records every state a runtime goes through, in order.
actor StateLog {
    private(set) var states: [MachineConnectionState] = []
    private var watcher: Task<Void, Never>?

    func watch(_ runtime: MachineRuntime) async {
        let updates = await runtime.updates()
        watcher = Task { [weak self] in
            for await update in updates {
                await self?.note(update.connection)
            }
        }
    }

    private func note(_ state: MachineConnectionState) {
        if states.last != state { states.append(state) }
    }

    func contains(_ predicate: @Sendable (MachineConnectionState) -> Bool) -> Bool {
        states.contains(where: predicate)
    }

    func end() { watcher?.cancel() }
}

extension MachineConnectionState {
    var isBackoff: Bool {
        if case .backoff = self { return true }
        return false
    }

    var backoffAttempt: Int? {
        if case .backoff(let info) = self { return info.attempt }
        return nil
    }

    var failure: MachineFailure? {
        switch self {
        case .backoff(let info): info.failure
        case .attention(let failure): failure
        default: nil
        }
    }
}

/// A runtime on the fake, with the usual waits.
struct RuntimeHarness {
    let server: FakeHerdr
    let closes = CloseCounter()
    let runtime: MachineRuntime
    let log = StateLog()

    init(server: FakeHerdr? = nil, session: String? = "nyatest", configuration: RuntimeConfiguration = quickConfiguration()) throws {
        let server = try server ?? FakeHerdr()
        self.server = server
        runtime = MachineRuntime(
            host: testHost(session: session), links: FakeLinkFactory(server: server, closes: closes),
            configuration: configuration
        )
    }

    func start() async {
        await log.watch(runtime)
        await runtime.start()
    }

    func untilOnline(_ what: String = "the machine to go online") async throws {
        try await eventually(what) { await runtime.snapshot.connection == .online }
    }

    func until(_ what: String, _ condition: @Sendable (MachineSnapshot) -> Bool) async throws {
        try await eventually(what) { condition(await runtime.snapshot) }
    }

    func stop() async {
        await runtime.stop()
        await log.end()
    }
}

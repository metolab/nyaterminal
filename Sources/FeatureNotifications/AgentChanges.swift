import Domain
import Fleet
import Foundation
import MachineRuntime

/// One agent, wherever its pane is: herdr keeps a terminal's id when its pane moves to another tab, so that is the key where
/// herdr gives one, and the pane's id where it does not.
public struct AgentKey: Hashable, Sendable {
    public let machine: MachineID
    let terminal: String

    init(machine: MachineID, pane: Pane) {
        self.machine = machine
        terminal = pane.terminalID.map { "terminal:\($0.rawValue)" } ?? "pane:\(pane.id.rawValue)"
    }

    /// The system's identifier for this agent's notification. One each: a newer one takes the place of the last.
    public var noticeID: String { "agent/\(machine.rawValue.uuidString)/\(terminal)" }

    /// Whether `pane` on `machine` is this agent.
    func matches(_ pane: Pane, on machine: MachineID) -> Bool {
        self == AgentKey(machine: machine, pane: pane)
    }
}

/// What happened to an agent that a person may want to hear of.
enum AgentChange: Hashable, Sendable {
    /// Done from working, blocked or idle: it finished, and nobody has looked.
    case finished(AgentKey)
    /// Waiting for a person: a permission, a question.
    case blocked(AgentKey)
    /// No longer done or blocked: looked at, back at work, or its pane closed. What was said of it is out of date.
    case over(AgentKey)
}

/// Fleet snapshots in, each agent's changes out, once. Pure.
///
/// A resync must not say again what was said: the first look at a machine, and at a pane, only learns what is. Only an online
/// machine with a fresh session counts, since a stale one repeats what was true. What is known outlives a disconnect, so that
/// an agent last seen working and done after it comes back finished meanwhile, and is told once. `unknown` overwrites nothing.
struct AgentChanges: Sendable {
    private var known: [MachineID: [AgentKey: AgentStatus]] = [:]

    mutating func follow(_ fleet: FleetSnapshot) -> [AgentChange] {
        var changes: [AgentChange] = []
        for machine in fleet.machines where machine.connection == .online && !machine.isStale {
            guard let session = machine.session else { continue }
            changes += follow(session, on: machine.machine)
        }
        // A machine taken out of the list: whatever it had out is over.
        let present = Set(fleet.machines.map(\.machine))
        for (machine, agents) in known where !present.contains(machine) {
            changes += agents.filter { Self.isOut($0.value) }.keys.map(AgentChange.over)
            known[machine] = nil
        }
        return changes
    }

    private mutating func follow(_ session: SessionSnapshot, on machine: MachineID) -> [AgentChange] {
        let before = known[machine]
        var now: [AgentKey: AgentStatus] = [:]
        var changes: [AgentChange] = []
        for pane in session.panes {
            let key = AgentKey(machine: machine, pane: pane)
            let last = before?[key]
            let status = pane.agentStatus == .unknown ? last ?? .unknown : pane.agentStatus
            now[key] = status
            if let last, let change = Self.change(of: key, from: last, to: status) { changes.append(change) }
        }
        for (key, status) in before ?? [:] where now[key] == nil && Self.isOut(status) {
            changes.append(.over(key))
        }
        known[machine] = now
        return changes
    }

    private static func change(of key: AgentKey, from last: AgentStatus, to status: AgentStatus) -> AgentChange? {
        guard last != status else { return nil }
        switch status {
        case .done:
            // From idle, a whole turn went by between two looks.
            return last == .unknown ? nil : .finished(key)
        case .blocked:
            return .blocked(key)
        case .idle, .working, .unknown:
            return isOut(last) ? .over(key) : nil
        }
    }

    /// Something a notification may be out about.
    private static func isOut(_ status: AgentStatus) -> Bool {
        status == .done || status == .blocked
    }
}

import Domain
import Foundation
import HerdrClient
import Testing

@Suite struct EventDecodingTests {
    private func decode(_ text: String) -> HerdrEvent {
        HerdrEvent.decode(line: Data(text.utf8))
    }

    @Test func everyRecordedEventDecodes() throws {
        let lines = try fixtureLines("events.ndjson")
        let events = lines.map(HerdrEvent.decode(line:))
        #expect(events.count == lines.count)
        for (event, line) in zip(events, lines) {
            switch event {
            case .undecodable, .unknown: Issue.record("did not decode: \(String(decoding: line, as: UTF8.self))")
            default: break
            }
        }
        #expect(events.contains { if case .workspaceCreated = $0 { true } else { false } })
        #expect(events.contains { if case .paneAgentStatusChanged = $0 { true } else { false } })
    }

    @Test func bothWireFormsDecode() {
        #expect(decode(#"{"event":"workspace_renamed","data":{"type":"workspace_renamed","workspace_id":"w1","label":"a"}}"#)
            == .workspaceRenamed(WorkspaceID("w1"), label: "a"))
        #expect(decode(#"{"event":"pane.agent_status_changed","data":{"pane_id":"w1:p1","workspace_id":"w1","agent_status":"working","agent":"cursor"}}"#)
            == .paneAgentStatusChanged(PaneID("w1:p1"), status: .working, agent: "cursor", displayAgent: nil, title: nil))
    }

    /// An integration's name for the agent comes beside herdr's id and does not replace it.
    @Test func aReportedAgentNameKeepsHerdrsID() {
        let line = #"{"event":"pane_agent_status_changed","data":{"pane_id":"w1:p1","agent_status":"idle","agent":"claude","display_agent":"Claude"}}"#
        #expect(decode(line)
            == .paneAgentStatusChanged(PaneID("w1:p1"), status: .idle, agent: "claude", displayAgent: "Claude", title: nil))
    }

    @Test func unknownEventsDoNoHarmAndBadOnesAreGaps() {
        #expect(decode(#"{"event":"quantum_entangled","data":{"spin":1}}"#) == .unknown("quantum_entangled"))
        #expect(decode(#"{"event":"pane_closed","data":{"workspace_id":"w1"}}"#) == .undecodable("pane_closed"))
        if case .undecodable = decode("][ not json") {} else { Issue.record("expected undecodable") }
        if case .undecodable = decode(#"{"no":"event"}"#) {} else { Issue.record("expected undecodable") }
    }

    @Test func extraFieldsInEventsAreIgnored() {
        #expect(decode(#"{"event":"tab_closed","extra":1,"data":{"tab_id":"w1:t2","workspace_id":"w1","new":{"x":[]}}}"#)
            == .tabClosed(TabID("w1:t2")))
    }
}

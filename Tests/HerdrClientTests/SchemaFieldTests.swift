import Domain
import Foundation
import HerdrClient
import Testing

/// herdr ignores fields it does not know, so a wrong name fails silently, and acts on the wrong thing.
/// These check each request against the schema recorded from a real 0.9.0: `herdr api schema --json`.
@Suite struct SchemaFieldTests {
    private static let paneID = PaneID("w1:p1")
    private static let tabID = TabID("w1:t1")
    private static let workspaceID = WorkspaceID("w1")

    /// Every request the client can build. A new one in `HerdrRequest` belongs here.
    private static let requests: [HerdrRequest] = [
        .ping, .snapshot, .exportLayout(tab: tabID),
        .createWorkspace(label: "a", cwd: "/tmp"), .renameWorkspace(workspaceID, label: "a"),
        .moveWorkspace(workspaceID, toIndex: 1), .closeWorkspace(workspaceID),
        .createTab(in: workspaceID, label: "a", cwd: "/tmp"), .renameTab(tabID, label: "a"),
        .moveTab(tabID, toIndex: 1), .closeTab(tabID), .focusTab(tabID),
        .splitPane(paneID, direction: .right, cwd: "/tmp"), .splitPane(paneID, direction: .down),
        .closePane(paneID), .getPane(paneID), .renamePane(paneID, label: "a"), .renamePane(paneID, label: nil),
        .swapPanes(paneID, with: PaneID("w1:p2")), .subscribe(HerdrSubscription.scroll(of: paneID)),
        .subscribe(HerdrSubscription.lifecycle + HerdrSubscription.agentStatus(of: [paneID])),
        .createWorkspace(label: nil, cwd: nil, environment: environment),
        .createTab(in: workspaceID, label: nil, cwd: nil, environment: environment),
        .splitPane(paneID, direction: .down, environment: environment)
    ]
    private static let environment = ["COLORFGBG": "0;15"]

    private func schema() throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: fixture("api-schema-0.9.0.request.json")) as? [String: Any]
        return try #require(object?["request"] as? [String: Any])
    }

    private func paramsDefinition(method: String, schema: [String: Any]) throws -> [String: Any] {
        let cases = try #require(schema["oneOf"] as? [[String: Any]])
        let entry = try #require(cases.first {
            (($0["properties"] as? [String: Any])?["method"] as? [String: Any])?["const"] as? String == method
        }, "no method \(method) in the schema")
        let params = try #require((entry["properties"] as? [String: Any])?["params"] as? [String: Any])
        let reference = try #require(params["$ref"] as? String)
        let name = try #require(reference.split(separator: "/").last.map(String.init))
        let definitions = try #require(schema["$defs"] as? [String: Any])
        return try #require(definitions[name] as? [String: Any], "\(name) is missing")
    }

    /// The problems with one request: unknown fields, and required ones it lacks.
    private func problems(with request: HerdrRequest, schema: [String: Any]) throws -> [String] {
        let definition = try paramsDefinition(method: request.method, schema: schema)
        let known = Set(((definition["properties"] as? [String: Any]) ?? [:]).keys)
        let required = Set((definition["required"] as? [String]) ?? [])
        let sent = Set(request.params.keys)
        return sent.subtracting(known).map { "\(request.method): unknown field \($0)" }
            + required.subtracting(sent).map { "\(request.method): lacks \($0)" }
    }

    @Test func everyRequestUsesOnlyFieldsTheServerKnows() throws {
        let schema = try schema()
        var found: [String] = []
        for request in Self.requests {
            found += try problems(with: request, schema: schema)
        }
        #expect(found == [])
    }

    /// The check itself works: this is the bug from M0, where `pane_id` split a pane in another workspace.
    @Test func theWrongSplitFieldIsCaught() throws {
        let wrong = HerdrRequest(method: "pane.split", params: ["pane_id": .string("w1:p1"), "direction": .string("right")])
        #expect(try problems(with: wrong, schema: schema()) == ["pane.split: unknown field pane_id"])
    }

    /// "New Agent" is out of scope for good, so the methods that start one have no way in.
    @Test func noRequestCanStartAnAgentOrSendInput() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/HerdrClient/HerdrRequest.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        for method in ["agent.start", "agent.prompt", "agent.send_keys", "pane.send_text", "pane.send_keys", "pane.send_input"] {
            #expect(!text.contains(method), "\(method)")
        }
    }

    /// `env` is a map of strings, and left out when there is nothing in it.
    @Test func anEnvironmentIsSentOnlyWhenThereIsOne() {
        let given = HerdrRequest.splitPane(Self.paneID, direction: .down, environment: Self.environment)
        #expect(given.params["env"] == .object(["COLORFGBG": .string("0;15")]))
        #expect(HerdrRequest.createWorkspace(label: nil, cwd: nil).params["env"] == nil)
        #expect(HerdrRequest.createTab(in: Self.workspaceID, label: nil, cwd: nil).params["env"] == nil)
    }

    @Test func splitTargetsThePaneByTheRightName() {
        let request = HerdrRequest.splitPane(Self.paneID, direction: .down)
        #expect(request.params["target_pane_id"] == .string("w1:p1"))
        #expect(request.params["pane_id"] == nil)
        #expect(request.params["direction"] == .string("down"))
        #expect(request.params["focus"] == .bool(false))
    }

    @Test func subscriptionTypesExistOnTheOldestServer() throws {
        let definitions = try #require(try schema()["$defs"] as? [String: Any])
        let subscription = try #require(definitions["Subscription"] as? [String: Any])
        let cases = try #require(subscription["oneOf"] as? [[String: Any]])
        var known: [String: Set<String>] = [:]
        for entry in cases {
            let properties = try #require(entry["properties"] as? [String: Any])
            let type = try #require((properties["type"] as? [String: Any])?["const"] as? String)
            known[type] = Set((entry["required"] as? [String] ?? []).filter { $0 != "type" })
        }
        for item in HerdrSubscription.lifecycle {
            #expect(known[item.type] == [], "\(item.type)")
        }
        #expect(known["pane.agent_status_changed"] == ["pane_id"])
    }
}

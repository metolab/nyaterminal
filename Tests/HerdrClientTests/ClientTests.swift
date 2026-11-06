import Domain
import Foundation
import HerdrClient
import HostLink
import TerminalBackend
import Testing

private func client(_ server: FakeHerdr, limits: HerdrLimits = .standard) -> HerdrClient {
    HerdrClient(
        link: FakeLink(server: server),
        endpoint: HerdrEndpoint(transport: .socket(RemotePath("/h/herdr.sock")), session: "nyatest"),
        limits: limits
    )
}

@Suite(.timeLimit(.minutes(1))) struct ClientTests {
    @Test func recordedFramesDecode() throws {
        let frames = try fixtureLines("terminal-control-vim.ndjson").map { try JSONDecoder().decode(TerminalFrame.self, from: $0) }
        let first = try #require(frames.first)
        #expect(first.full)
        #expect(first.encoding == "ansi")
        #expect(first.seq == 1)
        #expect(frames.map(\.seq) == Array(1...UInt64(frames.count)))
        #expect(frames.allSatisfy { String(decoding: $0.bytes.prefix(8), as: UTF8.self) == "\u{1B}[?2026h" })
    }

    @Test func pingFixtureAndCapabilityGates() async throws {
        let server = try FakeHerdr()
        let info = try await client(server).ping()
        #expect(info.versionText == "0.9.0")
        #expect(info.protocolVersion == 22)
        #expect(info.isSupported)
        #expect(!info.supportsTerminalMouse)
        #expect(info.capabilities.contains("live_handoff"))
        #expect(HerdrServerInfo(versionText: "0.9.2", protocolVersion: 22).supportsTerminalMouse)
        #expect(HerdrServerInfo(versionText: "0.9.3", protocolVersion: 22).supportsTerminalMouse)
        #expect(!HerdrServerInfo(versionText: "0.8.9", protocolVersion: 22).isSupported)
        #expect(!HerdrServerInfo(versionText: "soon", protocolVersion: 22).isSupported)
        #expect(HerdrVersion("herdr 1.10.0-preview.2") == HerdrVersion(major: 1, minor: 10, patch: 0))
    }

    @Test func snapshotFixtureDecodes() async throws {
        let server = try FakeHerdr()
        let snapshot = try await client(server).snapshot()
        #expect(snapshot.protocolVersion > 0)
        #expect(snapshot.focusedWorkspace == WorkspaceID("w1"))
        #expect(!snapshot.workspaces.isEmpty)
        #expect(snapshot.tabs.count >= snapshot.workspaces.count)
        #expect(snapshot.panes.allSatisfy { $0.terminalID != nil })
        let agents = snapshot.agents
        #expect(agents.count == 3)
        #expect(agents.first?.name == "cursor")
        #expect(agents.contains { $0.status == .done })
        let layout = try #require(snapshot.layouts.first { $0.panes.count == 3 })
        #expect(layout.area.width == 120)
        #expect(layout.panes[1].rect.column == 30)
        #expect(await server.requests(for: "session.snapshot").count == 1)
    }

    @Test func unknownFieldsStatusesAndBrokenRecordsAreTolerated() async throws {
        let server = try FakeHerdr()
        let result = #"""
        {"type":"session_snapshot","novel":{"a":1},"snapshot":{"version":"9.9.9","protocol":99,"future":[1,2],
        "workspaces":[{"workspace_id":"w1","label":"ok","agent_status":"pondering","extra":true},
                      {"label":"this one has no id"},{"workspace_id":7}],
        "tabs":[],"panes":[],"layouts":[],"agents":[]}}
        """#.replacingOccurrences(of: "\n", with: " ")
        await server.set { $0.snapshotResult = result }
        let snapshot = try await client(server).snapshot()
        #expect(snapshot.workspaces.map(\.id) == [WorkspaceID("w1")])
        #expect(snapshot.workspaces[0].agentStatus == .unknown)
        #expect(snapshot.serverVersion == "9.9.9")
    }

    @Test func errorRecordsAreTyped() async throws {
        let server = try FakeHerdr()
        await server.set { $0.replies["pane.get"] = .error(code: "pane_not_found", message: "pane w99:p99 not found") }
        await #expect(throws: HerdrError.server(code: "pane_not_found", message: "pane w99:p99 not found")) {
            _ = try await client(server).pane(PaneID("w99:p99"))
        }
        // A request that fails to parse is answered with an empty id, as recorded.
        let invalid = try fixture("error.invalid_request.json")
        let flat = try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: invalid))
        await server.set { $0.replies["ping"] = .raw(flat + Data("\n".utf8)) }
        await #expect {
            _ = try await client(server).ping()
        } throws: { error in
            if case HerdrError.server(let code, _) = error { return code == "invalid_request" }
            return false
        }
    }

    @Test func malformedRepliesAreTypedAndCloseTheStream() async throws {
        for bad in ["not json at all\n", #"{"id":"someone-else","result":{"type":"pong"}}"# + "\n", #"{"result":"#, "[1,2,3]\n"] {
            let server = try FakeHerdr()
            await server.set { $0.replies["ping"] = .raw(Data(bad.utf8)); $0.queuedReplies = [:] }
            if bad == #"{"result":"# {
                await server.set { $0.replies["ping"] = .raw(Data(bad.utf8)) }
                let task = Task { try await client(server, limits: Self.quick).ping() }
                await #expect(throws: HerdrError.self) { _ = try await task.value }
            } else {
                await #expect {
                    _ = try await client(server).ping()
                } throws: { error in
                    if case HerdrError.malformed = error { return true }
                    return false
                }
            }
            try await eventually("the stream to close") { await server.openStreams == 0 }
        }
    }

    private static var quick: HerdrLimits {
        var limits = HerdrLimits()
        limits.requestTimeout = .milliseconds(100)
        limits.subscribeTimeout = .milliseconds(100)
        return limits
    }

    @Test func oversizedReplyStopsAtTheBound() async throws {
        let server = try FakeHerdr()
        var limits = HerdrLimits()
        limits.maxResponseBytes = 1024
        await server.set { $0.replies["session.snapshot"] = .raw(Data(repeating: 0x61, count: 4096)) }
        await #expect(throws: HerdrError.responseTooLarge(limit: 1024)) {
            _ = try await client(server, limits: limits).snapshot()
        }
        #expect(await server.openStreams == 0)
    }

    @Test func oversizedEventThrowsAndIsNotBuffered() async throws {
        let server = try FakeHerdr()
        var limits = HerdrLimits()
        limits.maxEventBytes = 512
        let subscription = try await client(server, limits: limits).subscribe(HerdrSubscription.lifecycle)
        await server.push(Data(repeating: 0x61, count: 2048))
        await #expect(throws: HerdrError.responseTooLarge(limit: 512)) { _ = try await subscription.next() }
        await subscription.close()
    }

    @Test func silentServerTimesOutAndClosesTheStream() async throws {
        let server = try FakeHerdr()
        await server.set { $0.replies["ping"] = .hang }
        await #expect {
            _ = try await client(server, limits: Self.quick).ping()
        } throws: { error in
            if case HerdrError.timedOut = error { return true }
            return false
        }
        try await eventually("the stream to close") { await server.openStreams == 0 }
    }

    @Test func connectionClosedWithoutReply() async throws {
        let server = try FakeHerdr()
        await server.set { $0.replies["ping"] = .closeSilently }
        await #expect(throws: HerdrError.connectionClosed(detail: "")) { _ = try await client(server).ping() }
    }

    @Test func cancellationEndsACallPromptly() async throws {
        let server = try FakeHerdr()
        await server.set { $0.replies["ping"] = .hang }
        let task = Task { try await client(server).ping() }
        try await eventually { await server.openStreams == 1 }
        task.cancel()
        await #expect(throws: HerdrError.cancelled) { _ = try await task.value }
        try await eventually("the stream to close") { await server.openStreams == 0 }
    }

    @Test func relativeSocketPathIsRefusedBeforeAnythingOpens() async throws {
        let server = try FakeHerdr()
        let relative = HerdrClient(
            link: FakeLink(server: server),
            endpoint: HerdrEndpoint(transport: .socket(RemotePath("~/.config/herdr/herdr.sock")), session: nil)
        )
        await #expect {
            _ = try await relative.ping()
        } throws: { error in
            if case HerdrError.invalidEndpoint = error { return true }
            return false
        }
        #expect(await server.socketsOpened.isEmpty)
    }

    @Test func oneRequestPerConnection() async throws {
        let server = try FakeHerdr()
        let herdr = client(server)
        _ = try await herdr.ping()
        _ = try await herdr.ping()
        #expect(await server.socketsOpened == ["/h/herdr.sock", "/h/herdr.sock"])
        #expect(await server.peakOpen == 1)
    }

    @Test func bridgeRunsOneProcessPerRequestWithTheSessionFirst() async throws {
        let server = try FakeHerdr()
        let bridged = HerdrClient(
            link: FakeLink(server: server),
            endpoint: HerdrEndpoint(transport: .bridge(herdrPath: "/opt/my herdr"), session: "nyatest")
        )
        _ = try await bridged.ping()
        let execs = await server.execs
        #expect(execs == ["'/opt/my herdr' '--session' 'nyatest' 'remote-api-bridge'"])
    }

    @Test func subscribeWaitsForTheAck() async throws {
        let server = try FakeHerdr()
        let subscription = try await client(server).subscribe(HerdrSubscription.lifecycle)
        let request = try #require(await server.requests(for: "events.subscribe").first)
        #expect(request.params["subscriptions"]?.array.count == HerdrSubscription.lifecycle.count)
        await server.push(#"{"event":"workspace_focused","data":{"type":"workspace_focused","workspace_id":"w2"}}"#)
        #expect(try await subscription.next() == .workspaceFocused(WorkspaceID("w2")))
        await subscription.close()
        #expect(await server.openStreams == 0)
    }

    @Test func subscribeRejectionIsTheServersError() async throws {
        let server = try FakeHerdr()
        await server.set { $0.replies["events.subscribe"] = .error(code: "pane_not_found", message: "gone") }
        await #expect(throws: HerdrError.server(code: "pane_not_found", message: "gone")) {
            _ = try await client(server).subscribe(HerdrSubscription.agentStatus(of: [PaneID("w1:p9")]))
        }
        #expect(await server.openStreams == 0)
    }

    @Test func subscriptionStreamEndsOnServerStopAndOnLoss() async throws {
        let server = try FakeHerdr()
        let subscription = try await client(server).subscribe(HerdrSubscription.lifecycle)
        await server.stopServer()
        #expect(try await subscription.next() == nil)
        let second = try await client(server).subscribe(HerdrSubscription.lifecycle)
        await server.killConnection()
        await #expect(throws: HerdrError.link(.disconnected("connection lost"))) { _ = try await second.next() }
    }

    @Test func locateParsesAndRequiresAbsolutePaths() throws {
        let good = try HerdrLocation.parse(output: """
        home=/root
        config=/root/.config/herdr
        socket=/root/.config/herdr/sessions/nyatest/herdr.sock
        socket_exists=1
        herdr=/root/.local/bin/herdr
        version=herdr 0.9.0
        """)
        #expect(good.socketPath.isAbsolute)
        #expect(good.socketExists)
        #expect(good.herdrPath == "/root/.local/bin/herdr")
        let bare = try HerdrLocation.parse(output: "home=/h\nconfig=/h/.config/herdr\nsocket=/h/s\n")
        #expect(bare.herdrPath == nil)
        #expect(!bare.socketExists)
        #expect(throws: HerdrError.self) { try HerdrLocation.parse(output: "home=relative\nconfig=x\nsocket=y\n") }
    }

    @Test func locateTimesOutOnAHungMachine() async throws {
        let server = try FakeHerdr()
        await server.set { $0.hangLocate = true }
        await #expect {
            _ = try await HerdrLocation.locate(session: nil, on: FakeLink(server: server), timeout: .milliseconds(100))
        } throws: { error in
            if case HerdrError.timedOut = error { return true }
            return false
        }
        try await eventually { await server.openStreams == 0 }
    }
}

import XCTest
@testable import NyaCore

final class SidebarPresentationTests: XCTestCase {

    private func makeWindow(
        id: String,
        nodeId: String = "aya1",
        title: String = "lyn@aya-1_main: ~/workspace/aigc",
        cwd: String? = "/home/lyn/workspace/aigc",
        gitBranch: String? = nil,
        fg: String? = "agy",
        status: String = "idle",
        agentName: String? = "Antigravity",
        agentTitle: String? = nil,
        summary: String? = nil,
        unread: Bool = false,
        blockedKind: String? = nil,
        progress: UInt8? = nil,
        progressState: String? = nil,
        labels: [String: String] = [:],
        createdAt: Int64 = 100
    ) -> CoreWindowInfo {
        CoreWindowInfo(
            windowId: id,
            nodeId: nodeId,
            title: title,
            cwd: cwd,
            gitBranch: gitBranch,
            foregroundProcess: fg,
            cols: 120,
            rows: 40,
            activeController: nil,
            agent: CoreAgentInfo(
                status: status,
                agentName: agentName,
                title: agentTitle,
                summary: summary,
                updatedAt: createdAt,
                unread: unread,
                blockedKind: blockedKind,
                progress: progress
            ),
            progressState: progressState,
            progressPercent: nil,
            lastCommandExitCode: nil,
            exited: false,
            createdAt: createdAt,
            lastActivityAt: createdAt,
            labels: labels
        )
    }

    func testStateMapsToLeadingDotAndDoneClearsWhenRead() {
        XCTAssertEqual(sidebarDotState(for: makeWindow(id: "1", status: "error")), .error)
        XCTAssertEqual(sidebarDotState(for: makeWindow(id: "2", status: "waiting", blockedKind: "permission")), .waiting)
        XCTAssertEqual(sidebarDotState(for: makeWindow(id: "3", status: "done", unread: true)), .done)
        // Once switched to / acknowledged (unread = false or status = idle), done dot disappears
        XCTAssertEqual(sidebarDotState(for: makeWindow(id: "4", status: "done", unread: false)), .idle)
        XCTAssertEqual(sidebarDotState(for: makeWindow(id: "5", status: "idle", unread: false)), .idle)
        XCTAssertEqual(sidebarDotState(for: makeWindow(id: "6", status: "working")), .working)
        XCTAssertEqual(sidebarDotState(for: makeWindow(id: "7", status: "idle", progressState: "normal")), .working)
        XCTAssertEqual(sidebarDotState(for: makeWindow(id: "8", status: "idle", progressState: "paused")), .waiting)
        XCTAssertEqual(sidebarDotState(for: makeWindow(id: "9", status: "idle", progressState: "error")), .error)

        // Rolled-up priority: error > waiting > done(unread) > working > nil
        let wIdle = makeWindow(id: "a", status: "idle")
        let wWork = makeWindow(id: "b", status: "working")
        let wDone = makeWindow(id: "c", status: "done", unread: true)
        let wWait = makeWindow(id: "d", status: "waiting")
        let wErr = makeWindow(id: "e", status: "error")
        XCTAssertNil(highestPriorityDotState(in: [wIdle]))
        XCTAssertEqual(highestPriorityDotState(in: [wIdle, wWork]), .working)
        XCTAssertEqual(highestPriorityDotState(in: [wWork, wDone]), .done)
        XCTAssertEqual(highestPriorityDotState(in: [wDone, wWait]), .waiting)
        XCTAssertEqual(highestPriorityDotState(in: [wWait, wErr]), .error)
    }

    func testSingleAgentInDirectoryShowsThreeLinesAndOmitsBranchWhenAbsent() {
        // With git branch + conversation title -> 3 lines: dir, branch, conversation title
        let withBranch = makeWindow(
            id: "w1",
            title: "lyn@aya-1_main: ~/workspace/aigc",
            cwd: "/home/lyn/workspace/aigc",
            gitBranch: "main",
            status: "working",
            agentTitle: "Casual Greeting"
        )
        let lines1 = sidebarWindowLines(for: withBranch, groupedUnderDirectory: false)
        XCTAssertEqual(lines1.directoryLine, "aigc")
        XCTAssertEqual(lines1.branchLine, "main")
        XCTAssertEqual(lines1.titleLine, "Casual Greeting")
        XCTAssertEqual(lines1.dotState, .working)

        // Without git branch -> branchLine is nil (omitted!)
        let noBranch = makeWindow(
            id: "w2",
            title: "lyn@aya-1_main: ~/workspace/aigc",
            cwd: "/home/lyn/workspace/aigc",
            gitBranch: nil,
            status: "idle",
            agentTitle: "Casual Greeting"
        )
        let lines2 = sidebarWindowLines(for: noBranch, groupedUnderDirectory: false)
        XCTAssertEqual(lines2.directoryLine, "aigc")
        XCTAssertNil(lines2.branchLine)
        XCTAssertEqual(lines2.titleLine, "Casual Greeting")
        XCTAssertEqual(lines2.dotState, .idle)

        // Without conversation title, WITH active agent (OSC reported) -> falls back to terminal name
        let noConvTitleWithAgent = makeWindow(
            id: "w3",
            title: "lyn@aya-1_main: ~/workspace/aigc",
            cwd: "/home/lyn/workspace/aigc",
            gitBranch: "feat/ui",
            status: "idle",
            agentName: "Antigravity",
            agentTitle: nil
        )
        let lines3 = sidebarWindowLines(for: noConvTitleWithAgent, groupedUnderDirectory: false)
        XCTAssertEqual(lines3.directoryLine, "aigc")
        XCTAssertEqual(lines3.branchLine, "feat/ui")
        XCTAssertEqual(lines3.titleLine, "lyn@aya-1_main: ~/workspace/aigc")

        // Custom window rename used when active agent has no conversation title
        let renamedWithAgent = makeWindow(
            id: "w4",
            title: "zsh",
            cwd: "/Users/lyn/Code/nyaterminal",
            gitBranch: "main",
            agentName: "Claude Code",
            agentTitle: nil,
            labels: [LabelKey.name: "Dev Shell"]
        )
        let lines4 = sidebarWindowLines(for: renamedWithAgent, groupedUnderDirectory: false)
        XCTAssertEqual(lines4.directoryLine, "nyaterminal")
        XCTAssertEqual(lines4.branchLine, "main")
        XCTAssertEqual(lines4.titleLine, "Dev Shell")

        // Plain shell WITHOUT active agent / OSC report -> Line 3 is omitted (nil)!
        let plainShellWithBranch = makeWindow(
            id: "w5",
            title: "lyn@Mac:~/Code/nyaterminal",
            cwd: "/Users/lyn/Code/nyaterminal",
            gitBranch: "main",
            fg: "-zsh",
            status: "idle",
            agentName: nil,
            agentTitle: nil,
            summary: nil
        )
        let lines5 = sidebarWindowLines(for: plainShellWithBranch, groupedUnderDirectory: false)
        XCTAssertEqual(lines5.directoryLine, "nyaterminal")
        XCTAssertEqual(lines5.branchLine, "main")
        XCTAssertNil(lines5.titleLine)

        let plainShellNoBranch = makeWindow(
            id: "w6",
            title: "bash",
            cwd: "/tmp/plain",
            gitBranch: nil,
            fg: "bash",
            status: "idle",
            agentName: nil,
            agentTitle: nil,
            summary: nil
        )
        let lines6 = sidebarWindowLines(for: plainShellNoBranch, groupedUnderDirectory: false)
        XCTAssertEqual(lines6.directoryLine, "plain")
        XCTAssertNil(lines6.branchLine)
        XCTAssertNil(lines6.titleLine)
    }

    func testGroupedChildFallsBackToDirectoryNameWhenZeroLines() {
        // Grouped child with NO branch and NO active agent -> would be 0 lines -> falls back to directory name!
        let plainGroupedNoBranch = makeWindow(
            id: "g1",
            title: "bash",
            cwd: "/home/lyn/workspace/aigc",
            gitBranch: nil,
            fg: "bash",
            status: "idle",
            agentName: nil,
            agentTitle: nil,
            summary: nil
        )
        let zeroFallback = sidebarWindowLines(for: plainGroupedNoBranch, groupedUnderDirectory: true)
        XCTAssertEqual(zeroFallback.directoryLine, "aigc")
        XCTAssertNil(zeroFallback.branchLine)
        XCTAssertNil(zeroFallback.titleLine)

        // Grouped child WITH branch and NO active agent -> shows 1 line (branch only, no Line 3)
        let plainGroupedWithBranch = makeWindow(
            id: "g2",
            title: "zsh",
            cwd: "/Users/lyn/Code/nyaterminal",
            gitBranch: "main",
            fg: "-zsh",
            status: "idle",
            agentName: nil,
            agentTitle: nil,
            summary: nil
        )
        let branchOnly = sidebarWindowLines(for: plainGroupedWithBranch, groupedUnderDirectory: true)
        XCTAssertNil(branchOnly.directoryLine)
        XCTAssertEqual(branchOnly.branchLine, "main")
        XCTAssertNil(branchOnly.titleLine)

        // Grouped child WITHOUT branch, WITH active agent -> shows 1 line (conversation title)
        let agentGroupedNoBranch = makeWindow(
            id: "g3",
            cwd: "/home/lyn/workspace/aigc",
            gitBranch: nil,
            status: "working",
            agentName: "Antigravity",
            agentTitle: "Casual Greeting"
        )
        let titleOnly = sidebarWindowLines(for: agentGroupedNoBranch, groupedUnderDirectory: true)
        XCTAssertNil(titleOnly.directoryLine)
        XCTAssertNil(titleOnly.branchLine)
        XCTAssertEqual(titleOnly.titleLine, "Casual Greeting")
    }

    func testMultipleAgentsInSameDirectoryPromoteDirectoryToHierarchyLevel() {
        let a1 = makeWindow(
            id: "w1",
            cwd: "/home/lyn/workspace/aigc",
            gitBranch: "main",
            status: "working",
            agentTitle: "Casual Greeting",
            createdAt: 1
        )
        let b1 = makeWindow(
            id: "w2",
            title: "lyn@aya-1_main: ~/workspace/other",
            cwd: "/home/lyn/workspace/other",
            gitBranch: nil,
            status: "idle",
            agentTitle: nil,
            createdAt: 2
        )
        let a2 = makeWindow(
            id: "w3",
            cwd: "/home/lyn/workspace/aigc/", // trailing slash normalizes to same directory!
            gitBranch: "main",
            status: "done",
            agentTitle: "Fix OSC 7501",
            unread: true,
            createdAt: 3
        )
        // Different directory with same basename must NOT merge with `/home/lyn/workspace/aigc`
        let separateSameName = makeWindow(
            id: "w4",
            cwd: "/tmp/aigc",
            gitBranch: "dev",
            status: "idle",
            agentTitle: "Temp Session",
            createdAt: 4
        )

        let entries = buildSidebarDirectoryEntries(
            nodeId: "aya1",
            orderedWindows: [a1, b1, a2, separateSameName]
        )

        XCTAssertEqual(entries.count, 3)

        // First slot: `aigc` promoted to directory hierarchy with 2 children
        guard case .directoryGroup(_, let path, let displayName, let groupWins) = entries[0] else {
            return XCTFail("expected directoryGroup for /home/lyn/workspace/aigc")
        }
        XCTAssertEqual(path, "/home/lyn/workspace/aigc")
        XCTAssertEqual(displayName, "aigc")
        XCTAssertEqual(groupWins.map(\.windowId), ["w1", "w3"])

        // Each child under directory level omits directoryLine and keeps branch + title logic
        let child1 = sidebarWindowLines(for: groupWins[0], groupedUnderDirectory: true)
        XCTAssertNil(child1.directoryLine)
        XCTAssertEqual(child1.branchLine, "main")
        XCTAssertEqual(child1.titleLine, "Casual Greeting")
        XCTAssertEqual(child1.dotState, .working)

        let child2 = sidebarWindowLines(for: groupWins[1], groupedUnderDirectory: true)
        XCTAssertNil(child2.directoryLine)
        XCTAssertEqual(child2.branchLine, "main")
        XCTAssertEqual(child2.titleLine, "Fix OSC 7501")
        XCTAssertEqual(child2.dotState, .done)

        // Second slot: single window in `/home/lyn/workspace/other`
        guard case .single(let singleOther) = entries[1] else {
            return XCTFail("expected single entry for /home/lyn/workspace/other")
        }
        XCTAssertEqual(singleOther.windowId, "w2")

        // Third slot: single window in `/tmp/aigc` (not merged with `/home/lyn/workspace/aigc`)
        guard case .single(let singleTmp) = entries[2] else {
            return XCTFail("expected single entry for /tmp/aigc")
        }
        XCTAssertEqual(singleTmp.windowId, "w4")
    }
}

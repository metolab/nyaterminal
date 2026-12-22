import XCTest
@testable import NyaApp
@testable import NyaCore
import SwiftUI
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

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

        // Active agent WITHOUT OSC 7501 preserves the raw terminal title verbatim on Line 3
        let cursorWorking = makeWindow(
            id: "w7",
            title: "Lua Logic Hotfix - ⏳ Working ···",
            cwd: "/cbs/wt/tree2/magic",
            gitBranch: "feat/hot_swap",
            fg: "/root/.local/bin/cursor-agent --disable-sigusr1 /root/.local/share/cursor-agent/versions/2026.12.15/index.js",
            status: "working",
            agentName: "Cursor",
            agentTitle: nil
        )
        let lines7 = sidebarWindowLines(for: cursorWorking, groupedUnderDirectory: false)
        XCTAssertEqual(lines7.directoryLine, "magic")
        XCTAssertEqual(lines7.branchLine, "feat/hot_swap")
        XCTAssertEqual(lines7.titleLine, "Lua Logic Hotfix - ⏳ Working ···")
        XCTAssertEqual(lines7.dotState, .working)

        // Even when an older daemon hasn't populated agentName yet, cursor-agent in foregroundProcess
        // still counts as an active agent and shows the raw terminal title without stripping prefixes
        let cursorLegacyDaemon = makeWindow(
            id: "w8",
            title: "✳ PPT 汇报网页 - ✅ Ready",
            cwd: "/cbs/wt/tree2/magic",
            gitBranch: "feat/hot_swap",
            fg: "/root/.local/bin/agent --disable-sigusr1 --use-system-ca /root/.local/share/cursor-agent/versions/2026.12.15/index.js",
            status: "idle",
            agentName: nil,
            agentTitle: nil,
            summary: nil
        )
        let lines8 = sidebarWindowLines(for: cursorLegacyDaemon, groupedUnderDirectory: true)
        XCTAssertNil(lines8.directoryLine)
        XCTAssertEqual(lines8.branchLine, "feat/hot_swap")
        XCTAssertEqual(lines8.titleLine, "✳ PPT 汇报网页 - ✅ Ready")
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

    private func makeNode(id: String, name: String, windows: [CoreWindowInfo]) -> CoreNodeInfo {
        CoreNodeInfo(
            nodeId: id,
            displayName: name,
            platform: "linux",
            isHost: true,
            isClient: false,
            online: true,
            connected: true,
            activeCarrier: "direct-tcp",
            lastSeenUnix: 100,
            lanEndpoints: [],
            publicEndpoints: [],
            labels: [:],
            version: "0.2.4",
            upgrade: nil,
            windows: windows
        )
    }

    private func removing(_ sel: WindowSelection, from nodes: [CoreNodeInfo]) -> [CoreNodeInfo] {
        nodes.map { n in
            guard n.nodeId == sel.nodeId else { return n }
            return makeNode(
                id: n.nodeId,
                name: n.displayName,
                windows: n.windows.filter { $0.windowId != sel.windowId }
            )
        }
    }

    func testCloseWindowSelectsPreviousPreferringSameDirectoryThenSameMachine() {
        let alphaW = makeWindow(id: "alp1", nodeId: "alpha", cwd: "/Users/lyn/Code/nyaterminal", createdAt: 1)
        let ayaDirA1 = makeWindow(id: "a1", nodeId: "aya1", cwd: "/home/lyn/workspace/aigc", createdAt: 1)
        let ayaDirA2 = makeWindow(id: "a2", nodeId: "aya1", cwd: "/home/lyn/workspace/aigc", createdAt: 2)
        let ayaDirA3 = makeWindow(id: "a3", nodeId: "aya1", cwd: "/home/lyn/workspace/aigc", createdAt: 3)
        let ayaDirB1 = makeWindow(id: "b1", nodeId: "aya1", cwd: "/home/lyn/workspace/other", createdAt: 4)
        let tbW1 = makeWindow(id: "tb1", nodeId: "tb", cwd: "/root", createdAt: 1)

        let nodes = [
            makeNode(id: "alpha", name: "alpha-mac", windows: [alphaW]),
            makeNode(id: "aya1", name: "aya-1_main", windows: [ayaDirA1, ayaDirA2, ayaDirA3, ayaDirB1]),
            makeNode(id: "tb", name: "tencent-b", windows: [tbW1]),
        ]

        // 1. Closing last window in same directory (a3) -> goes to previous in same directory (a2)
        let closeA3 = WindowSelection(nodeId: "aya1", windowId: "a3")
        XCTAssertEqual(
            resolveSelectionAfterWindowRemoved(closed: closeA3, previousNodes: nodes, nextNodes: removing(closeA3, from: nodes)),
            WindowSelection(nodeId: "aya1", windowId: "a2")
        )

        // 2. Closing middle window in same directory (a2) -> goes to previous in same directory (a1)
        let closeA2 = WindowSelection(nodeId: "aya1", windowId: "a2")
        XCTAssertEqual(
            resolveSelectionAfterWindowRemoved(closed: closeA2, previousNodes: nodes, nextNodes: removing(closeA2, from: nodes)),
            WindowSelection(nodeId: "aya1", windowId: "a1")
        )

        // 3. Closing first window in same directory (a1) -> stays in same directory (a2) instead of jumping to previous machine!
        let closeA1 = WindowSelection(nodeId: "aya1", windowId: "a1")
        XCTAssertEqual(
            resolveSelectionAfterWindowRemoved(closed: closeA1, previousNodes: nodes, nextNodes: removing(closeA1, from: nodes)),
            WindowSelection(nodeId: "aya1", windowId: "a2")
        )

        // 4. Closing sole window of dirB (b1) on aya1 -> goes to previous window on SAME machine (a3)
        let closeB1 = WindowSelection(nodeId: "aya1", windowId: "b1")
        XCTAssertEqual(
            resolveSelectionAfterWindowRemoved(closed: closeB1, previousNodes: nodes, nextNodes: removing(closeB1, from: nodes)),
            WindowSelection(nodeId: "aya1", windowId: "a3")
        )

        // 5. Closing first dir's sole window on aya1 when dirB exists -> stays on SAME machine (b1)
        let ayaTwoDirs = [
            makeNode(id: "alpha", name: "alpha-mac", windows: [alphaW]),
            makeNode(id: "aya1", name: "aya-1_main", windows: [ayaDirA1, ayaDirB1]),
            makeNode(id: "tb", name: "tencent-b", windows: [tbW1]),
        ]
        XCTAssertEqual(
            resolveSelectionAfterWindowRemoved(closed: closeA1, previousNodes: ayaTwoDirs, nextNodes: removing(closeA1, from: ayaTwoDirs)),
            WindowSelection(nodeId: "aya1", windowId: "b1")
        )

        // 6. Closing the only window on tencent-b (tb1) -> goes to previous window globally (b1 on aya1)
        let closeTb1 = WindowSelection(nodeId: "tb", windowId: "tb1")
        XCTAssertEqual(
            resolveSelectionAfterWindowRemoved(closed: closeTb1, previousNodes: nodes, nextNodes: removing(closeTb1, from: nodes)),
            WindowSelection(nodeId: "aya1", windowId: "b1")
        )

        // 7. Closing the very first window globally (alp1) -> moves to next surviving window (a1 on aya1)
        let closeAlpha1 = WindowSelection(nodeId: "alpha", windowId: "alp1")
        XCTAssertEqual(
            resolveSelectionAfterWindowRemoved(closed: closeAlpha1, previousNodes: nodes, nextNodes: removing(closeAlpha1, from: nodes)),
            WindowSelection(nodeId: "aya1", windowId: "a1")
        )

        // 8. Closing the last remaining window anywhere -> nil
        let onlyOne = [makeNode(id: "alpha", name: "alpha-mac", windows: [alphaW])]
        XCTAssertNil(
            resolveSelectionAfterWindowRemoved(closed: closeAlpha1, previousNodes: onlyOne, nextNodes: removing(closeAlpha1, from: onlyOne))
        )
    }

    #if canImport(AppKit) || canImport(UIKit)
    private func resolveSRGB(_ color: Color, dark: Bool) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        #if canImport(AppKit)
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
        var result: (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
        appearance.performAsCurrentDrawingAppearance {
            let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(color)
            result = (ns.redComponent, ns.greenComponent, ns.blueComponent)
        }
        return result
        #elseif canImport(UIKit)
        let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        let ui = UIColor(color).resolvedColor(with: traits)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (r, g, b)
        #endif
    }

    @MainActor
    func testAgentStatusColorsMatchLegacyNyaTerminalPalette() {
        for isDark in [false, true] {
            let working = resolveSRGB(sidebarDotColor(for: .working), dark: isDark)
            // Legacy working: system orange (high red, mid green, low blue)
            XCTAssertGreaterThan(working.r, 0.85, "working red should be bright (dark=\(isDark))")
            XCTAssertGreaterThan(working.g, 0.45, "working green should create orange hue (dark=\(isDark))")
            XCTAssertLessThan(working.g, 0.75, "working green should stay orange, not yellow (dark=\(isDark))")
            XCTAssertLessThan(working.b, 0.25, "working blue should stay low (dark=\(isDark))")

            let waiting = resolveSRGB(sidebarDotColor(for: .waiting), dark: isDark)
            // Legacy blocked/waiting: system red (high red, low green & blue)
            XCTAssertGreaterThan(waiting.r, 0.85, "waiting dot must be red (dark=\(isDark))")
            XCTAssertLessThan(waiting.g, 0.40, "waiting dot green must be low (dark=\(isDark))")
            XCTAssertLessThan(waiting.b, 0.40, "waiting dot blue must be low (dark=\(isDark))")

            let done = resolveSRGB(sidebarDotColor(for: .done), dark: isDark)
            // Legacy done: system teal (lighter cyan-blue: high blue & green, low red)
            XCTAssertGreaterThan(done.b, 0.70, "done dot must be teal/light-blue (dark=\(isDark))")
            XCTAssertGreaterThan(done.g, 0.55, "done dot must have teal cyan-green component (dark=\(isDark))")
            XCTAssertLessThan(done.r, 0.45, "done dot red must stay low (dark=\(isDark))")
        }

        // Progress bar for working agent uses orange; paused uses red (waiting)
        let workingWin = makeWindow(id: "p1", status: "working", progress: 42)
        let spec = sidebarProgressSpec(for: workingWin)
        XCTAssertEqual(spec?.percent, 42)
        if let barColor = spec?.color {
            let rgb = resolveSRGB(barColor, dark: true)
            XCTAssertGreaterThan(rgb.r, 0.85)
            XCTAssertGreaterThan(rgb.g, 0.45)
            XCTAssertLessThan(rgb.b, 0.25)
        } else {
            XCTFail("expected sidebarProgressSpec for working window with progress")
        }

        let pausedWin = makeWindow(id: "p2", status: "waiting", progressState: "paused")
        if let pausedColor = sidebarProgressSpec(for: pausedWin)?.color {
            let rgb = resolveSRGB(pausedColor, dark: true)
            XCTAssertGreaterThan(rgb.r, 0.85)
            XCTAssertLessThan(rgb.g, 0.40)
            XCTAssertLessThan(rgb.b, 0.40)
        } else {
            XCTFail("expected sidebarProgressSpec for paused window")
        }

        // QuickSwitcherView tints match: working -> orange, waiting -> red, unread done -> teal
        let store = FleetStore()
        let doneWin = makeWindow(id: "d1", status: "done", unread: true)
        store.setNodesForTesting([makeNode(id: "aya1", name: "aya-1_main", windows: [workingWin, pausedWin, doneWin])])
        let items = QuickSwitcherView.buildItems(store: store, query: "")
        guard let workItem = items.first(where: { $0.id == "win:aya1:p1" }),
              let waitItem = items.first(where: { $0.id == "win:aya1:p2" }),
              let doneItem = items.first(where: { $0.id == "win:aya1:d1" }) else {
            return XCTFail("expected working, waiting, and done items in QuickSwitcher")
        }
        let qsWork = resolveSRGB(workItem.tint, dark: true)
        XCTAssertGreaterThan(qsWork.r, 0.85)
        XCTAssertLessThan(qsWork.b, 0.25)

        let qsWait = resolveSRGB(waitItem.tint, dark: true)
        XCTAssertGreaterThan(qsWait.r, 0.85)
        XCTAssertLessThan(qsWait.g, 0.40)

        let qsDone = resolveSRGB(doneItem.tint, dark: true)
        XCTAssertGreaterThan(qsDone.b, 0.70)
        XCTAssertGreaterThan(qsDone.g, 0.55)
        XCTAssertLessThan(qsDone.r, 0.45)
    }

    @MainActor
    func testSidebarHostUpgradeToolbarState() {
        func makeHostNode(
            id: String,
            name: String,
            version: String?,
            isHost: Bool = true,
            online: Bool = true,
            connected: Bool = true,
            upgradeStage: String? = nil
        ) -> CoreNodeInfo {
            let progress: CoreDaemonUpgradeProgress? = upgradeStage.map { stage in
                CoreDaemonUpgradeProgress(
                    jobId: "job-\(id)",
                    stage: stage,
                    targetVersion: "0.3.4",
                    downloadedBytes: 0,
                    totalBytes: nil,
                    message: nil,
                    error: nil,
                    errorCode: nil
                )
            }
            return CoreNodeInfo(
                nodeId: id,
                displayName: name,
                platform: "linux",
                isHost: isHost,
                isClient: !isHost,
                online: online,
                connected: connected,
                activeCarrier: connected ? "direct-tcp" : nil,
                lastSeenUnix: 100,
                lanEndpoints: [],
                publicEndpoints: [],
                labels: [:],
                version: version,
                upgrade: progress,
                windows: []
            )
        }

        func makeManifest(version: String = "0.3.4", compatible: Bool = true) -> CoreHostChannelManifest {
            CoreHostChannelManifest(
                version: version,
                tag: "host-v\(version)",
                channel: "stable",
                protocolVersion: 3,
                minProtocolVersion: compatible ? 3 : 4,
                publishedAt: "2026-12-22T00:00:00Z",
                resolvedMirror: "github",
                protocolCompatible: compatible
            )
        }

        let store = FleetStore()
        store.sidebarShown = true

        // 1. No manifest -> hidden
        store.setNodesForTesting([makeHostNode(id: "h1", name: "prod-1", version: "0.3.3")])
        store.setHostUpdateStateForTesting(manifest: nil)
        XCTAssertNil(SidebarHostUpgradeState.resolve(store: store))

        // 2. All hosts up to date -> hidden
        store.setNodesForTesting([makeHostNode(id: "h1", name: "prod-1", version: "0.3.4")])
        store.setHostUpdateStateForTesting(manifest: makeManifest(version: "0.3.4"))
        XCTAssertNil(SidebarHostUpgradeState.resolve(store: store))

        // 3. Only offline/disconnected host or client-only device outdated -> hidden
        store.setNodesForTesting([
            makeHostNode(id: "h1", name: "prod-1", version: "0.3.3", online: false, connected: false),
            makeHostNode(id: "c1", name: "iPhone", version: "0.3.0", isHost: false, online: true, connected: true),
        ])
        XCTAssertNil(SidebarHostUpgradeState.resolve(store: store))

        // 4. Incompatible protocol -> hidden
        store.setNodesForTesting([makeHostNode(id: "h1", name: "prod-1", version: "0.3.3")])
        store.setHostUpdateStateForTesting(manifest: makeManifest(version: "0.4.0", compatible: false))
        XCTAssertNil(SidebarHostUpgradeState.resolve(store: store))

        // 5. Single outdated connected host -> ready state with host name + target version tooltip
        store.setHostUpdateStateForTesting(manifest: makeManifest(version: "0.3.4", compatible: true))
        let single = SidebarHostUpgradeState.resolve(store: store)
        XCTAssertEqual(single?.tooltip, "Update prod-1 to v0.3.4")
        XCTAssertEqual(single?.isUpgrading, false)
        XCTAssertEqual(single?.readyCount, 1)

        // 6. Sidebar hidden -> hidden on macOS (`requireSidebarShown: true`), still active for iOS (`requireSidebarShown: false`)
        store.sidebarShown = false
        XCTAssertNil(SidebarHostUpgradeState.resolve(store: store, requireSidebarShown: true))
        XCTAssertEqual(
            SidebarHostUpgradeState.resolve(store: store, requireSidebarShown: false)?.readyCount,
            1
        )
        store.sidebarShown = true

        // 7. Multiple outdated connected hosts (+ 1 up-to-date + 1 offline) -> readyCount == 2
        store.setNodesForTesting([
            makeHostNode(id: "h1", name: "prod-1", version: "0.3.3"),
            makeHostNode(id: "h2", name: "prod-2", version: "0.3.2"),
            makeHostNode(id: "h3", name: "prod-3", version: "0.3.4"),
            makeHostNode(id: "h4", name: "offline-box", version: "0.3.1", online: false, connected: false),
        ])
        let multi = SidebarHostUpgradeState.resolve(store: store)
        XCTAssertEqual(multi?.tooltip, "Update all 2 hosts to v0.3.4")
        XCTAssertEqual(multi?.isUpgrading, false)
        XCTAssertEqual(multi?.readyCount, 2)

        // 8. Batch upgrade in progress (even while hosts transiently disconnect during handoff) -> upgrading
        store.setNodesForTesting([
            makeHostNode(id: "h1", name: "prod-1", version: "0.3.3", online: false, connected: false),
            makeHostNode(id: "h2", name: "prod-2", version: "0.3.2", online: false, connected: false),
        ])
        store.setHostUpdateStateForTesting(
            manifest: makeManifest(version: "0.3.4"),
            busyNodeIds: ["h1", "h2"],
            isUpgradingAll: true
        )
        let batchBusy = SidebarHostUpgradeState.resolve(store: store)
        XCTAssertEqual(batchBusy?.tooltip, "Upgrading 2 hosts…")
        XCTAssertEqual(batchBusy?.isUpgrading, true)

        // 9. Single outdated host already upgrading individually (via context menu/Settings) -> upgrading
        store.setNodesForTesting([
            makeHostNode(id: "h1", name: "prod-1", version: "0.3.3", upgradeStage: "downloading"),
        ])
        store.setHostUpdateStateForTesting(manifest: makeManifest(version: "0.3.4"), busyNodeIds: [], isUpgradingAll: false)
        let individualBusy = SidebarHostUpgradeState.resolve(store: store)
        XCTAssertEqual(individualBusy?.tooltip, "Upgrading prod-1…")
        XCTAssertEqual(individualBusy?.isUpgrading, true)

        // 10. Mixed: 1 host upgrading individually, 1 host still idle & outdated -> ready for remaining host
        store.setNodesForTesting([
            makeHostNode(id: "h1", name: "prod-1", version: "0.3.3", upgradeStage: "downloading"),
            makeHostNode(id: "h2", name: "prod-2", version: "0.3.2"),
        ])
        let mixed = SidebarHostUpgradeState.resolve(store: store)
        XCTAssertEqual(mixed?.tooltip, "Update prod-2 to v0.3.4")
        XCTAssertEqual(mixed?.isUpgrading, false)
        XCTAssertEqual(mixed?.readyCount, 1)
    }
    #endif
}

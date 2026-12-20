#if !os(macOS)
import SwiftUI
import UIKit
import XCTest
@testable import NyaApp
@testable import NyaCore

@MainActor
final class IOSSidebarLayoutTests: XCTestCase {
    private func makeWindow(
        id: String,
        nodeId: String,
        cwd: String,
        gitBranch: String? = nil,
        agentTitle: String? = nil,
        status: String = "idle"
    ) -> CoreWindowInfo {
        CoreWindowInfo(
            windowId: id,
            nodeId: nodeId,
            title: id,
            cwd: cwd,
            gitBranch: gitBranch,
            foregroundProcess: agentTitle != nil ? "claude" : "zsh",
            cols: 120,
            rows: 40,
            activeController: nil,
            agent: CoreAgentInfo(
                status: status,
                agentName: agentTitle != nil ? "Claude" : nil,
                title: agentTitle,
                summary: nil,
                updatedAt: 100,
                unread: status == "done",
                blockedKind: nil,
                progress: nil
            ),
            progressState: nil,
            progressPercent: nil,
            lastCommandExitCode: nil,
            exited: false,
            createdAt: 100,
            lastActivityAt: 100,
            labels: [:]
        )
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

    private func findTableView(in root: UIView) -> UITableView? {
        if let tv = root as? UITableView { return tv }
        for sub in root.subviews {
            if let found = findTableView(in: sub) { return found }
        }
        return nil
    }

    /// Regression test: UIHostingConfiguration on iOS 26 defaults to a ~52pt minimum row height
    /// unless `.minSize(height: 0)` is explicitly set, causing massive dead vertical whitespace on
    /// host headers, folder headers, and 1-2 line session rows.
    func testSidebarRowsStayDenseWithoutInflatedMinimumHeight() throws {
        let store = FleetStore()
        store.setNodesForTesting([
            makeNode(id: "host-a", name: "aya-1_main", windows: [
                makeWindow(id: "w1", nodeId: "host-a", cwd: "/home/lyn/nyaterminal", gitBranch: "main", agentTitle: "Fix image paste", status: "working"),
                makeWindow(id: "w2", nodeId: "host-a", cwd: "/home/lyn/nyaterminal", gitBranch: "main", agentTitle: "iOS sidebar", status: "done"),
                makeWindow(id: "w3", nodeId: "host-a", cwd: "/home/lyn/aigc", gitBranch: "feat/ui", agentTitle: "3-line session", status: "working"),
                makeWindow(id: "w4", nodeId: "host-a", cwd: "/home/lyn/plain", gitBranch: nil, agentTitle: nil, status: "idle"),
            ]),
            makeNode(id: "host-b", name: "tencent-b", windows: [
                makeWindow(id: "w5", nodeId: "host-b", cwd: "/root/ops", gitBranch: nil, agentTitle: nil, status: "idle"),
            ]),
        ])

        let view = NavigationStack {
            IOSSidebarView(
                store: store,
                onTriggerSettings: {},
                onSelectWindow: { _ in },
                onCloseWindow: { _ in },
                onCreateWindow: { _, _ in },
                onOpenDirectoryInFiles: { _, _ in },
                onEditLabels: { _ in }
            )
            .navigationTitle("NyaTerminal")
            .navigationBarTitleDisplayMode(.inline)
        }

        let host = UIHostingController(rootView: view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.backgroundColor = .systemBackground
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        let tableView = try XCTUnwrap(findTableView(in: host.view))
        tableView.layoutIfNeeded()

        XCTAssertEqual(tableView.numberOfSections, 2)
        XCTAssertEqual(tableView.numberOfRows(inSection: 0), 6)
        XCTAssertEqual(tableView.numberOfRows(inSection: 1), 2)

        // Zero phantom section header/footer heights.
        XCTAssertEqual(tableView.rectForHeader(inSection: 0).height, 0, accuracy: 0.5)
        XCTAssertEqual(tableView.rectForFooter(inSection: 0).height, 0, accuracy: 0.5)
        XCTAssertEqual(tableView.rectForHeader(inSection: 1).height, 0, accuracy: 0.5)

        let firstHostH = tableView.rectForRow(at: IndexPath(row: 0, section: 0)).height
        let folderHeaderH = tableView.rectForRow(at: IndexPath(row: 1, section: 0)).height
        let twoLineFolderWinH = tableView.rectForRow(at: IndexPath(row: 2, section: 0)).height
        let threeLineSingleWinH = tableView.rectForRow(at: IndexPath(row: 4, section: 0)).height
        let oneLineSingleWinH = tableView.rectForRow(at: IndexPath(row: 5, section: 0)).height
        let secondHostH = tableView.rectForRow(at: IndexPath(row: 0, section: 1)).height

        // All compact rows must stay well below UIKit's default 52pt iOS 26 minimum height.
        XCTAssertGreaterThan(firstHostH, 24)
        XCTAssertLessThan(firstHostH, 40, "First host header should be compact (got \(firstHostH))")

        XCTAssertGreaterThan(folderHeaderH, 22)
        XCTAssertLessThan(folderHeaderH, 38, "Folder header should be compact (got \(folderHeaderH))")

        XCTAssertGreaterThan(twoLineFolderWinH, 32)
        XCTAssertLessThan(twoLineFolderWinH, 48, "2-line grouped session should be compact (got \(twoLineFolderWinH))")

        XCTAssertGreaterThan(oneLineSingleWinH, 22)
        XCTAssertLessThan(oneLineSingleWinH, 38, "1-line standalone session should be compact (got \(oneLineSingleWinH))")

        // 3-line session must still auto-size cleanly without clipping.
        XCTAssertGreaterThan(threeLineSingleWinH, twoLineFolderWinH)
        XCTAssertLessThan(threeLineSingleWinH, 72)

        // Second host includes a modest top gap above it while staying well below 52pt.
        XCTAssertGreaterThan(secondHostH, firstHostH)
        XCTAssertLessThan(secondHostH, 48, "Second host header should stay compact (got \(secondHostH))")
    }
}
#endif

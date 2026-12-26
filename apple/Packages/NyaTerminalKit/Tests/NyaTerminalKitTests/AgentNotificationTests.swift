import Foundation
@testable import NyaApp
@testable import NyaCore
import UserNotifications
import XCTest

final class AgentNotificationTests: XCTestCase {
    private let prefKeys = [
        "nyaterminal.v2.pref.notificationsEnabled",
        "nyaterminal.v2.pref.notifyOnDone",
        "nyaterminal.v2.pref.notifyOnWaiting",
        "nyaterminal.v2.pref.notifyOnError",
        "nyaterminal.v2.pref.notificationSound",
    ]
    private var savedDefaults: [String: Any?] = [:]

    override func setUp() {
        super.setUp()
        savedDefaults = [:]
        for key in prefKeys {
            savedDefaults[key] = UserDefaults.standard.object(forKey: key)
        }
    }

    override func tearDown() {
        for (key, value) in savedDefaults {
            if let value {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        super.tearDown()
    }

    private func makeAlert(
        nodeId: String = "host-1",
        nodeName: String = "Mac Studio",
        windowId: String = "win-1",
        windowTitle: String = "zsh",
        status: String = "done",
        blockedKind: String? = nil,
        agentName: String? = "Claude Code",
        summary: String? = "Tests passed"
    ) -> CoreAgentAlert {
        CoreAgentAlert(
            nodeId: nodeId,
            nodeName: nodeName,
            windowId: windowId,
            windowTitle: windowTitle,
            status: status,
            blockedKind: blockedKind,
            agentName: agentName,
            summary: summary
        )
    }

    func testSystemNotificationStatusMapping() {
        XCTAssertEqual(
            SystemNotificationStatus.from(authorizationStatus: .notDetermined, alertSetting: .notSupported),
            .notDetermined
        )
        XCTAssertEqual(
            SystemNotificationStatus.from(authorizationStatus: .denied, alertSetting: .disabled),
            .denied
        )
        XCTAssertEqual(
            SystemNotificationStatus.from(authorizationStatus: .authorized, alertSetting: .enabled),
            .allowed
        )
        XCTAssertEqual(
            SystemNotificationStatus.from(authorizationStatus: .authorized, alertSetting: .disabled),
            .allowedNoBanners
        )
        XCTAssertEqual(
            SystemNotificationStatus.from(authorizationStatus: .provisional, alertSetting: .enabled),
            .allowed
        )
    }

    func testMacSystemSettingsURLTargetsBundleId() {
        let url = SystemNotificationStatus.macSystemSettingsURL(bundleIdentifier: "moe.lyn.nyaterminal.v2")
        XCTAssertEqual(
            url?.absoluteString,
            "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=moe.lyn.nyaterminal.v2"
        )
    }

    @MainActor
    func testNotificationPolicyRespectsPreferencesAndFocusSuppression() {
        let prefs = AppPreferences()
        prefs.notificationsEnabled = true
        prefs.notifyOnDone = true
        prefs.notifyOnWaiting = true
        prefs.notifyOnError = true

        let doneAlert = makeAlert(status: "done")
        let waitAlert = makeAlert(status: "waiting", blockedKind: "permission")
        let errAlert = makeAlert(status: "error")

        // Background or non-focused window posts normally
        XCTAssertTrue(AgentNotificationPolicy.shouldPost(
            alert: doneAlert,
            preferences: prefs,
            isTargetWindowActivelyFocused: false,
            isScreenLocked: false
        ))

        // Actively focused window while unlocked is suppressed
        XCTAssertFalse(AgentNotificationPolicy.shouldPost(
            alert: doneAlert,
            preferences: prefs,
            isTargetWindowActivelyFocused: true,
            isScreenLocked: false
        ))

        // Actively focused window while screen IS locked still notifies
        XCTAssertTrue(AgentNotificationPolicy.shouldPost(
            alert: doneAlert,
            preferences: prefs,
            isTargetWindowActivelyFocused: true,
            isScreenLocked: true
        ))

        // Per-status toggles respected
        prefs.notifyOnDone = false
        XCTAssertFalse(AgentNotificationPolicy.shouldPost(
            alert: doneAlert,
            preferences: prefs,
            isTargetWindowActivelyFocused: false,
            isScreenLocked: false
        ))
        XCTAssertTrue(AgentNotificationPolicy.shouldPost(
            alert: waitAlert,
            preferences: prefs,
            isTargetWindowActivelyFocused: false,
            isScreenLocked: false
        ))

        prefs.notifyOnWaiting = false
        XCTAssertFalse(AgentNotificationPolicy.shouldPost(
            alert: waitAlert,
            preferences: prefs,
            isTargetWindowActivelyFocused: false,
            isScreenLocked: false
        ))

        prefs.notifyOnError = false
        XCTAssertFalse(AgentNotificationPolicy.shouldPost(
            alert: errAlert,
            preferences: prefs,
            isTargetWindowActivelyFocused: false,
            isScreenLocked: false
        ))

        // Unknown / non-alertable statuses are strictly rejected by the allowlist.
        for nonAlertable in ["idle", "working", "unknown_future_status", ""] {
            XCTAssertFalse(
                AgentNotificationPolicy.shouldPost(
                    alert: makeAlert(status: nonAlertable),
                    preferences: prefs,
                    isTargetWindowActivelyFocused: false,
                    isScreenLocked: false
                ),
                "Expected status '\(nonAlertable)' to be rejected by allowlist"
            )
        }

        // Master toggle off suppresses everything
        prefs.notifyOnDone = true
        prefs.notificationsEnabled = false
        XCTAssertFalse(AgentNotificationPolicy.shouldPost(
            alert: doneAlert,
            preferences: prefs,
            isTargetWindowActivelyFocused: false,
            isScreenLocked: false
        ))
    }

    func testFormattingAndUniqueRequestIdentifiers() {
        let perm = AgentNotificationPolicy.format(makeAlert(
            status: "waiting",
            blockedKind: "permission",
            agentName: "Codex",
            summary: "Run cargo test?"
        ))
        XCTAssertEqual(perm.title, "Codex needs permission · Mac Studio")
        XCTAssertEqual(perm.body, "Run cargo test?")
        XCTAssertEqual(perm.threadIdentifier, "nyaterminal.agent.host-1.win-1")

        let fallbackBody = AgentNotificationPolicy.format(makeAlert(
            windowTitle: "vim README.md",
            status: "done",
            agentName: nil,
            summary: "   "
        ))
        XCTAssertEqual(fallbackBody.title, "Agent finished · Mac Studio")
        XCTAssertEqual(fallbackBody.body, "vim README.md")

        let id1 = AgentNotificationPolicy.requestIdentifier(nodeId: "host-1", windowId: "win-1")
        let id2 = AgentNotificationPolicy.requestIdentifier(nodeId: "host-1", windowId: "win-1")
        XCTAssertNotEqual(id1, id2)
        XCTAssertTrue(id1.hasPrefix("nyaterminal.agent.host-1.win-1."))
    }

    @MainActor
    func testAcknowledgeAgentInvokesNotificationClearedCallback() {
        let store = FleetStore()
        var cleared: [(String, String)] = []
        store.onAgentNotificationCleared = { nid, wid in
            cleared.append((nid, wid))
        }
        let win = CoreWindowInfo(
            windowId: "w-1",
            nodeId: "host-1",
            title: "zsh",
            cwd: "/tmp",
            gitBranch: nil,
            foregroundProcess: nil,
            cols: 80,
            rows: 24,
            activeController: nil,
            agent: CoreAgentInfo(
                status: "done",
                agentName: "Claude Code",
                title: "Fix bug",
                summary: "Fix bug: Done",
                updatedAt: 100,
                unread: true,
                blockedKind: nil,
                progress: nil
            ),
            progressState: nil,
            progressPercent: nil,
            lastCommandExitCode: nil,
            exited: false,
            createdAt: 1,
            lastActivityAt: 100,
            labels: [:]
        )
        let node = CoreNodeInfo(
            nodeId: "host-1",
            displayName: "Mac",
            platform: "macos",
            isHost: true,
            isClient: false,
            online: true,
            connected: true,
            activeCarrier: "direct",
            lastSeenUnix: 100,
            lanEndpoints: [],
            publicEndpoints: [],
            labels: [:],
            version: "0.3.5",
            upgrade: nil,
            windows: [win]
        )
        store.setNodesForTesting([node])

        store.acknowledgeAgentIfNeeded(nodeId: "host-1", windowId: "w-1")
        XCTAssertEqual(cleared.count, 1)
        XCTAssertEqual(cleared.first?.0, "host-1")
        XCTAssertEqual(cleared.first?.1, "w-1")
    }

    @MainActor
    func testDeepLinkRoutingDefersUnknownWindowUntilSnapshotAndNormalizesSemVer() {
        let store = FleetStore()
        store.autoSelectFirstWindow = false

        // Deep-link for an unknown/cold-launch window must NOT pollute `store.selection` immediately.
        let url = URL(string: "nyaterminal-v2://window/host-1/w-target")!
        XCTAssertTrue(AgentNotificationCoordinator.handleDeepLink(url, store: store))
        XCTAssertNil(store.selection)

        // When snapshot arrives containing the target window, deferred selection applies automatically!
        let win = CoreWindowInfo(
            windowId: "w-target",
            nodeId: "host-1",
            title: "zsh",
            cwd: "/tmp",
            gitBranch: nil,
            foregroundProcess: nil,
            cols: 80,
            rows: 24,
            activeController: nil,
            agent: CoreAgentInfo(
                status: "idle",
                agentName: nil,
                title: nil,
                summary: nil,
                updatedAt: 1,
                unread: false,
                blockedKind: nil,
                progress: nil
            ),
            progressState: nil,
            progressPercent: nil,
            lastCommandExitCode: nil,
            exited: false,
            createdAt: 1,
            lastActivityAt: 1,
            labels: [:]
        )
        let node = CoreNodeInfo(
            nodeId: "host-1",
            displayName: "Host",
            platform: "linux",
            isHost: true,
            isClient: false,
            online: true,
            connected: true,
            activeCarrier: "direct-tcp",
            lastSeenUnix: 1,
            lanEndpoints: [],
            publicEndpoints: [],
            labels: [:],
            version: "0.4.0",
            upgrade: nil,
            windows: [win]
        )
        store.applySnapshot(CoreFleetSnapshot(
            snapshotVersion: 1,
            localNodeId: "client-1",
            relayConnected: true,
            relayCarrier: "relay-wss",
            nodes: [node]
        ))
        XCTAssertEqual(store.selection, WindowSelection(nodeId: "host-1", windowId: "w-target"))

        // SemVer normalization must never strip trailing `v` in prereleases (e.g. `0.4.0-dev`),
        // and malformed versions must be rejected cleanly.
        XCTAssertEqual(FleetStore.normalizeVersion("host-v0.4.0-dev"), "0.4.0-dev")
        XCTAssertEqual(FleetStore.compareSemVer("0.4.0-dev", "0.4.0-de"), .orderedDescending)
        XCTAssertEqual(FleetStore.compareSemVer("0.4.0-rc.2", "0.4.0-rc.10"), .orderedAscending)
        XCTAssertNil(FleetStore.compareSemVer("1..2.3", "1.2.3"))
        XCTAssertNil(FleetStore.compareSemVer("1.0.0-", "1.0.0"))
    }
}

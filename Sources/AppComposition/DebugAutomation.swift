#if DEBUG
import Domain
import FeatureHosts
import FeatureKeys
import Foundation
import HostLink
import Vault

/// What a platform shell offers a scripted run of the app. Debug builds only.
@MainActor
public protocol AutomationSurface {
    func prepare()
    func setAppearance(dark: Bool)
    func capture(name: String, directory: URL) throws
    func pressMenu(title: String) -> Bool
    func quit(status: Int32)
    /// Characters as key events to the key window, the way a keyboard's arrive: to Quick Look's panel while it is up.
    func typeKeys(_ text: String)
    func sendSpecialKey(_ key: AutomationKey)
    /// What an input method does: marks text in the first responder, then commits something else.
    func composeThenCommit(marked: String, committed: String)
    /// A scroll wheel event over what has the keyboard, up by this many notches.
    func scrollWheel(lines: Int)
    /// A click in the middle of the pane's surface, found by the pane's id.
    func click(viewIdentifiedBy suffix: String) throws
    func setWindowSize(width: Double, height: Double)
    /// ⌘-click near the top left of the pane's surface, on its first row, through the window.
    func commandClickFirstRow(viewIdentifiedBy suffix: String) throws
    /// Mouse events through `NSWindow.sendEvent`, as AppKit delivers a person's: hit testing and every gesture recognizer
    /// on the way. Calling a view's `mouseDown` directly skips both, which is how a tap gesture over the surface once
    /// swallowed every click while all tests passed.
    func mouse(_ gesture: AutomationMouse, viewIdentifiedBy suffix: String, grid: AutomationGrid) throws
    /// Whether the system's Quick Look panel is up. Asked in the process, which needs no permission.
    func quickLookIsVisible() -> Bool
    /// A press at this point of the window numbered `window`, in AppKit's window coordinates, through the window's hit testing as a
    /// person's. The window is named: with Settings restored at launch, the first window found was at times Settings.
    func press(atWindowPoint point: CGPoint, inWindow window: Int)
    /// The same, as in the app a person is working in, which is active then: AppKit's table selects nothing on a press otherwise.
    func pressInActiveApp(atWindowPoint point: CGPoint, inWindow window: Int)
    /// The button titled so on the main window's sheet, clicked, so that AppKit ends the sheet itself. False with no such button.
    func pressSheetButton(title: String) -> Bool
    /// The identifiers of the menu a right click at this point would open, submenus' included, found as AppKit finds it.
    func contextMenuItems(atWindowPoint point: CGPoint, inWindow window: Int) -> [String]
    /// That menu's item with this identifier chosen, as a person's choice runs it. False with no such item.
    func pressContextMenuItem(_ identifier: String, atWindowPoint point: CGPoint, inWindow window: Int) -> Bool
    /// A press at `from`, moved to `to` a few points at a time, and let go, in AppKit's coordinates of the window numbered `window`:
    /// every event to the view the press found, as AppKit sends a drag to the view it began in.
    /// `midway` is run before letting go.
    func drag(from: CGPoint, to: CGPoint, inWindow window: Int, midway: @MainActor () async -> Void) async
    /// The pointer moved from `previous` (nil: from outside) to `point` of the window numbered `window`, with no button down, for
    /// what shows under the pointer.
    func hover(from previous: CGPoint?, to point: CGPoint, inWindow window: Int)
    /// What is above the main window's terminals, or with `pane` that pane's alone. `nil` with no terminal. The highest of them
    /// all was a surface kept for another tab, and a shown one stopping under the toolbar passed.
    func chromeAboveTerminals(pane: String?) -> AutomationChrome?
    /// Makes the app active with its window key, as a person working in it has it. False if macOS would not, as when a person is using
    /// another app: Quick Look's panel then shows and cannot be put away.
    func activate() -> Bool
}

/// The keys whose encoding the scenarios check. Debug builds only.
public enum AutomationKey: Sendable {
    case leftOptionB, functionFive, arrowUp, controlA, controlC, commandD, commandW
    case arrowDown, commandArrowDown, commandArrowUp, commandDelete
}

/// A pane's grid, for placing a pointer on a cell. Debug builds only.
public struct AutomationGrid: Sendable {
    public let columns: Int
    public let rows: Int
}

/// What a pointer does, in cells from the top left. Debug builds only.
public enum AutomationMouse: Sendable {
    case click(column: Int, row: Int)
    case rightClick(column: Int, row: Int)
    case drag(column: Int, fromRow: Int, toRow: Int)
    /// Notches toward newer lines, at a cell, as a mouse wheel's.
    case wheelDown(column: Int, row: Int, notches: Int)
    /// The pointer moved over a cell with no button down.
    case move(column: Int, row: Int)
}

struct AutomationFailure: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

extension AppGraph {
    /// Runs the scenario named by `NYA_AUTOMATION`, writes a report to `NYA_AUTOMATION_RESULT` and
    /// quits. It holds a watchdog of its own, so a stuck step cannot keep the app up.
    public func runAutomationIfRequested(surface: any AutomationSurface) async {
        let environment = ProcessInfo.processInfo.environment
        guard let scenario = environment["NYA_AUTOMATION"], let result = environment["NYA_AUTOMATION_RESULT"] else {
            return
        }
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(280))
            if !Task.isCancelled {
                Self.writeReport(to: result, scenario: scenario, failure: "watchdog", steps: [])
                surface.quit(status: 3)
            }
        }
        surface.prepare()
        let run = AutomationRun(graph: self, surface: surface, environment: environment)
        do {
            try await run.perform(scenario: scenario)
            Self.writeReport(to: result, scenario: scenario, failure: nil, steps: run.steps)
            watchdog.cancel()
            surface.quit(status: 0)
        } catch {
            Self.writeReport(to: result, scenario: scenario, failure: "\(error)", steps: run.steps)
            watchdog.cancel()
            surface.quit(status: 1)
        }
    }

    private nonisolated static func writeReport(
        to path: String, scenario: String, failure: String?, steps: [String]
    ) {
        var report: [String: Any] = ["scenario": scenario, "ok": failure == nil, "steps": steps]
        if let failure { report["failure"] = failure }
        guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
    }
}

/// The scripted scenarios: real models and real connections. Menu commands go through the app's real
/// menus. Control-level presses are covered by the iOS XCUITest over the same views.
@MainActor
final class AutomationRun {
    let graph: AppGraph
    let surface: any AutomationSurface
    let environment: [String: String]
    /// Each also goes to the app's log as it passes: the report is written at the end, and a run that crashed left none, so nothing
    /// said how far it got.
    private(set) var steps: [String] = [] {
        didSet { if let step = steps.last { FileHandle.standardError.write(Data("    ok  \(step)\n".utf8)) } }
    }

    init(graph: AppGraph, surface: any AutomationSurface, environment: [String: String]) {
        self.graph = graph
        self.surface = surface
        self.environment = environment
    }

    private var hostName: String { "fixture" }
    var keyName: String { "ui-key" }

    func perform(scenario: String) async throws {
        try await settle()
        guard let body = scenarios[scenario] else { throw AutomationFailure("unknown scenario \(scenario)") }
        try await body(self)()
    }

    private var scenarios: [String: (AutomationRun) -> () async throws -> Void] {
        [
            "first": AutomationRun.first,
            "relaunch": AutomationRun.relaunch,
            "changed": AutomationRun.changed,
            "screens": AutomationRun.screens,
            "delete": AutomationRun.deleteEverything,
            "workspace": AutomationRun.workspaceScenario,
            "terminal": AutomationRun.terminalScenario,
            "files": AutomationRun.filesScenario,
            "paste": AutomationRun.pasteScenario,
            "walkthrough": AutomationRun.walkthroughScenario,
            "local": AutomationRun.localScenario,
            "settings": AutomationRun.settingsScenario,
            "launch": { run in { try await run.settle() } }
        ]
    }

    func value(_ name: String) throws -> String {
        guard let value = environment[name] else { throw AutomationFailure("missing \(name)") }
        return value
    }

    func settle(_ duration: Duration = .milliseconds(500)) async throws {
        try await Task.sleep(for: duration)
    }

    func wait(_ what: String, until condition: () -> Bool) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw AutomationFailure("timed out waiting for \(what)")
    }

    func require(_ condition: Bool, _ what: String) throws {
        guard condition else { throw AutomationFailure(what) }
        steps.append(what)
    }

    func menu(_ title: String) throws {
        guard surface.pressMenu(title: title) else { throw AutomationFailure("menu item \(title) not available") }
        steps.append("menu: \(title)")
    }

    /// One screenshot per appearance, if a directory was given.
    func shoot(_ name: String) async throws {
        guard let path = environment["NYA_AUTOMATION_SHOTS"] else { return }
        let directory = URL(fileURLWithPath: path)
        for (dark, label) in [(false, "light"), (true, "dark")] {
            surface.setAppearance(dark: dark)
            try await settle(.milliseconds(600))
            try surface.capture(name: "\(name)-\(label)", directory: directory)
        }
        surface.setAppearance(dark: false)
        try await settle(.milliseconds(200))
    }

    func first() async throws {
        try require(graph.catalog.hosts.isEmpty && graph.keys.keys.isEmpty, "starts empty")
        try await shoot("mac-01-empty")
        let key = try await generateKey()
        try await authorize(key)
        try await addHost(key: key)
        try await testAcceptingFirstKey()
    }

    private func generateKey() async throws -> KeyMetadata {
        try menu("Generate Key…")
        try await wait("the generate sheet") { graph.keys.generateForm != nil }
        try await settle()
        graph.keys.generateForm?.name = keyName
        try await shoot("mac-02-key-generate")
        await graph.keys.generateForm?.generate()
        try await wait("the key") { graph.keys.selectedKey?.name == keyName }
        let key = try unwrap(graph.keys.selectedKey, "the generated key")
        try require(key.publicKeyLine.hasPrefix("ssh-ed25519 "), "generated an Ed25519 key")
        try await settle()
        try await shoot("mac-03-key-detail")
        return key
    }

    private func authorize(_ key: KeyMetadata) async throws {
        let file = URL(fileURLWithPath: try value("NYA_FIXTURE_AUTHORIZED_KEYS"))
        try Data((key.publicKeyLine + "\n").utf8).write(to: file)
    }

    private func addHost(key: KeyMetadata) async throws {
        try menu("New Machine…")
        try await wait("the host form") { graph.hosts.form != nil }
        try await settle()
        let form = try unwrap(graph.hosts.form, "the form")
        await form.save()
        try require(form.visibleIssue(.name) == .required, "an empty form shows what is missing")
        try await shoot("mac-04-host-form-issues")
        form.draft.name = hostName
        form.draft.address = "127.0.0.1"
        form.draft.portText = try value("NYA_FIXTURE_PORT")
        form.draft.user = try value("NYA_FIXTURE_USER")
        form.draft.keyID = key.id
        form.draft.herdrSession = "nyatest"
        try await settle()
        try await shoot("mac-05-host-form")
        await form.save()
        // Added from the main window, which goes to the new machine. Settings keeps its own selection.
        try await wait("the saved host") {
            guard let saved = graph.catalog.hosts.first(where: { $0.name == hostName }) else { return false }
            return graph.selection.route == .machine(saved.id)
        }
        try require(graph.hosts.form == nil, "saved the host, and the window shows the new machine")
        try await settle()
    }

    func selectFixture() throws -> Domain.Host {
        let host = try unwrap(graph.catalog.hosts.first { $0.name == hostName }, "the host in the catalog")
        graph.settings.route = .host(host.id)
        return host
    }

    func runTest(_ test: ConnectionTestModel) async throws {
        try menu("Test Connection")
        try await wait("the test to start") { test.isRunning || test.outcome != .idle }
        await test.waitUntilFinished()
        try await settle()
    }

    private func testAcceptingFirstKey() async throws {
        let host = try selectFixture()
        try await settle()
        let test = graph.hosts.connectionTest(for: host.id)
        try await shoot("mac-06-host-detail")
        try await runTest(test)
        let decision = try unwrap(test.decision, "the first-connection confirmation")
        try require(decision.kind == .firstConnection, "the first connection asks for confirmation")
        let expected = try value("NYA_FIXTURE_FINGERPRINT")
        try require(decision.presented.fingerprint == expected, "the fingerprint matches ssh-keygen")
        try await shoot("mac-07-hostkey-first")
        await test.acceptDecision()
        await test.waitUntilFinished()
        try await settle()
        guard case .passed(let report) = test.outcome else {
            throw AutomationFailure("test failed after accepting: \(test.outcome)")
        }
        try require(!report.home.isEmpty, "every stage passes after accepting")
        try await shoot("mac-08-test-passed")
    }

    private func relaunch() async throws {
        try require(graph.keys.keys.contains { $0.name == keyName }, "the key survived the relaunch")
        let host = try selectFixture()
        try require(host.herdrSession == "nyatest", "the host survived the relaunch")
        try await settle()
        let test = graph.hosts.connectionTest(for: host.id)
        try await runTest(test)
        guard case .passed = test.outcome else { throw AutomationFailure("relaunch test: \(test.outcome)") }
        try require(test.decision == nil, "the trusted key is not asked for again")
    }

    private func changed() async throws {
        let host = try selectFixture()
        try await settle()
        let test = graph.hosts.connectionTest(for: host.id)
        try await runTest(test)
        let decision = try unwrap(test.decision, "the changed-key warning")
        guard case .changed = decision.kind else { throw AutomationFailure("expected a changed key") }
        try require(true, "a changed key is refused and warned about")
        try require(
            decision.presented.fingerprint == (try value("NYA_FIXTURE_FINGERPRINT")),
            "the warning shows the new fingerprint"
        )
        try await shoot("mac-09-hostkey-changed")
        await test.acceptDecision()
        await test.waitUntilFinished()
        guard case .passed = test.outcome else { throw AutomationFailure("after accepting: \(test.outcome)") }
        try require(true, "the connection works after the explicit accept")
    }

    /// The screens not reached on the way through the other scenarios.
    private func screens() async throws {
        let key = try unwrap(graph.keys.keys.first { $0.name == keyName }, "the key")
        try menu("Import Key…")
        try await wait("the import sheet") { graph.keys.importForm != nil }
        try await settle()
        try await shoot("mac-10-key-import")
        graph.keys.importForm?.cancel()
        try await settle()
        graph.keys.beginInstall(key)
        try await wait("the install sheet") { graph.keys.installForm != nil }
        try await settle()
        try await shoot("mac-11-key-install")
        let form = try unwrap(graph.keys.installForm, "the install form")
        await form.install()
        if case .succeeded(.alreadyPresent) = form.status {
            try require(true, "installing to the fixture finds the key already there")
        } else {
            throw AutomationFailure("install: \(form.status)")
        }
        form.close()
        try await settle()
        graph.settings.route = .key(key.id)
        try await settle()
        graph.keys.requestDelete(key)
        try await settle()
        try await shoot("mac-12-key-delete")
        graph.keys.pendingDeletion = nil
    }

    private func deleteEverything() async throws {
        let host = try selectFixture()
        try await settle()
        try menu("Delete…")
        try await wait("the delete confirmation") { graph.hosts.pendingDeletion != nil }
        await graph.hosts.confirmDelete()
        try require(graph.catalog.hosts.isEmpty, "the host is gone")
        let record = try await graph.knownHosts.record(host: host.address, port: host.port)
        try require(record == nil, "its known-host entry is gone")
        let key = try unwrap(graph.keys.keys.first { $0.name == keyName }, "the key")
        graph.keys.requestDelete(key)
        await graph.keys.confirmDelete()
        try require(graph.keys.keys.isEmpty, "the key is gone")
        let left = try await graph.secrets.store.accounts(withPrefix: "")
        try require(left.isEmpty, "no secret is left behind")
    }

    func unwrap<Value>(_ value: Value?, _ what: String) throws -> Value {
        guard let value else { throw AutomationFailure("missing \(what)") }
        return value
    }
}
#endif

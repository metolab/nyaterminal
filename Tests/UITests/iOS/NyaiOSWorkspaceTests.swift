import XCTest

/// The workspace flows against a real herdr behind the fixture sshd. They run after the tests in
/// `NyaiOSUITests` have made the key and host, and accepted the host key. The same scheme runs both.
extension NyaiOSUITests {
    var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    /// A workspace's tabs, in the toolbar.
    var tabSegments: XCUIElementQuery {
        app.segmentedControls["workspace.detail"].buttons
    }

    /// The first element whose identifier starts with this.
    func first(prefix: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix)).firstMatch
    }

    /// Asks the script outside of the simulator to run `herdr --session nyatest ARGS...` in the fixture.
    @discardableResult
    func fixtureHerdr(_ arguments: [String]) throws -> String {
        let mailbox = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["NYA_FIXTURE_MAILBOX"]))
        let name = UUID().uuidString
        let request = mailbox.appendingPathComponent("\(name).cmd")
        try (arguments.joined(separator: "\n") + "\n").write(to: request, atomically: true, encoding: .utf8)
        let done = mailbox.appendingPathComponent("\(name).cmd.done")
        for _ in 0..<150 {
            if FileManager.default.fileExists(atPath: done.path) {
                let out = mailbox.appendingPathComponent("\(name).cmd.out")
                let text = (try? String(contentsOf: out, encoding: .utf8)) ?? ""
                print("FIXTURE \(arguments): \(text)")
                return text
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTFail("the fixture did not answer the request \(arguments)")
        return ""
    }

    func openMachine(_ name: String) {
        showList()
        revealInSidebar("machines.row.\(name)").tap()
        require("machine.detail")
    }

    /// A list has no element for a row it has not laid out, which on a short screen can be the row wanted. From its top, then down.
    func revealInSidebar(_ id: String) -> XCUIElement {
        let target = element(id)
        if target.waitForExistence(timeout: 3), target.isHittable { return target }
        for _ in 0..<3 where !target.exists { app.collectionViews.firstMatch.swipeDown(velocity: .fast) }
        return reveal(id)
    }

    /// Brings the fixture's server up if it is not, then waits for the machine to be usable.
    func untilOnline(timeout: TimeInterval = 60) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let create = element("machine.newWorkspace")
            if create.exists, create.isEnabled { return }
            if element("machine.startServer").exists, element("machine.startServer").isHittable {
                element("machine.startServer").tap()
                Thread.sleep(forTimeInterval: 2)
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTFail("the machine did not go online")
    }

    func enterName(_ text: String) {
        require("name.field")
        let field = element("name.field")
        field.tap()
        if let old = field.value as? String, !old.isEmpty, old != "Name" {
            field.tap()
            field.press(forDuration: 1.2)
            let selectAll = app.menuItems["Select All"]
            if selectAll.waitForExistence(timeout: 2) { selectAll.tap() }
        }
        field.typeText(text)
        tapConfirm()
    }

    private func tapConfirm() {
        let button = element("name.confirm")
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
    }

    func moreMenu(_ item: String) {
        element("workspace.more").tap()
        let button = app.buttons[item].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 5), "\(item) is not in the menu")
        // No retry: a tap on an open menu going nowhere was a real bug, see `WorkspaceMoreMenu`.
        button.tap()
    }

    func waitGone(_ id: String, timeout: TimeInterval = 20) {
        let gone = NSPredicate(format: "exists == false")
        let expectation = XCTNSPredicateExpectation(predicate: gone, object: element(id))
        XCTAssertEqual(XCTWaiter().wait(for: [expectation], timeout: timeout), .completed, "\(id) did not go")
    }

    /// The names of the workspace's tabs, in order: on a tablet the segmented control's, on a phone the title menu's.
    func tabNames() -> [String] {
        if isPad { return tabSegments.allElementsBoundByIndex.map { $0.label } }
        openTitleMenu()
        let names = titleMenuChoices().tabs.map { $0.label }
        closeMenu()
        return names
    }

    /// An open menu, closed by a tap on the empty part of the navigation bar, between Back and where either menu starts. Not on the
    /// status bar, which is another window and leaves the menu open, and not on the terminal, which brings up the keyboard: the
    /// screen laid out again under the next menu, and a tap in it went nowhere.
    func closeMenu() {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.17, dy: 0.11)).tap()
        Thread.sleep(forTimeInterval: 0.6)
    }

    /// An item of the bar's menu on a phone, by its identifier, inside the submenu named, if any.
    func phoneMenu(_ item: String, in submenu: String? = nil) {
        element("workspace.more").tap()
        let button = app.buttons[item].firstMatch
        if let submenu {
            let group = app.buttons[submenu].firstMatch
            XCTAssertTrue(group.waitForExistence(timeout: 5), "\(submenu) is not in the menu")
            group.tap()
            // Right after a sheet closes the keyboard comes back to the terminal, and a first tap on a submenu then and there was
            // seen to go nowhere now and then, with a tap two seconds later opening it. See "The phone" in docs/ARCHITECTURE.md.
            if !button.waitForExistence(timeout: 3) {
                print("SUBMENU-MISSED \(submenu) for \(item), tapped again")
                Thread.sleep(forTimeInterval: 2)
                if group.exists { group.tap() }
            }
        }
        // At the largest type the menu is taller than the screen, and its last items are laid out only once scrolled to.
        if !button.waitForExistence(timeout: 5) { app.collectionViews.firstMatch.swipeUp() }
        XCTAssertTrue(button.waitForExistence(timeout: 5), "\(item) is not in the menu")
        button.tap()
    }

    /// A tab's action: in the toolbar's menu on a tablet, in the Tab submenu of the bar's menu on a phone. By its title.
    func tabAction(_ title: String) {
        if isPad { moreMenu(title) } else { phoneMenu(title, in: "tab.menu") }
    }

    func testW1WorkspaceFlows() throws {
        launch()
        openMachine("fixture")
        untilOnline()
        shootOnce("machine-empty")
        element("machine.newWorkspace").tap()
        require("name.field")
        shootOnce("workspace-new")
        enterName("alpha")
        requireWorkspace(timeout: 30)
        // One tab, which shows its pane's title as it is named "1".
        XCTAssertEqual(tabNames().count, 1)

        // A tab: create, rename, reorder.
        if isPad {
            require("workspace.newTab")
            element("workspace.newTab").tap()
        } else {
            phoneMenu("pane.menu.newTab")
        }
        enterName("beta")
        let named = { (name: String) in
            self.expectation(for: NSPredicate { [unowned self] _, _ in self.tabNames().contains(name) }, evaluatedWith: NSObject())
        }
        if isPad {
            XCTAssertTrue(tabSegments["beta"].waitForExistence(timeout: 30))
        } else {
            wait(for: [named("beta")], timeout: 30)
        }
        tabAction("Rename Tab")
        enterName("gamma")
        if isPad {
            XCTAssertTrue(tabSegments["gamma"].waitForExistence(timeout: 30))
            let leftBefore = tabSegments.element(boundBy: 0).frame.minX
            moreMenu("Move Left")
            let moved = expectation(for: NSPredicate { [unowned self] _, _ in
                self.tabSegments["gamma"].frame.minX < leftBefore + 1
            }, evaluatedWith: NSObject())
            wait(for: [moved], timeout: 20)
        } else {
            wait(for: [named("gamma")], timeout: 30)
            tabAction("Move Left")
            let moved = expectation(for: NSPredicate { [unowned self] _, _ in self.tabNames().first == "gamma" }, evaluatedWith: NSObject())
            wait(for: [moved], timeout: 20)
        }

        // Panes: on a phone each on a screen of its own, chosen from the title's menu; on a tablet in the layout.
        if isPad {
            // A pane alone in its tab has no header: its actions are in the toolbar's menu.
            moreMenu("Split Right")
            let cells = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'pane.close.'"))
            let twoCells = expectation(for: NSPredicate { _, _ in cells.count == 2 }, evaluatedWith: NSObject())
            wait(for: [twoCells], timeout: 20)
            shootOnce("workspace")
            let close = first(prefix: "pane.close.")
            XCTAssertTrue(close.waitForExistence(timeout: 10))
            close.tap()
        } else {
            shootOnce("pane-screen")
            phoneMenu("pane.menu.splitRight")
            let twoPanes = expectation(for: NSPredicate { [unowned self] _, _ in
                self.openTitleMenu()
                defer { self.closeMenu() }
                return self.titleMenuChoices().panes.count == 2
            }, evaluatedWith: NSObject())
            wait(for: [twoPanes], timeout: 20)
            openTitleMenu()
            shootOnce("workspace")
            titleMenuChoices().panes[0].tap()
            phoneMenu("pane.menu.close")
        }
        require("close.confirm")
        shootOnce("pane-close")
        element("close.confirm").tap()
        if isPad {
            let cells = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'pane.surface.'"))
            let oneCell = expectation(for: NSPredicate { _, _ in cells.count == 1 }, evaluatedWith: NSObject())
            wait(for: [oneCell], timeout: 20)
            XCTAssertFalse(first(prefix: "pane.close.").exists, "a pane alone has no header")
        } else {
            requireWorkspace(timeout: 20)
            let onePane = expectation(for: NSPredicate { [unowned self] _, _ in
                self.openTitleMenu()
                defer { self.closeMenu() }
                return self.titleMenuChoices().panes.isEmpty
            }, evaluatedWith: NSObject())
            wait(for: [onePane], timeout: 20)
        }

        // A second workspace, reordered from the machine, then closed. The machine is in the sidebar.
        openMachine("fixture")
        require("machine.workspace.alpha")
        element("machine.newWorkspace").tap()
        enterName("to-close")
        requireWorkspace(timeout: 30)
        if isPad { moreMenu("Close") } else { phoneMenu("Close", in: "workspace.menu") }
        require("close.confirm")
        element("close.confirm").tap()
        require("machine.workspace.alpha", timeout: 20)
        XCTAssertFalse(element("machine.workspace.to-close").exists)

        // Shown by the sidebar too.
        showList()
        require("workspaces.row.alpha")
        shootOnce("sidebar-online")
    }

    func testW2AgentRowAttaches() throws {
        launch()
        require("machines.row.fixture")
        element("machines.row.fixture").tap()
        require("machine.detail")
        untilOnline()
        element("machine.workspace.alpha").tap()
        requireWorkspace()
        // With one pane too: an outer container once took over the only one inside it, name and all.
        let cell = first(prefix: "pane.surface.")
        XCTAssertTrue(cell.waitForExistence(timeout: 20))
        let pane = String(cell.identifier.dropFirst("pane.surface.".count))
        try reportAgent(on: pane)
        try attach(to: pane)
    }

    /// A report does not stand on a pane at a shell prompt, so the pane gets something in the foreground.
    private func reportAgent(on pane: String) throws {
        try fixtureHerdr(["pane", "run", pane, "sleep 600"])
        Thread.sleep(forTimeInterval: 1)
        try fixtureHerdr(["pane", "report-agent", pane, "--source", "uitest", "--agent", "fixture-agent", "--state", "blocked"])
    }

    /// The sidebar has no agent rows: an agent's state shows on its workspace's row, as in herdr's own, and that row goes there.
    private func attach(to pane: String) throws {
        showList()
        let row = "workspaces.row.alpha"
        require(row, timeout: 20)
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, !(element(row).value as? String ?? "").contains("Needs input") {
            Thread.sleep(forTimeInterval: 0.3)
        }
        XCTAssertTrue((element(row).value as? String ?? "").contains("Needs input"), "the status reaches the workspace's row")
        shootOnce("agents")
        element(row).tap()
        requireWorkspace(timeout: 20)
        shootOnce("agent-attached")
    }

    /// The server goes away while its workspace is on screen. What was known stays, marked and inert. Starting
    /// the server brings it back up to date.
    func testW3StaleThenBack() throws {
        launch()
        require("machines.row.fixture")
        element("machines.row.fixture").tap()
        require("machine.detail")
        untilOnline()
        element("machine.workspace.alpha").tap()
        requireWorkspace()
        try fixtureHerdr(["server", "stop"])
        require("machine.startServer", timeout: 60)
        XCTAssertTrue(
            isPad ? element("workspace.detail").exists : first(prefix: "pane.surface.").exists, "what was known stays on screen"
        )
        shootOnce("stale")
        XCTAssertFalse(actionIsEnabled(), "and cannot be acted on")
        element("machine.startServer").tap()
        waitGone("machine.startServer", timeout: 60)
        let enabled = expectation(for: NSPredicate { [unowned self] _, _ in self.actionIsEnabled() }, evaluatedWith: NSObject())
        wait(for: [enabled], timeout: 30)
    }

    /// Whether the workspace can be acted on: its new tab button on a tablet, its menu's Split Right on a phone.
    private func actionIsEnabled() -> Bool {
        if isPad {
            return element("workspace.newTab").waitForExistence(timeout: 20) && element("workspace.newTab").isEnabled
        }
        element("workspace.more").tap()
        let split = app.buttons["pane.menu.splitRight"].firstMatch
        let enabled = split.waitForExistence(timeout: 5) && split.isEnabled
        closeMenu()
        return enabled
    }

    /// A machine that cannot be reached and one whose key was never accepted leave the first one alone.
    func testW4OtherMachineFailsAlone() throws {
        let env = ProcessInfo.processInfo.environment
        launch()
        require("machines.row.fixture")
        try addHost(name: "unreachable", address: "127.0.0.1", port: try XCTUnwrap(env["NYA_FIXTURE_CLOSED_PORT"]))
        try addHost(name: "untrusted", address: "localhost", port: try XCTUnwrap(env["NYA_FIXTURE_PORT"]))
        openMachine("unreachable")
        require("machine.retry", timeout: 30)
        shootOnce("machine-unreachable")
        element("machine.retry").tap()
        require("machine.retry", timeout: 30)
        openMachine("untrusted")
        require("machine.settings", timeout: 30)
        shootOnce("machine-untrusted")
        // The way to its settings, which are in Settings.
        element("machine.settings").tap()
        require("host.detail")
        openMachine("fixture")
        untilOnline()
        showList()
        shootOnce("sidebar-mixed")
        for name in ["unreachable", "untrusted"] {
            openHostSettings(name)
            tap("host.delete")
            require("hosts.delete.confirm")
            element("hosts.delete.confirm").tap()
            waitGone("hosts.row.\(name)")
            showList()
            waitGone("machines.row.\(name)")
        }
    }

    /// Saved without a test: neither of these could pass one.
    private func addHost(name: String, address: String, port: String) throws {
        beginAddMachine()
        fillHost(
            name: name, address: address, port: port,
            user: try XCTUnwrap(ProcessInfo.processInfo.environment["NYA_FIXTURE_USER"]), keyName: "ui-key"
        )
        tap("hostForm.save")
        finishAddMachine(name)
    }

    func testW5WorkspaceInChinese() {
        launch(arguments: ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"])
        XCTAssertTrue(app.buttons["设置"].waitForExistence(timeout: 20), "the main list is not in Chinese")
        element("machines.row.fixture").tap()
        require("machine.detail")
        XCTAssertTrue(app.staticTexts["工作区"].waitForExistence(timeout: 20))
        shootOnce("machine-zh")
    }
}

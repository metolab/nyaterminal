import XCTest

/// Every screen, in the light and dark, in Chinese, on its side and at the largest type: an accessibility audit on each, and a
/// screenshot for a person to read, when `NYA_UI_POLISH_SHOTS` names a directory. Runs after the workspace flows.
extension NyaiOSUITests {
    private var polishEnvironment: [String: String] { ProcessInfo.processInfo.environment }
    private var english: [String] { ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"] }

    /// What the audit may report without failing: the elements in `AuditAllowances`, each with its reason, and two kinds of element
    /// that are not the app's to change. Everything is still written to the log.
    @MainActor private func isIgnoredIssue(_ issue: XCUIAccessibilityAuditIssue, on screen: String) -> Bool {
        let element = issue.element
        // The system keyboard is not the app's. Its keys report themselves.
        if (element?.description ?? "").contains("Keyboard") || element?.elementType == .key { return true }
        // The Debug-only stand-in for a Metal view's text, so that tests can read the screen. Not in Release.
        if let id = element?.identifier, id.hasPrefix("terminal.text.") { return true }
        return AuditAllowances.covers(
            type: issue.auditType, identifier: element?.identifier ?? "", label: element?.label ?? "", screen: screen
        )
    }

    /// Writes what the audit says to `audit-<device>.txt`, next to the failure screenshots, whether it fails on it or not.
    @MainActor private func auditScreen(_ screen: String, file: StaticString = #filePath, line: UInt = #line) {
        let device = polishEnvironment["NYA_UI_DEVICE"] ?? "ios"
        let directory = polishEnvironment["NYA_UI_FAILSHOTS"] ?? NSTemporaryDirectory()
        let log = URL(fileURLWithPath: directory).appendingPathComponent("audit-\(device).txt")
        let collectOnly = polishEnvironment["NYA_UI_AUDIT_COLLECT"] != nil
        do {
            try app.performAccessibilityAudit { issue in
                let ignored = self.isIgnoredIssue(issue, on: screen)
                let element = issue.element.map { "\($0.elementType.rawValue) '\($0.identifier)' '\($0.label)' \($0.frame)" }
                    ?? "no element"
                let text = "\(self.polishTag)/\(screen) ignored=\(ignored) type=\(issue.auditType.rawValue) "
                    + "\(issue.compactDescription) | \(issue.detailedDescription) | \(element)\n"
                let old = (try? Data(contentsOf: log)) ?? Data()
                try? (old + Data(text.utf8)).write(to: log)
                // Kept for the end of the walk, which fails on any of them: stopping at the first hid the rest of the walk.
                if !ignored, !collectOnly { self.auditFindings.append("\(screen): \(issue.compactDescription) | \(element)") }
                return true
            }
        } catch {
            XCTFail("the audit of \(screen) could not run: \(error)", file: file, line: line)
        }
    }

    private func visit(_ screen: String, audit: Bool = true) {
        Thread.sleep(forTimeInterval: 0.7)
        if let directory = polishEnvironment["NYA_UI_POLISH_SHOTS"] {
            let device = polishEnvironment["NYA_UI_DEVICE"] ?? "ios"
            let url = URL(fileURLWithPath: directory).appendingPathComponent("\(device)-\(polishTag)-\(screen).png")
            try? XCUIScreen.main.screenshot().pngRepresentation.write(to: url)
        }
        // Tests run on the main thread, and the audit's API is isolated to it.
        nonisolated(unsafe) let test = self
        if audit { MainActor.assumeIsolated { test.auditScreen(screen) } }
    }

    private func walkHostsAndKeys() {
        require("settings.open")
        visit("sidebar")
        beginAddMachine()
        visit("host-form-new")
        element("hostForm.cancel").tap()
        waitGone("hostForm.name")
        openSettings()
        visit("settings")
        openSettingsPage("machines")
        visit("settings-machines")
        openHostSettings("fixture")
        visit("host-detail")
        tap("host.edit")
        require("hostForm.name")
        visit("host-form-edit")
        element("hostForm.cancel").tap()
        waitGone("hostForm.name")
        openKeySettings("ui-key")
        visit("key-detail")
        tap("key.install")
        require("keyInstall.confirm")
        visit("key-install")
        element("keyInstall.close").tap()
        waitGone("keyInstall.confirm")
        openSettingsPage("keys")
        visit("settings-keys")
        chooseAddKey("keys.generate")
        require("keyGenerate.name")
        visit("key-generate")
        tap("keyGenerate.cancel")
        waitGone("keyGenerate.name")
        chooseAddKey("keys.import")
        require("keyImport.name")
        visit("key-import")
        tap("keyImport.cancel")
        waitGone("keyImport.name")
        for page in ["terminal", "sidebar", "cloud", "about"] {
            openSettingsPage(page)
            require("settings.\(page)")
            visit("settings-\(page)")
        }
        showList()
    }

    private func chooseAddKey(_ item: String) {
        tap("keys.add")
        let button = app.buttons[item]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        visit("key-add-menu", audit: false)
        button.tap()
    }

    /// Up to a pane with a live terminal, whose id it returns.
    private func walkToPane() -> String {
        openMachine("fixture")
        untilOnline()
        visit("machine")
        let known = element("machine.workspace.polish")
        // The workspaces of the stages before this are above it.
        for _ in 0..<5 where !known.exists {
            app.collectionViews.firstMatch.swipeUp(velocity: .fast)
            Thread.sleep(forTimeInterval: 0.5)
        }
        if known.exists {
            known.tap()
        } else {
            element("machine.newWorkspace").tap()
            require("name.field")
            visit("name-sheet")
            enterName("polish")
        }
        requireWorkspace(timeout: 30)
        visit("workspace")
        let text = first(prefix: "terminal.text.")
        XCTAssertTrue(text.waitForExistence(timeout: 30), "no terminal appeared")
        let pane = text.identifier.replacingOccurrences(of: "terminal.text.", with: "")
        waitForScreen(pane, "a prompt") { $0.contains("%") || $0.contains("$") || $0.contains("#") }
        return pane
    }

    private func walkTerminal() {
        let pane = walkToPane()
        visit("pane")
        focusSurface(pane)
        require("terminal.bar.paste", timeout: 15)
        typeInto(pane, "clear; printf 'polish\\n'; ls -la /\n")
        Thread.sleep(forTimeInterval: 1)
        visit("terminal-keyboard")
        element("pane.surface.\(pane)").tap()
        Thread.sleep(forTimeInterval: 1)
        visit("terminal-no-keyboard", audit: false)
        if isPad {
            // By its title, which is in the walk's language.
            moreMenu(polishTag == "zh" ? "向右拆分" : "Split Right")
            let closes = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'pane.close.'"))
            let two = expectation(for: NSPredicate { _, _ in closes.count == 2 }, evaluatedWith: NSObject())
            wait(for: [two], timeout: 20)
            visit("split")
            closes.firstMatch.tap()
        } else {
            element("workspace.more").tap()
            visit("pane-menu", audit: false)
            let split = app.buttons["pane.menu.splitRight"].firstMatch
            XCTAssertTrue(split.waitForExistence(timeout: 10))
            split.tap()
            let two = expectation(for: NSPredicate { [unowned self] _, _ in
                self.openTitleMenu()
                defer { self.closeMenu() }
                return self.titleMenuChoices().panes.count == 2
            }, evaluatedWith: NSObject())
            wait(for: [two], timeout: 20)
            openTitleMenu()
            visit("title-menu", audit: false)
            titleMenuChoices().panes[0].tap()
            requireWorkspace()
            phoneMenu("pane.menu.close")
        }
        require("close.confirm")
        visit("close-confirm", audit: false)
        element("close.confirm").tap()
        waitGone("close.confirm")
    }

    private func walkFiles() throws {
        openMachine("fixture")
        tap("files.toggle")
        require("files.row.notes.txt", timeout: 30)
        visit("files")
        element("files.row.notes.txt").tap()
        require("files.preview.text", timeout: 20)
        visit("files-preview")
        element("files.preview.done").tap()
        waitGone("files.preview.text")
        filesAction("files.newFolder")
        require("files.name.field")
        visit("files-new-folder")
        element("files.name.cancel").tap()
        waitGone("files.name.field")
        try? FileManager.default.removeItem(at: fixtureHome.appendingPathComponent("upload me.txt"))
        filesAction("files.upload")
        waitForTransfer("upload me.txt", "finished")
        visit("files-transfers")
        filesAction("files.upload")
        require("transfer.conflict.skip", timeout: 30)
        visit("files-conflict")
        element("transfer.conflict.skip").tap()
        element("files.row.notes.txt").swipeLeft()
        require("files.swipe.delete", timeout: 5)
        visit("files-swipe", audit: false)
        // Closed by a swipe back. At the largest type on an iPad the row is not hittable with its swipe open, and XCUITest's own
        // swipe refuses it: a finger's drag across it then.
        let row = element("files.row.notes.txt")
        if row.isHittable {
            row.swipeRight()
        } else {
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
                .press(forDuration: 0.05, thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)))
        }
        element("transfers.clear").tap()
        showList()
    }

    /// A machine whose key was never accepted: `localhost` is another name for the same fixture. It stays for the next walk, as
    /// typing into a form this long at the largest type is a test of its own. `testP6BackgroundAndBack` removes it.
    private func walkHostKeyDecision(mayAdd: Bool) throws {
        openSettingsPage("machines")
        if !reveal("hosts.row.polish-untrusted").exists {
            guard mayAdd else { return }
            beginAddMachine()
            fillHost(
                name: "polish-untrusted", address: "localhost",
                port: try XCTUnwrap(polishEnvironment["NYA_FIXTURE_PORT"]),
                user: try XCTUnwrap(polishEnvironment["NYA_FIXTURE_USER"]), keyName: "ui-key"
            )
            tap("hostForm.save")
            finishAddMachine("polish-untrusted")
        }
        openHostSettings("polish-untrusted")
        tap("test.start")
        require("hostKey.accept", timeout: 40)
        visit("hostkey-decision")
        element("hostKey.reject").tap()
        waitGone("hostKey.accept")
    }

    private func removeUntrustedHost() {
        openSettingsPage("machines")
        guard reveal("hosts.row.polish-untrusted").exists else { return }
        openHostSettings("polish-untrusted")
        tap("host.delete")
        require("hosts.delete.confirm")
        element("hosts.delete.confirm").tap()
        waitGone("hosts.row.polish-untrusted")
    }

    /// Each way of looking is walked in three parts, each a test and a stage of its own: the whole walk took over 480 seconds on an
    /// iPad, which is a stage's bound, and Settings with its forms alone came to it once Settings had a page for each thing.
    private enum Half {
        /// Settings, each of its pages, and the machine and key forms.
        case settings
        /// A host key to decide on, from a machine added for it.
        case hostKey
        /// A machine, a workspace and its terminal, and the files.
        case workspace
    }

    private func walk(
        _ half: Half, tag: String, arguments: [String], mayAddHost: Bool = true, landscape: Bool = false
    ) throws {
        polishTag = tag
        launch(extra: try launchForFiles(), arguments: arguments)
        if landscape { requireLandscape() }
        switch half {
        case .settings:
            walkHostsAndKeys()
        case .hostKey:
            try walkHostKeyDecision(mayAdd: mayAddHost)
        case .workspace:
            walkTerminal()
            try walkFiles()
        }
        requireNoAuditFindings()
    }

    /// Every finding of the walk that `AuditAllowances` does not allow, at once.
    private func requireNoAuditFindings(file: StaticString = #filePath, line: UInt = #line) {
        let findings = auditFindings
        auditFindings = []
        XCTAssertTrue(findings.isEmpty, "the audit found \(findings.count):\n" + findings.joined(separator: "\n"), file: file, line: line)
    }

    func testP1Light() throws {
        // An earlier run stopped from outside can leave these as they were.
        XCUIDevice.shared.appearance = .light
        XCUIDevice.shared.orientation = .portrait
        try walk(.settings, tag: "light", arguments: english)
    }

    func testP1LightHostKey() throws {
        XCUIDevice.shared.appearance = .light
        XCUIDevice.shared.orientation = .portrait
        try walk(.hostKey, tag: "light", arguments: english)
    }

    func testP1LightWorkspace() throws {
        XCUIDevice.shared.appearance = .light
        XCUIDevice.shared.orientation = .portrait
        try walk(.workspace, tag: "light", arguments: english)
    }

    func testP2Dark() throws {
        XCUIDevice.shared.appearance = .dark
        defer { XCUIDevice.shared.appearance = .light }
        try walk(.settings, tag: "dark", arguments: english)
    }

    func testP2DarkHostKey() throws {
        XCUIDevice.shared.appearance = .dark
        defer { XCUIDevice.shared.appearance = .light }
        try walk(.hostKey, tag: "dark", arguments: english)
    }

    func testP2DarkWorkspace() throws {
        XCUIDevice.shared.appearance = .dark
        defer { XCUIDevice.shared.appearance = .light }
        try walk(.workspace, tag: "dark", arguments: english)
    }

    private var chinese: [String] { ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"] }

    func testP3Chinese() throws {
        try walk(.settings, tag: "zh", arguments: chinese)
    }

    func testP3ChineseHostKey() throws {
        try walk(.hostKey, tag: "zh", arguments: chinese)
    }

    func testP3ChineseWorkspace() throws {
        try walk(.workspace, tag: "zh", arguments: chinese)
    }

    func testP4Landscape() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        try walk(.settings, tag: "landscape", arguments: english, landscape: true)
    }

    func testP4LandscapeHostKey() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        try walk(.hostKey, tag: "landscape", arguments: english, landscape: true)
    }

    func testP4LandscapeWorkspace() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        try walk(.workspace, tag: "landscape", arguments: english, landscape: true)
    }

    private var largestType: [String] {
        english + ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
    }

    func testP5LargestType() throws {
        try walk(.settings, tag: "xxxl", arguments: largestType)
    }

    func testP5LargestTypeHostKey() throws {
        try walk(.hostKey, tag: "xxxl", arguments: largestType, mayAddHost: false)
    }

    func testP5LargestTypeWorkspace() throws {
        try walk(.workspace, tag: "xxxl", arguments: largestType)
    }

    /// To the home screen and back, in a terminal and in a list: what was on screen comes back, and a terminal takes input again.
    func testP6BackgroundAndBack() throws {
        polishTag = "background"
        launch(extra: try launchForFiles(), arguments: english)
        let pane = walkToPane()
        focusSurface(pane)
        typeInto(pane, "clear; echo before-background\n")
        waitForScreen(pane, "the marker") { $0.contains("before-background") }
        for _ in 0..<2 {
            pressHome()
            app.activate()
            waitForScreen(pane, "the content after coming back", timeout: 40) { $0.contains("before-background") }
        }
        focusSurface(pane)
        typeInto(pane, "echo after-background\n")
        waitForScreen(pane, "input after coming back") { $0.contains("\nafter-background") }
        requireNoAuditFindings()
        openMachine("fixture")
        tap("files.toggle")
        require("files.row.notes.txt", timeout: 30)
        pressHome()
        app.activate()
        require("files.row.notes.txt", timeout: 20)
        removeUntrustedHost()
    }

    /// By what is in front: `app.state` was seen to say foreground with the home screen showing.
    private func pressHome() {
        XCUIDevice.shared.press(.home)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCTAssertTrue(springboard.wait(for: .runningForeground, timeout: 10), "the home button did not reach the home screen")
        Thread.sleep(forTimeInterval: 3)
    }
}

import XCTest

/// The real app on a simulator, driven through its controls. `scripts/ui-test-ios.sh` provides the
/// environment and runs these in stages. Nothing here reads or prints a private key.
final class NyaiOSUITests: XCTestCase {
    private var environment: [String: String] { ProcessInfo.processInfo.environment }
    var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        // Whatever the last test left, as a failure skips its `defer`. A device on its side made every later stage fail.
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = .light
    }

    override func tearDown() {
        guard (testRun?.failureCount ?? 0) > 0, let directory = environment["NYA_UI_FAILSHOTS"] else { return }
        let url = URL(fileURLWithPath: directory).appendingPathComponent("fail-\(name).png")
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: url)
    }

    func launch(extra: [String: String] = [:], arguments: [String] = []) {
        app = XCUIApplication()
        app.launchEnvironment["NYA_TEST_DATA_DIR"] = environment["NYA_UI_DATA_DIR"]
        extra.forEach { app.launchEnvironment[$0.key] = $0.value }
        // Explicit every time: iOS remembers a language given on an earlier launch.
        app.launchArguments = arguments.isEmpty ? ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"] : arguments
        app.launch()
    }

    func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    func require(_ id: String, timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line) {
        if !element(id).waitForExistence(timeout: timeout) {
            print("HIERARCHY\n\(app.debugDescription)")
            XCTFail("\(id) did not appear", file: file, line: line)
        }
    }

    func tap(_ id: String) {
        reveal(id).tap()
    }

    func type(_ text: String, into id: String) {
        let field = reveal(id)
        field.tap()
        field.typeText(text)
    }

    /// The Files panel closed: from the window's Files button where it is a column, or on a phone by pulling its sheet down by its
    /// header, which does not scroll. The panel has no close button of its own.
    func closeFiles() {
        guard element("files.browser").exists else { return }
        let toggle = element("files.toggle")
        if toggle.exists, toggle.isHittable {
            toggle.tap()
        } else {
            let header = element("files.title").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            header.press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98)))
        }
        waitGone("files.browser")
    }

    /// One of the Files panel's actions, from its menu: `files.newFolder`, `files.upload` or `files.showHidden`.
    func filesAction(_ id: String) {
        tap("files.actions")
        let item = app.buttons[id].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), "\(id) is not in the Files menu")
        item.tap()
    }

    /// Back to the main list: Settings closed, then on an iPhone the back button, on an iPad the sidebar toggle.
    func showList() {
        closeSettings()
        // The files panel is a sheet on an iPhone, and a column beside the detail on an iPad.
        closeFiles()
        if isShowingList(wait: 1) { return }
        app.navigationBars.buttons.firstMatch.tap()
        if isShowingList(wait: 3) { return }
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(isShowingList(wait: 10))
    }

    /// By the search in the list's bar, or the list's title.
    private func isShowingList(wait: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(wait)
        repeat {
            let search = element("workspace.openSwitcher")
            if search.exists, search.isHittable { return true }
            // Between those two, in a long list. The list's own title, as its identifier lands on the label below it.
            let title = app.navigationBars["Nya Terminal"]
            if title.exists, title.isHittable { return true }
            Thread.sleep(forTimeInterval: 0.2)
        } while Date() < deadline
        return false
    }

    /// At the very top of the list. A row that has scrolled under the navigation bar still says it can be tapped.
    func shoot(_ name: String) {
        guard let directory = environment["NYA_UI_SHOTS"] else { return }
        for (appearance, label) in [(XCUIDevice.Appearance.light, "light"), (.dark, "dark")] {
            XCUIDevice.shared.appearance = appearance
            Thread.sleep(forTimeInterval: 1)
            let device = environment["NYA_UI_DEVICE"] ?? "ios"
            let url = URL(fileURLWithPath: directory).appendingPathComponent("\(device)-\(name)-\(label).png")
            try? XCUIScreen.main.screenshot().pngRepresentation.write(to: url)
        }
        XCUIDevice.shared.appearance = .light
    }

    func value(_ id: String) -> String {
        element(id).value as? String ?? ""
    }

    /// Settings, at its list of pages: hosts and keys are kept there, in a sheet on iOS. From the gear under the main list.
    /// At its list, or at a page pushed over it on an iPhone, where the list is not on screen.
    var isSettingsOpen: Bool {
        ["settings.list", "hosts.list", "keys.list", "host.detail", "key.detail", "settings.about"]
            .contains { element($0).exists }
    }

    /// A page of Settings, chosen in its sidebar: `machines`, `keys`, `terminal`, `sidebar`, `cloud` or `about`.
    func openSettingsPage(_ page: String) {
        openSettings()
        tap("settings.page.\(page)")
    }

    func openSettings() {
        if !isSettingsOpen {
            showList()
            tap("settings.open")
            require("settings.list")
        }
        backToSettingsList()
    }

    /// Back from wherever Settings is, to the main window.
    func closeSettings() {
        guard isSettingsOpen else { return }
        let done = element("settings.done")
        backToSettingsList()
        done.tap()
        waitGone("settings.list")
    }

    /// Back to the first screen of each column: on an iPhone the list of pages, whose bar holds Done, and on an iPad the chosen page's
    /// own first screen, with no host or key pushed over it. The system's back button, and only one that can be pressed: the main
    /// window's bar is under the sheet.
    private func backToSettingsList() {
        for _ in 0..<3 {
            let back = app.buttons.matching(identifier: "BackButton").allElementsBoundByIndex.first { $0.isHittable }
            guard let back else { break }
            back.tap()
            Thread.sleep(forTimeInterval: 0.6)
        }
    }

    /// A host in Settings, its page open.
    func openHostSettings(_ name: String) {
        openSettingsPage("machines")
        reveal("hosts.row.\(name)").tap()
        require("host.detail")
    }

    /// A key in Settings, its page open.
    func openKeySettings(_ name: String) {
        openSettingsPage("keys")
        reveal("keys.row.\(name)").tap()
        require("key.detail")
    }

    func generateKey(named name: String) {
        openSettingsPage("keys")
        tap("keys.add")
        let generate = app.buttons["keys.generate"]
        XCTAssertTrue(generate.waitForExistence(timeout: 5))
        generate.tap()
        require("keyGenerate.name")
        shootOnce("key-generate")
        type(name, into: "keyGenerate.name")
        tap("keyGenerate.confirm")
        require("key.publicKey")
    }

    var shot = Set<String>()
    /// What the accessibility audit found that `AuditAllowances` does not allow, kept until the end of a walk so that one run shows all.
    var auditFindings: [String] = []
    /// What this polish run is called, in the names of its screenshots and audit lines.
    var polishTag = "en"
    func shootOnce(_ name: String) {
        if shot.insert(name).inserted { shoot(name) }
    }

    private func chooseKey(_ name: String) {
        tap("hostForm.key")
        let item = app.buttons[name].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.tap()
    }

    func fillHost(name: String, address: String, port: String, user: String, keyName: String) {
        type(name, into: "hostForm.name")
        type(address, into: "hostForm.address")
        let portField = reveal("hostForm.port")
        // Focus, then select the default port as a word, so that typing replaces it.
        portField.tap()
        Thread.sleep(forTimeInterval: 1)
        portField.doubleTap()
        portField.typeText(port)
        XCTAssertEqual(portField.value as? String, port)
        type(user, into: "hostForm.user")
        // Return ends the editing: on its side the keyboard leaves a band of the form too thin for a drag to stop the key row in.
        app.typeText("\n")
        chooseKey(keyName)
        type("nyatest", into: "hostForm.session")
    }

    func acceptFirstKeyAndPass(expectedFingerprint: String?) {
        tap("test.start")
        require("hostKey.accept", timeout: 40)
        require("hostKey.fingerprint")
        if let expectedFingerprint { XCTAssertEqual(value("hostKey.fingerprint"), expectedFingerprint) }
        shootOnce("hostkey-first")
        element("hostKey.accept").tap()
        XCTAssertTrue(reveal("test.result.passed").waitForExistence(timeout: 40), "the test did not pass")
    }

    /// A machine: the form, its own connection test with the host key accepted, and Save. The machine's page follows.
    func addMachine(
        name: String, address: String, port: String, user: String, keyName: String, fingerprint: String?
    ) {
        beginAddMachine()
        fillHost(name: name, address: address, port: port, user: user, keyName: keyName)
        acceptFirstKeyAndPass(expectedFingerprint: fingerprint)
        tap("hostForm.save")
        finishAddMachine(name)
    }

    /// The host form for a new machine: from the list's own button while there are no machines, else from Settings, where machines
    /// are added.
    func beginAddMachine() {
        showList()
        let empty = element("machines.empty")
        if empty.waitForExistence(timeout: 2), empty.isHittable {
            empty.tap()
        } else {
            openSettingsPage("machines")
            tap("hosts.add")
        }
        require("hostForm.name")
    }

    /// After Save: from the list, the window shows the new machine; from Settings, Settings is closed and the machine opened.
    func finishAddMachine(_ name: String) {
        if isSettingsOpen {
            closeSettings()
            revealInSidebar("machines.row.\(name)").tap()
        }
        require("machine.detail")
    }

    func test1FirstRunAgainstFixture() throws {
        let env = environment
        let port = try XCTUnwrap(env["NYA_FIXTURE_PORT"])
        launch()
        require("machines.empty")
        shootOnce("list-empty")
        generateKey(named: "ui-key")
        shootOnce("key-detail")
        let line = value("key.publicKey")
        XCTAssertTrue(line.hasPrefix("ssh-ed25519 "))
        try Data((line + "\n").utf8).write(to: URL(fileURLWithPath: try XCTUnwrap(env["NYA_FIXTURE_AUTHORIZED_KEYS"])))
        showList()

        // A machine from the main window's empty list: the form, its connection test, and Save.
        beginAddMachine()
        tap("hostForm.save")
        require("hostForm.name.issue")
        shootOnce("host-form-issues")
        fillHost(
            name: "fixture", address: "127.0.0.1", port: port,
            user: try XCTUnwrap(env["NYA_FIXTURE_USER"]), keyName: "ui-key"
        )
        acceptFirstKeyAndPass(expectedFingerprint: env["NYA_FIXTURE_FINGERPRINT"])
        shootOnce("test-passed")
        for stage in ["dial", "handshake", "hostKey", "authenticate", "openSession", "locateHerdr"] {
            XCTAssertTrue(element("test.stage.\(stage)").exists, stage)
        }
        tap("hostForm.save")
        require("machine.detail")
        shootOnce("machine-added")
        // Its settings are in Settings.
        openHostSettings("fixture")
        shootOnce("host-detail")
    }

    func test2RelaunchKeepsEverything() {
        launch()
        require("machines.row.fixture")
        shootOnce("list")
        openSettingsPage("keys")
        require("keys.row.ui-key")
        shootOnce("settings")
        openSettingsPage("machines")
        reveal("hosts.row.fixture").tap()
        require("host.detail")
        tap("test.start")
        XCTAssertTrue(reveal("test.result.passed").waitForExistence(timeout: 40))
        XCTAssertFalse(element("hostKey.accept").exists, "a trusted key must not be asked for again")
        XCTAssertTrue(reveal("host.knownFingerprint").exists, "the trusted key is gone")
        // The fonts, with their preview in them. Last: `isSettingsOpen` does not know this page.
        openSettingsPage("terminal")
        require("settings.font.preview")
        shootOnce("settings-terminal")
    }

    func test3OtherScreensAndChinese() {
        launch(arguments: ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"])
        XCTAssertTrue(app.buttons["设置"].waitForExistence(timeout: 20), "the main list is not in Chinese")
        shootOnce("list-zh")
        openKeySettings("ui-key")
        require("key.install")
        tap("key.install")
        require("keyInstall.confirm")
        shootOnce("key-install-zh")
    }

    func test4ImportScreen() {
        launch()
        require("machines.row.fixture")
        openSettingsPage("keys")
        tap("keys.add")
        let item = app.buttons["keys.import"]
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.tap()
        require("keyImport.name")
        type("pasted", into: "keyImport.name")
        tap("keyImport.confirm")
        require("keyImport.problem")
        shootOnce("key-import")
        tap("keyImport.cancel")
    }

    /// Runs after the fixture got a new host key.
    func test5ChangedKeyNeedsExplicitAccept() {
        launch()
        require("settings.open")
        openHostSettings("fixture")
        tap("test.start")
        require("hostKey.acknowledge", timeout: 40)
        XCTAssertTrue(element("hostKey.expectedFingerprint").exists)
        XCTAssertFalse(app.buttons["hostKey.accept"].isEnabled, "accept must wait for the acknowledgement")
        shootOnce("hostkey-changed")
        app.switches["hostKey.acknowledge"].switches.firstMatch.tap()
        XCTAssertTrue(app.buttons["hostKey.accept"].isEnabled)
        app.buttons["hostKey.accept"].tap()
        XCTAssertTrue(reveal("test.result.passed").waitForExistence(timeout: 40))
    }

    func test6DeleteConfirms() {
        launch()
        require("settings.open")
        openHostSettings("fixture")
        tap("host.delete")
        require("hosts.delete.confirm")
        shootOnce("host-delete")
        element("hosts.delete.confirm").tap()
        require("hosts.empty")
        showList()
        require("machines.empty")
    }

    /// The real remote host, with explicit settings and the key imported by the Debug-only hook.
    func test7ReachesRemoteHost() throws {
        let env = environment
        guard let address = env["NYA_E2E_HOST"], let keyPath = env["NYA_E2E_KEY_PATH"] else {
            throw XCTSkip("NYA_E2E_HOST and NYA_E2E_KEY_PATH are not set")
        }
        // No screenshots of the real host go into the repository.
        shot.insert("hostkey-first")
        launch(extra: ["NYA_TEST_IMPORT_KEY_PATH": keyPath, "NYA_TEST_IMPORT_KEY_NAME": "e2e"])
        openSettingsPage("keys")
        // Below the fold with enough rows above it: a List has no element for a row it has not laid out, so no wait would find it.
        XCTAssertTrue(reveal("keys.row.e2e").exists, "the imported key is not in the list")
        beginAddMachine()
        fillHost(
            name: "remote", address: address, port: env["NYA_E2E_PORT"] ?? "22",
            user: try XCTUnwrap(env["NYA_E2E_USER"]), keyName: "e2e"
        )
        acceptFirstKeyAndPass(expectedFingerprint: nil)
        XCTAssertTrue(element("test.stage.locateHerdr").exists)
        tap("hostForm.save")
        finishAddMachine("remote")
    }
}

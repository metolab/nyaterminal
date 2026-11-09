import XCTest

/// Files and pasting on a simulator, pressing real controls, against the fixture sshd. Run after the first test made the key and host.
/// The two system pickers cannot be driven from here, so a Debug environment variable stands in for each, see `docs/DEFERRED.md`.
extension NyaiOSUITests {
    private var environmentValues: [String: String] { ProcessInfo.processInfo.environment }

    var fixtureHome: URL {
        let keys = URL(fileURLWithPath: environmentValues["NYA_FIXTURE_AUTHORIZED_KEYS"] ?? "/nonexistent")
        return keys.deletingLastPathComponent().deletingLastPathComponent()
    }

    var work: URL { URL(fileURLWithPath: environmentValues["NYA_UI_WORK"] ?? "/nonexistent") }

    /// - Parameter downloads: the folder downloads land in, under the run's work directory. A stage that starts from nothing has
    ///   its own, or what an earlier stage downloaded is a conflict to it.
    func launchForFiles(downloads folder: String = "downloads") throws -> [String: String] {
        let upload = work.appendingPathComponent("upload me.txt")
        try Data(repeating: 65, count: 500_000).write(to: upload)
        let downloads = work.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try Data("hello from the machine\n".utf8).write(to: fixtureHome.appendingPathComponent("notes.txt"))
        return ["NYA_TEST_UPLOAD_FILE": upload.path, "NYA_TEST_DOWNLOAD_DIR": downloads.path]
    }

    private func openFiles() {
        openMachine("fixture")
        tap("files.toggle")
        require("files.browser", timeout: 30)
        require("files.row.notes.txt", timeout: 30)
    }

    /// By the swipe. A context menu works too, but XCUITest then waits 60 seconds for its animation to be over, every time.
    func rowAction(_ row: String, _ item: String) {
        element(row).swipeLeft()
        let button = element("files.swipe.\(item)")
        XCTAssertTrue(button.waitForExistence(timeout: 5), "\(item) is not offered on \(row)")
        button.tap()
    }

    private func enterFileName(_ text: String) {
        require("files.name.field")
        let field = element("files.name.field")
        field.tap()
        if let old = field.value as? String, !old.isEmpty, old != "Name" {
            field.press(forDuration: 1.2)
            let selectAll = app.menuItems["Select All"]
            if selectAll.waitForExistence(timeout: 2) { selectAll.tap() }
        }
        field.typeText(text)
        element("files.name.confirm").tap()
    }

    func waitForTransfer(_ name: String, _ state: String, timeout: TimeInterval = 40) {
        let status = element("transfer.status.\(name)")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if status.exists, status.value as? String == state { return }
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTFail("transfer \(name) never reached \(state), it says \(String(describing: status.value)) \(status.label)")
    }

    func testF1BrowseAndChange() throws {
        launch(extra: try launchForFiles())
        openFiles()
        shoot("files-home")
        // A folder: make, enter, come back by the breadcrumb.
        filesAction("files.newFolder")
        shootOnce("files-new-folder")
        enterFileName("photos")
        require("files.row.photos", timeout: 20)
        element("files.row.photos").tap()
        require("files.crumb.photos", timeout: 20)
        require("files.empty", timeout: 20)
        element("files.home").tap()
        require("files.row.notes.txt", timeout: 20)
        // Rename, then delete, which asks first.
        rowAction("files.row.photos", "rename")
        enterFileName("pictures")
        require("files.row.pictures", timeout: 20)
        rowAction("files.row.pictures", "delete")
        require("files.delete.confirm", timeout: 10)
        shootOnce("files-delete")
        XCTAssertTrue(element("files.row.pictures").exists, "a delete does nothing until confirmed")
        element("files.delete.confirm").tap()
        waitGone("files.row.pictures")
        // Preview.
        element("files.row.notes.txt").tap()
        require("files.preview.text", timeout: 20)
        XCTAssertTrue((element("files.preview.text").label).contains("hello from the machine"))
        shootOnce("files-preview")
        element("files.preview.done").tap()
    }

    func testF2TransfersAndConflicts() throws {
        launch(extra: try launchForFiles())
        openFiles()
        filesAction("files.upload")
        waitForTransfer("upload me.txt", "finished")
        XCTAssertEqual(
            try Data(contentsOf: fixtureHome.appendingPathComponent("upload me.txt")).count, 500_000,
            "the upload is not whole on the machine"
        )
        filesAction("files.upload")
        require("transfer.conflict.keepBoth", timeout: 30)
        shoot("files-conflict")
        element("transfer.conflict.keepBoth").tap()
        let kept = fixtureHome.appendingPathComponent("upload me (1).txt")
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, !FileManager.default.fileExists(atPath: kept.path) { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path), "keep both did not land")
        rowAction("files.row.notes.txt", "download")
        let landed = work.appendingPathComponent("downloads/notes.txt")
        let end = Date().addingTimeInterval(20)
        while Date() < end, !FileManager.default.fileExists(atPath: landed.path) { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertEqual(try String(contentsOf: landed, encoding: .utf8), "hello from the machine\n")
        require("transfer.notes.txt")
        shootOnce("files-transfers")
    }

    /// `XCUIApplication.open` ends the running process and starts a new one, without saying so in its log, even with nothing wrong with
    /// the app: a pid and `launches.log` both change. It is a cold start every time. This one reaches the running process.
    private func openIntoRunningApp(_ link: URL) {
        XCUIDevice.shared.system.open(link)
    }

    /// The URL scheme, through the system: this fails if it is not registered in the app's Info.plist.
    func testF3DeepLinksAndFailures() throws {
        launch(extra: try launchForFiles())
        openFiles()
        let machineLink = try XCTUnwrap(URL(string: "nyaterminal://machine/\(try machineID())"))
        openIntoRunningApp(machineLink)
        require("machine.detail", timeout: 20)
        let gone = fixtureHome.appendingPathComponent("not-here").path
        var parts = URLComponents()
        parts.scheme = "nyaterminal"
        parts.host = "files"
        parts.path = "/\(try machineID())"
        parts.queryItems = [URLQueryItem(name: "path", value: gone)]
        openIntoRunningApp(try XCTUnwrap(parts.url))
        // A link from outside lists nothing until a person says so.
        let cancel = app.alerts.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 20), "a link should ask first")
        XCTAssertFalse(element("files.failure.gone").exists, "the link acted before anyone said yes")
        cancel.tap()
        require("machine.detail", timeout: 5)
        openIntoRunningApp(try XCTUnwrap(parts.url))
        confirmLink()
        require("files.failure.gone", timeout: 20)
        shoot("files-gone")
        // Permission denied, the same way.
        let locked = fixtureHome.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        parts.queryItems = [URLQueryItem(name: "path", value: locked.path)]
        openIntoRunningApp(try XCTUnwrap(parts.url))
        confirmLink()
        require("files.failure.permissionDenied", timeout: 20)
        shootOnce("files-denied")
    }

    /// By its label, as a person finds it. On iOS 26.5 this alert's buttons do carry their identifiers, `link.confirm` and `link.cancel`.
    func confirmLink(_ title: String = "Open", file: StaticString = #filePath, line: UInt = #line) {
        let open = app.alerts.buttons[title].firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 20), "a link should ask first", file: file, line: line)
        open.tap()
    }

    /// A link that starts the app, the way M4's "not in the list" came about: its test opened links with `XCUIApplication.open`, each
    /// of them a new process, where the fleet had no host list yet. This counts the launches both ways.
    func testF5ColdStartLink() throws {
        let directory = URL(fileURLWithPath: environmentValues["NYA_UI_DATA_DIR"] ?? "/nonexistent")
        let launches = directory.appendingPathComponent("launches.log")
        func launchCount() -> Int {
            ((try? String(contentsOf: launches, encoding: .utf8)) ?? "").split(separator: "\n").count
        }
        launch(extra: try launchForFiles())
        openFiles()
        var parts = URLComponents()
        parts.scheme = "nyaterminal"
        parts.host = "files"
        parts.path = "/\(try machineID())"
        parts.queryItems = [URLQueryItem(name: "path", value: fixtureHome.path)]
        let link = try XCTUnwrap(parts.url)
        let running = launchCount()
        for _ in 0..<3 {
            openIntoRunningApp(link)
            confirmLink()
            require("files.list", timeout: 20)
        }
        XCTAssertEqual(launchCount(), running, "a link into a running app started another")
        // With the process gone, the system would start it without the test's environment and so with other data. Only this keeps it.
        app.terminate()
        app.open(link)
        confirmLink()
        require("files.list", timeout: 30)
        XCTAssertFalse(element("files.failure.machineUnavailable").exists)
        XCTAssertEqual(launchCount(), running + 1, "the link should have started the app once")
        // `open` on a running app is also one launch more, which is what this finding rests on.
        app.open(link)
        confirmLink()
        require("files.list", timeout: 30)
        XCTAssertEqual(launchCount(), running + 2, "XCUIApplication.open no longer starts a new process: see openIntoRunningApp")
    }

    /// A delete from an open swipe, in a long folder, a screen down. A red swipe button with the destructive role threw "invalid number
    /// of items in section" here. And what is on screen stays: the list is the same list after a change.
    func testF6SwipeDeleteKeepsPlace() throws {
        let folder = fixtureHome.appendingPathComponent("many")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for index in 0..<80 {
            try Data().write(to: folder.appendingPathComponent(String(format: "f%03d.txt", index)))
        }
        launch(extra: try launchForFiles())
        openFiles()
        reveal("files.row.many").tap()
        require("files.row.f000.txt", timeout: 20)
        element("files.list").swipeUp(velocity: .fast)
        Thread.sleep(forTimeInterval: 2)
        XCTAssertFalse(firstRowIsVisible, "the scroll did not move the list")
        for _ in 0..<6 {
            let row = try middleRow()
            rowAction(row, "delete")
            require("files.delete.confirm", timeout: 10)
            element("files.delete.confirm").tap()
            waitGone(row)
            Thread.sleep(forTimeInterval: 1)
            XCTAssertFalse(firstRowIsVisible, "a change went back to the top of the list")
        }
    }

    private var firstRowIsVisible: Bool {
        let row = element("files.row.f000.txt")
        return row.exists && row.isHittable
    }

    private func middleRow() throws -> String {
        let list = element("files.list").frame
        let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'files.row.f'"))
        let inside = rows.allElementsBoundByIndex.first {
            $0.frame.minY > list.minY + 120 && $0.frame.maxY < list.maxY - 120 && $0.isHittable
        }
        return try XCTUnwrap(inside?.identifier, "no row in the middle of the list")
    }

    /// The machine's id is the host's, as saved by the app in its catalog.
    func machineID() throws -> String {
        let directory = URL(fileURLWithPath: environmentValues["NYA_UI_DATA_DIR"] ?? "/nonexistent")
        let data = try Data(contentsOf: directory.appendingPathComponent("hosts.json"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let hosts = try XCTUnwrap(object["hosts"] as? [[String: Any]])
        let host = try XCTUnwrap(hosts.first { $0["name"] as? String == "fixture" })
        if let id = host["id"] as? String { return id }
        let wrapped = try XCTUnwrap(host["id"] as? [String: Any])
        return try XCTUnwrap(wrapped["rawValue"] as? String)
    }

    func testF4FilesInChinese() throws {
        launch(
            extra: try launchForFiles(),
            arguments: ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        )
        openFiles()
        XCTAssertTrue(app.staticTexts["传输"].exists || !element("files.transfers").exists)
        shootOnce("files-zh")
    }

    // MARK: Pasting

    private func openPane(workspace: String) -> String {
        openMachine("fixture")
        untilOnline()
        if element("machine.workspace.\(workspace)").waitForExistence(timeout: 2) {
            element("machine.workspace.\(workspace)").tap()
        } else {
            element("machine.newWorkspace").tap()
            enterName(workspace)
        }
        requireWorkspace(timeout: 30)
        let text = first(prefix: "terminal.text.")
        XCTAssertTrue(text.waitForExistence(timeout: 30), "no terminal appeared")
        return text.identifier.replacingOccurrences(of: "terminal.text.", with: "")
    }

    /// The bar's paste button, with the pasteboard stood in for: iOS raises its own notice on reading a real one.
    func testA2PasteFromTheBar() throws {
        let pasted = work.appendingPathComponent("from the bar.png")
        try Data("pretend".utf8).write(to: pasted)
        launch(extra: ["NYA_TEST_PASTE_FILE": pasted.path])
        let pane = openPane(workspace: "pasting")
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline, !(element("terminal.text.\(pane)").value as? String ?? "").contains("%") {
            Thread.sleep(forTimeInterval: 0.3)
        }
        // A tap on the terminal brings no keyboard: the input box's ⌨ does, with the bar above it.
        element("compose.keyboard").tap()
        let bar = app.buttons["terminal.bar.paste"].firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 15), "no paste button in the accessory bar")
        shoot("terminal-paste-bar")
        bar.tap()
        let end = Date().addingTimeInterval(30)
        while Date() < end {
            // A long path wraps where the pane's width says: read the screen as one line.
            let screen = (element("terminal.text.\(pane)").value as? String ?? "").replacingOccurrences(of: "\n", with: "")
            if screen.contains("nyaterminal/paste/nya-") { return }
            Thread.sleep(forTimeInterval: 0.3)
        }
        XCTFail("the path never reached the pane: \(String(describing: element("terminal.text.\(pane)").value))")
    }
}

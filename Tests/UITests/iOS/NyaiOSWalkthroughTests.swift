import XCTest

/// The whole product, in the order a person meets it, from an empty data directory, through real controls, against the fixture sshd.
/// The script gives this stage a data directory of its own.
extension NyaiOSUITests {
    func testZWalkthrough() throws {
        let env = ProcessInfo.processInfo.environment
        let pasted = work.appendingPathComponent("walk paste.png")
        try Data("pretend".utf8).write(to: pasted)
        var extra = try launchForFiles(downloads: "downloads-walkthrough")
        extra["NYA_TEST_PASTE_FILE"] = pasted.path
        launch(extra: extra)

        // A machine: a key, the key on the machine, a host, its host key.
        require("machines.empty")
        generateKey(named: "walk-key")
        let line = value("key.publicKey")
        let keys = URL(fileURLWithPath: try XCTUnwrap(env["NYA_FIXTURE_AUTHORIZED_KEYS"]))
        // Added, as the other stages' key has to keep working.
        let old = (try? Data(contentsOf: keys)) ?? Data()
        try (old + Data((line + "\n").utf8)).write(to: keys)
        addMachine(
            name: "fixture", address: "127.0.0.1", port: try XCTUnwrap(env["NYA_FIXTURE_PORT"]),
            user: try XCTUnwrap(env["NYA_FIXTURE_USER"]), keyName: "walk-key",
            fingerprint: env["NYA_FIXTURE_FINGERPRINT"]
        )

        // A workspace and a terminal, typed into.
        let pane = openWalkPane()
        focusSurface(pane)
        typeInto(pane, "clear; echo walk-$((6*7))\n")
        waitForScreen(pane, "the echo") { $0.contains("walk-42") }

        // Paste from the bar. The file stands in for the pasteboard: it goes up, and its path into the pane.
        let bar = app.buttons["terminal.bar.paste"].firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 15), "no paste button in the accessory bar")
        bar.tap()
        // A long path wraps where the pane's width says: read the screen as one line.
        waitForScreen(pane, "the pasted path") { $0.replacingOccurrences(of: "\n", with: "").contains("nyaterminal/paste/nya-") }

        // Files: browse, upload, download.
        openMachine("fixture")
        tap("files.toggle")
        require("files.row.notes.txt", timeout: 30)
        element("files.upload").tap()
        waitForTransfer("upload me.txt", "finished")
        XCTAssertEqual(
            try Data(contentsOf: fixtureHome.appendingPathComponent("upload me.txt")).count, 500_000,
            "the upload is not whole on the machine"
        )
        rowAction("files.row.notes.txt", "download")
        waitForTransfer("notes.txt", "finished")
        let landed = work.appendingPathComponent("downloads-walkthrough/notes.txt")
        XCTAssertEqual(try String(contentsOf: landed, encoding: .utf8), "hello from the machine\n")

        // The server goes, and comes back from the app's own button, on the machine's page: the files are closed first, as a
        // phone's sheet over the page leaves nothing under it to press.
        element("files.close").tap()
        waitGone("files.browser")
        try fixtureHerdr(["server", "stop"])
        require("machine.startServer", timeout: 60)
        element("machine.startServer").tap()
        waitGone("machine.startServer", timeout: 60)
        // And the machine is as good as new: a new workspace, a new terminal, typed into.
        let after = openWalkPane(named: "walk-after")
        focusSurface(after)
        typeInto(after, "clear; echo back-$((6*7))\n")
        waitForScreen(after, "the echo after the reconnect") { $0.contains("back-42") }
    }

    private func openWalkPane(named name: String = "walk") -> String {
        openMachine("fixture")
        untilOnline()
        element("machine.newWorkspace").tap()
        enterName(name)
        requireWorkspace(timeout: 30)
        let text = first(prefix: "terminal.text.")
        XCTAssertTrue(text.waitForExistence(timeout: 30), "no terminal appeared")
        let pane = text.identifier.replacingOccurrences(of: "terminal.text.", with: "")
        waitForScreen(pane, "a prompt") { $0.contains("%") || $0.contains("$") || $0.contains("#") }
        return pane
    }
}

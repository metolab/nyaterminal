import XCTest

/// Terminals on a simulator: real touches and keys, a real surface, real herdr behind the fixture sshd. Run after the workspace
/// tests. A Metal view has no text of its own, so Debug builds publish what the screen says as `terminal.text.<pane>`.
extension NyaiOSUITests {
    private func openTerminal(workspace: String, extra: [String: String] = [:]) -> String {
        launch(extra: extra)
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
        let id = text.identifier.replacingOccurrences(of: "terminal.text.", with: "")
        waitForScreen(id, "a prompt") { $0.contains("%") || $0.contains("$") || $0.contains("#") }
        return id
    }

    func screen(_ pane: String) -> String {
        element("terminal.text.\(pane)").value as? String ?? ""
    }

    private func terminalInfo(_ pane: String) -> String {
        element("terminal.text.\(pane)").label
    }

    func waitForScreen(
        _ pane: String, _ what: String, timeout: TimeInterval = 30, _ condition: (String) -> Bool,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition(screen(pane)) { return }
            Thread.sleep(forTimeInterval: 0.3)
        }
        XCTFail("\(what) never appeared. \(terminalInfo(pane)). Screen:\n\(screen(pane))", file: file, line: line)
    }

    /// The input box's ⌨ gives the surface the keyboard, and what is typed goes through its text input. A tap on the surface
    /// brings none: it asks for the pane, and puts a keyboard that is up away, the box's included.
    func focusSurface(_ pane: String) {
        if app.keyboards.firstMatch.exists, !element("compose.key.escape").exists { return }
        element("pane.surface.\(pane)").tap()
        let keyboard = element("compose.keyboard")
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "no input box under the terminal")
        keyboard.tap()
        Thread.sleep(forTimeInterval: 1)
    }

    func typeInto(_ pane: String, _ text: String) {
        app.typeText(text)
    }

    func testT1TypeAndSeeOutput() throws {
        let pane = openTerminal(workspace: "t1")
        focusSurface(pane)
        typeInto(pane, "echo nya-$((6*7))\n")
        waitForScreen(pane, "the echo") { $0.contains("nya-42") }
        typeInto(pane, "clear; ls -la /; printf '\\033[31mred\\033[32m green\\033[34m blue\\033[0m 日本語 ✓\\n'\n")
        waitForScreen(pane, "colors and wide text") { $0.contains("red green blue 日本語 ✓") }
        shootOnce("terminal-shell")
        // An input method's commit, which is how CJK arrives: the text goes in as one.
        typeInto(pane, "echo 你好世界\n")
        waitForScreen(pane, "CJK typed") { $0.contains("\n你好世界") }
    }

    func testT2RotateResizes() throws {
        let pane = openTerminal(workspace: "t2")
        focusSurface(pane)
        typeInto(pane, "clear; stty size\n")
        let before = terminalInfo(pane)
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        requireLandscape()
        let deadline = Date().addingTimeInterval(20)
        while terminalInfo(pane) == before, Date() < deadline { Thread.sleep(forTimeInterval: 0.3) }
        XCTAssertNotEqual(terminalInfo(pane), before, "rotating should change the grid")
        Thread.sleep(forTimeInterval: 1)
        let grid = try XCTUnwrap(terminalInfo(pane).components(separatedBy: "grid=").last?.components(separatedBy: " ").first)
        let parts = grid.split(separator: "x")
        typeInto(pane, "clear; stty size\n")
        waitForScreen(pane, "the new size from the server") { $0.contains("\(parts[1]) \(parts[0])") }
        shootOnce("terminal-landscape")
    }

    /// A simulator can get stuck and rotate nothing, Safari included, until it is rebooted. See docs/TESTING.md. Saying so here
    /// keeps that from reading as a terminal that did not resize, or a landscape walk that was never in landscape.
    func requireLandscape(file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let frame = app.windows.firstMatch.frame
            if frame.width > frame.height { return }
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTFail("the window did not rotate: \(app.windows.firstMatch.frame). Reboot the simulator", file: file, line: line)
    }

    func testT3ScrollbackAndKeys() throws {
        let pane = openTerminal(workspace: "t3")
        focusSurface(pane)
        typeInto(pane, "clear; seq 1 800; echo scroll-end\n")
        waitForScreen(pane, "the output") { $0.contains("scroll-end") }
        // A finger moves the server's scrollback, not a local one.
        element("pane.surface.\(pane)").swipeDown(velocity: .fast)
        waitForScreen(pane, "older lines", timeout: 20) { !$0.contains("scroll-end") }
        require("terminal.scroll.indicator", timeout: 15)
        shootOnce("terminal-scrollback")
        element("terminal.scroll.indicator").tap()
        waitForScreen(pane, "the end again", timeout: 15) { $0.contains("scroll-end") }
        waitGone("terminal.scroll.indicator")
        // The accessory bar, when a software keyboard shows it.
        let escape = app.buttons["Escape"].firstMatch
        if escape.waitForExistence(timeout: 3) {
            typeInto(pane, "clear; cat -vt\n")
            Thread.sleep(forTimeInterval: 1)
            escape.tap()
            app.buttons["Tab"].firstMatch.tap()
            app.buttons["Up Arrow"].firstMatch.tap()
            typeInto(pane, "\n")
            waitForScreen(pane, "keys from the bar") { $0.contains("^[^I^[[A") }
            shootOnce("terminal-accessory")
            app.buttons["Control"].firstMatch.tap()
            typeInto(pane, "c")
            Thread.sleep(forTimeInterval: 1)
            typeInto(pane, "echo after-control-c\n")
            waitForScreen(pane, "control-c from the bar") { $0.contains("\nafter-control-c") }
        } else {
            print("NOTE: no accessory bar on screen, a hardware keyboard is connected to the simulator")
        }
    }

    func testT4SelectAndCopy() throws {
        let pane = openTerminal(workspace: "t4")
        focusSurface(pane)
        typeInto(pane, "clear; echo select-this-word https://example.com/a\n")
        waitForScreen(pane, "the text") { $0.contains("select-this-word") }
        let before = UIPasteboard.general.changeCount
        let surface = element("pane.surface.\(pane)")
        surface.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.08)).doubleTap()
        let copy = app.menuItems["Copy"].firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 8), "a double tap should select a word and offer Copy")
        shootOnce("terminal-selection")
        copy.tap()
        Thread.sleep(forTimeInterval: 1)
        XCTAssertGreaterThan(UIPasteboard.general.changeCount, before, "Copy should have written the pasteboard")
    }

    func testT5TakeoverAndForeground() throws {
        let pane = openTerminal(workspace: "t5")
        focusSurface(pane)
        typeInto(pane, "clear; echo before-takeover\n")
        waitForScreen(pane, "the marker") { $0.contains("before-takeover") }
        // Another client, in the fixture. Its standard input is empty, so it takes over and leaves again. Over herdr's endpoint, the
        // default on every server the app supports, this pane is a viewer of its tab, which nothing takes over: it stays live and
        // takes keys. Losing a control stream to a takeover is in `TerminalE2EScenario.takeover`.
        let info = try fixtureHerdr(["pane", "get", pane])
        let terminal = try XCTUnwrap(info.components(separatedBy: "\"terminal_id\":\"").last?.components(separatedBy: "\"").first)
        try fixtureHerdr(["terminal", "session", "control", terminal, "--takeover"])
        Thread.sleep(forTimeInterval: 4)
        XCTAssertFalse(element("terminal.status.takenOver").exists, "a viewer is not taken over by another client")
        typeInto(pane, "echo after-takeover\n")
        waitForScreen(pane, "input after another client's takeover") { $0.contains("\nafter-takeover") }
        // To the background and back: the stream goes and returns by itself, with the content intact.
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 4)
        app.activate()
        // A tap straight away, on a keyboard that is still on its way back, must not put it away. It takes XCUITest about 1.3 s
        // to deliver, inside `KeyboardReturn.window`, so nothing may come before it.
        element("pane.surface.\(pane)").tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "the keyboard came back")
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(app.keyboards.firstMatch.exists, "and stayed")
        waitForScreen(pane, "the content after foreground", timeout: 40) { $0.contains("before-takeover") }
        typeInto(pane, "echo after-foreground\n")
        waitForScreen(pane, "input after foreground") { $0.contains("\nafter-foreground") }
    }

    func testT6ServerStopAndBack() throws {
        let pane = openTerminal(workspace: "t6")
        try fixtureHerdr(["server", "stop"])
        require("terminal.status.serverStopped", timeout: 20)
        shootOnce("terminal-server-stopped")
        waitForScreen(pane, "the last frame stays") { !$0.isEmpty }
        require("machine.startServer", timeout: 60)
        element("machine.startServer").tap()
        waitGone("machine.startServer", timeout: 60)
    }

    /// The input box under the terminal: written there, sent with Return, a line as keys and several lines as one paste. The ⌨
    /// gives the keyboard to the terminal, and the ✎ on the terminal's bar brings it back to the box.
    func testT8InputBoxSendsAndRuns() throws {
        let pane = openTerminal(workspace: "t8")
        require("compose.field", timeout: 10)
        let field = element("compose.field")
        field.tap()
        require("compose.key.escape", timeout: 5)
        field.typeText("echo nya-box-$((6*7))")
        shootOnce("terminal-compose")
        element("compose.send").tap()
        waitForScreen(pane, "the line, run") { $0.contains("\nnya-box-42") }
        XCTAssertEqual(field.value as? String ?? "", "", "the box empties once its text went")

        field.tap()
        field.typeText("echo line-one\necho line-two")
        element("compose.send").tap()
        waitForScreen(pane, "both lines, run") { $0.contains("\nline-one") && $0.contains("\nline-two") }

        // The keyboard to the terminal itself: what is typed now goes straight there.
        if !element("compose.keyboard").exists { field.tap() }
        element("compose.keyboard").tap()
        Thread.sleep(forTimeInterval: 1)
        typeInto(pane, "echo nya-direct\n")
        waitForScreen(pane, "typing into the terminal") { $0.contains("\nnya-direct") }
        let compose = element("terminal.bar.compose")
        if compose.waitForExistence(timeout: 3) {
            compose.tap()
            require("compose.key.escape", timeout: 5)
            app.typeText("back-in-the-box")
            XCTAssertTrue((element("compose.field").value as? String ?? "").contains("back-in-the-box"))
        } else {
            print("NOTE: no accessory bar on screen, a hardware keyboard is connected to the simulator")
        }
    }

    /// A tap on the terminal brings no keyboard: the box and its ⌨ do. It puts one that is up away, the box's or the terminal's,
    /// and its click still reaches the program. The terminal's bar is up exactly while the terminal has the keyboard, so it is what
    /// is looked at: XCUITest's simulator has a hardware keyboard, which the app is told to ignore, and shows no software one.
    func testT9TapBringsNoKeyboard() throws {
        let pane = openTerminal(workspace: "t9", extra: ["NYA_TEST_NO_HARDWARE_KEYBOARD": "1"])
        let surface = element("pane.surface.\(pane)")
        let bar = element("terminal.bar.paste")
        require("compose.field", timeout: 10)

        surface.tap()
        XCTAssertFalse(bar.waitForExistence(timeout: 2), "a tap on the terminal gave it the keyboard")
        XCTAssertFalse(element("compose.key.escape").exists, "or gave the box the keyboard")

        element("compose.field").tap()
        require("compose.key.escape", timeout: 5)
        surface.tap()
        waitGone("compose.key.escape", timeout: 5)
        XCTAssertFalse(bar.waitForExistence(timeout: 2), "the tap put the box's keyboard away, and gave none to the terminal")

        element("compose.keyboard").tap()
        require("terminal.bar.paste", timeout: 5)
        XCTAssertFalse(element("compose.keyboard").exists, "the box stands aside while the terminal has a software keyboard")
        typeInto(pane, "echo nya-tapped\n")
        waitForScreen(pane, "typing after the ⌨") { $0.contains("\nnya-tapped") }
        surface.tap()
        waitGone("terminal.bar.paste", timeout: 5)
        require("compose.keyboard", timeout: 5)
        XCTAssertFalse(bar.waitForExistence(timeout: 2), "a second tap brought the keyboard back")
    }

    /// The keyboard and the input box push the terminal up rather than resize it (the owner's request, 2026-11-10). With the box's
    /// keys and a few lines in it, its grid is the one it had at rest, the server's tty says the same, and the surface keeps its
    /// height with its bottom at its room's, its last rows just above the box. XCUITest's simulator shows no software keyboard, so
    /// what takes the room here is the box's row of keys and its lines; a phone's own keyboard is in docs/DEFERRED.md.
    func testT10KeyboardKeepsTheTerminalsSize() throws {
        let pane = openTerminal(workspace: "t10", extra: ["NYA_TEST_NO_HARDWARE_KEYBOARD": "1"])
        require("compose.field", timeout: 10)
        let rest = settled(pane)
        XCTAssertEqual(rest.top, 0, "at rest the surface fills its room: \(rest)")
        XCTAssertEqual(rest.height, rest.room)

        let field = element("compose.field")
        field.tap()
        require("compose.key.escape", timeout: 5)
        field.typeText("echo t10-one\necho t10-two\necho t10-three\nstty size")
        let held = settled(pane)
        XCTAssertEqual(held.grid, rest.grid, "the box's keys and lines resized the terminal")
        XCTAssertEqual(held.height, rest.height, "the surface shrank: \(held)")
        XCTAssertLessThan(held.room, rest.room, "nothing took room from the terminal: \(held)")
        XCTAssertEqual(held.top + held.height, held.room, "its last rows are not just above the box: \(held)")
        if !isPad {
            let room = element("pane.surface.\(pane)").frame
            XCTAssertEqual(room.maxY, element("compose.bar").frame.minY, accuracy: 1, "the terminal's room ends at the box")
        }

        // Left with the lines in it, the box is one line again, and the terminal is as it was at rest; back in it, held again.
        element("pane.surface.\(pane)").tap()
        waitGone("compose.key.escape", timeout: 5)
        let left = settled(pane)
        XCTAssertEqual(left.grid, rest.grid, "a draft left in the box resized the terminal")
        XCTAssertEqual(left.room, rest.room, "the box did not go back to one line: \(left)")
        XCTAssertEqual(left.top, 0)
        shootOnce("terminal-compose-draft-at-rest")
        field.tap()
        require("compose.key.escape", timeout: 5)
        XCTAssertTrue((field.value as? String ?? "").contains("echo t10-three"), "the draft was lost")
        XCTAssertEqual(settled(pane).grid, rest.grid, "going back into the draft resized the terminal")

        element("compose.send").tap()
        let size = rest.grid.split(separator: "x")
        waitForScreen(pane, "the server's size, unchanged") { $0.contains("\(size[1]) \(size[0])") }
        XCTAssertEqual(settled(pane).grid, rest.grid)

        // The simulator's bar alone is shorter than the box that stands aside for it, so the terminal has more room here and fills
        // it, as a held one does. A phone's keyboard is taller than the box, and is held: docs/DEFERRED.md.
        element("compose.keyboard").tap()
        require("terminal.bar.paste", timeout: 5)
        let typing = settled(pane)
        XCTAssertEqual(typing.top + typing.height, typing.room, "its last rows are not just above the bar: \(typing)")
        element("pane.surface.\(pane)").tap()
        waitGone("terminal.bar.paste", timeout: 5)
        let back = settled(pane)
        XCTAssertEqual(back.grid, rest.grid)
        XCTAssertEqual(back.top, 0, "the surface did not take its room back: \(back)")
    }

    /// The grid and the surface's place once a resize would have come through, past its debounce and the label's polling.
    private func settled(_ pane: String) -> (grid: String, top: Int, height: Int, room: Int) {
        Thread.sleep(forTimeInterval: 1.2)
        let info = terminalInfo(pane)
        let grid = info.components(separatedBy: "grid=").last?.components(separatedBy: " ").first ?? ""
        let place = (info.components(separatedBy: "place=").last ?? "").split(separator: ",").compactMap { Int($0) }
        guard place.count == 3 else {
            XCTFail("no place in \(info)")
            return (grid, 0, 0, 0)
        }
        return (grid, place[0], place[1], place[2])
    }

    /// A phone's pane screen going straight to another pane, as from a notification or ⌘K: the same screen, another pane. The first
    /// pane's surface stayed, with the keyboard, under the second one's header, and typing went to the first.
    func testT7PaneToPaneShowsTheOtherSurface() throws {
        if isPad { throw XCTSkip("an iPad shows a pane in its workspace, not on a screen of its own") }
        let first = openTerminal(workspace: "t7")
        let split = try fixtureHerdr(["pane", "split", first, "--direction", "down"])
        let second = try XCTUnwrap(
            split.components(separatedBy: "\"pane_id\":\"").dropFirst().map { $0.components(separatedBy: "\"")[0] }
                .first { $0 != first }, "no new pane in \(split)"
        )
        let link = try XCTUnwrap(URL(string: "nyaterminal://pane/\(try machineID())/\(second)"))
        XCUIDevice.shared.system.open(link)
        confirmLink()
        require("terminal.text.\(second)", timeout: 30)
        waitGone("pane.surface.\(first)")
        waitForScreen(second, "a prompt in the second pane") { $0.contains("%") || $0.contains("$") || $0.contains("#") }
        focusSurface(second)
        typeInto(second, "echo nya-second-$((6*7))\n")
        waitForScreen(second, "typing reaching the second pane") { $0.contains("nya-second-42") }
    }
}

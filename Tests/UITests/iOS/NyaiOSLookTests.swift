import XCTest

/// A walk through the phone's main screens for looking at them: the list, a machine, a terminal with its menus and keyboard, the
/// files and a preview. Screenshots go to `NYA_UI_POLISH_SHOTS` when it is set. It asserts that each screen is reached, nothing about
/// how it looks.
extension NyaiOSUITests {
    private func look(_ name: String) {
        Thread.sleep(forTimeInterval: 0.8)
        guard let directory = ProcessInfo.processInfo.environment["NYA_UI_POLISH_SHOTS"] else { return }
        let device = ProcessInfo.processInfo.environment["NYA_UI_DEVICE"] ?? "ios"
        let url = URL(fileURLWithPath: directory).appendingPathComponent("look-\(device)-\(name).png")
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: url)
    }

    func testV1PhoneLook() throws {
        if isPad { throw XCTSkip("the phone's screens") }
        try Data(Self.sampleCode.utf8).write(to: fixtureHome.appendingPathComponent("sample.swift"))
        launch()
        require("machines.row.fixture")
        look("01-list")
        openMachine("fixture")
        untilOnline()
        look("02-machine")
        app.swipeUp()
        look("02b-machine-actions")
        app.swipeDown()
        element("machine.newWorkspace").tap()
        enterName("look")
        requireWorkspace(timeout: 30)
        look("03-pane")
        print("NAVBAR\n\(app.navigationBars.firstMatch.debugDescription)")

        element("workspace.more").tap()
        look("04-more")
        let split = app.buttons["pane.menu.splitRight"].firstMatch
        XCTAssertTrue(split.waitForExistence(timeout: 5))
        split.tap()
        Thread.sleep(forTimeInterval: 3)
        look("05-after-split")

        openTitleMenu()
        look("06-title-menu")
        let panes = titleMenuChoices().panes
        XCTAssertEqual(panes.count, 2, "both panes are in the title's menu")
        panes[0].tap()
        look("07-other-pane")

        let surface = first(prefix: "pane.surface.")
        XCTAssertTrue(surface.waitForExistence(timeout: 10), "the other pane is not on screen")
        if !app.keyboards.firstMatch.exists { element("compose.keyboard").tap() }
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        look("08-keyboard")

        element("workspace.more").tap()
        let files = app.buttons["files.toggle"].firstMatch
        XCTAssertTrue(files.waitForExistence(timeout: 5))
        files.tap()
        require("files.browser", timeout: 30)
        require("files.row.sample.swift", timeout: 30)
        look("09-files")
        element("files.row.sample.swift").tap()
        require("files.preview.text", timeout: 20)
        look("10-preview")
        element("files.preview.more").tap()
        look("11-preview-menu")
        app.buttons["files.preview.wrap"].firstMatch.tap()
        look("12-preview-nowrap")
        element("files.preview.done").tap()
    }

    /// The title's menu, by pressing the title: the bar's button with no identifier of its own, between Back and More.
    func openTitleMenu() {
        let bar = app.navigationBars.firstMatch
        let title = bar.buttons.allElementsBoundByIndex.first { $0.identifier.isEmpty }
        XCTAssertNotNil(title, "the title is not a button")
        title?.tap()
        // The one shown has a check. SwiftUI passes no identifiers into a title's menu.
        let shown = app.cells.buttons.matching(NSPredicate(format: "isSelected == true")).firstMatch
        if !shown.waitForExistence(timeout: 5) {
            print("TITLEMENU\n\(app.debugDescription)")
            XCTFail("the title's menu did not open")
        }
    }

    /// The open title menu's tabs and panes, top to bottom, told apart by the panes' section header. New Tab is neither.
    func titleMenuChoices() -> (tabs: [XCUIElement], panes: [XCUIElement]) {
        let buttons = app.cells.buttons.allElementsBoundByIndex
            .filter { !["New Tab", "新建标签页"].contains($0.label) }
            .sorted { $0.frame.minY < $1.frame.minY }
        let header = app.staticTexts.matching(NSPredicate(format: "label IN %@", ["Panes", "窗格"])).firstMatch
        guard header.exists else { return (buttons, []) }
        let line = header.frame.minY
        return (buttons.filter { $0.frame.minY < line }, buttons.filter { $0.frame.minY > line })
    }

    /// A workspace is on screen: on a phone its pane, on a tablet its tabs and panes.
    func requireWorkspace(timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line) {
        if isPad {
            require("workspace.detail", timeout: timeout, file: file, line: line)
        } else {
            XCTAssertTrue(first(prefix: "pane.surface.").waitForExistence(timeout: timeout), "no pane", file: file, line: line)
        }
    }

    private static let sampleCode = """
    import Foundation

    /// A greeting, said a number of times.
    struct Greeter {
        let name: String
        var count = 3

        func greet() -> [String] {
            // One line each time, numbered.
            (1...count).map { "Hello, \\(name) #\\($0)" }
        }
    }

    let lines = Greeter(name: "nya").greet()
    for line in lines where !line.isEmpty {
        print(line, 42, 0x2A)
    }
    /* A block comment
       over two lines. */
    """
}

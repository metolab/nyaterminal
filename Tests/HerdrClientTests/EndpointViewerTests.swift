import Domain
import Foundation
@testable import HerdrClient
import HostLink
import TerminalBackend
import Testing

@Suite struct EndpointSizingTests {
    /// A pane as herdr lays it out: by default beside others on the main screen, a border round it and the scroll bar's column.
    private func pane(
        _ id: String, x: UInt16, width: UInt16, height: UInt16 = 45, chrome: (UInt16, UInt16) = (3, 2), alternate: Bool = false
    ) -> EndpointPane {
        EndpointPane(
            paneID: id, contentRevision: 0, rect: EndpointRect(x: x, y: 0, width: width, height: height),
            innerRect: EndpointRect(x: x + 1, y: 1, width: width - chrome.0, height: height - chrome.1),
            scrollbarRect: nil, scroll: nil, focused: false, mouseReporting: false, sgrPixelMouse: false,
            alternateScreenActive: alternate, pixelWidth: 0, pixelHeight: 0
        )
    }

    @Test func onePaneGetsItsGridAndTheBorder() {
        let size = EndpointSizing.surface(for: ["p1": EndpointGrid(cols: 47, rows: 28)], current: nil)
        #expect(size == EndpointGrid(cols: 49, rows: 30))
    }

    @Test func aPaneAloneInItsTabGetsItsGrid() {
        let size = EndpointSizing.surface(for: ["p1": EndpointGrid(cols: 104, rows: 30)], current: nil, aloneInTab: true)
        #expect(size == EndpointGrid(cols: 104, rows: 30))
    }

    @Test func onePaneUsesTheBorderHerdrDrew() {
        // Alone, with nothing round it but the scroll bar's column: not the border a pane beside others has.
        let current = (size: EndpointGrid(cols: 60, rows: 30), panes: ["p1": pane("p1", x: 0, width: 60, height: 30, chrome: (1, 0))])
        let size = EndpointSizing.surface(for: ["p1": EndpointGrid(cols: 70, rows: 20)], current: current)
        #expect(size == EndpointGrid(cols: 70, rows: 20))
    }

    /// Claude Code's fullscreen view and Cursor, each alone in a tab of one window: herdr gives the scroll bar's column to a
    /// program on the alternate screen, and keeps it beside one on the main. Both tabs want the same surface, so that herdr,
    /// which lays every tab out at the size of its one client, resizes neither for the other.
    @Test func theScrollBarsColumnDoesNotChangeTheSurface() {
        let grid = EndpointGrid(cols: 187, rows: 61)
        let onMain = (size: EndpointGrid(cols: 187, rows: 61), panes: ["m": pane("m", x: 0, width: 187, height: 61, chrome: (1, 0))])
        let onAlternate = (
            size: EndpointGrid(cols: 187, rows: 61),
            panes: ["a": pane("a", x: 0, width: 187, height: 61, chrome: (0, 0), alternate: true)]
        )
        let main = EndpointSizing.surface(for: ["m": grid], current: onMain, aloneInTab: true)
        let alternate = EndpointSizing.surface(for: ["a": grid], current: onAlternate, aloneInTab: true)
        #expect(main == grid)
        #expect(alternate == grid)
        #expect(EndpointSizing.initial(for: ["a": grid], layout: nil) == grid, "a new viewer's hello")
    }

    @Test func twoPanesSideBySideScaleByTheirShare() {
        // Laid out at 80 wide, 40 each; each view has 77 columns, and each program on the main screen gets 76.
        let current = (size: EndpointGrid(cols: 80, rows: 45), panes: [
            "a": pane("a", x: 0, width: 40), "b": pane("b", x: 40, width: 40),
        ])
        let wants = ["a": EndpointGrid(cols: 77, rows: 43), "b": EndpointGrid(cols: 77, rows: 43)]
        #expect(EndpointSizing.surface(for: wants, current: current) == EndpointGrid(cols: 158, rows: 45))
    }

    @Test func onePaneOfALayoutKeepsItsShareWhileTheOtherIsAway() {
        let current = (size: EndpointGrid(cols: 126, rows: 19), panes: [
            "a": pane("a", x: 0, width: 63, height: 19), "b": pane("b", x: 63, width: 63, height: 19),
        ])
        let wants = ["a": EndpointGrid(cols: 61, rows: 17)]
        #expect(EndpointSizing.surface(for: wants, current: current) == EndpointGrid(cols: 126, rows: 19))
        #expect(
            EndpointSizing.surface(for: wants, current: current, inLayout: false) == EndpointGrid(cols: 63, rows: 19),
            "shown alone, which herdr zooms, it gets its view's size"
        )
    }

    @Test func theSmallestShareDecidesSoNoPaneGetsMoreThanItsView() {
        let current = (size: EndpointGrid(cols: 160, rows: 45), panes: [
            "a": pane("a", x: 0, width: 80), "b": pane("b", x: 80, width: 80),
        ])
        let wants = ["a": EndpointGrid(cols: 77, rows: 43), "b": EndpointGrid(cols: 70, rows: 43)]
        let size = EndpointSizing.surface(for: wants, current: current)
        #expect(size == EndpointGrid(cols: 144, rows: 45))
    }

    @Test func panesNotLaidOutYetStartFromTheLargest() {
        let wants = ["a": EndpointGrid(cols: 77, rows: 43), "b": EndpointGrid(cols: 60, rows: 20)]
        #expect(EndpointSizing.surface(for: wants, current: nil) == EndpointGrid(cols: 79, rows: 45))
    }

    @Test func overflowSaysWhichWay() {
        let panes = ["a": pane("a", x: 0, width: 80)]
        let result = EndpointSizing.overflows(["a": EndpointGrid(cols: 70, rows: 50)], panes: panes)
        #expect(result.cols && !result.rows)
    }
}

@Suite struct EndpointInputTests {
    @Test func keysGoAsTheTextLibghosttyEncoded() {
        let event = EndpointPaneTerminal.inputEvent(for: .input(Data("\u{1b}[A".utf8)))
        #expect(event == .text("\u{1b}[A"))
    }

    @Test func aPasteGoesWithoutItsBrackets() throws {
        let command = try TerminalPaste.command(for: "one\ntwo")
        #expect(EndpointPaneTerminal.inputEvent(for: command) == .paste("one\rtwo"))
    }

    @Test func theWheelIsAScrollInThePanesCells() {
        let event = EndpointPaneTerminal.inputEvent(
            for: .scroll(.older, lines: 3, cell: TerminalCell(column: 4, row: 2))
        )
        #expect(event == .mouse(EndpointMouse(kind: .scrollUp, column: 4, row: 2, lines: 3)))
    }

    /// herdr closes the connection over a `pane_input` of more than 4096 scrolled lines: the jump back from thousands of lines
    /// up went as one, and the phone reconnected where it was.
    @Test func aLongScrollGoesInPartsHerdrTakes() {
        let cell = TerminalCell(column: 4, row: 2)
        let events = EndpointPaneTerminal.inputEvents(for: .scroll(.newer, lines: 10_000, cell: cell))
        #expect(events == [4096, 4096, 1808].map {
            .mouse(EndpointMouse(kind: .scrollDown, column: 4, row: 2, lines: $0))
        })
        let most = EndpointPaneTerminal.inputEvents(for: .scroll(.older, lines: .max))
        #expect(most.count == 16)
        #expect(most.allSatisfy {
            guard case .mouse(let mouse) = $0 else { return false }
            return mouse.kind == .scrollUp && mouse.lines <= EndpointPaneTerminal.maxEventsPerMessage
        })
    }

    @Test func aScrollHerdrTakesWholeGoesWhole() {
        let events = EndpointPaneTerminal.inputEvents(for: .scroll(.newer, lines: 4096))
        #expect(events == [.mouse(EndpointMouse(kind: .scrollDown, column: 0, row: 0, lines: 4096))])
        #expect(EndpointPaneTerminal.inputEvents(for: .release).isEmpty)
    }

    @Test func aDragKeepsItsButtonAndModifiers() {
        let event = EndpointPaneTerminal.inputEvent(
            for: .mouse(.drag, button: .right, cell: TerminalCell(column: 1, row: 9), modifiers: [.shift, .alt])
        )
        #expect(event == .mouse(EndpointMouse(kind: .drag(.right), column: 1, row: 9, modifiers: 5)))
    }

    @Test func pageKeysGoAsKeysForHerdrToDecide() {
        let event = EndpointPaneTerminal.inputEvent(for: .scroll(.older, lines: 40, source: .pageKey))
        #expect(event == .key(EndpointKey(code: .pageUp, modifiers: 0)))
    }

    @Test func bytesThatAreNotUTF8StillGoWithTheRest() {
        let event = EndpointPaneTerminal.inputEvent(for: .input(Data([0x61, 0xFF, 0x62])))
        #expect(event == .text("a\u{FFFD}b"))
    }

    @Test func viewerCommandsAreNotInput() {
        #expect(EndpointPaneTerminal.inputEvent(for: .resize(cols: 80, rows: 24)) == nil)
        #expect(EndpointPaneTerminal.inputEvent(for: .presence(.hidden)) == nil)
        #expect(EndpointPaneTerminal.inputEvent(for: .release) == nil)
    }

    @Test func theClientSocketIsBesideTheAPIs() {
        let api = RemotePath("/h/.config/herdr/sessions/nyatest/herdr.sock")
        #expect(EndpointTransport.clientSocket(beside: api).value == "/h/.config/herdr/sessions/nyatest/herdr-client.sock")
    }
}

@Suite struct EndpointSurfaceStateTests {
    private func cells(_ count: Int) -> [EndpointCell] { Array(repeating: .blank, count: count) }

    private func surface(revision: UInt64) -> EndpointSurfaceFrame {
        let left = EndpointPane(
            paneID: "a", contentRevision: 0, rect: EndpointRect(x: 0, y: 0, width: 10, height: 6),
            innerRect: EndpointRect(x: 1, y: 1, width: 7, height: 4), scrollbarRect: nil, scroll: nil, focused: true,
            mouseReporting: false, sgrPixelMouse: false, alternateScreenActive: false, pixelWidth: 0, pixelHeight: 0
        )
        var right = left
        right.paneID = "b"
        right.focused = false
        right.rect.x = 10
        right.innerRect.x = 11
        return EndpointSurfaceFrame(
            bootID: "boot", projectionRevision: 1, surfaceRevision: revision,
            frame: EndpointFrame(cells: cells(120), width: 20, height: 6, cursor: nil, hyperlinks: [], graphics: Data()),
            panes: [left, right], splits: [], popup: nil, graphics: EndpointGraphicsScene()
        )
    }

    @Test func aPatchTouchesThePanesItsRowsCross() throws {
        var state = EndpointSurfaceState()
        #expect(state.take(surface(revision: 1)) == ["a", "b"])
        var cell = EndpointCell.blank
        cell.symbol = "x"
        let patch = EndpointSurfacePatch(
            bootID: "boot", projectionRevision: 1, baseSurfaceRevision: 1, surfaceRevision: 2,
            rows: [EndpointPatchRow(x: 12, y: 2, cells: [cell])], panes: [], cursor: nil
        )
        #expect(state.take(patch) == ["b"])
        #expect(state.content(of: "b")?.cells[1 * 7 + 1].symbol == "x")
        #expect(state.content(of: "a")?.cells.allSatisfy { $0.symbol == " " } == true)
    }

    @Test func aPatchAgainstAnotherSurfaceAsksForAWholeOne() {
        var state = EndpointSurfaceState()
        _ = state.take(surface(revision: 5))
        let patch = EndpointSurfacePatch(
            bootID: "boot", projectionRevision: 1, baseSurfaceRevision: 4, surfaceRevision: 6, rows: [], panes: [],
            cursor: nil
        )
        #expect(state.take(patch) == nil)
    }

    @Test func colorsAreToldAsHerdrsOwnClientTellsItsTerminals() {
        let colors = TerminalColors(isDark: true, foreground: 0xD8DADD, background: 0x1C1E22, palette: [0x32363C, 0xF0716B])
        let updates = EndpointTabViewer.themeUpdates(colors)
        #expect(updates == [
            .defaultForeground(red: 0xD8, green: 0xDA, blue: 0xDD),
            .defaultBackground(red: 0x1C, green: 0x1E, blue: 0x22),
            .palette([
                EndpointPaletteColor(index: 0, red: 0x32, green: 0x36, blue: 0x3C),
                EndpointPaletteColor(index: 1, red: 0xF0, green: 0x71, blue: 0x6B),
            ]),
            .appearance(dark: true),
        ])
    }
}

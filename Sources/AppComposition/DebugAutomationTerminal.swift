#if DEBUG
import Domain
import FeatureTerminal
import FeatureWorkspace
import Foundation
import HerdrClient
import MachineRuntime

/// Terminals on the Mac, in the real window: real key and mouse events through AppKit, real surfaces, real herdr behind a
/// real sshd. What is on screen is read back from the renderer. No system automation is involved, so no permission prompt.
extension AutomationRun {
    func terminalScenario() async throws {
        let host = try selectFixture()
        graph.selection.route = .machine(host.id)
        try await connect(host.id)
        let first = try await openWorkspace(on: host.id, label: "term")
        try await typingThroughTheWindow(first)
        try await keysAsPrograms(first)
        try await wideText(first)
        try await inputMethod(first)
        try await links(first)
        try await scrollback(first)
        try await fontSize(first)
        let second = try await splitting(first, on: host.id)
        try await resizing(first)
        try await shootTerminals(first)
        try await fonts(first)
        try await realPrograms(second)
        try await takeover(first, on: host.id)
        try await reattachAfterServerStop(first, on: host.id)
    }

    func screen(_ pane: PaneID, on machine: MachineID) -> String {
        let text = graph.terminals.existingSession(for: TerminalPaneKey(machine: machine, pane: pane))?.viewportText()
        return (text ?? "").components(separatedBy: "\n")
            .map { line in
                var line = line
                while line.last == " " { line.removeLast() }
                return line
            }
            .joined(separator: "\n")
    }

    private func session(_ ref: TerminalRef) throws -> TerminalPaneSession {
        try unwrap(graph.terminals.existingSession(for: ref.key), "the session of \(ref.key.pane)")
    }

    func waitForText(_ ref: TerminalRef, _ text: String) async throws {
        do {
            try await wait("\(text) on screen") { self.screen(ref.key.pane, on: ref.key.machine).contains(text) }
        } catch {
            let shown = screen(ref.key.pane, on: ref.key.machine)
            let status = (try? session(ref).status).map { "\($0)" } ?? "none"
            throw AutomationFailure("\(error). Status \(status). Screen:\n\(shown)")
        }
        try require(true, "on screen: \(text)")
    }

    func waitForStatus(
        _ ref: TerminalRef, _ what: String, _ condition: (TerminalPaneStatus) -> Bool
    ) async throws {
        let session = try session(ref)
        do {
            try await wait(what) { condition(session.status) }
        } catch {
            let grid = session.currentGrid.map { "\($0.columns)x\($0.rows)" } ?? "none"
            throw AutomationFailure("\(error). Status \(session.status), grid \(grid), stream \(session.hasStream)")
        }
        try require(true, what)
    }

    func connect(_ machine: MachineID) async throws {
        try await wait("the machine to settle") {
            let connection = self.graph.workspace.fleet.machine(machine)?.connection
            if case .backoff(let info) = connection { return info.failure == .serverNotRunning }
            return connection == .online
        }
        do {
            // Asked until it takes: a press while the machine is between tries is not applicable, as for a person, whose test passing
            // has just made it try again.
            try await wait("the machine online") {
                let connection = self.graph.workspace.fleet.machine(machine)?.connection
                if case .backoff(let info) = connection, info.failure == .serverNotRunning {
                    Task { await self.graph.workspace.startServer(machine) }
                }
                return connection == .online
            }
        } catch {
            let connection = graph.workspace.fleet.machine(machine)?.connection
            throw AutomationFailure("\(error): \(String(describing: connection))")
        }
    }

    func openWorkspace(on machine: MachineID, label: String) async throws -> TerminalRef {
        graph.workspace.open(machine: machine)
        try await press("New Workspace…")
        try await wait("the name sheet") { self.graph.workspace.nameEntry != nil }
        graph.workspace.nameEntry?.text = label
        await graph.workspace.nameEntry?.confirm()
        guard let position = graph.workspace.position, let pane = position.pane else {
            throw AutomationFailure("no pane in the new workspace")
        }
        let ref = TerminalRef(key: TerminalPaneKey(machine: machine, pane: pane.id))
        try await wait("a surface") { self.graph.terminals.existingSession(for: ref.key) != nil }
        try await waitForStatus(ref, "the first pane goes live") { $0 == .live }
        try await waitForText(ref, "%")
        return ref
    }

    /// Key events through the window, as a keyboard's would go: focus had to land on the surface for this to work at all.
    func typingThroughTheWindow(_ ref: TerminalRef) async throws {
        surface.typeKeys("echo typed-by-keys\r")
        try await waitForText(ref, "\ntyped-by-keys")
    }

    /// `cat -v` shows what a key sends, so that the encoding of the keys that matter can be read off the screen.
    private func keysAsPrograms(_ ref: TerminalRef) async throws {
        surface.typeKeys("clear; cat -v\r")
        try await settle()
        surface.sendSpecialKey(.leftOptionB)
        surface.sendSpecialKey(.functionFive)
        surface.sendSpecialKey(.arrowUp)
        surface.sendSpecialKey(.controlA)
        surface.typeKeys("\r")
        try await waitForText(ref, "^[b^[[15~^[[A^A")
        // Control-C ends `cat`, which only works if it is sent as such.
        surface.sendSpecialKey(.controlC)
        try await settle()
        surface.typeKeys("echo still-here\r")
        try await waitForText(ref, "\nstill-here")
    }

    private func wideText(_ ref: TerminalRef) async throws {
        surface.typeKeys("clear; printf '\\346\\227\\245\\346\\234\\254\\350\\252\\236 CJK-ok\\n'\r")
        try await waitForText(ref, "日本語 CJK-ok")
    }

    /// The way an input method talks to the view: marked text is not input, and only a commit is.
    private func inputMethod(_ ref: TerminalRef) async throws {
        surface.typeKeys("clear; cat\r")
        try await settle()
        surface.composeThenCommit(marked: "nihao", committed: "你好")
        try await settle()
        surface.typeKeys("\r")
        try await waitForText(ref, "你好\n你好")
        surface.sendSpecialKey(.controlC)
        try await settle()
    }

    /// An OSC 8 link, ⌘-clicked, reaches the app's way of opening things, which here only remembers it. A path does not: it
    /// goes to Files, see `fileLinks`.
    private func links(_ ref: TerminalRef) async throws {
        var opened: [URL] = []
        let realOpen = graph.terminals.openURL
        graph.terminals.openURL = { opened.append($0) }
        defer { graph.terminals.openURL = realOpen }
        func show(_ url: String) {
            surface.typeKeys("clear; printf '\\033]8;;\(url)\\033\\\\link-text-here\\033]8;;\\033\\\\\\n'\r")
        }
        show("https://example.com/nya")
        try await wait("the link on the first row") {
            self.screen(ref.key.pane, on: ref.key.machine).hasPrefix("link-text-here")
        }
        try await settle()
        try surface.commandClickFirstRow(viewIdentifiedBy: ref.key.pane.rawValue)
        try await wait("the link to open") { opened.count == 1 }
        try require(opened.first?.absoluteString == "https://example.com/nya", "a ⌘-click opens an OSC 8 link")
        try await fileLinks(ref)
        try require(opened.count == 1, "no path went to the system")
    }

    private func scrollback(_ ref: TerminalRef) async throws {
        surface.typeKeys("clear; seq 1 1500; echo scroll-end\r")
        try await waitForText(ref, "scroll-end")
        surface.scrollWheel(lines: 10)
        let session = try session(ref)
        try await wait("the server to say it scrolled") { (session.scroll?.offsetFromBottom ?? 0) > 0 }
        try await wait("older lines") { !self.screen(ref.key.pane, on: ref.key.machine).contains("scroll-end") }
        try require(true, "the wheel moves the server's scrollback")
        try await shoot("mac-31-terminal-scrollback")
        session.jumpToBottom()
        try await waitForText(ref, "scroll-end")
    }

    private func fontSize(_ ref: TerminalRef) async throws {
        let session = try session(ref)
        let before = try unwrap(session.currentGrid, "a grid")
        try menu("Bigger Text")
        try menu("Bigger Text")
        try menu("Bigger Text")
        try await wait("a smaller grid from larger text") { (session.currentGrid?.columns ?? 0) < before.columns }
        try require(graph.terminals.preferences.fontSize != nil, "the size is kept as a preference")
        try menu("Default Text Size")
        try await wait("the grid back") { session.currentGrid == before }
    }

    private func splitting(_ first: TerminalRef, on machine: MachineID) async throws -> TerminalRef {
        // By its key, so this also proves that libghostty does not get ⌘D before the app's menu.
        surface.sendSpecialKey(.commandD)
        try await wait("a second pane") { self.graph.workspace.position?.pane?.id != first.key.pane }
        let pane = try unwrap(graph.workspace.position?.pane, "the new pane")
        let second = TerminalRef(key: TerminalPaneKey(machine: machine, pane: pane.id))
        try await wait("its surface") { self.graph.terminals.existingSession(for: second.key) != nil }
        try await waitForStatus(second, "the second pane goes live") { $0 == .live }
        // The selection moved to it, and focus with it.
        surface.typeKeys("echo in-the-second\r")
        try await waitForText(second, "\nin-the-second")
        let firstScreen = screen(first.key.pane, on: machine)
        try require(!firstScreen.contains("in-the-second"), "keys went to the selected pane only")
        // ⌃⇧← goes back, by its menu item, and the keyboard follows.
        try menu("Previous Pane")
        try await wait("the first pane selected") { self.graph.workspace.position?.pane?.id == first.key.pane }
        try await settle()
        surface.typeKeys("echo in-the-first\r")
        try await waitForText(first, "\nin-the-first")
        // A click on the other pane selects it, through the real mouse path.
        try surface.click(viewIdentifiedBy: second.key.pane.rawValue)
        try await wait("the click to select") { self.graph.workspace.position?.pane?.id == second.key.pane }
        try require(true, "a click selects the pane and takes the keyboard")
        surface.typeKeys("echo clicked\r")
        try await waitForText(second, "\nclicked")
        return second
    }

    private func resizing(_ ref: TerminalRef) async throws {
        let session = try session(ref)
        let before = try unwrap(session.currentGrid, "a grid")
        surface.setWindowSize(width: 1300, height: 900)
        try await wait("a new grid") { session.currentGrid != before }
        try await settle(.seconds(1))
        let after = try unwrap(session.currentGrid, "a grid")
        graph.workspace.selectPane(ref.key.pane, on: ref.key.machine)
        try await settle()
        surface.typeKeys("clear; stty size\r")
        try await waitForText(ref, "\(after.rows) \(after.columns)")
    }

    private func shootTerminals(_ ref: TerminalRef) async throws {
        let colors = "\\033[31mred\\033[32m green\\033[34m blue\\033[0m"
        let wide = "\\346\\227\\245\\346\\234\\254\\350\\252\\236"
        surface.typeKeys("clear; ls -la /; printf '\(colors) \(wide)\\n'\r")
        try await waitForText(ref, "red green blue")
        try await shoot("mac-30-terminal-split")
    }

    /// Fonts chosen in Settings reach a pane that is open, from the bundled files. A family Ghostty could not find would leave its
    /// own JetBrains Mono, and the grid as it was: Cascadia Code's cells are narrower.
    private func fonts(_ ref: TerminalRef) async throws {
        let session = try session(ref)
        let before = try unwrap(session.currentGrid, "a grid")
        let preferences = graph.terminals.preferences
        preferences.font = .cascadiaCode
        preferences.cjkFont = .notoSansMonoCJK
        try await wait("a new grid in Cascadia Code") { (session.currentGrid?.columns ?? 0) > before.columns }
        try await settle()
        try await shoot("mac-33-terminal-fonts")
        preferences.font = .default
        preferences.cjkFont = .default
        try await wait("the grid back in JetBrains Mono") { session.currentGrid == before }
    }

    private func realPrograms(_ ref: TerminalRef) async throws {
        graph.workspace.selectPane(ref.key.pane, on: ref.key.machine)
        try await settle()
        surface.typeKeys("clear; vim -u NONE\r")
        try await waitForText(ref, "~")
        surface.typeKeys("ivim-inside-a-pane\u{1b}")
        try await waitForText(ref, "vim-inside-a-pane")
        try await shoot("mac-32-terminal-vim")
        surface.typeKeys(":q!\r")
        try await wait("vim gone") { !self.screen(ref.key.pane, on: ref.key.machine).contains("~\n~") }
        try await mouseInVim(ref)
    }

    /// A program that asks for the mouse, and a person's clicks delivered the way AppKit delivers them, through the window.
    /// Each is checked by what vim draws: its ruler, its mode line, its first line.
    private func mouseInVim(_ ref: TerminalRef) async throws {
        let grid = try unwrap(try session(ref).currentGrid, "a grid")
        let cells = AutomationGrid(columns: Int(grid.columns), rows: Int(grid.rows))
        let row = max(3, cells.rows / 4)
        let pane = ref.key.pane.rawValue
        surface.typeKeys("clear; vim -u NONE -c 'set mouse=a ruler showmode' -c 'put =range(1,300)' -c '1d' -c '1'\r")
        try await waitForRuler(ref, "vim with numbered lines", line: 1)
        try surface.mouse(.click(column: 1, row: row), viewIdentifiedBy: pane, grid: cells)
        try await waitForRuler(ref, "a click to move vim's cursor to row \(row)", line: row + 1)
        try require(true, "a click reaches vim at the cell under the pointer")
        try surface.mouse(.drag(column: 1, fromRow: 1, toRow: row), viewIdentifiedBy: pane, grid: cells)
        try await waitForText(ref, "-- VISUAL --")
        try require(vimRuler(ref)?.line == row + 1, "a drag selects in vim, to where it ended")
        surface.typeKeys("\u{1b}")
        try await wait("normal mode") { !self.screen(ref.key.pane, on: ref.key.machine).contains("-- VISUAL --") }
        try await settle()
        try surface.mouse(.wheelDown(column: 1, row: 2, notches: 2), viewIdentifiedBy: pane, grid: cells)
        try await wait("vim to scroll") { !self.screen(ref.key.pane, on: ref.key.machine).hasPrefix("1\n") }
        try require(true, "the wheel scrolls vim")
        surface.typeKeys(":q!\r")
        try await wait("vim gone") { self.vimRuler(ref) == nil }
        try await rightButton(ref, cells: cells, row: row)
    }

    /// What the server writes for a right press, read by `cat -v` after asking for SGR mouse reports: button 2. vim only moves its
    /// cursor for one, which a left press would do too. It lands below where the drag above was, off any selection that left here.
    private func rightButton(_ ref: TerminalRef, cells: AutomationGrid, row: Int) async throws {
        surface.typeKeys("clear; printf '\\033[?1000h\\033[?1006h'; cat -v\r")
        try await settle()
        try surface.mouse(.rightClick(column: 1, row: row + 3), viewIdentifiedBy: ref.key.pane.rawValue, grid: cells)
        surface.typeKeys("\r")
        try await waitForText(ref, "^[[<2;")
        try require(true, "a right click reaches the program as the right button")
        surface.sendSpecialKey(.controlC)
        try await settle()
        surface.typeKeys("printf '\\033[?1000l\\033[?1006l'; clear\r")
        try await settle()
        try await hover(ref, cells: cells, row: row)
    }

    /// A program that asks for every motion (`?1003`) sees the pointer move with no button down: button 35 in SGR.
    private func hover(_ ref: TerminalRef, cells: AutomationGrid, row: Int) async throws {
        surface.typeKeys("clear; printf '\\033[?1003h\\033[?1006h'; cat -v\r")
        try await settle()
        try surface.mouse(.move(column: 2, row: row + 2), viewIdentifiedBy: ref.key.pane.rawValue, grid: cells)
        try surface.mouse(.move(column: 4, row: row + 2), viewIdentifiedBy: ref.key.pane.rawValue, grid: cells)
        surface.typeKeys("\r")
        try await waitForText(ref, "^[[<35;")
        try require(true, "the pointer moving reaches a program that asks for motion")
        surface.sendSpecialKey(.controlC)
        try await settle()
        surface.typeKeys("printf '\\033[?1003l\\033[?1006l'; clear\r")
        try await settle()
    }

    private func waitForRuler(_ ref: TerminalRef, _ what: String, line: Int) async throws {
        do {
            try await wait(what) { self.vimRuler(ref)?.line == line }
        } catch {
            let ruler = vimRuler(ref).map { "\($0.line),\($0.column)" } ?? "none"
            throw AutomationFailure("\(error). Ruler \(ruler). Screen:\n\(screen(ref.key.pane, on: ref.key.machine))")
        }
    }

    /// vim's ruler, `LINE,COLUMN`, on the last line that has anything.
    private func vimRuler(_ ref: TerminalRef) -> (line: Int, column: Int)? {
        let last = screen(ref.key.pane, on: ref.key.machine).split(separator: "\n").last ?? ""
        guard let match = last.firstMatch(of: /\s(\d+),(\d+)(-\d+)?\s+(All|Top|Bot|\d+%)$/),
              let line = Int(match.1), let column = Int(match.2) else { return nil }
        return (line, column)
    }

    /// Another client takes the pane's terminal, by `herdr --session nyatest` in the fixture's home. Over herdr's endpoint, the default
    /// on every server the app supports, the pane is a viewer of its tab, which nothing takes over: it stays live and its keys arrive,
    /// while the other client holds the terminal and after it goes. On control streams (`herdrControlStreams`) the pane says it was
    /// taken and stays so until Take Back.
    private func takeover(_ ref: TerminalRef, on machine: MachineID) async throws {
        let session = try session(ref)
        let access = try await graph.fleet.terminalAccess(for: machine)
        let target = try unwrap(
            graph.workspace.fleet.machine(machine)?.session?.pane(ref.key.pane)?.terminalID?.rawValue, "a terminal id"
        )
        let other = try await access.link.exec(access.command(["terminal", "session", "control", target, "--takeover"]))
        guard AppGraph.herdrTerminals == .controlStreams else {
            try await settle(.seconds(3))
            try require(session.status == .live && session.hasStream, "a viewer is not taken over by another client")
            // The second pane has the keyboard since `realPrograms`: a click gives it back to this one.
            try surface.click(viewIdentifiedBy: ref.key.pane.rawValue)
            try await wait("this pane selected") { self.graph.workspace.position?.pane?.id == ref.key.pane }
            try await settle()
            surface.typeKeys("echo still-mine\r")
            try await waitForText(ref, "\nstill-mine")
            await other.close()
            try await settle(.seconds(1))
            try require(session.status == .live && session.hasStream, "nor by that client leaving")
            return
        }
        try await waitForStatus(ref, "the takeover shows") { $0 == .takenOver }
        try await settle(.seconds(3))
        try require(session.status == .takenOver && !session.hasStream, "no retry on a takeover")
        await other.close()
        graph.terminals.reattach(ref.key)
        try await waitForStatus(ref, "taking it back works") { $0 == .live }
    }

    func reattachAfterServerStop(_ ref: TerminalRef, on machine: MachineID) async throws {
        let access = try await graph.fleet.terminalAccess(for: machine)
        let stop = try await access.link.exec(access.command(["server", "stop"]))
        _ = try? await stop.readToEnd()
        await stop.close()
        try await waitForStatus(ref, "the server stopping shows") { $0 == .serverStopped || $0 == .offline }
        // The pane can say so before the machine does. Until the machine has seen its server go it still reads online, and `connect`
        // took that for settled, pressed no Start Server, and the pane waited for a server nobody started: a flake of the full run.
        try await wait("the machine to see its server gone") {
            self.graph.workspace.fleet.machine(machine)?.connection != .online
        }
    }
}

struct TerminalRef {
    let key: TerminalPaneKey
}
#endif

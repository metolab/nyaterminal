#if DEBUG
import DesignSystem
import Domain
import FeatureFiles
import FeatureTerminal
import FeatureWorkspace
import Foundation
import HostLink
import Navigation
import Transfers

/// Files and pasting on the Mac, in the real window, against a real sshd: real models, and what can be seen of them rendered. Nothing here
/// can raise a prompt: no pasteboard but a private one is touched.
extension AutomationRun {
    private var fixtureHome: URL {
        get throws {
            URL(fileURLWithPath: try value("NYA_FIXTURE_AUTHORIZED_KEYS"))
                .deletingLastPathComponent().deletingLastPathComponent()
        }
    }

    var workDirectory: URL {
        get throws { URL(fileURLWithPath: try value("NYA_UI_WORK")) }
    }

    func filesScenario() async throws {
        let host = try selectFixture()
        let home = try fixtureHome
        try prepareRemoteFiles(in: home)
        graph.selection.show(.files(host.id, path: nil))
        let browser = graph.files.browser(for: host.id)
        try await waitForBrowser(browser) { $0.path?.value.hasSuffix("/home") == true }
        try require(browser.rows.contains { $0.name == "notes.txt" }, "the browser shows the machine's home")
        try require(!browser.rows.contains { $0.name == ".secret" }, "hidden files are hidden")
        try await shoot("mac-20-files-home")
        browser.showHidden = true
        try await wait("hidden files") { browser.rows.contains { $0.name == ".secret" } }
        try require(true, "the hidden files toggle works")
        browser.showHidden = false
        try await quickLook(browser)
        try await changeThings(browser)
        try await transfers(browser, machine: host.id, home: home)
        try await previewAndDeletion(browser)
        try await bigAndFailing(browser, home: home)
    }

    /// Space on a file in a focused list, as a person would: the file is fetched into the app's cache, the system's panel shows it, and
    /// Space again closes it and removes the copy.
    private func quickLook(_ browser: FileBrowserModel) async throws {
        guard surface.activate() else {
            throw AutomationFailure("the app could not become active: another app is in front, and Quick Look needs it")
        }
        let notes = try unwrap(browser.rows.first { $0.name == "notes.txt" }, "notes.txt")
        browser.selection = [notes.id]
        browser.toggleQuickLook()
        try await wait("the file fetched for Quick Look") { browser.quickLook.url != nil }
        let copy = try unwrap(browser.quickLook.url, "the copy")
        let fetched = try Data(contentsOf: copy)
        try require(fetched == Data("hello from the machine\n".utf8), "Quick Look has the machine's file")
        try await wait("the Quick Look panel") { self.surface.quickLookIsVisible() }
        try require(true, "Space shows the system's Quick Look")
        try await shoot("mac-20-files-quicklook")
        browser.toggleQuickLook()
        do {
            try await wait("the panel closed") { !self.surface.quickLookIsVisible() }
        } catch {
            throw AutomationFailure("\(error), with Quick Look \(String(describing: browser.quickLook.state))")
        }
        try require(!FileManager.default.fileExists(atPath: copy.path), "Space again closes it, and the copy is gone")
        try await lookFollowsSelection(browser, from: notes)
        browser.selection = []
    }

    /// As in the Finder: moving the selection while a look is up looks at what is selected now, and a folder ends it, along with
    /// whatever was still coming down. Through the list's own `onChange`, so the view's wiring is what is tested.
    private func lookFollowsSelection(_ browser: FileBrowserModel, from notes: FileRow) async throws {
        let folder = try unwrap(browser.rows.first { $0.isDirectory }, "a folder in home")
        browser.selection = [notes.id]
        browser.toggleQuickLook()
        try await wait("the file fetched again") { browser.quickLook.url != nil }
        let copy = try unwrap(browser.quickLook.url, "the copy")
        browser.selection = [folder.id]
        try await wait("the look ended by selecting a folder") { browser.quickLook.state == nil }
        try await wait("the panel closed again") { !self.surface.quickLookIsVisible() }
        try require(
            !FileManager.default.fileExists(atPath: copy.path), "selecting a folder ends the look, and its copy is gone"
        )
    }

    private func prepareRemoteFiles(in home: URL) throws {
        try Data("hello from the machine\n".utf8).write(to: home.appendingPathComponent("notes.txt"))
        try Data("x".utf8).write(to: home.appendingPathComponent(".secret"))
        let many = home.appendingPathComponent("many")
        try FileManager.default.createDirectory(at: many, withIntermediateDirectories: true)
        for index in 0..<12_000 {
            FileManager.default.createFile(atPath: many.appendingPathComponent("entry-\(index)").path, contents: nil)
        }
        let locked = home.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
    }

    func waitForBrowser(_ browser: FileBrowserModel, until condition: (FileBrowserModel) -> Bool) async throws {
        do {
            try await wait("the browser") { !browser.isLoading && condition(browser) }
        } catch {
            let (path, failure) = (String(describing: browser.path), String(describing: browser.failure))
            throw AutomationFailure("\(error): at \(path), \(failure)")
        }
    }

    private func changeThings(_ browser: FileBrowserModel) async throws {
        browser.beginNewFolder()
        try await settle()
        try await shoot("mac-21-files-new-folder")
        var entry = try unwrap(browser.nameEntry, "the name sheet")
        entry.text = "photos"
        await browser.commit(entry)
        try await waitForBrowser(browser) { $0.rows.contains { $0.name == "photos" } }
        try require(browser.rows.first?.name == "locked" || browser.rows.first?.isDirectory == true,
            "directories come first")
        browser.beginRename(try unwrap(browser.rows.first { $0.name == "photos" }, "the new folder"))
        entry = try unwrap(browser.nameEntry, "the rename sheet")
        entry.text = "pictures"
        await browser.commit(entry)
        try await waitForBrowser(browser) { $0.rows.contains { $0.name == "pictures" } }
        try require(true, "made and renamed a folder")
    }

    private func transfers(_ browser: FileBrowserModel, machine: MachineID, home: URL) async throws {
        let work = try workDirectory
        let file = work.appendingPathComponent("upload me.txt")
        try Data(repeating: 65, count: 2_000_000).write(to: file)
        await browser.upload([file])
        try await waitForTransfer(machine, "upload me.txt") { $0 == .finished }
        browser.reload()
        try await waitForBrowser(browser) { $0.rows.contains { $0.name == "upload me.txt" } }
        try require(
            (try? Data(contentsOf: home.appendingPathComponent("upload me.txt")).count) == 2_000_000,
            "an upload reaches the machine, whole"
        )
        await browser.upload([file])
        try await wait("the conflict") {
            graph.files.transfers(on: machine).contains {
                if case .waitingForDecision = $0.state { true } else { false }
            }
        }
        try await shoot("mac-22-files-conflict")
        let waiting = try unwrap(
            graph.files.transfers(on: machine).first { if case .waitingForDecision = $0.state { true } else { false } },
            "the waiting transfer"
        )
        graph.files.resolve(waiting, ConflictAnswer(decision: .keepBoth))
        let kept = home.appendingPathComponent("upload me (1).txt").path
        try await wait("keep both") { FileManager.default.fileExists(atPath: kept) }
        try require(true, "keep both picks a free name")
        let downloads = work.appendingPathComponent("downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        await browser.download(browser.rows.filter { $0.name == "notes.txt" }, to: downloads)
        let landed = downloads.appendingPathComponent("notes.txt").path
        try await wait("the download") { FileManager.default.fileExists(atPath: landed) }
        try require(true, "a download lands in the chosen folder")
        try await settle()
        try await shoot("mac-23-files-transfers")
    }

    func waitForTransfer(
        _ machine: MachineID, _ name: String, _ condition: (TransferState) -> Bool
    ) async throws {
        try await wait("transfer \(name)") {
            graph.files.transfers(on: machine).contains { $0.request.name == name && condition($0.state) }
        }
    }

    private func previewAndDeletion(_ browser: FileBrowserModel) async throws {
        browser.reload()
        try await waitForBrowser(browser) { $0.rows.contains { $0.name == "notes.txt" } }
        browser.beginPreview(try unwrap(browser.rows.first { $0.name == "notes.txt" }, "the notes"))
        let preview = try unwrap(browser.preview, "the preview")
        await preview.load()
        guard case .text(let text, _) = preview.content, text.contains("hello from the machine") else {
            throw AutomationFailure("preview: \(preview.content)")
        }
        try require(true, "a text file previews")
        try await settle()
        try await shoot("mac-24-files-preview")
        browser.preview = nil
        try await settle()
        let target = try unwrap(browser.rows.first { $0.name == "pictures" }, "the folder")
        browser.requestDelete([target])
        try await settle()
        try await shoot("mac-25-files-delete")
        await browser.confirmDelete(try unwrap(browser.pendingDelete, "the confirmation"))
        try await waitForBrowser(browser) { !$0.rows.contains { $0.name == "pictures" } }
        try require(true, "a delete asks first, and then deletes")
    }

    private func bigAndFailing(_ browser: FileBrowserModel, home: URL) async throws {
        browser.load(RemotePath(home.appendingPathComponent("many").path))
        try await waitForBrowser(browser) { $0.rows.count == 12_000 }
        try require(browser.rows.first?.name == "entry-0", "twelve thousand entries, in order")
        try await shoot("mac-26-files-many")
        browser.load(RemotePath(home.appendingPathComponent("locked").path))
        try await wait("permission denied") { browser.failure != nil }
        guard case .permissionDenied = browser.failure else {
            throw AutomationFailure("expected permission denied, got \(String(describing: browser.failure))")
        }
        try require(true, "a folder that cannot be read says so")
        try await shoot("mac-27-files-denied")
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: home.appendingPathComponent("locked").path
        )
        browser.load(RemotePath(home.appendingPathComponent("gone").path))
        try await wait("gone") { browser.failure == .gone(home.appendingPathComponent("gone").path) }
        try require(true, "a folder that is not there says so")
    }

    // MARK: Pasting, and an agent's state

    func pasteScenario() async throws {
        let host = try selectFixture()
        graph.selection.route = .machine(host.id)
        try await wait("the machine to settle") {
            let connection = graph.workspace.fleet.machine(host.id)?.connection
            if case .backoff(let info) = connection { return info.failure == .serverNotRunning }
            return connection == .online
        }
        if graph.workspace.fleet.machine(host.id)?.connection != .online { await graph.workspace.startServer(host.id) }
        try await wait("online") { graph.workspace.fleet.machine(host.id)?.connection == .online }
        graph.workspace.beginCreateWorkspace(on: host.id)
        try await wait("the sheet") { graph.workspace.nameEntry != nil }
        graph.workspace.nameEntry?.text = "agents"
        await graph.workspace.nameEntry?.confirm()
        try await settle(.seconds(1))
        let pane = try unwrap(graph.workspace.position?.pane?.id, "the new pane")
        try await pastingIntoAShell(pane, machine: host.id)
        try await agentSaysSomething(pane, machine: host.id)
    }

    func pastingIntoAShell(_ pane: PaneID, machine: MachineID) async throws {
        let key = TerminalPaneKey(machine: machine, pane: pane)
        let session = try unwrap(graph.terminals.existingSession(for: key), "the session")
        try await wait("a live terminal") { session.status == .live }
        let file = try workDirectory.appendingPathComponent("pasted screenshot.png")
        try Data("pretend".utf8).write(to: file)
        surface.typeKeys("ls -l ")
        // Keys go through the event queue, and the paste must come after them, as a person's would.
        try await settle()
        let board = "moe.lyn.nyaterminal.automation.\(UUID().uuidString)"
        Clipboard.placeOnPrivatePasteboard(named: board, file: file, text: nil)
        session.paste(Clipboard.content(named: board))
        // A long path wraps where the pane's width says, which the Files panel beside it narrows: read the screen as one line.
        let unwrapped = { (session.viewportText() ?? "").replacingOccurrences(of: "\n", with: "") }
        do {
            try await wait("the path") { unwrapped().contains("nyaterminal/paste/nya-") }
        } catch {
            throw AutomationFailure("\(error). Screen:\n\(session.viewportText() ?? "")")
        }
        surface.typeKeys("\r")
        try await wait("the listing") { session.viewportText()?.contains("-rw-------") == true }
        try require(true, "a pasted file is on the machine, and its path reached the shell")
        Clipboard.placeOnPrivatePasteboard(named: board, file: nil, text: "echo one\necho two\n")
        session.paste(Clipboard.content(named: board))
        try await wait("the question") { session.pendingPaste?.lineCount == 2 }
        try require(session.viewportText()?.contains("echo one") != true, "nothing was sent before the answer")
        try await settle()
        try await shoot("mac-30-paste-warning")
        session.confirmPendingPaste(try unwrap(session.pendingPaste, "the paste"))
        try await wait("the lines") { session.viewportText()?.contains("echo two") == true }
        try require(true, "several lines paste once a person says so")
    }

    /// What an agent reports shows on its workspace, as herdr's own sidebar shows it, and a link from outside goes to its pane.
    func agentSaysSomething(_ pane: PaneID, machine: MachineID) async throws {
        try await herdr(["pane", "run", pane.rawValue, "sleep 600"], machine: machine)
        try await settle(.seconds(1))
        let workspace = try unwrap(graph.workspace.position?.workspace?.id, "the workspace")
        for state in [AgentStatus.working, .blocked] {
            try await herdr(["pane", "report-agent", pane.rawValue, "--source", "ui", "--agent", "cursor", "--state",
                state.rawValue], machine: machine)
            try await wait("the workspace \(state.rawValue)") {
                let session = graph.workspace.fleet.machine(machine)?.session
                return session?.workspaces.first { $0.id == workspace }?.agentStatus == state
            }
        }
        try require(true, "an agent's state shows on its workspace")
        try await shoot("mac-31-agent-on-workspace")
        graph.selection.route = .machine(machine)
        try require(graph.selection.open(try unwrap(AppRoute.pane(machine, pane).url, "the link")), "a pane link opens")
        try await wait("the pane") { graph.workspace.position?.pane?.id == pane }
    }

    /// In the same session the app is on, through the same link, so with the fixture's home and never anything else.
    private func herdr(_ arguments: [String], machine: MachineID) async throws {
        let access = try await graph.fleet.terminalAccess(for: machine)
        let stream = try await access.link.exec(access.command(arguments))
        _ = try await stream.readToEnd()
        await stream.close()
    }
}
#endif

import Domain
import Foundation
import HostLink
import Testing
import Transfers
@testable import FeatureFiles

@MainActor
private func makeBrowser(_ remote: BrowserRemote) -> FileBrowserModel {
    FileBrowserModel(machine: MachineID(), dependencies: FilesDependencies(
        fileSystems: remote, transfers: TransferCenter(provider: remote), downloads: nil
    ))
}

@MainActor
private func settled(_ model: FileBrowserModel, _ condition: () -> Bool) async {
    for _ in 0..<2000 {
        if !model.isLoading, condition() { return }
        try? await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("did not settle")
}

/// `/home/me/project/src/a.swift`, a hidden file and a PDF beside it, and a README in the project.
private func project() -> BrowserRemote {
    let remote = BrowserRemote()
    remote.add("project", type: .directory)
    remote.add("README.md", in: "/home/me/project")
    remote.add("src", in: "/home/me/project", type: .directory)
    remote.add("a.swift", in: "/home/me/project/src", data: Data("one\ntwo\nthree\n".utf8))
    remote.add(".env", in: "/home/me/project/src", data: Data("A=1\n".utf8))
    remote.add("spec.pdf", in: "/home/me/project/src")
    return remote
}

/// Paths a program printed in a terminal, followed into the browser.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct FileRevealTests {
    @Test func aRelativePathIsFromTheProgramsDirectoryAndOpensAtItsLine() async {
        let model = makeBrowser(project())
        model.reveal(FileReveal(path: "src/a.swift", directory: "/home/me/project", line: 2))
        await settled(model) { model.preview != nil }
        #expect(model.path == RemotePath("/home/me/project/src"))
        let row = model.rows.first { $0.name == "a.swift" }
        #expect(row != nil && model.selection == [row!.id])
        #expect(model.scrollTarget?.rowID == row?.id)
        #expect(model.preview?.row.name == "a.swift")
        #expect(model.preview?.line == 2)
        #expect(model.revealMiss == nil)
    }

    @Test func aPathThatIsNotThereShowsTheNearestFolderAndSaysSo() async {
        let model = makeBrowser(project())
        model.reveal(FileReveal(path: "src/gone/b.swift", directory: "/home/me/project", line: 4))
        await settled(model) { model.path != nil }
        #expect(model.path == RemotePath("/home/me/project/src"))
        #expect(model.revealMiss == FileRevealMiss(asked: "src/gone/b.swift", lookedFor: "/home/me/project/src/gone/b.swift"))
        #expect(model.selection.isEmpty)
        #expect(model.preview == nil)
        model.goUp()
        await settled(model) { model.path == RemotePath("/home/me/project") }
        #expect(model.revealMiss == nil, "going elsewhere puts the notice away")
    }

    @Test func aFileUnderAFileIsNotThereEither() async {
        let model = makeBrowser(project())
        model.reveal(FileReveal(path: "/home/me/project/README.md/x", directory: nil))
        await settled(model) { model.path != nil }
        #expect(model.path == RemotePath("/home/me/project"))
        #expect(model.revealMiss?.lookedFor == "/home/me/project/README.md/x")
        #expect(model.preview == nil)
    }

    @Test func aFolderIsOpenedWithItsDotsTakenOut() async {
        let model = makeBrowser(project())
        model.reveal(FileReveal(path: "./src/../src/", directory: "/home/me/project"))
        await settled(model) { model.path != nil }
        #expect(model.path == RemotePath("/home/me/project/src"))
        #expect(model.selection.isEmpty && model.preview == nil && model.revealMiss == nil)
        model.reveal(FileReveal(path: "~/project", directory: "/somewhere/else"))
        await settled(model) { model.path == RemotePath("/home/me/project") }
        #expect(model.revealMiss == nil)
    }

    @Test func aHiddenFileOpensThoughItIsNotAmongTheRows() async {
        let model = makeBrowser(project())
        model.reveal(FileReveal(path: "/home/me/project/src/.env", directory: nil))
        await settled(model) { model.preview != nil }
        #expect(model.preview?.row.path == RemotePath("/home/me/project/src/.env"))
        #expect(model.selection.isEmpty)
    }

    @Test func whatOnlyQuickLookShowsIsSelectedButNotFetched() async {
        let model = makeBrowser(project())
        model.reveal(FileReveal(path: "src/spec.pdf", directory: "/home/me/project"))
        await settled(model) { !model.selection.isEmpty }
        #expect(model.preview == nil)
        #expect(model.quickLook.url == nil)
    }

    /// The click that followed a path in another pane also selected that pane, whose directory comes to the browser next.
    @Test func aFollowedPathIsNotUndoneByThePanesDirectoryButAPersonsOwnStepWins() async {
        let remote = project()
        remote.delay = .milliseconds(100)
        let model = makeBrowser(remote)
        model.reveal(FileReveal(path: "src/a.swift", directory: "/home/me/project"))
        model.start(at: "/home/me")
        await settled(model) { model.preview != nil }
        #expect(model.path == RemotePath("/home/me/project/src"))

        model.reveal(FileReveal(path: "README.md", directory: "/home/me/project"))
        model.load(RemotePath("/home/me"))
        await settled(model) { model.path == RemotePath("/home/me") }
        try? await Task.sleep(for: .milliseconds(250))
        #expect(model.path == RemotePath("/home/me"))
        #expect(model.preview?.row.name == "a.swift", "the abandoned one opened nothing")
    }

    @Test func aMachineThatIsNotThereIsTheBrowsersFailure() async {
        let remote = project()
        remote.failure = .disconnected("lost")
        let model = makeBrowser(remote)
        model.reveal(FileReveal(path: "src/a.swift", directory: "/home/me/project"))
        await settled(model) { model.failure != nil }
        #expect(model.failure?.identifier == "disconnected")
        #expect(model.revealMiss == nil)
    }

    @Test func resolvingIsByNameAsACdWouldBe() {
        let home = RemotePath("/home/me")
        func resolve(_ path: String, from directory: String? = nil) -> String {
            FileReveal(path: path, directory: directory).resolved(home: home).value
        }
        #expect(resolve("~") == "/home/me")
        #expect(resolve("~/a/./b") == "/home/me/a/b")
        #expect(resolve("a/b") == "/home/me/a/b", "with no directory, from home")
        #expect(resolve("../x", from: "/srv/app") == "/srv/x")
        #expect(resolve("../../../../x", from: "/srv") == "/x")
        #expect(resolve("/etc//hosts") == "/etc/hosts")
        #expect(resolve("a", from: "relative/dir") == "/home/me/a", "a directory that is not absolute is not used")
    }
}

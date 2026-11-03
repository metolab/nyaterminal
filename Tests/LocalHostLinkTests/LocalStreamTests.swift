import Darwin
import Foundation
import HostLink
@testable import LocalHostLink
import Testing

private func makeHome() throws -> String {
    let path = "/tmp/nya-lhl-\(UUID().uuidString.prefix(8))"
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return path
}

private func withLink(
    inherited: [String: String] = [:], _ body: (LocalHostLink, String) async throws -> Void
) async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(atPath: home) }
    let link = LocalHostLink(options: LocalHostLinkOptions(home: home, inherited: inherited))
    try await body(link, home)
    await link.close()
    #expect(link.openStreamCount == 0)
}

private func output(_ link: LocalHostLink, _ command: String) async throws -> String {
    let stream = try await link.exec(RemoteCommand(loginShellLine: command))
    let bytes = try await stream.readToEnd()
    await stream.close()
    return String(decoding: bytes, as: UTF8.self)
}

@Suite(.timeLimit(.minutes(2))) struct LocalExecTests {
    @Test func outputExitStatusAndHome() async throws {
        try await withLink { link, home in
            let real = String(cString: realpath(home, nil))
            #expect(try await output(link, "pwd; printf %s \"$HOME\"") == "\(real)\n\(home)")
            let stream = try await link.exec(RemoteCommand(loginShellLine: "exit 7"))
            #expect(try await stream.readToEnd().isEmpty)
            #expect(try await stream.exitStatus() == RemoteExitStatus(code: 7))
            await stream.close()
        }
    }

    @Test func aChildGetsNoHerdrVariablesFromThisProcess() async throws {
        try await withLink(inherited: [
            "HERDR_SOCKET_PATH": "/real/herdr.sock", "HERDR_SESSION": "real", "HERDR_PANE_ID": "w1:p1", "LANG": "C.UTF-8", "SECRET": "x",
        ]) { link, _ in
            let environment = try await output(link, "env")
            #expect(!environment.contains("HERDR_"))
            #expect(!environment.contains("SECRET"))
            #expect(environment.contains("LANG=C.UTF-8"))
        }
    }

    @Test func aChangedHomeDoesNotUseTheRealConfigDirectory() {
        let environment = LocalEnvironment.make(
            home: "/tmp/x", extraDirectories: [],
            inherited: ["HOME": "/Users/real", "XDG_CONFIG_HOME": "/Users/real/.config"]
        )
        #expect(environment["XDG_CONFIG_HOME"] == nil)
        let same = LocalEnvironment.make(
            home: "/Users/real", extraDirectories: [],
            inherited: ["HOME": "/Users/real", "XDG_CONFIG_HOME": "/Users/real/.xdg"]
        )
        #expect(same["XDG_CONFIG_HOME"] == "/Users/real/.xdg")
    }

    @Test func standardInputReachesTheProcessAndEOFEndsIt() async throws {
        try await withLink { link, _ in
            let stream = try await link.exec(RemoteCommand(loginShellLine: "cat"))
            try await stream.write(Data("hello".utf8))
            #expect(try await stream.read() == Data("hello".utf8))
            try await stream.closeWrite()
            #expect(try await stream.read() == nil)
            #expect(try await stream.exitStatus() == RemoteExitStatus(code: 0))
            await stream.close()
        }
    }

    @Test func closeEndsAProcessThatIgnoresStandardInput() async throws {
        try await withLink { link, _ in
            let stream = try await link.exec(RemoteCommand(loginShellLine: "exec sleep 600"))
            let started = ContinuousClock.now
            await stream.close()
            let status = try await stream.exitStatus()
            #expect(status?.signal == "TERM")
            #expect(ContinuousClock.now - started < .seconds(3))
        }
    }

    @Test func closeKillsWhatIgnoresTERM() async throws {
        try await withLink { link, _ in
            let stream = try await link.exec(RemoteCommand(loginShellLine: "trap '' TERM; echo up; while :; do sleep 1; done"))
            #expect(try await stream.read() == Data("up\n".utf8))
            await stream.close()
            #expect(try await stream.exitStatus()?.signal == "KILL")
        }
    }

    /// A server someone asked to start must outlive the command that started it, and the stream's close.
    @Test func whatABackgroundProcessLeavesIsLeftAlone() async throws {
        try await withLink { link, home in
            let marker = home + "/alive"
            let stream = try await link.exec(RemoteCommand(
                loginShellLine: "(trap '' HUP; exec sh -c 'sleep 1; touch \(marker)' >/dev/null 2>&1 </dev/null) & sleep 0.1"
            ))
            _ = try await stream.readToEnd()
            await stream.close()
            try await Task.sleep(for: .milliseconds(1500))
            #expect(FileManager.default.fileExists(atPath: marker))
        }
    }

    @Test func standardErrorIsABoundedTailThatNeverStallsOutput() async throws {
        try await withLink { link, _ in
            let stream = try await link.exec(RemoteCommand(loginShellLine: "head -c 500000 /dev/zero | tr '\\0' e >&2; printf done"))
            #expect(try await stream.readToEnd() == Data("done".utf8))
            _ = try await stream.exitStatus()
            try await Task.sleep(for: .milliseconds(100))
            let tail = await stream.stderrTail()
            #expect(tail.count <= 64 * 1024)
            #expect(tail.count > 0)
            await stream.close()
        }
    }

    /// The end of output comes before the end of the process: a kernel closes descriptors first. A close in that gap used to TERM
    /// the whole group, and with it the server this command had just started, as about one Start Server in 30. Here the gap is held
    /// open for 50 ms, so that the close always lands in it.
    @Test func closingBetweenTheEndOfOutputAndTheEndOfTheProcessLeavesTheBackgroundAlone() async throws {
        try await withLink { link, home in
            let marker = home + "/alive"
            let stream = try await link.exec(RemoteCommand(
                loginShellLine: "(trap '' HUP; exec sh -c 'sleep 1; touch \(marker)' >/dev/null 2>&1 </dev/null) & exec >&- 2>&-; sleep 0.05"
            ))
            _ = try await stream.readToEnd()
            await stream.close()
            try await Task.sleep(for: .milliseconds(1500))
            #expect(FileManager.default.fileExists(atPath: marker))
        }
    }

    @Test func writingToAProcessThatEndedIsAnErrorAndNotASignal() async throws {
        try await withLink { link, _ in
            let stream = try await link.exec(RemoteCommand(loginShellLine: "exit 0"))
            _ = try await stream.exitStatus()
            await #expect(throws: HostLinkError.self) {
                for _ in 0..<10 { try await stream.write(Data(repeating: 1, count: 65536)) }
            }
            await stream.close()
        }
    }

    @Test func aReaderThatStopsHoldsTheWriterBack() async throws {
        try await withLink { link, home in
            let progress = home + "/progress"
            let stream = try await link.exec(RemoteCommand(
                loginShellLine: "i=0; while [ $i -lt 2000 ]; do head -c 65536 /dev/zero; i=$((i+1)); echo $i > \(progress); done"
            ))
            _ = try await stream.read()
            try await Task.sleep(for: .milliseconds(500))
            let reached = Int((try? String(contentsOfFile: progress, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
            #expect(reached < 10, "wrote \(reached) x 64 KiB with nobody reading")
            await stream.close()
        }
    }

    @Test func cancellingAReadLosesNothing() async throws {
        try await withLink { link, _ in
            // Says nothing until told to, so that the read can only still be waiting when it is cancelled.
            let stream = try await link.exec(RemoteCommand(loginShellLine: "read go; printf late; cat"))
            let waiting = Task { try await stream.read() }
            try await Task.sleep(for: .milliseconds(50))
            waiting.cancel()
            await #expect(throws: HostLinkError.cancelled) { _ = try await waiting.value }
            try await stream.write(Data("go\n".utf8))
            #expect(try await stream.read() == Data("late".utf8))
            await stream.close()
        }
    }

    @Test func closeEndsAPendingRead() async throws {
        try await withLink { link, _ in
            let stream = try await link.exec(RemoteCommand(loginShellLine: "exec sleep 600"))
            let waiting = Task { try await stream.read() }
            try await Task.sleep(for: .milliseconds(50))
            await stream.close()
            await #expect(throws: HostLinkError.closed) { _ = try await waiting.value }
        }
    }

    @Test func noDescriptorIsInherited() async throws {
        try await withLink { link, _ in
            // Not close-on-exec, as a descriptor from any library in this process might be. At a free number of its own: this used
            // `dup2` onto 77, which closed whatever another test running beside it had there, a socket or a pipe, and then closed
            // it again. That was the cause of the full run's flaky connections, see "Flaky tests" in docs/ARCHITECTURE.md.
            let opened = open("/dev/null", O_RDONLY)
            try #require(opened >= 0)
            let inheritable = fcntl(opened, F_DUPFD, 200)
            close(opened)
            try #require(inheritable >= 200)
            defer { close(inheritable) }
            let listing = try await output(link, "ls /dev/fd")
            let numbers = listing.split(separator: "\n").compactMap { Int($0) }
            #expect(numbers.contains(2))
            #expect(!numbers.contains(Int(inheritable)), "\(numbers)")
        }
    }

    @Test func descriptorsAndThreadsDoNotLeak() async throws {
        try await withLink { link, _ in
            func countDescriptors() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0 }
            _ = try await output(link, "true")
            try await Task.sleep(for: .milliseconds(100))
            let before = countDescriptors()
            for _ in 0..<100 { _ = try await output(link, "true") }
            try await Task.sleep(for: .milliseconds(200))
            #expect(countDescriptors() <= before + 2)
        }
    }

    @Test func tooManyStreamsAreRefusedAndALinkThatClosedStaysClosed() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        var options = LocalHostLinkOptions(home: home, inherited: [:])
        options.maximumStreams = 2
        let link = LocalHostLink(options: options)
        let first = try await link.exec(RemoteCommand(loginShellLine: "exec sleep 600"))
        let second = try await link.exec(RemoteCommand(loginShellLine: "exec sleep 600"))
        await #expect(throws: HostLinkError.self) { _ = try await link.exec(RemoteCommand(loginShellLine: "true")) }
        await first.close()
        let third = try await link.exec(RemoteCommand(loginShellLine: "true"))
        await third.close()
        await link.close()
        #expect(try await second.exitStatus()?.signal == "TERM")
        await #expect(throws: HostLinkError.closed) { _ = try await link.exec(RemoteCommand(loginShellLine: "true")) }
    }
}

@Suite(.timeLimit(.minutes(2))) struct LocalSearchPathTests {
    @Test func theUsualPlacesThenWhatTheSystemSays() {
        let path = LocalEnvironment.searchPath(home: "/h", extraDirectories: ["/picked"]) { file in
            file == "/etc/paths" ? "/usr/local/bin\n/from/paths\n# comment\nrelative\n" : nil
        }
        #expect(path.first == "/picked")
        #expect(path.contains("/h/.local/bin"))
        #expect(path.contains("/opt/homebrew/bin"))
        #expect(path.contains("/from/paths"))
        #expect(!path.contains("relative"))
        #expect(path.filter { $0 == "/usr/local/bin" }.count == 1)
    }

    /// The link's own binary location wins, and the locator does not fall back to a login shell here.
    @Test func noLoginShellIsEverRun() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let marker = home + "/ran"
        let shell = home + "/fake-shell"
        try "#!/bin/sh\ntouch \(marker)\n".write(toFile: shell, atomically: true, encoding: .utf8)
        chmod(shell, 0o755)
        let link = LocalHostLink(options: LocalHostLinkOptions(home: home, inherited: ["SHELL": shell]))
        let script = "if [ -n \"$SHELL\" ] && [ -z \"$\(LocalHostLink.noLoginShellVariable)\" ]; then \"$SHELL\"; fi"
        let stream = try await link.exec(RemoteCommand(loginShellLine: script))
        _ = try await stream.readToEnd()
        await stream.close()
        await link.close()
        #expect(!FileManager.default.fileExists(atPath: marker))
    }
}

@Suite(.timeLimit(.minutes(2))) struct LocalSocketTests {
    private func listen(at path: String) throws -> Int32 {
        let server = try bindOnly(at: path)
        Darwin.listen(server, 8)
        return server
    }

    private func bindOnly(at path: String) throws -> Int32 {
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        let code = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(code == 0)
        return server
    }

    @Test func oneRequestAndAReplyAndEndOfFile() async throws {
        try await withLink { link, home in
            let path = home + "/s.sock"
            let server = try listen(at: path)
            defer { close(server) }
            let stream = try await link.openSocket(RemotePath(path))
            let accepted = accept(server, nil, nil)
            // A SIGPIPE would end the whole test process.
            var enabled: Int32 = 1
            setsockopt(accepted, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
            try await stream.write(Data("ping\n".utf8))
            var buffer = [UInt8](repeating: 0, count: 16)
            let got = recv(accepted, &buffer, 16, 0)
            #expect(String(decoding: buffer[0..<got], as: UTF8.self) == "ping\n")
            send(accepted, "pong\n", 5, 0)
            close(accepted)
            #expect(try await stream.read() == Data("pong\n".utf8))
            #expect(try await stream.read() == nil)
            #expect(try await stream.exitStatus() == nil)
            await stream.close()
        }
    }

    @Test func aRelativeAndATildePathMeanHome() async throws {
        try await withLink { link, home in
            let server = try listen(at: home + "/t.sock")
            defer { close(server) }
            let first = try await link.openSocket(RemotePath("~/t.sock"))
            await first.close()
            let second = try await link.openSocket(RemotePath("t.sock"))
            await second.close()
        }
    }

    @Test func aMissingSocketAndOneNobodyListensOnAreRefused() async throws {
        try await withLink { link, home in
            await #expect {
                _ = try await link.openSocket(RemotePath(home + "/none.sock"))
            } throws: { error in
                if case HostLinkError.channelRefused = error { return true }
                return false
            }
            // Bound and never listening, which connecting treats like a stale file. Closing a listener would not do: while another
            // test spawns a process, its child briefly holds every descriptor, and the listener with it.
            let path = home + "/stale.sock"
            let server = try bindOnly(at: path)
            defer { close(server) }
            await #expect {
                _ = try await link.openSocket(RemotePath(path))
            } throws: { error in
                if case HostLinkError.channelRefused = error { return true }
                return false
            }
        }
    }

    @Test func aPathTooLongForTheKernelIsRefusedNotCutShort() async throws {
        try await withLink { link, _ in
            let long = "/tmp/" + String(repeating: "x", count: 200) + "/herdr.sock"
            await #expect {
                _ = try await link.openSocket(RemotePath(long))
            } throws: { error in
                if case HostLinkError.channelRefused = error { return true }
                return false
            }
        }
    }
}

/// The real locator's script, as `HerdrLocation` runs it, on a Local link with nothing of this process's environment.
@Suite(.timeLimit(.minutes(1))) struct LocalLocateTests {
    private func makeBinary(named name: String, in home: String) throws -> String {
        let path = home + "/" + name
        try "#!/bin/sh\necho herdr 9.9.9\n".write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o755)
        return path
    }

    private func locate(home: String, named: String?) async throws -> String {
        let link = LocalHostLink(options: LocalHostLinkOptions(home: home, herdrPath: named, inherited: [:]))
        let stream = try await link.exec(RemoteCommand(loginShellLine: "printf %s \"$NYA_LOCATE_NAMED\"; [ -n \"$NYA_LOCATE_NO_LOGIN_SHELL\" ] && printf ' guarded'"))
        let output = try await stream.readToEnd()
        await stream.close()
        await link.close()
        return String(decoding: output, as: UTF8.self)
    }

    @Test func aNamedBinaryIsPassedAndALoginShellIsNeverAllowed() async throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let binary = try makeBinary(named: "herdr-dev", in: home)
        #expect(try await locate(home: home, named: binary) == "\(binary) guarded")
        #expect(try await locate(home: home, named: nil) == " guarded")
    }
}

/// A stream being made while the link closes. `closeAll` saw only its placeholder, and the stream was attached after it and outlived
/// the link, which a Reload then left running.
@Suite struct StreamRegistryTests {
    @Test func aStreamAttachedAfterCloseAllIsRefused() async throws {
        let registry = StreamRegistry(limit: 4)
        let registration = try registry.reserve()
        await registry.closeAll()
        #expect(!registration.attach { }, "the caller has to close it")
        #expect(registry.openCount == 0)
        #expect(throws: HostLinkError.closed) { _ = try registry.reserve() }
    }
}

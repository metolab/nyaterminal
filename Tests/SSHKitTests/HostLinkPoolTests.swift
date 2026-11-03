import Domain
import Foundation
import HostLink
import SSHHostLink
import SSHKit
import Testing
import Vault

/// A link to a fixture, with its key in a vault, the way the app builds one.
private struct Harness {
    let fixture: SshdFixture
    let link: SSHHostLink
    let knownHosts: KnownHostsStore
    let vault: KeyVault
    let secrets: InMemorySecretStore

    init(
        fixture: SshdFixture? = nil,
        options: SSHHostLinkOptions = .trustingFirstUse,
        keepalive: KeepaliveSettings = .standard,
        socks5: Socks5Settings? = nil
    ) async throws {
        let fixture = try fixture ?? SshdFixture()
        let secrets = InMemorySecretStore()
        let vault = KeyVault(store: secrets)
        let key = try await vault.importKey(name: "fixture", pem: try Data(contentsOf: fixture.userKeyPath))
        let knownHosts = KnownHostsStore(store: secrets)
        let host = Domain.Host(
            name: "fixture", address: "127.0.0.1", port: fixture.port, user: fixture.user,
            auth: .privateKey(keyID: key.id), herdrSession: "nyatest", socks5: socks5, keepalive: keepalive
        )
        self.fixture = fixture
        self.secrets = secrets
        self.vault = vault
        self.knownHosts = knownHosts
        self.link = SSHHostLink(host: host, keys: vault, secrets: secrets, knownHosts: knownHosts, options: options)
    }
}

private func hostLinkError(_ body: () async throws -> Void) async -> HostLinkError? {
    do {
        try await body()
        return nil
    } catch let error as HostLinkError {
        return error
    } catch {
        Issue.record("not a HostLinkError: \(error)")
        return nil
    }
}

private func runToEnd(_ link: SSHHostLink, _ command: String) async throws -> (String, Int32?) {
    let stream = try await link.exec(RemoteCommand(loginShellLine: command))
    let output = try await stream.readToEnd()
    let status = try await stream.exitStatus()
    await stream.close()
    return (String(decoding: output, as: UTF8.self), status?.code)
}

@Suite(.enabled(if: SshdFixture.isAvailable), .timeLimit(.minutes(3)))
struct SSHHostLinkTests {
    @Test func execAndSocketThroughTheSeam() async throws {
        let harness = try await Harness()
        let echo = try UnixEchoServer()
        let result = try await runToEnd(harness.link, "echo seam")
        #expect(result.0.hasSuffix("seam\n"))
        #expect(result.1 == 0)
        let socket = try await harness.link.openSocket(RemotePath(echo.path))
        try await socket.write(Data("x".utf8))
        #expect(try await socket.read() == Data("x".utf8))
        #expect(try await socket.exitStatus() == nil)
        await socket.close()
        await harness.link.close()
    }

    @Test func homeIsReadOnceForAConnectionSet() async throws {
        let harness = try await Harness()
        let home = try await harness.link.home()
        #expect(home.value == harness.fixture.home.path)
        let sessions = { harness.fixture.logText.components(separatedBy: "Starting session").count }
        try await Task.sleep(for: .milliseconds(500))
        let afterFirst = sessions()
        #expect(afterFirst > 1)
        for _ in 0..<3 { #expect(try await harness.link.home() == home) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(sessions() == afterFirst)
        await harness.link.close()
    }

    @Test func relativeSocketPathsBecomeAbsolute() async throws {
        let harness = try await Harness()
        let echo = try UnixEchoServerAt(directory: harness.fixture.home)
        let socket = try await harness.link.openSocket(RemotePath("~/\(echo.name)"))
        try await socket.write(Data("y".utf8))
        #expect(try await socket.read() == Data("y".utf8))
        await socket.close()
        let relative = try await harness.link.openSocket(RemotePath(echo.name))
        await relative.close()
        await harness.link.close()
    }

    @Test func errorsCrossTheSeamTyped() async throws {
        let harness = try await Harness()
        let error = await hostLinkError { _ = try await harness.link.openSocket(RemotePath("/tmp/nya-nothing-here")) }
        guard case .channelRefused = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
        await harness.link.close()
        #expect(await hostLinkError { _ = try await runToEnd(harness.link, "true") } == .closed)
    }

    @Test func hostKeyIsTrustedOnFirstUseThenPinned() async throws {
        let harness = try await Harness()
        try await harness.link.testConnection()
        let record = try await harness.knownHosts.record(host: "127.0.0.1", port: harness.fixture.port)
        #expect(record?.fingerprint == (try harness.fixture.hostFingerprint()))
        await harness.link.close()

        let pinned = KnownHost(host: "127.0.0.1", port: harness.fixture.port, algorithm: "ssh-ed25519", fingerprint: "SHA256:other")
        try await harness.knownHosts.trust(pinned)
        let second = SSHHostLink(
            host: try await hostFor(harness), keys: harness.vault, secrets: harness.secrets, knownHosts: harness.knownHosts
        )
        let error = await hostLinkError { try await second.testConnection() }
        guard case .hostKeyChanged(let expected, let presented) = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(expected == "SHA256:other")
        #expect(presented.algorithm == "ssh-ed25519")
    }

    @Test func requireKnownRefusesAnUnknownHost() async throws {
        var options = SSHHostLinkOptions.trustingFirstUse
        options.hostKeyPolicy = .requireKnown
        let harness = try await Harness(options: options)
        let error = await hostLinkError { try await harness.link.testConnection() }
        guard case .hostKeyUnknown(let key) = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(key.fingerprint == (try harness.fixture.hostFingerprint()))
    }

    @Test func missingKeyIsAConfigurationError() async throws {
        let fixture = try SshdFixture()
        let secrets = InMemorySecretStore()
        let host = Domain.Host(
            name: "x", address: "127.0.0.1", port: fixture.port, user: fixture.user, auth: .privateKey(keyID: UUID())
        )
        let link = SSHHostLink(
            host: host, keys: KeyVault(store: secrets), secrets: secrets, knownHosts: KnownHostsStore(store: secrets),
            options: .trustingFirstUse
        )
        let error = await hostLinkError { try await link.testConnection() }
        guard case .configuration = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
    }

    @Test func wrongKeyIsAuthFailed() async throws {
        let fixture = try SshdFixture()
        let secrets = InMemorySecretStore()
        let vault = KeyVault(store: secrets)
        let stranger = try await vault.generateEd25519(name: "stranger")
        let host = Domain.Host(
            name: "x", address: "127.0.0.1", port: fixture.port, user: fixture.user, auth: .privateKey(keyID: stranger.id)
        )
        let link = SSHHostLink(
            host: host, keys: vault, secrets: secrets, knownHosts: KnownHostsStore(store: secrets), options: .trustingFirstUse
        )
        let error = await hostLinkError { try await link.testConnection() }
        guard case .authenticationFailed = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
    }

    @Test func proxyFailureCrossesTheSeam() async throws {
        let port = try TestSockets.freePort()
        let harness = try await Harness(socks5: Socks5Settings(host: "127.0.0.1", port: port))
        let error = await hostLinkError { try await harness.link.testConnection() }
        guard case .proxyFailure = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
    }

    @Test func worksThroughAnAuthenticatedProxyWithSecretFromTheStore() async throws {
        let proxy = try Socks5TestServer(credentials: .init(username: "u", password: "stored"))
        let harness = try await Harness(socks5: Socks5Settings(host: "127.0.0.1", port: proxy.port, username: "u", passwordSecretID: "proxy"))
        await harness.secrets.write(Data("stored".utf8), account: "proxy")
        try await harness.link.testConnection()
        #expect(proxy.targets.count == 1)
        await harness.link.close()
    }

    @Test func networkDownIsReported() async throws {
        let harness = try await Harness()
        harness.fixture.kill()
        let error = await hostLinkError { try await harness.link.testConnection() }
        guard case .networkUnreachable = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
    }

    @Test func cancellationCrossesTheSeam() async throws {
        let harness = try await Harness()
        let stream = try await harness.link.exec(RemoteCommand(loginShellLine: "sleep 30"))
        let task = Task { try await stream.read() }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        #expect(await hostLinkError { _ = try await task.value } == .cancelled)
        await harness.link.close()
    }

    private func hostFor(_ harness: Harness) async throws -> Domain.Host {
        let key = try await harness.vault.keys()[0]
        return Domain.Host(
            name: "fixture", address: "127.0.0.1", port: harness.fixture.port, user: harness.fixture.user,
            auth: .privateKey(keyID: key.id)
        )
    }
}

@Suite(.enabled(if: SshdFixture.isAvailable), .timeLimit(.minutes(3)))
struct ConnectionPoolTests {
    /// sshd allows 10 sessions per connection by default, and this needs 40 at the same time.
    @Test func manyChannelsPastMaxSessionsAllRun() async throws {
        let harness = try await Harness()
        let streams = try await withThrowingTaskGroup(of: (any ByteStream).self) { group in
            for _ in 0..<40 {
                group.addTask { try await harness.link.exec(RemoteCommand(loginShellLine: "cat")) }
            }
            var opened: [any ByteStream] = []
            for try await stream in group { opened.append(stream) }
            return opened
        }
        #expect(streams.count == 40)
        #expect(await harness.link.connectionCount >= 5)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, stream) in streams.enumerated() {
                group.addTask {
                    let message = Data("stream \(index)\n".utf8)
                    try await stream.write(message)
                    try await stream.closeWrite()
                    #expect(try await stream.readToEnd() == message)
                    #expect(try await stream.exitStatus()?.code == 0)
                    await stream.close()
                }
            }
            try await group.waitForAll()
        }
        await harness.link.close()
    }

    @Test func aServerLimitBelowTheBudgetIsDiscovered() async throws {
        let fixture = try SshdFixture(options: .init(maxSessions: 3))
        let harness = try await Harness(fixture: fixture)
        var streams: [any ByteStream] = []
        for _ in 0..<12 { streams.append(try await harness.link.exec(RemoteCommand(loginShellLine: "sleep 30"))) }
        #expect(await harness.link.connectionCount >= 4)
        for stream in streams { await stream.close() }
        await harness.link.close()
    }

    @Test func limitsAreReportedWhenAllConnectionsAreFull() async throws {
        var options = SSHHostLinkOptions.trustingFirstUse
        options.sessionBudget = 2
        options.maxConnections = 2
        let harness = try await Harness(options: options)
        var streams: [any ByteStream] = []
        for _ in 0..<4 { streams.append(try await harness.link.exec(RemoteCommand(loginShellLine: "sleep 30"))) }
        let error = await hostLinkError { _ = try await harness.link.exec(RemoteCommand(loginShellLine: "sleep 30")) }
        guard case .channelRefused = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
        for stream in streams { await stream.close() }
        // A closed stream's slot is available again straight away.
        #expect(try await runToEnd(harness.link, "echo again").1 == 0)
        await harness.link.close()
    }

    @Test func idleExtraConnectionsCloseAndTheFirstStays() async throws {
        var options = SSHHostLinkOptions.trustingFirstUse
        options.sessionBudget = 2
        options.idleTimeout = .milliseconds(300)
        let harness = try await Harness(options: options)
        var streams: [any ByteStream] = []
        for _ in 0..<6 { streams.append(try await harness.link.exec(RemoteCommand(loginShellLine: "sleep 30"))) }
        #expect(await harness.link.connectionCount == 3)
        for stream in streams { await stream.close() }
        #expect(await eventually { await harness.link.connectionCount == 1 })
        #expect(try await runToEnd(harness.link, "echo still").1 == 0)
        #expect(await harness.link.connectionCount == 1)
        await harness.link.close()
    }

    @Test func extraConnectionsInUseStayUp() async throws {
        var options = SSHHostLinkOptions.trustingFirstUse
        options.sessionBudget = 1
        options.idleTimeout = .milliseconds(200)
        let harness = try await Harness(options: options)
        let first = try await harness.link.exec(RemoteCommand(loginShellLine: "sleep 30"))
        let second = try await harness.link.exec(RemoteCommand(loginShellLine: "sleep 30"))
        try await Task.sleep(for: .seconds(1))
        #expect(await harness.link.connectionCount == 2)
        await first.close()
        await second.close()
        await harness.link.close()
    }

    @Test func socketsStayOnTheFirstConnectionHoweverManyExecsThereAre() async throws {
        var options = SSHHostLinkOptions.trustingFirstUse
        options.sessionBudget = 1
        let harness = try await Harness(options: options)
        let echo = try UnixEchoServer()
        var streams: [any ByteStream] = []
        for _ in 0..<3 { streams.append(try await harness.link.exec(RemoteCommand(loginShellLine: "sleep 30"))) }
        let before = await harness.link.connectionCount
        var sockets: [any ByteStream] = []
        for _ in 0..<15 { sockets.append(try await harness.link.openSocket(RemotePath(echo.path))) }
        #expect(await harness.link.connectionCount == before)
        for stream in streams + sockets { await stream.close() }
        await harness.link.close()
    }

    @Test func aDeadSetReconnectsOnTheNextCallAndReadsHomeAgain() async throws {
        let fixture = try SshdFixture()
        let harness = try await Harness(fixture: fixture)
        #expect(try await harness.link.home().value == fixture.home.path)
        fixture.kill()
        #expect(await eventually { await harness.link.connectionCount == 0 })
        try fixture.restartOnSamePort()
        #expect(try await harness.link.home().value == fixture.home.path)
        #expect(try await runToEnd(harness.link, "echo back").1 == 0)
        await harness.link.close()
    }

    @Test func concurrentFirstCallsShareOneDial() async throws {
        let harness = try await Harness()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<5 { group.addTask { _ = try await harness.link.home() } }
            try await group.waitForAll()
        }
        #expect(await harness.link.connectionCount == 1)
        await harness.link.close()
    }

    @Test func cancellingOneWaiterDoesNotDisturbAnother() async throws {
        let harness = try await Harness()
        let cancelled = Task { try await harness.link.home() }
        let kept = Task { try await harness.link.home() }
        cancelled.cancel()
        _ = await cancelled.result
        #expect(try await kept.value.value == harness.fixture.home.path)
        await harness.link.close()
    }

    @Test func closingALinkReleasesEverything() async throws {
        let harness = try await Harness()
        let stream = try await harness.link.exec(RemoteCommand(loginShellLine: "sleep 30"))
        let fileSystem = try await harness.link.fileSystem()
        _ = try await fileSystem.home()
        #expect(await harness.link.hasFileSystemConnection)
        let reading = Task { try await stream.read() }
        await harness.link.close()
        #expect(await hostLinkError { _ = try await reading.value } != nil)
        let port = harness.fixture.port
        #expect(await eventually {
            ThreadCPU.threadCount(namePrefix: "nya-ssh 127.0.0.1:\(port)") == 0
                && Descriptors.socketCount(peerPort: port) == 0
        })
    }
}

@Suite(.enabled(if: SshdFixture.isAvailable), .timeLimit(.minutes(3)))
struct RemoteFileSystemTests {
    @Test func theSeamCoversAFileSystemWorkout() async throws {
        let harness = try await Harness()
        let fileSystem = try await harness.link.fileSystem()
        let root = RemotePath(harness.fixture.directory.appendingPathComponent("fs").path)
        try await fileSystem.makeDirectory(root)
        let file = root.appending("a.txt")

        let writer = try await fileSystem.openWrite(file, mode: .createNew)
        try await writer.write(Data("contents".utf8))
        try await writer.finish()
        #expect(try await fileSystem.stat(file).size == 8)
        #expect(try await fileSystem.stat(file).type == .file)
        #expect(try await fileSystem.stat(file).modified != nil)
        #expect(try await fileSystem.list(root).map(\.name) == ["a.txt"])

        await #expect(throws: HostLinkError.fileSystem(.notFound, path: root.appending("nope").value)) {
            _ = try await fileSystem.stat(root.appending("nope"))
        }

        let reader = try await fileSystem.openRead(file, offset: 3)
        #expect(try await reader.read() == Data("tents".utf8))
        await reader.close()

        try await fileSystem.rename(file, to: root.appending("b.txt"), overwrite: false)
        try await fileSystem.removeFile(root.appending("b.txt"))
        try await fileSystem.removeDirectory(root)
        await harness.link.close()
    }

    @Test func aConflictIsTheCaseTransfersHandle() async throws {
        let harness = try await Harness()
        let fileSystem = try await harness.link.fileSystem()
        let file = RemotePath(harness.fixture.directory.appendingPathComponent("conflict").path)
        let writer = try await fileSystem.openWrite(file, mode: .createNew)
        try await writer.finish()
        do {
            _ = try await fileSystem.openWrite(file, mode: .createNew)
            Issue.record("should have failed")
        } catch let error as HostLinkError {
            guard case .fileSystem = error else {
                Issue.record("got \(error)")
                return
            }
        }
        await harness.link.close()
    }

    @Test func sftpIsADedicatedConnection() async throws {
        let harness = try await Harness()
        #expect(try await runToEnd(harness.link, "true").1 == 0)
        #expect(await harness.link.connectionCount == 1)
        #expect(!(await harness.link.hasFileSystemConnection))
        let fileSystem = try await harness.link.fileSystem()
        _ = try await fileSystem.home()
        #expect(await harness.link.connectionCount == 1)
        #expect(await harness.link.hasFileSystemConnection)
        await harness.link.close()
    }

    @Test func sftpConnectionClosesWhenIdleAndComesBackOnDemand() async throws {
        var options = SSHHostLinkOptions.trustingFirstUse
        options.idleTimeout = .milliseconds(300)
        let harness = try await Harness(options: options)
        let fileSystem = try await harness.link.fileSystem()
        _ = try await fileSystem.home()
        #expect(await eventually { !(await harness.link.hasFileSystemConnection) })
        _ = try await fileSystem.home()
        #expect(await harness.link.hasFileSystemConnection)
        await harness.link.close()
    }

    @Test func anOpenFileKeepsTheSftpConnection() async throws {
        var options = SSHHostLinkOptions.trustingFirstUse
        options.idleTimeout = .milliseconds(200)
        let harness = try await Harness(options: options)
        let fileSystem = try await harness.link.fileSystem()
        let file = RemotePath(harness.fixture.directory.appendingPathComponent("held").path)
        let writer = try await fileSystem.openWrite(file)
        try await Task.sleep(for: .seconds(1))
        #expect(await harness.link.hasFileSystemConnection)
        try await writer.write(Data("still works".utf8))
        try await writer.finish()
        await harness.link.close()
    }

    @Test func largeSeamTransferIntegrity() async throws {
        let harness = try await Harness()
        let fileSystem = try await harness.link.fileSystem()
        let file = RemotePath(harness.fixture.directory.appendingPathComponent("large").path)
        var pattern = PatternBytes(seed: 7)
        var original = Data()
        let writer = try await fileSystem.openWrite(file)
        for _ in 0..<24 {
            let piece = pattern.next(1 << 20)
            original.append(piece)
            try await writer.write(piece)
        }
        try await writer.finish()
        let reader = try await fileSystem.openRead(file)
        var copy = Data()
        while let chunk = try await reader.read() { copy.append(chunk) }
        await reader.close()
        #expect(copy == original)
        await harness.link.close()
    }
}

@Suite(.enabled(if: SshdFixture.isAvailable), .timeLimit(.minutes(3)))
struct AuthorizedKeysInstallTests {
    @Test func installingThenLoggingInWithTheNewKey() async throws {
        let harness = try await Harness()
        let vault = harness.vault
        let newKey = try await vault.generateEd25519(name: "new", comment: "installed key")
        #expect(try await harness.link.installPublicKey(newKey.publicKeyLine) == .added)
        await harness.link.close()

        let host = Domain.Host(
            name: "x", address: "127.0.0.1", port: harness.fixture.port, user: harness.fixture.user,
            auth: .privateKey(keyID: newKey.id)
        )
        let viaNewKey = SSHHostLink(host: host, keys: vault, secrets: harness.secrets, knownHosts: harness.knownHosts)
        #expect(try await runToEnd(viaNewKey, "echo in").0.hasSuffix("in\n"))
        await viaNewKey.close()
    }

    @Test func installingTwiceAddsOnce() async throws {
        let harness = try await Harness()
        let key = try await harness.vault.generateEd25519(name: "k", comment: "c")
        #expect(try await harness.link.installPublicKey(key.publicKeyLine) == .added)
        #expect(try await harness.link.installPublicKey(key.publicKeyLine) == .alreadyPresent)
        let lines = try String(contentsOf: harness.fixture.authorizedKeysPath, encoding: .utf8)
            .split(separator: "\n").filter { $0.contains(key.publicKeyLine) }
        #expect(lines.count == 1)
        await harness.link.close()
    }

    @Test func theSameKeyWithAnotherCommentIsTheSameKey() async throws {
        let harness = try await Harness()
        let key = try OpenSSHPrivateKey.generateEd25519(comment: "first comment")
        #expect(try await harness.link.installPublicKey(key.publicKeyLine) == .added)
        let other = "\(key.algorithm) \(key.publicKeyBlob.base64EncodedString()) another"
        #expect(try await harness.link.installPublicKey(other) == .alreadyPresent)
        let bare = "\(key.algorithm) \(key.publicKeyBlob.base64EncodedString())"
        #expect(try await harness.link.installPublicKey(bare) == .alreadyPresent)
        await harness.link.close()
    }

    /// Only an active line without options is the key being there. Text anywhere in a line used to count, so a commented-out
    /// key was "present" and nothing was added, and a restricted one said nothing of its restriction.
    @Test(arguments: [
        ("# %@", AuthorizedKeysResult.added),
        ("#%@", .added),
        ("restrict %@", .presentWithOptions),
        (#"command="/bin/true",no-pty %@"#, .presentWithOptions),
        ("  %@", .alreadyPresent),
    ])
    func whatIsActiveDecides(template: String, expected: AuthorizedKeysResult) async throws {
        let harness = try await Harness()
        let key = try OpenSSHPrivateKey.generateEd25519(comment: "mine")
        try harness.fixture.addAuthorizedKey(line: template.replacingOccurrences(of: "%@", with: key.publicKeyLine))
        let before = try String(contentsOf: harness.fixture.authorizedKeysPath, encoding: .utf8)
        #expect(try await harness.link.installPublicKey(key.publicKeyLine) == expected)
        let after = try String(contentsOf: harness.fixture.authorizedKeysPath, encoding: .utf8)
        if expected == .added {
            #expect(after.split(separator: "\n").contains { $0 == key.publicKeyLine }, "an active line now")
        } else {
            #expect(after == before, "nothing changed")
        }
        await harness.link.close()
    }

    @Test func aPrefixOfAnotherKeyIsNotThatKey() async throws {
        let harness = try await Harness()
        let key = try OpenSSHPrivateKey.generateEd25519(comment: "")
        let blob = key.publicKeyBlob.base64EncodedString()
        let prefix = String(blob.prefix(40))
        #expect(try await harness.link.installPublicKey("\(key.algorithm) \(blob) x") == .added)
        #expect(try await harness.link.installPublicKey("\(key.algorithm) \(prefix)") == .added)
        await harness.link.close()
    }

    @Test func hostileCommentsStayData() async throws {
        let harness = try await Harness()
        let canary = harness.fixture.directory.appendingPathComponent("pwned")
        let comment = #"it's "x" `touch \#(canary.path)` $(touch \#(canary.path)); * ~ \ %s"#
        let key = try OpenSSHPrivateKey.generateEd25519(comment: comment)
        #expect(try await harness.link.installPublicKey(key.publicKeyLine) == .added)
        #expect(!FileManager.default.fileExists(atPath: canary.path))
        let contents = try String(contentsOf: harness.fixture.authorizedKeysPath, encoding: .utf8)
        #expect(contents.contains(key.publicKeyLine))
        await harness.link.close()
    }

    @Test(arguments: [
        "", "not a key", "ssh-ed25519", "ssh-ed25519 !!!notbase64!!!",
        "ssh-ed25519 AAAA comment\ninjected-line", "command=\"x\" ssh-ed25519 AAAA",
        "ssh-dss AAAA", "ssh-ed25519 AAAA tab\tcomment",
    ])
    func badLinesAreRefusedBeforeAnythingRuns(line: String) async throws {
        let harness = try await Harness()
        let before = try Data(contentsOf: harness.fixture.authorizedKeysPath)
        let error = await hostLinkError { try await harness.link.installPublicKey(line) }
        guard case .configuration = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(try Data(contentsOf: harness.fixture.authorizedKeysPath) == before)
        await harness.link.close()
    }

    @Test func createsTheFileAndDirectoryWithStrictPermissions() async throws {
        let harness = try await Harness()
        let ssh = harness.fixture.home.appendingPathComponent(".ssh")
        // Log in first since this removes the file that made that possible.
        try await harness.link.testConnection()
        try FileManager.default.removeItem(at: ssh)
        let key = try OpenSSHPrivateKey.generateEd25519(comment: "fresh")
        #expect(try await harness.link.installPublicKey(key.publicKeyLine) == .added)
        let attributes = try FileManager.default.attributesOfItem(atPath: ssh.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o700)
        let file = try FileManager.default.attributesOfItem(atPath: harness.fixture.authorizedKeysPath.path)
        #expect((file[.posixPermissions] as? Int) == 0o600)
        #expect(try String(contentsOf: harness.fixture.authorizedKeysPath, encoding: .utf8) == key.publicKeyLine + "\n")
        await harness.link.close()
    }

    @Test func aFileWithoutAFinalNewlineStaysValid() async throws {
        let harness = try await Harness()
        let path = harness.fixture.authorizedKeysPath
        let original = try String(contentsOf: path, encoding: .utf8).trimmingCharacters(in: .newlines)
        try original.write(to: path, atomically: true, encoding: .utf8)
        let key = try OpenSSHPrivateKey.generateEd25519(comment: "next")
        #expect(try await harness.link.installPublicKey(key.publicKeyLine) == .added)
        let lines = try String(contentsOf: path, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.contains { $0 == key.publicKeyLine })
        #expect(lines.contains { $0 == original })
        await harness.link.close()
    }

    @Test func tightensLoosePermissions() async throws {
        let harness = try await Harness()
        let path = harness.fixture.authorizedKeysPath
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: path.path)
        let key = try OpenSSHPrivateKey.generateEd25519(comment: "x")
        _ = try await harness.link.installPublicKey(key.publicKeyLine)
        let file = try FileManager.default.attributesOfItem(atPath: path.path)
        #expect((file[.posixPermissions] as? Int) == 0o600)
        await harness.link.close()
    }
}

/// A Unix socket server inside the fixture's home.
private final class UnixEchoServerAt: @unchecked Sendable {
    let name = "e\(UUID().uuidString.prefix(4)).sock"
    private let server: UnixEchoServer

    init(directory: URL) throws {
        server = try UnixEchoServer()
        try FileManager.default.createSymbolicLink(
            atPath: directory.appendingPathComponent(name).path, withDestinationPath: server.path
        )
    }
}

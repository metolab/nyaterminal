import Darwin
import Domain
import Foundation
import HostLink
@testable import SSHHostLink
import SSHKit
import Testing
import Vault

/// The SFTP connection when what is behind it goes wrong while SSH itself stays up: `sftp-server` exits or stops, a call is stuck, a
/// dial is still running at close. See "SSHHostLink pool" in docs/ARCHITECTURE.md.
@Suite(.enabled(if: SshdFixture.isAvailable), .timeLimit(.minutes(2)))
struct SFTPRecoveryTests {
    private struct Rig {
        let fixture: SshdFixture
        let link: SSHHostLink

        init(options: SSHHostLinkOptions = .trustingFirstUse, fixture fixtureOptions: SshdFixture.Options = .init()) async throws {
            fixture = try SshdFixture(options: fixtureOptions)
            let secrets = InMemorySecretStore()
            let vault = KeyVault(store: secrets)
            let key = try await vault.importKey(name: "fixture", pem: try Data(contentsOf: fixture.userKeyPath))
            let host = Domain.Host(
                name: "fixture", address: "127.0.0.1", port: fixture.port, user: fixture.user, auth: .privateKey(keyID: key.id)
            )
            link = SSHHostLink(
                host: host, keys: vault, secrets: secrets, knownHosts: KnownHostsStore(store: secrets), options: options
            )
        }

        var directory: RemotePath { RemotePath(fixture.directory.path) }

        /// This fixture's `sftp-server` processes, found below its own sshd only.
        func sftpServers() throws -> Set<pid_t> {
            guard let sshd = fixture.pid else { return [] }
            return Set(try SshdFixture.descendants(of: sshd).filter { pid in
                try Shell.run("/bin/ps", ["-o", "comm=", "-p", String(pid)], timeout: 5).contains("sftp-server")
            })
        }
    }

    /// sshd keeps the connection when `sftp-server` exits. A call whose request went out before that waited for ever: libssh2 answers
    /// EAGAIN at the channel's end, and the cached client was handed out again for every later call.
    @Test func anEndedSubsystemFailsItsCallAndIsOpenedAgain() async throws {
        let rig = try await Rig()
        let fileSystem = try await rig.link.fileSystem()
        _ = try await fileSystem.list(rig.directory)
        let first = await rig.link.pool.sftpConnectionForTesting
        let servers = try rig.sftpServers()
        try #require(servers.count == 1)
        // Stopped first, so that the request is surely sent and never answered, then ended.
        for pid in servers { kill(pid, SIGSTOP) }
        let call = Task { try await fileSystem.list(rig.directory) }
        try await Task.sleep(for: .milliseconds(300))
        for pid in servers { kill(pid, SIGKILL) }
        let started = ContinuousClock.now
        await #expect(throws: HostLinkError.self) { _ = try await call.value }
        #expect(ContinuousClock.now - started < .seconds(10), "well before the call's own bound of a minute")
        _ = try await fileSystem.list(rig.directory)
        let second = await rig.link.pool.sftpConnectionForTesting
        #expect(second != nil && second !== first, "a new connection for a new subsystem")
        #expect(first?.isAlive == false, "the old one was given up")
        await rig.link.close()
    }

    /// A stopped `sftp-server` answers nothing, while sshd answers the keepalive. A call is bounded, gives its connection up, and the
    /// next call gets a new one.
    @Test func aStoppedServerTimesOutAndTheNextCallGetsANewConnection() async throws {
        var options = SSHHostLinkOptions.trustingFirstUse
        options.sftpCallTimeout = .seconds(2)
        let rig = try await Rig(options: options)
        let fileSystem = try await rig.link.fileSystem()
        _ = try await fileSystem.list(rig.directory)
        let stopped = try rig.sftpServers()
        try #require(stopped.count == 1)
        for pid in stopped { kill(pid, SIGSTOP) }
        defer { for pid in stopped { kill(pid, SIGKILL) } }
        let started = ContinuousClock.now
        await #expect(throws: HostLinkError.self) { _ = try await fileSystem.list(rig.directory) }
        #expect(ContinuousClock.now - started < .seconds(10))
        _ = try await fileSystem.list(rig.directory)
        #expect(try rig.sftpServers().subtracting(stopped).count == 1, "a new sftp-server answered")
        await rig.link.close()
    }

    /// Giving up on a stuck call closes that call's connection. It used to close whichever was current, which by then could be
    /// a healthy one that another part of the app was using.
    @Test func abandoningClosesTheStuckConnectionAndNotTheCurrentOne() async throws {
        let rig = try await Rig()
        let stuck = try await rig.link.fileSystem()
        _ = try await stuck.list(rig.directory)
        for pid in try rig.sftpServers() { kill(pid, SIGKILL) }
        try await Task.sleep(for: .milliseconds(300))
        let other = try await rig.link.fileSystem()
        _ = try? await other.list(rig.directory)
        _ = try await other.list(rig.directory)
        let current = try #require(await rig.link.pool.sftpConnectionForTesting)
        await stuck.abandonConnection()
        #expect(current.isAlive, "the healthy connection stayed")
        #expect(await rig.link.pool.sftpConnectionForTesting === current)
        _ = try await other.list(rig.directory)
        await rig.link.close()
    }

    /// The pool hands out a client with its lease already taken. Taken by the caller afterwards, the reaper could close the connection
    /// in between, under the first call after a quiet spell.
    @Test func aClientHandedOutIsNotReapedUnderItsCaller() async throws {
        var options = SSHHostLinkOptions.trustingFirstUse
        options.idleTimeout = .milliseconds(200)
        let rig = try await Rig(options: options)
        let (_, opening) = try await rig.link.pool.sftpClient()
        opening.end()
        // Handed out again from the pool's cache, which is where the lease used to be the caller's to take.
        let (client, lease) = try await rig.link.pool.sftpClient()
        try await Task.sleep(for: .milliseconds(600))
        #expect(client.isAlive, "reaped while handed out")
        lease.end()
        #expect(await eventually { !(await rig.link.hasFileSystemConnection) }, "and reaped once given back")
        await rig.link.close()
    }

    /// A refusal lowers a connection's budget for a while. For good, one refusal while a channel was closing kept it low for ever.
    @Test func aRefusalLowersTheBudgetForAWhileOnly() async throws {
        var options = SSHHostLinkOptions.trustingFirstUse
        options.maxConnections = 1
        options.sessionBudget = 3
        options.refusalMemory = .milliseconds(500)
        let rig = try await Rig(options: options, fixture: .init(maxSessions: 1))
        let held = try await rig.link.exec(RemoteCommand(loginShellLine: "sleep 30"))
        await #expect(throws: HostLinkError.self) { _ = try await rig.link.exec(RemoteCommand(loginShellLine: "true")) }
        #expect(await rig.link.pool.budgetsForTesting == [1], "sshd's answer holds for now")
        try await Task.sleep(for: .milliseconds(700))
        #expect(await rig.link.pool.budgetsForTesting == [3], "and not for ever")
        await held.close()
        await rig.link.close()
    }

    /// `close` used to return with a dial still running, whose connection and thread outlived it.
    @Test func closingWaitsForADialInFlight() async throws {
        let silent = try TestSockets.listen()
        defer { Darwin.close(silent.fd) }
        let secrets = InMemorySecretStore()
        let vault = KeyVault(store: secrets)
        let key = try await vault.generateEd25519(name: "k")
        let host = Domain.Host(
            name: "silent", address: "127.0.0.1", port: silent.port, user: "nobody", auth: .privateKey(keyID: key.id)
        )
        let link = SSHHostLink(
            host: host, keys: vault, secrets: secrets, knownHosts: KnownHostsStore(store: secrets), options: .trustingFirstUse
        )
        let attempt = Task { try await link.exec(RemoteCommand(loginShellLine: "true")) }
        #expect(
            await eventually { ThreadCPU.threadCount(namePrefix: "nya-ssh 127.0.0.1:\(silent.port)") == 1 },
            "the dial is in its handshake"
        )
        let started = ContinuousClock.now
        await link.close()
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(ThreadCPU.threadCount(namePrefix: "nya-ssh 127.0.0.1:\(silent.port)") == 0, "nothing of the dial is left")
        _ = await attempt.result
    }
}

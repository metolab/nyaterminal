import CryptoKit
import Darwin
import Domain
import Foundation
import HostLink
import SSHHostLink
import Testing
import Transfers
import Vault

/// A real sshd, a real `sftp-server` and real libssh2. Nothing here leaves the fixture's directory.
private struct StallRig {
    let fixture: SshdFixture
    let proxy: FaultProxy
    let link: SSHHostLink
    let shell: SSHHostLink
    let rig: FilesRig
    let local: URL

    init() async throws {
        fixture = try SshdFixture()
        proxy = try FaultProxy(target: fixture.port)
        let secrets = InMemorySecretStore()
        let keys = KeyVault(store: secrets)
        let knownHosts = KnownHostsStore(store: secrets)
        let key = try await keys.importKey(name: "lab", pem: Data(contentsOf: fixture.userKeyPath)).id
        let host = Domain.Host(
            name: "stall", address: "127.0.0.1", port: proxy.port, user: fixture.user, auth: .privateKey(keyID: key),
            keepalive: KeepaliveSettings(intervalSeconds: 2, maxMissed: 1)
        )
        let direct = Domain.Host(
            name: "shell", address: "127.0.0.1", port: fixture.port, user: fixture.user, auth: .privateKey(keyID: key)
        )
        for known in [host, direct] {
            try await knownHosts.trust(KnownHost(
                host: known.address, port: known.port, algorithm: "ssh-ed25519", fingerprint: try fixture.hostFingerprint()
            ))
        }
        link = SSHHostLink.forMachineRuntime(host: host, keys: keys, secrets: secrets, knownHosts: knownHosts)
        shell = SSHHostLink.forMachineRuntime(host: direct, keys: keys, secrets: secrets, knownHosts: knownHosts)
        let root = fixture.directory.appendingPathComponent("files").path
        rig = FilesRig(link: link, shell: shell, root: root, cut: {}, sha256Command: "shasum -a 256")
        try await rig.run("mkdir -p \(RemoteCommand.quoted(root))")
        local = FileManager.default.temporaryDirectory.appendingPathComponent("nya-stall-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
    }

    func finish() async {
        await link.close()
        await shell.close()
        try? FileManager.default.removeItem(at: local)
    }

    func makeFile(megabytes: Int) throws -> (URL, String) {
        let url = local.appendingPathComponent("big.bin")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var hash = SHA256()
        for index in 0..<megabytes {
            let chunk = Data(repeating: UInt8(truncatingIfNeeded: index &* 37), count: 1_048_576)
            hash.update(data: chunk)
            try handle.write(contentsOf: chunk)
        }
        return (url, hash.finalize().map { String(format: "%02x", $0) }.joined())
    }

    /// The `sftp-server` of this fixture, which is the only one below its sshd.
    func sftpServers() throws -> [pid_t] {
        let pid = try #require(fixture.pid)
        return try SshdFixture.descendants(of: pid).filter { child in
            try Shell.run("/bin/ps", ["-o", "comm=", "-p", String(child)], timeout: 5).contains("sftp-server")
        }
    }

    func limits(stall: Duration) -> TransferLimits {
        var limits = TransferLimits()
        limits.retryBase = .milliseconds(200)
        limits.retryMaximum = .seconds(1)
        limits.stallTimeout = stall
        return limits
    }
}

private func waitForBytes(_ center: TransferCenter, _ id: TransferID, on machine: MachineID, atLeast bytes: UInt64) async throws {
    let start = ContinuousClock.now
    while ContinuousClock.now - start < .seconds(60) {
        if let done = await center.record(id, on: machine)?.progress.bytesDone, done >= bytes { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw HostLinkError.timedOut("no bytes moved")
}

@Suite(.serialized, .timeLimit(.minutes(4)), .enabled(if: SshdFixture.isAvailable))
struct TransferStallE2ETests {
    /// The server's file process stops. The connection stays up and sshd goes on answering keepalives, so only the bound can tell.
    @Test func aStoppedFileServerWithAConnectionThatStaysUp() async throws {
        let lab = try await StallRig()
        let (file, digest) = try lab.makeFile(megabytes: 200)
        let center = TransferCenter(provider: lab.rig, limits: lab.limits(stall: .seconds(6)))
        let machine = lab.rig.machine
        let id = await center.enqueue(.upload(local: file, toDirectory: RemotePath(lab.rig.root), policy: .ask), on: machine)
        try await waitForBytes(center, id, on: machine, atLeast: 4_000_000)
        let servers = try lab.sftpServers()
        try #require(servers.count == 1, "found \(servers)")
        Darwin.kill(servers[0], SIGSTOP)
        let stopped = ContinuousClock.now
        let start = await center.record(id, on: machine)?.progress.bytesDone ?? 0
        await center.waitForAll(on: machine)
        Darwin.kill(servers[0], SIGKILL)
        let took = ContinuousClock.now - stopped
        let state = await center.record(id, on: machine)?.state
        print("[files-e2e] sftp-server stopped at \(start) bytes, \(String(describing: state)) \(took) later")
        #expect(await center.record(id, on: machine)?.state == .finished)
        #expect(took >= .seconds(5), "the bound and nothing else noticed: keepalives kept being answered")
        #expect(try await lab.rig.remoteSHA(lab.rig.root + "/big.bin") == digest)
        await lab.finish()
    }

    /// Nothing moves in either direction, and the connection does not close.
    @Test func aStalledRelayInTheMiddleOfATransfer() async throws {
        let lab = try await StallRig()
        let (file, digest) = try lab.makeFile(megabytes: 200)
        let center = TransferCenter(provider: lab.rig, limits: lab.limits(stall: .seconds(120)))
        let machine = lab.rig.machine
        let id = await center.enqueue(.upload(local: file, toDirectory: RemotePath(lab.rig.root), policy: .ask), on: machine)
        try await waitForBytes(center, id, on: machine, atLeast: 4_000_000)
        lab.proxy.stallExisting()
        let stalled = ContinuousClock.now
        await center.waitForAll(on: machine)
        print("[files-e2e] relay stalled, finished \(ContinuousClock.now - stalled) later, from the keepalive's bound of 4 s")
        #expect(await center.record(id, on: machine)?.state == .finished)
        #expect(try await lab.rig.remoteSHA(lab.rig.root + "/big.bin") == digest)
        await lab.finish()
    }

    /// And when no new connection gets anywhere either: it says so, instead of hanging.
    @Test func aRelayThatStaysStalledFailsTheTransferOutLoud() async throws {
        let lab = try await StallRig()
        let (file, _) = try lab.makeFile(megabytes: 200)
        var limits = lab.limits(stall: .seconds(6))
        limits.maxAttempts = 2
        let center = TransferCenter(provider: lab.rig, limits: limits)
        let machine = lab.rig.machine
        let id = await center.enqueue(.upload(local: file, toDirectory: RemotePath(lab.rig.root), policy: .ask), on: machine)
        try await waitForBytes(center, id, on: machine, atLeast: 4_000_000)
        lab.proxy.set(.stall)
        lab.proxy.stallExisting()
        let stalled = ContinuousClock.now
        await center.waitForAll(on: machine)
        print("[files-e2e] relay stays stalled, reported \(ContinuousClock.now - stalled) later")
        guard case .failed = await center.record(id, on: machine)?.state else {
            Issue.record("not reported: \(String(describing: await center.record(id, on: machine)?.state))")
            return
        }
        await lab.finish()
    }
}

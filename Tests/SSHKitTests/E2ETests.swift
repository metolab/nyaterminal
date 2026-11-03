import Domain
import Foundation
import HostLink
import SSHHostLink
import SSHKit
import Testing
import Vault

/// Against a real machine, and only when NYA_E2E_HOST is set. See docs/TESTING.md for what is allowed
/// there: these tests touch only herdr session `nyatest` and /tmp/nyatest, and remove both afterwards.
private struct E2ETarget {
    let host: String
    let port: UInt16
    let user: String
    let keyPath: String

    static var current: E2ETarget? {
        let environment = ProcessInfo.processInfo.environment
        guard let host = environment["NYA_E2E_HOST"], let user = environment["NYA_E2E_USER"],
              let key = environment["NYA_E2E_KEY_PATH"] else { return nil }
        return E2ETarget(
            host: host, port: UInt16(environment["NYA_E2E_PORT"] ?? "22") ?? 22, user: user,
            keyPath: (key as NSString).expandingTildeInPath
        )
    }

    func configuration(keepalive: SSHKeepalive = SSHKeepalive(interval: .seconds(15), maxMissed: 2)) throws -> SSHConfiguration {
        SSHConfiguration(
            host: host, port: port, user: user,
            authentication: .privateKey(pem: try Data(contentsOf: URL(fileURLWithPath: keyPath)), passphrase: nil),
            hostKeyVerifier: AcceptAnyHostKey(), keepalive: keepalive
        )
    }

    func link(options: SSHHostLinkOptions = .trustingFirstUse) async throws -> SSHHostLink {
        let secrets = InMemorySecretStore()
        let vault = KeyVault(store: secrets)
        let key = try await vault.importKey(name: "e2e", pem: try Data(contentsOf: URL(fileURLWithPath: keyPath)))
        let machine = Domain.Host(
            name: "e2e", address: host, port: port, user: user, auth: .privateKey(keyID: key.id), herdrSession: "nyatest"
        )
        return SSHHostLink(
            host: machine, keys: vault, secrets: secrets, knownHosts: KnownHostsStore(store: secrets), options: options
        )
    }
}

private let labRoot = "/tmp/nyatest"
private let herdr = "\"$HOME/.local/bin/herdr\" --session nyatest"

/// Gives a test a fresh directory under /tmp/nyatest, removed again whatever happens.
private func withLab(_ body: (SSHConnection, String) async throws -> Void) async throws {
    let target = try #require(E2ETarget.current)
    let connection = try await SSHConnection.connect(try target.configuration())
    let directory = "\(labRoot)/\(UUID().uuidString.prefix(8))"
    #expect(try await connection.capture("mkdir -p \(directory)").code == 0)
    do {
        try await body(connection, directory)
    } catch {
        _ = try? await connection.capture("rm -rf \(labRoot)")
        await connection.close()
        throw error
    }
    #expect(try await connection.capture("rm -rf \(labRoot)").code == 0)
    await connection.close()
}

@Suite(.serialized, .enabled(if: E2ETarget.current != nil), .timeLimit(.minutes(5)))
struct E2ETests {
    @Test func negotiatesModernAlgorithms() async throws {
        let target = try #require(E2ETarget.current)
        let connection = try await SSHConnection.connect(try target.configuration())
        let found = connection.negotiated
        print("""
        e2e negotiated: kex \(found.keyExchange), hostkey \(found.hostKey), \
        cipher \(found.cipherClientToServer)/\(found.cipherServerToClient), \
        mac \(found.macClientToServer)/\(found.macServerToClient), \
        comp \(found.compressionClientToServer)
        """)
        #expect(found.hostKey == "ssh-ed25519")
        #expect(found.keyExchange.contains("curve25519"))
        #expect(found.cipherClientToServer.contains("chacha20") || found.cipherClientToServer.contains("gcm"))
        await connection.close()
    }

    @Test func aStrangerKeyIsRefused() async throws {
        let target = try #require(E2ETarget.current)
        let stranger = try OpenSSHPrivateKey.generateEd25519(comment: "not authorized")
        var configuration = try target.configuration()
        configuration.authentication = .privateKey(pem: stranger.unencryptedPEM, passphrase: nil)
        let settings = configuration
        let error = await sshError { _ = try await SSHConnection.connect(settings) }
        guard case .authenticationFailed = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
    }

    @Test func execIntegrity() async throws {
        try await withLab { connection, directory in
            var pattern = PatternBytes(seed: 20)
            let data = pattern.next(16 * 1024 * 1024)
            let upload = try await connection.exec("cat > \(directory)/exec.bin")
            var offset = 0
            while offset < data.count {
                let piece = data[offset..<min(offset + (1 << 20), data.count)]
                try await upload.write(Data(piece))
                offset += piece.count
            }
            try await upload.closeWrite()
            #expect(try await upload.exitStatus().code == 0)
            let sum = try await connection.capture("sha256sum \(directory)/exec.bin")
            #expect(sum.output.hasPrefix(sha256Hex(data)))
            let download = try await connection.exec("cat \(directory)/exec.bin")
            #expect(try await download.readAll() == data)
        }
    }

    @Test func sftpWorkout() async throws {
        try await withLab { connection, directory in
            let client = try await connection.openSFTP()
            var pattern = PatternBytes(seed: 21)
            let data = pattern.next(16 * 1024 * 1024)
            let writer = try await client.openWrite("\(directory)/sftp.bin")
            try await writer.write(data)
            try await writer.finish()
            #expect(try await connection.capture("sha256sum \(directory)/sftp.bin").output.hasPrefix(sha256Hex(data)))
            let reader = try await client.openRead("\(directory)/sftp.bin")
            var copy = Data()
            while let chunk = try await reader.read() { copy.append(chunk) }
            await reader.close()
            #expect(copy == data)
            #expect(try await client.stat("\(directory)/sftp.bin").size == UInt64(data.count))
            #expect(try await client.list(directory).map(\.name) == ["sftp.bin"])
            try await client.rename("\(directory)/sftp.bin", to: "\(directory)/moved.bin")
            try await client.removeFile("\(directory)/moved.bin")
            #expect(try await client.realPath(".").hasPrefix("/"))
            await client.close()
        }
    }

    @Test func poolGoesPastMaxSessions() async throws {
        try await withLab { _, _ in
            let target = try #require(E2ETarget.current)
            let link = try await target.link()
            let streams = try await withThrowingTaskGroup(of: (any ByteStream).self) { group in
                for _ in 0..<25 { group.addTask { try await link.exec(RemoteCommand(loginShellLine: "cat")) } }
                var opened: [any ByteStream] = []
                for try await stream in group { opened.append(stream) }
                return opened
            }
            #expect(streams.count == 25)
            #expect(await link.connectionCount >= 3)
            for stream in streams {
                try await stream.write(Data("x".utf8))
                try await stream.closeWrite()
                #expect(try await stream.readToEnd() == Data("x".utf8))
                await stream.close()
            }
            await link.close()
        }
    }

    @Test func quietConnectionSurvivesKeepalive() async throws {
        let target = try #require(E2ETarget.current)
        let configuration = try target.configuration(keepalive: SSHKeepalive(interval: .seconds(3), maxMissed: 1))
        let connection = try await SSHConnection.connect(configuration)
        try await Task.sleep(for: .seconds(10))
        #expect(connection.isAlive)
        #expect(try await connection.capture("true").code == 0)
        await connection.close()
    }

    /// The whole seam on the path the product uses: `$HOME`, then RPC over a socket, session `nyatest` only.
    @Test func herdrRPCOverStreamlocal() async throws {
        let target = try #require(E2ETarget.current)
        let link = try await target.link()
        let start = try await link.exec(RemoteCommand(loginShellLine: "mkdir -p \(labRoot); (nohup \(herdr) server >/dev/null 2>&1 &) ; sleep 1"))
        _ = try await start.readToEnd()
        await start.close()
        do {
            for index in 0..<20 {
                let socket = try await link.openSocket(RemotePath("~/.config/herdr/sessions/nyatest/herdr.sock"))
                try await socket.write(Data("{\"id\":\"p\(index)\",\"method\":\"ping\",\"params\":{}}\n".utf8))
                let reply = String(bytes: try await socket.readToEnd(), encoding: .utf8) ?? ""
                #expect(reply.contains("\"id\":\"p\(index)\""))
                #expect(reply.contains("pong"))
                await socket.close()
            }
        } catch {
            try await stopLab(link)
            throw error
        }
        try await stopLab(link)
    }

    private func stopLab(_ link: SSHHostLink) async throws {
        let stop = try await link.exec(RemoteCommand(loginShellLine: "\(herdr) server stop; rm -rf \(labRoot) \"$HOME/.config/herdr/sessions/nyatest\"; rmdir \"$HOME/.config/herdr/sessions\" 2>/dev/null; true"))
        _ = try await stop.readToEnd()
        await stop.close()
        await link.close()
    }
}

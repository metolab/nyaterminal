import Domain
import Foundation
import HostLink
import SSHKit
import Vault

/// Proves a host's settings work, one stage at a time, on a connection of its own.
///
/// It never trusts a host key: an unknown or changed key ends the probe with a `.hostKey` failure,
/// for the user to decide on. Nothing is stored, and `temporarySecrets` are used only in memory, so
/// settings can be tried before they are saved.
public struct ConnectionProbe: Sendable {
    public typealias Report = @Sendable (ConnectionProbeEvent) -> Void

    private let keys: KeyVault
    private let secrets: any SecretStore
    private let knownHosts: KnownHostsStore

    public init(keys: KeyVault, secrets: any SecretStore, knownHosts: KnownHostsStore) {
        self.keys = keys
        self.secrets = secrets
        self.knownHosts = knownHosts
    }

    /// Runs to its end, reporting as it goes. The last event is `.finished` or `.failed`.
    public func run(host: Domain.Host, temporarySecrets: [String: Data] = [:], report: @escaping Report) async {
        let factory = ConnectionFactory(
            host: host,
            keys: keys,
            secrets: OverlaySecretStore(overlay: temporarySecrets, base: secrets),
            knownHosts: knownHosts,
            policy: .requireKnown,
            tuning: { configuration in
                configuration.connectTimeout = .seconds(15)
                configuration.handshakeTimeout = .seconds(15)
                configuration.channelOpenTimeout = .seconds(15)
                configuration.dialer = ReportingDialer(base: configuration.dialer, report: report)
                configuration.hostKeyVerifier = ReportingVerifier(base: configuration.hostKeyVerifier, report: report)
            }
        )
        do {
            report(.started(.dial))
            let connection = try await factory.connect()
            do {
                let found = try await Self.inspect(connection, report: report)
                await connection.close()
                report(.finished(found))
            } catch {
                await connection.close()
                throw error
            }
        } catch {
            report(.failed(HostLinkError.from(error)))
        }
    }

    private static func inspect(_ connection: SSHConnection, report: Report) async throws -> ConnectionProbeReport {
        report(.started(.openSession))
        let home = try await shell(Self.homeCommand, on: connection)
        report(.started(.locateHerdr))
        return await locateHerdr(home: home, on: connection)
    }

    /// Through `sh -c`, as every command the product sends, never as a line for the login shell: fish and csh refuse `for … do`, and
    /// a failure here reads as "herdr not found" while the runtime, which goes through `sh`, finds it. See `LoginShellTests`.
    static let homeCommand = RemoteCommand.script(#"printf %s "$HOME""#, name: "nya-home")
    static var locateCommand: RemoteCommand { .script(locateScript, name: "nya-locate") }

    /// The usual places. `--version` touches no session.
    private static let locateScript = [
        #"for p in "$(command -v herdr 2>/dev/null)" "$HOME/.local/bin/herdr" /usr/local/bin/herdr"#,
        #"/opt/homebrew/bin/herdr; do if [ -n "$p" ] && [ -x "$p" ]; then printf "%s\n" "$p";"#,
        #""$p" --version 2>/dev/null | head -n 1; exit 0; fi; done; exit 127"#
    ].joined(separator: " ")

    private static func locateHerdr(home: String, on connection: SSHConnection) async -> ConnectionProbeReport {
        let output = try? await shell(locateCommand, on: connection)
        let lines = (output ?? "").split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        return ConnectionProbeReport(home: home, herdrPath: lines.first, herdrVersion: lines.dropFirst().first)
    }

    private static func shell(_ command: RemoteCommand, on connection: SSHConnection) async throws -> String {
        let channel = try await connection.exec(command.commandLine)
        do {
            let output = try await withDeadline(.seconds(15), label: "the remote command") {
                var bytes = Data()
                while let chunk = try await channel.read() {
                    bytes.append(chunk)
                    if bytes.count > 64 * 1024 { break }
                }
                return bytes
            }
            await channel.close()
            return (String(bytes: output, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            await channel.close()
            throw error
        }
    }
}

/// Runs `body`, and gives up with `.timedOut` after `limit`. `body` must react to cancellation.
func withDeadline<Value: Sendable>(
    _ limit: Duration, label: String, _ body: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    try await withThrowingTaskGroup(of: Value.self) { group in
        group.addTask(operation: body)
        group.addTask {
            try await Task.sleep(for: limit)
            throw HostLinkError.timedOut("\(label) did not finish in time")
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw HostLinkError.cancelled }
        return first
    }
}

private struct ReportingDialer: SocketDialer {
    let base: any SocketDialer
    let report: ConnectionProbe.Report

    func dial(host: String, port: UInt16, timeout: Duration) async throws -> ConnectedSocket {
        let socket = try await base.dial(host: host, port: port, timeout: timeout)
        report(.started(.handshake))
        return socket
    }
}

private struct ReportingVerifier: SSHHostKeyVerifier {
    let base: any SSHHostKeyVerifier
    let report: ConnectionProbe.Report

    func verify(_ key: SSHHostKey) async throws {
        report(.started(.hostKey))
        try await base.verify(key)
        report(.started(.authenticate))
    }
}

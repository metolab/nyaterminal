import Domain
import FeatureHosts
import FeatureKeys
import Fleet
import Foundation
import HostLink
import MachineRuntime
import SSHHostLink
import TerminalBackend
import Transfers
import Vault

/// `FeatureHosts`' connection test: over SSH, or on this Mac where there is such a thing.
struct AppConnectionTester: HostConnectionTesting {
    let probe: ConnectionProbe

    func probe(host: Domain.Host, temporarySecrets: [String: Data]) -> AsyncStream<ConnectionProbeEvent> {
        AsyncStream { continuation in
            let task = Task {
                if host.isLocal {
                    await LocalMachine.probe(host: host) { continuation.yield($0) }
                } else {
                    await probe.run(host: host, temporarySecrets: temporarySecrets) { continuation.yield($0) }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// `FeatureKeys`' key installation, over SSH.
struct SSHPublicKeyInstaller: PublicKeyInstalling {
    let installer: KeyInstaller

    func install(
        publicKeyLine: String, on host: Domain.Host, using credential: KeyInstallCredential
    ) async throws -> KeyInstallOutcome {
        let mapped: KeyInstaller.Credential = switch credential {
        case .hostSettings: .hostSettings
        case .key(let id): .key(id)
        case .oneTimePassword(let password): .oneTimePassword(password)
        }
        switch try await installer.install(publicKeyLine: publicKeyLine, on: host, using: mapped) {
        case .added: return .added
        case .alreadyPresent: return .alreadyPresent
        case .presentWithOptions: return .presentWithOptions
        }
    }
}

/// `MachineRuntime`'s links: over SSH, where unknown or changed host keys are refused, see `forMachineRuntime`, or on this Mac.
struct AppMachineLinkFactory: MachineLinkFactory {
    let keys: KeyVault
    let secrets: any SecretStore
    let knownHosts: KnownHostsStore

    func makeLink(for host: Domain.Host) async -> MachineLinkHandle {
        if host.isLocal { return LocalMachine.makeLink(for: host) }
        let link = SSHHostLink.forMachineRuntime(host: host, keys: keys, secrets: secrets, knownHosts: knownHosts)
        return MachineLinkHandle(link: link) { await link.close() }
    }
}

/// `Transfers` and `FeatureFiles` get at a machine's files through this. It needs a link and no herdr: a machine with no server still
/// has files. It says whether waiting could help, which decides whether a transfer retries.
struct FleetFileSystems: FileSystemProviding {
    let fleet: any FleetControlling

    func fileSystem(for machine: MachineID) async throws -> any RemoteFileSystem {
        var waited: Duration = .zero
        while true {
            do {
                return try await fleet.fileSystem(for: machine)
            } catch MachineCommandError.needsPerson {
                throw FileSystemUnavailable.needsPerson("a host key or a login needs attention")
            } catch {
                // On a cold start a link gets here before the fleet has read the host list or started its runtimes: wait a moment.
                guard waited < Self.startupWait else { throw try await reason(for: error, machine: machine) }
                try await Task.sleep(for: .milliseconds(100))
                waited += .milliseconds(100)
            }
        }
    }

    private static var startupWait: Duration { .seconds(5) }

    private func reason(for error: any Error, machine: MachineID) async throws -> FileSystemUnavailable {
        switch error {
        case MachineCommandError.notConnected:
            return .notNow("not connected")
        case FleetError.noSuchMachine:
            let known = await fleet.currentSnapshot().machine(machine) != nil
            return .needsPerson(known ? "this machine is turned off" : "this machine is not in the list any more")
        default:
            throw error
        }
    }
}

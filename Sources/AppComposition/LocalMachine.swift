import Domain
import Foundation
import HerdrClient
import HostLink
import MachineRuntime
#if canImport(LocalHostLink)
import LocalHostLink
#endif

/// The one place that makes a Local link, and that knows whether there can be one. On iOS there cannot: `LocalHostLink` is not even built.
enum LocalMachine {
    #if canImport(LocalHostLink)
    static let isSupported = true

    static func makeLink(for host: Domain.Host) -> MachineLinkHandle {
        guard let options = options(for: host) else {
            return MachineLinkHandle(link: RefusedLink(reason: refusal)) {}
        }
        let link = LocalHostLink(options: options)
        return MachineLinkHandle(link: link) { await link.close() }
    }

    /// The host to start the list with. An automated run gets none, unless it has set up a home to be isolated in.
    static func firstRunHost() -> Domain.Host? {
        #if DEBUG
        if ProcessInfo.processInfo.environment[TestHookEnvironment.dataDirectory] != nil {
            guard ProcessInfo.processInfo.environment[TestHookEnvironment.localHome] != nil else { return nil }
            return .local(name: L10n.text("local.machine.name"), herdrSession: "nyatest")
        }
        #endif
        return .local(name: L10n.text("local.machine.name"))
    }

    /// Finding a shell and herdr. There is no network, no key and no login to try, so nothing can be asked of a person.
    static func probe(host: Domain.Host, report: @escaping @Sendable (ConnectionProbeEvent) -> Void) async {
        guard let options = options(for: host) else {
            report(.started(.openSession))
            report(.failed(.configuration(refusal)))
            return
        }
        let link = LocalHostLink(options: options)
        report(.started(.openSession))
        do {
            let location = try await HerdrLocation.locate(session: host.herdrSession, on: link, timeout: .seconds(15))
            report(.started(.locateHerdr))
            report(.finished(ConnectionProbeReport(
                home: location.home.value, herdrPath: location.herdrPath, herdrVersion: location.herdrVersion
            )))
        } catch {
            report(.failed(.protocolFailure(String(describing: error))))
        }
        await link.close()
    }

    private static let refusal = "refused: a Local machine under automation must use its isolated home"

    /// `nil` if this run must not touch the real thing. See `LocalRunGuard`.
    private static func options(for host: Domain.Host) -> LocalHostLinkOptions? {
        #if DEBUG
        switch LocalRunGuard.verdict(session: host.herdrSession) {
        case .refuse?: return nil
        case .isolated(let home)?: return LocalHostLinkOptions(home: home, herdrPath: host.herdrPath)
        case nil: break
        }
        #endif
        return LocalHostLinkOptions(herdrPath: host.herdrPath)
    }
    #else
    static let isSupported = false

    static func firstRunHost() -> Domain.Host? { nil }

    /// Unreachable: a catalog cannot hold such a host on a device, as there is no sync. Still an answer and not a crash.
    static func makeLink(for host: Domain.Host) -> MachineLinkHandle {
        MachineLinkHandle(link: RefusedLink(reason: "this device has no Local machine")) {}
    }

    static func probe(host: Domain.Host, report: @escaping @Sendable (ConnectionProbeEvent) -> Void) async {
        report(.started(.openSession))
        report(.failed(.configuration("this device has no Local machine")))
    }
    #endif
}

/// A link that answers everything with why it will not.
struct RefusedLink: HostLink {
    let reason: String

    func openSocket(_ path: RemotePath) async throws -> any ByteStream {
        throw HostLinkError.configuration(reason)
    }

    func exec(_ command: RemoteCommand) async throws -> any ByteStream {
        throw HostLinkError.configuration(reason)
    }

    func fileSystem() async throws -> any RemoteFileSystem {
        throw HostLinkError.configuration(reason)
    }
}

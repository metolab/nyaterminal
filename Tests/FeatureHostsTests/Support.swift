import Domain
import FeatureHosts
import Foundation
import HostCatalog
import HostLink
import Navigation
import Vault

/// Plays back a scripted probe for each call, and remembers what it was asked.
actor ScriptedTester: HostConnectionTesting {
    private var scripts: [[ConnectionProbeEvent]]
    private(set) var calls: [(host: Domain.Host, secrets: [String: Data])] = []

    init(_ scripts: [[ConnectionProbeEvent]]) {
        self.scripts = scripts
    }

    private func next(host: Domain.Host, secrets: [String: Data]) -> [ConnectionProbeEvent] {
        calls.append((host, secrets))
        return scripts.isEmpty ? [] : scripts.removeFirst()
    }

    nonisolated func probe(host: Domain.Host, temporarySecrets: [String: Data]) -> AsyncStream<ConnectionProbeEvent> {
        AsyncStream { continuation in
            Task {
                for event in await self.next(host: host, secrets: temporarySecrets) {
                    continuation.yield(event)
                }
                continuation.finish()
            }
        }
    }
}

extension ConnectionProbeEvent {
    static func upTo(_ stage: ConnectionStage) -> [ConnectionProbeEvent] {
        ConnectionStage.allCases.prefix { $0 != stage }.map(ConnectionProbeEvent.started) + [.started(stage)]
    }
}

@MainActor
struct HostsHarness {
    private let temporary = TemporaryDirectory("nya-hosts")
    var directory: URL { temporary.url }
    let secrets = InMemorySecretStore()
    let catalog: HostCatalog
    let selection = SelectionStore()
    let vault: KeyVault
    let knownHosts: KnownHostsStore
    let tester: ScriptedTester
    let model: HostsModel

    init(scripts: [[ConnectionProbeEvent]] = []) async {
        catalog = HostCatalog(directory: temporary.url)
        await catalog.load()
        vault = KeyVault(store: secrets)
        knownHosts = KnownHostsStore(store: secrets)
        tester = ScriptedTester(scripts)
        model = HostsModel(dependencies: HostsDependencies(
            catalog: catalog, selection: selection, keys: vault, secrets: secrets,
            knownHosts: knownHosts, tester: tester
        ))
    }

    func fill(_ form: HostFormModel, name: String = "box", address: String = "box.example") {
        form.draft.name = name
        form.draft.address = address
        form.draft.user = "me"
    }

    /// Adds a password host through the form.
    func addPasswordHost(name: String = "box", address: String = "box.example") async throws -> Domain.Host {
        model.beginAdd()
        let form = try unwrapped(model.form)
        fill(form, name: name, address: address)
        form.draft.authKind = .password
        form.draft.password = "secret"
        await form.save()
        return try unwrapped(catalog.hosts.first { $0.name == name })
    }
}

struct MissingValue: Error {}

func unwrapped<Value>(_ value: Value?) throws -> Value {
    guard let value else { throw MissingValue() }
    return value
}

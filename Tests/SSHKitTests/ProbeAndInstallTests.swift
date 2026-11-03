import Domain
import Foundation
import HostLink
import SSHHostLink
import Testing
import Vault

/// The stages of the connection test and key installation, against a real sshd.
@Suite(.enabled(if: SshdFixture.isAvailable), .timeLimit(.minutes(3)))
struct ProbeAndInstallTests {
    private final class Log: @unchecked Sendable { // Guarded by `lock`.
        private let lock = NSLock()
        private var events: [ConnectionProbeEvent] = []
        func add(_ event: ConnectionProbeEvent) {
            lock.lock()
            events.append(event)
            lock.unlock()
        }
        var all: [ConnectionProbeEvent] {
            lock.lock()
            defer { lock.unlock() }
            return events
        }
    }

    private struct Rig {
        let fixture: SshdFixture
        let secrets = InMemorySecretStore()
        let keys: KeyVault
        let knownHosts: KnownHostsStore
        let keyID: UUID

        init(fixture: SshdFixture) async throws {
            self.fixture = fixture
            keys = KeyVault(store: secrets)
            knownHosts = KnownHostsStore(store: secrets)
            let metadata = try await keys.importKey(name: "k", pem: Data(contentsOf: fixture.userKeyPath))
            keyID = metadata.id
        }

        var host: Domain.Host {
            Domain.Host(
                name: "fixture", address: "127.0.0.1", port: fixture.port, user: fixture.user,
                auth: .privateKey(keyID: keyID)
            )
        }

        func probe(_ host: Domain.Host? = nil, secrets temporary: [String: Data] = [:]) async -> [ConnectionProbeEvent] {
            let log = Log()
            let probe = ConnectionProbe(keys: keys, secrets: secrets, knownHosts: knownHosts)
            await probe.run(host: host ?? self.host, temporarySecrets: temporary) { log.add($0) }
            return log.all
        }

        func hostKey(from events: [ConnectionProbeEvent]) throws -> HostKeyDescription {
            guard case .failed(.hostKeyUnknown(let key))? = events.last else { throw ProbeTestError.noKey(events) }
            return key
        }

        func trust(_ key: HostKeyDescription) async throws {
            try await knownHosts.trust(KnownHost(
                host: "127.0.0.1", port: fixture.port, algorithm: key.algorithm, fingerprint: key.fingerprint
            ))
        }
    }

    private enum ProbeTestError: Error {
        case noKey([ConnectionProbeEvent])
    }

    @Test func anUnknownKeyStopsBeforeAuthentication() async throws {
        let rig = try await Rig(fixture: try SshdFixture())
        let events = await rig.probe()
        #expect(events.dropLast() == [.started(.dial), .started(.handshake), .started(.hostKey)])
        let key = try rig.hostKey(from: events)
        #expect(key.fingerprint.hasPrefix("SHA256:"))
        #expect(key.algorithm == "ssh-ed25519")
        #expect(try await rig.knownHosts.all().isEmpty, "a probe must never trust by itself")
        #expect(!rig.fixture.logText.contains("Accepted publickey"))
    }

    @Test func aTrustedHostPassesEveryStage() async throws {
        let rig = try await Rig(fixture: try SshdFixture())
        try await rig.trust(try rig.hostKey(from: await rig.probe()))
        let events = await rig.probe()
        let stages: [ConnectionProbeEvent] = ConnectionStage.allCases.map { .started($0) }
        #expect(Array(events.dropLast()) == stages)
        guard case .finished(let report)? = events.last else {
            Issue.record("no report: \(events)")
            return
        }
        #expect(report.home == rig.fixture.home.path)
    }

    @Test func aChangedKeyIsReportedWithBothFingerprints() async throws {
        let rig = try await Rig(fixture: try SshdFixture())
        try await rig.knownHosts.trust(KnownHost(
            host: "127.0.0.1", port: rig.fixture.port, algorithm: "ssh-ed25519", fingerprint: "SHA256:old"
        ))
        let events = await rig.probe()
        guard case .failed(.hostKeyChanged(let expected, let presented))? = events.last else {
            Issue.record("expected a changed key: \(events)")
            return
        }
        #expect(expected == "SHA256:old")
        #expect(presented.fingerprint != "SHA256:old")
        #expect(events.dropLast().last == .started(.hostKey))
    }

    @Test func aWrongKeyFailsAtAuthentication() async throws {
        let rig = try await Rig(fixture: try SshdFixture())
        try await rig.trust(try rig.hostKey(from: await rig.probe()))
        let stranger = try await rig.keys.generateEd25519(name: "stranger")
        var host = rig.host
        host.auth = .privateKey(keyID: stranger.id)
        let events = await rig.probe(host)
        #expect(events.dropLast().last == .started(.authenticate))
        guard case .failed(.authenticationFailed)? = events.last else {
            Issue.record("expected an auth failure: \(events)")
            return
        }
    }

    @Test func nobodyListeningFailsAtDial() async throws {
        let rig = try await Rig(fixture: try SshdFixture())
        var host = rig.host
        host.port = try TestSockets.freePort()
        let events = await rig.probe(host)
        #expect(events.first == .started(.dial))
        #expect(events.count == 2)
        guard case .failed(.networkUnreachable)? = events.last else {
            Issue.record("expected a network failure: \(events)")
            return
        }
    }

    @Test func aMissingKeyIsAConfigurationFailure() async throws {
        let rig = try await Rig(fixture: try SshdFixture())
        var host = rig.host
        host.auth = .privateKey(keyID: UUID())
        let events = await rig.probe(host)
        guard case .failed(.configuration)? = events.last else {
            Issue.record("expected a configuration failure: \(events)")
            return
        }
    }

    @Test func installUsingAnotherKeyThenLogsInWithTheNewOne() async throws {
        let rig = try await Rig(fixture: try SshdFixture())
        let key = try rig.hostKey(from: await rig.probe())
        let installer = KeyInstaller(keys: rig.keys, secrets: rig.secrets, knownHosts: rig.knownHosts)
        let fresh = try await rig.keys.generateEd25519(name: "fresh")
        var freshHost = rig.host
        freshHost.auth = .privateKey(keyID: fresh.id)

        await #expect(throws: HostLinkError.hostKeyUnknown(key)) {
            try await installer.install(publicKeyLine: fresh.publicKeyLine, on: freshHost, using: .key(rig.keyID))
        }
        try await rig.trust(key)
        let first = try await installer.install(publicKeyLine: fresh.publicKeyLine, on: freshHost, using: .key(rig.keyID))
        #expect(first == .added)
        let second = try await installer.install(publicKeyLine: fresh.publicKeyLine, on: freshHost, using: .hostSettings)
        #expect(second == .alreadyPresent)
        guard case .finished? = await rig.probe(freshHost).last else {
            Issue.record("the installed key does not log in")
            return
        }
    }

    @Test func aOneTimePasswordIsTriedAndNeverStored() async throws {
        let rig = try await Rig(fixture: try SshdFixture())
        try await rig.trust(try rig.hostKey(from: await rig.probe()))
        let installer = KeyInstaller(keys: rig.keys, secrets: rig.secrets, knownHosts: rig.knownHosts)
        // The fixture refuses passwords, which is enough: nothing may be stored either way.
        await #expect(throws: HostLinkError.self) {
            try await installer.install(
                publicKeyLine: "ssh-ed25519 AAAA", on: rig.host, using: .oneTimePassword("do-not-keep")
            )
        }
        for account in try await rig.secrets.accounts(withPrefix: "") {
            let value = try await rig.secrets.read(account: account) ?? Data()
            #expect(!String(decoding: value, as: UTF8.self).contains("do-not-keep"))
            #expect(!account.hasPrefix("onetime."))
        }
    }

    @Test func probeLeavesNoConnectionBehind() async throws {
        let rig = try await Rig(fixture: try SshdFixture())
        try await rig.trust(try rig.hostKey(from: await rig.probe()))
        _ = await rig.probe()
        #expect(Descriptors.socketCount(peerPort: rig.fixture.port) == 0)
    }
}

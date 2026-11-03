import Domain
import Foundation
import Testing

private func roundTrip<T: Codable>(_ value: T) throws -> T {
    try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
}

@Suite struct HostTests {
    @Test func keyHostRoundTrips() throws {
        let host = Domain.Host(
            name: "lab", address: "10.0.0.1", port: 2222, user: "root", auth: .privateKey(keyID: UUID()),
            herdrSession: "nyatest",
            socks5: Socks5Settings(host: "proxy", port: 1081, username: "u", passwordSecretID: "s"),
            keepalive: KeepaliveSettings(intervalSeconds: 5, maxMissed: 1), enabled: false
        )
        #expect(try roundTrip(host) == host)
    }

    @Test func passwordHostRoundTrips() throws {
        let host = Domain.Host(name: "a", address: "b", user: "c", auth: .password(secretID: "pw"))
        #expect(try roundTrip(host) == host)
    }

    @Test func defaultsAreApplied() {
        let host = Domain.Host(name: "a", address: "b", user: "c", auth: .password(secretID: "pw"))
        #expect(host.port == 22)
        #expect(host.enabled)
        #expect(host.socks5 == nil)
        #expect(host.herdrSession == nil)
        #expect(host.keepalive == .standard)
    }

    @Test func decodingAnOlderRecordFillsTheNewFields() throws {
        let id = UUID().uuidString
        let json = """
        {"id":{"rawValue":"\(id)"},"name":"n","address":"a","user":"u",
         "auth":{"password":{"secretID":"s"}}}
        """
        let host = try JSONDecoder().decode(Domain.Host.self, from: Data(json.utf8))
        #expect(host.port == 22)
        #expect(host.enabled)
        #expect(host.keepalive == .standard)
        #expect(host.sidebarDetail == nil, "follows the default")
    }

    @Test func aMachinesSecondLineIsKeptAndAnUnknownOneIsTheDefault() throws {
        var host = Host(name: "n", address: "a", user: "u", auth: .password(secretID: "s"))
        host.sidebarDetail = .path
        let data = try JSONEncoder().encode(host)
        #expect(try JSONDecoder().decode(Domain.Host.self, from: data).sidebarDetail == .path)
        let later = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"path\"", with: "\"hologram\"")
        let decoded = try JSONDecoder().decode(Domain.Host.self, from: Data(later.utf8))
        #expect(decoded.sidebarDetail == nil, "a choice from a later version is the default, and the catalog still loads")
        #expect(decoded.name == "n")
    }

    @Test func missingRequiredFieldFails() {
        let json = #"{"name":"n"}"#
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(Domain.Host.self, from: Data(json.utf8))
        }
    }
}

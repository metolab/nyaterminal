import Domain
import FeatureHosts
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1))) struct HostDraftTests {
    private let key = UUID()
    private var context: HostValidationContext { HostValidationContext(otherHosts: [], knownKeyIDs: [key]) }

    private func valid() -> HostDraft {
        var draft = HostDraft()
        draft.name = "Build box"
        draft.address = "build.example.com"
        draft.user = "lyn"
        draft.keyID = key
        return draft
    }

    private func issue(_ field: HostField, _ change: (inout HostDraft) -> Void) -> HostFieldIssue? {
        var draft = valid()
        change(&draft)
        return draft.issues(in: context, editing: nil)[field]
    }

    @Test func aCompleteFormHasNoIssues() {
        #expect(valid().issues(in: context, editing: nil).isEmpty)
    }

    @Test func nameRules() {
        #expect(issue(.name) { $0.name = "  " } == .required)
        #expect(issue(.name) { $0.name = String(repeating: "x", count: 65) } == .tooLong(limit: 64))
        let other = Domain.Host(name: "TAKEN", address: "a", user: "u", auth: .privateKey(keyID: key))
        var draft = valid()
        draft.name = "taken"
        let shared = HostValidationContext(otherHosts: [other], knownKeyIDs: [key])
        #expect(draft.issues(in: shared, editing: nil)[.name] == .duplicateName)
        #expect(draft.issues(in: shared, editing: other.id)[.name] == nil)
    }

    @Test(arguments: [
        "example.com", "a", "10.8.16.28", "::1", "[::1]", "fe80::1%en0", "2001:db8::1", "under_score.local",
        "xn--fiq228c.example",
    ])
    func goodAddresses(_ address: String) {
        #expect(issue(.address) { $0.address = address } == nil)
    }

    @Test(arguments: [
        "ssh://host", "host:22", "has space", "-leading", "trailing-", "bad..dots", "中文.example", "1:2", "a/b",
        "user@host", "[::1", ":::", "\u{0}x",
    ])
    func badAddresses(_ address: String) {
        #expect(issue(.address) { $0.address = address } == .invalidAddress)
    }

    @Test func emptyAddressIsRequired() {
        #expect(issue(.address) { $0.address = " " } == .required)
    }

    @Test(arguments: ["1", "22", "65535", " 2222 "]) func goodPorts(_ text: String) {
        #expect(issue(.port) { $0.portText = text } == nil)
    }

    @Test(arguments: ["0", "65536", "-1", "22a", "2.2"]) func badPorts(_ text: String) {
        #expect(issue(.port) { $0.portText = text } == .invalidPort)
    }

    @Test func userRules() {
        #expect(issue(.user) { $0.user = "" } == .required)
        #expect(issue(.user) { $0.user = "two words" } == .invalidUser)
        #expect(issue(.user) { $0.user = "a\tb" } == .invalidUser)
        #expect(issue(.user) { $0.user = String(repeating: "x", count: 256) } == .tooLong(limit: 255))
    }

    @Test func authRules() {
        #expect(issue(.key) { $0.keyID = nil } == .required)
        #expect(issue(.key) { $0.keyID = UUID() } == .keyMissing)
        #expect(issue(.password) { $0.authKind = .password } == .required)
        #expect(issue(.password) {
            $0.authKind = .password
            $0.password = "pw"
        } == nil)
        #expect(issue(.password) {
            $0.authKind = .password
            $0.hasStoredPassword = true
        } == nil)
    }

    @Test(arguments: ["", "nyatest", "a.b_c-d", "A1"]) func goodSessions(_ name: String) {
        #expect(issue(.session) { $0.herdrSession = name } == nil)
    }

    @Test(arguments: [".", "..", "a b", "a/b", "$(x)", "a;b", "`x`", "é"]) func badSessions(_ name: String) {
        #expect(issue(.session) { $0.herdrSession = name } == .invalidSession)
    }

    @Test func sessionLengthIsHerdrs() {
        #expect(issue(.session) { $0.herdrSession = String(repeating: "x", count: 64) } == nil)
        #expect(issue(.session) { $0.herdrSession = String(repeating: "x", count: 65) } == .tooLong(limit: 64))
    }

    @Test func proxyIsOnlyCheckedWhenEnabled() {
        #expect(issue(.socksHost) { $0.socksHost = "" } == nil)
        #expect(issue(.socksHost) { $0.socksEnabled = true } == .required)
        #expect(issue(.socksPort) {
            $0.socksEnabled = true
            $0.socksPortText = "x"
        } == .invalidPort)
    }

    @Test func proxyCredentialsGoTogether() {
        func proxy(_ change: (inout HostDraft) -> Void) -> [HostField: HostFieldIssue] {
            var draft = valid()
            draft.socksEnabled = true
            draft.socksHost = "proxy"
            change(&draft)
            return draft.issues(in: context, editing: nil)
        }
        #expect(proxy { _ in }.isEmpty)
        #expect(proxy { $0.socksPassword = "pw" }[.socksUser] == .passwordNeedsUser)
        #expect(proxy { $0.socksUser = "u" }[.socksPassword] == .required)
        #expect(proxy {
            $0.socksUser = "u"
            $0.hasStoredSocksPassword = true
        }.isEmpty)
        #expect(proxy { $0.socksUser = String(repeating: "x", count: 256) }[.socksUser] == .tooLong(limit: 255))
    }

    @Test func keepaliveRanges() {
        #expect(issue(.keepaliveInterval) { $0.keepaliveIntervalText = "1" } == .outOfRange(low: 2, high: 3600))
        #expect(issue(.keepaliveMissed) { $0.keepaliveMissedText = "0" } == .outOfRange(low: 1, high: 20))
        #expect(issue(.keepaliveInterval) {
            $0.keepaliveEnabled = false
            $0.keepaliveIntervalText = "nonsense"
        } == nil)
    }

    @Test func makeHostNormalizesAndKeepsSecretsOut() throws {
        var draft = valid()
        draft.name = " Box "
        draft.address = " [fe80::1] "
        draft.portText = "2222"
        draft.authKind = .password
        draft.password = "hunter2"
        draft.herdrSession = "nyatest"
        draft.socksEnabled = true
        draft.socksHost = "proxy.local"
        draft.socksUser = "pu"
        draft.socksPassword = "proxy-secret"
        draft.keepaliveEnabled = false
        draft.enabled = false
        let id = MachineID()
        let host = try #require(draft.makeHost(id: id, context: context))
        #expect(host.name == "Box")
        #expect(host.address == "fe80::1")
        #expect(host.port == 2222)
        #expect(host.auth == .password(secretID: HostSecrets.passwordAccount(for: id)))
        #expect(host.herdrSession == "nyatest")
        #expect(host.socks5?.passwordSecretID == HostSecrets.proxyPasswordAccount(for: id))
        #expect(host.keepalive.intervalSeconds == 0)
        #expect(!host.enabled)
        let encoded = String(decoding: try JSONEncoder().encode(host), as: UTF8.self)
        #expect(!encoded.contains("hunter2"))
        #expect(!encoded.contains("proxy-secret"))
        #expect(draft.typedSecrets(id: id) == [
            HostSecrets.passwordAccount(for: id): Data("hunter2".utf8),
            HostSecrets.proxyPasswordAccount(for: id): Data("proxy-secret".utf8),
        ])
    }

    @Test func anInvalidFormMakesNoHost() {
        var draft = valid()
        draft.portText = "nope"
        #expect(draft.makeHost(id: MachineID(), context: context) == nil)
    }

    @Test func aHostRoundTripsThroughTheForm() throws {
        let id = MachineID()
        let host = Domain.Host(
            id: id, name: "Box", address: "box", port: 2200, user: "me",
            auth: .password(secretID: HostSecrets.passwordAccount(for: id)), herdrSession: "work",
            socks5: Socks5Settings(
                host: "proxy", port: 1081, username: "pu",
                passwordSecretID: HostSecrets.proxyPasswordAccount(for: id)
            ),
            keepalive: KeepaliveSettings(intervalSeconds: 30, maxMissed: 5), enabled: false
        )
        let draft = HostDraft(host: host)
        #expect(draft.password.isEmpty)
        #expect(draft.hasStoredPassword)
        #expect(draft.makeHost(id: id, context: context) == host)
    }
}

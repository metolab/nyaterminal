import Domain
@testable import FeatureHosts
import Foundation
import HostCatalog
import Testing

@Suite @MainActor struct LocalMachineFormTests {
    private let context = HostValidationContext(otherHosts: [], knownKeyIDs: [])

    @Test func onlyWhatMeansSomethingIsAskedFor() {
        var draft = HostDraft()
        draft.isLocal = true
        draft.name = "This Mac"
        // No address, user or key, none of which a Local machine has.
        #expect(draft.issues(in: context, editing: nil).isEmpty)
        let host = draft.makeHost(id: MachineID(), context: context)
        #expect(host?.isLocal == true)
        #expect(host?.herdrSession == nil)
        #expect(host?.herdrPath == nil)
    }

    @Test func aSessionAndABinaryAreChecked() {
        var draft = HostDraft()
        draft.isLocal = true
        draft.name = "This Mac"
        draft.herdrSession = "not valid!"
        #expect(draft.issues(in: context, editing: nil)[.session] == .invalidSession)
        draft.herdrSession = "work"
        draft.herdrPath = "relative/herdr"
        #expect(draft.issues(in: context, editing: nil)[.herdrPath] == .notAbsolutePath)
        draft.herdrPath = "/opt/x/herdr\n"
        #expect(draft.issues(in: context, editing: nil)[.herdrPath] == nil, "a trailing line end is trimmed")
        draft.herdrPath = "/opt/x\u{1B}/herdr"
        #expect(draft.issues(in: context, editing: nil)[.herdrPath] == .notAbsolutePath)
        draft.herdrPath = "/opt/x y/herdr"
        let host = draft.makeHost(id: MachineID(), context: context)
        #expect(host?.herdrPath == "/opt/x y/herdr")
        #expect(host?.herdrSession == "work")
    }

    @Test func itComesBackAsItWasAndTheFormKnowsIt() throws {
        let host = Domain.Host.local(name: "Mine", herdrSession: "work", herdrPath: "/opt/herdr")
        let data = try JSONEncoder().encode(host)
        let decoded = try JSONDecoder().decode(Domain.Host.self, from: data)
        #expect(decoded == host)
        let draft = HostDraft(host: decoded)
        #expect(draft.isLocal)
        #expect(draft.herdrPath == "/opt/herdr")
        #expect(draft.typedSecrets(id: host.id).isEmpty)
    }

    /// A catalog from before this has no such field, which is also how a host without one is written.
    @Test func aHostFromBeforeThisStillLoads() throws {
        let host = Domain.Host(name: "a", address: "a.example", user: "me", auth: .password(secretID: "s"))
        let data = try JSONEncoder().encode(host)
        #expect(!String(bytes: data, encoding: .utf8)!.contains("herdrPath"))
        #expect(try JSONDecoder().decode(Domain.Host.self, from: data) == host)
        #expect(!host.isLocal)
    }

    @Test func aMachineOnlyOffersTheChoiceWhereThereIsOne() async {
        let harness = await HostsHarness()
        harness.model.beginAdd()
        #expect(harness.model.form?.canChooseKind == false, "this harness is a device with no Local machine")
    }
}

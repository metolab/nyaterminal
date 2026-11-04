import Domain
import FeatureHosts
import Foundation
import HostCatalog
import Testing

@Suite(.timeLimit(.minutes(1))) @MainActor struct DeviceOnlyFormTests {
    @Test func keepingASyncedMachineHereIsAskedFirst() async throws {
        let harness = await HostsHarness()
        let host = try await harness.addPasswordHost()
        #expect(host.syncsToCloud)
        harness.model.beginEdit(host)
        let form = try #require(harness.model.form)
        form.draft.deviceOnly = true
        await form.save()
        #expect(form.asksToKeepOnDevice)
        #expect(harness.catalog.host(id: host.id)?.scope == .synced, "nothing is saved before the answer")
        await form.confirmKeepOnDevice()
        #expect(harness.catalog.host(id: host.id)?.scope == .deviceOnly)
        #expect(harness.model.form == nil)
    }

    @Test func aNewMachineKeptHereAndWhetherToConnectAskNothing() async throws {
        let harness = await HostsHarness()
        harness.model.beginAdd()
        let form = try #require(harness.model.form)
        harness.fill(form)
        form.draft.authKind = .password
        form.draft.password = "secret"
        form.draft.deviceOnly = true
        form.draft.enabled = false
        await form.save()
        #expect(!form.asksToKeepOnDevice)
        let saved = try #require(harness.catalog.hosts.first)
        #expect(saved.scope == .deviceOnly)
        #expect(!saved.enabled)
        #expect(HostDraft(host: saved).deviceOnly)
    }
}

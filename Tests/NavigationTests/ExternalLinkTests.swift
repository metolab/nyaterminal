import Domain
import Foundation
import Navigation
import Testing

@Suite @MainActor struct ExternalLinkTests {
    private let machine = "11111111-2222-3333-4444-555555555555"

    private func url(_ text: String) throws -> URL { try #require(URL(string: text)) }

    @Test func aLinkThatOnlyShowsAListGoesAtOnce() throws {
        for link in ["nyaterminal://machine/\(machine)", "nyaterminal://host/\(machine)", "nyaterminal://key/\(machine)"] {
            let store = SelectionStore()
            #expect(store.openFromOutside(try url(link)))
            #expect(store.route != nil, "\(link)")
            #expect(store.pendingLink == nil)
        }
    }

    /// A pane shown is a pane attached with `--takeover`, and files listed are a machine read.
    @Test func aLinkThatActsWaitsForAPerson() throws {
        for link in [
            "nyaterminal://pane/\(machine)/w1:p1", "nyaterminal://workspace/\(machine)/w1",
            "nyaterminal://files/\(machine)", "nyaterminal://files/\(machine)?path=/etc",
        ] {
            let store = SelectionStore()
            #expect(store.openFromOutside(try url(link)))
            #expect(store.route == nil, "\(link) went without asking")
            #expect(store.pendingLink != nil)
            store.confirmPendingLink()
            #expect(store.route != nil)
            #expect(store.pendingLink == nil)
        }
    }

    /// This app's own notification can go straight there.
    @Test func aLinkFromInsideDoesNotAsk() throws {
        let store = SelectionStore()
        #expect(store.open(try url("nyaterminal://pane/\(machine)/w1:p1")))
        #expect(store.route != nil)
    }

    @Test(arguments: [
        "nyaterminal://", "nyaterminal://pane", "nyaterminal://pane/not-a-uuid/w1", "nyaterminal://run/\(UUID())/x",
        "nyaterminal://pane/\(UUID())/", "nyaterminal://files/\(UUID())/a/b", "nyaterminal://alerts", "http://alerts", "file:///etc/passwd",
        "nyaterminal://host/\(UUID())/../../x", "NYATERMINAL://exec/\(UUID())?cmd=rm%20-rf",
    ])
    func aHostileLinkDoesNothing(link: String) throws {
        let store = SelectionStore()
        #expect(!store.openFromOutside(try url(link)))
        #expect(store.route == nil)
        #expect(store.pendingLink == nil)
    }
}

import Domain
import Foundation
import HostLink
import Navigation
import Testing
import Transfers
@testable import FeatureFiles

/// Each tab has a browser of its own, so that its panel is where that tab left it; a tab that went takes its browser with it.
@Suite(.timeLimit(.minutes(1))) @MainActor struct FilesHubTests {
    @Test func eachPlaceHasItsOwnBrowser() {
        let remote = BrowserRemote()
        let hub = FilesHub(dependencies: FilesDependencies(
            fileSystems: remote, transfers: TransferCenter(provider: remote), downloads: nil
        ))
        let machine = MachineID()
        let (first, second) = (FilesPlace.tab(machine, TabID("t1")), FilesPlace.tab(machine, TabID("t2")))
        let browser = hub.browser(for: first)
        #expect(hub.browser(for: first) === browser, "the same tab, the same browser")
        #expect(hub.browser(for: second) !== browser, "another tab, its own")
        #expect(hub.browser(for: .machine(machine)) !== browser, "and the machine's page its own")
        #expect(browser.machine == machine)
        hub.keepBrowsers { $0 != first }
        #expect(hub.browser(for: first) !== browser, "a tab that went took its browser with it")
    }
}

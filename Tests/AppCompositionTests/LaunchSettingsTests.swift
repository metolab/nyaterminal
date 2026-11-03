@testable import AppComposition
import Domain
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1))) struct LaunchSettingsTests {
    @Test func aMacHasNoAutomaticDownloadsFolderAndNothingIsMade() {
        // The test binary has no data directory override, so this is what a person's launch computes.
        let launch = LaunchSettings(dataDirectory: URL(fileURLWithPath: "/tmp/nya-nothing-\(UUID().uuidString)"))
        #expect(LaunchSettings.downloadsDirectory(launch: launch) == nil)
        #expect(!FileManager.default.fileExists(atPath: launch.dataDirectory.path))
    }
}

#if DEBUG
@Suite struct LocalRunGuardTests {
    private let automated = [TestHookEnvironment.dataDirectory: "/tmp/nya-ui-1/data"]

    @Test func aPersonsRunIsNotTouched() {
        #expect(LocalRunGuard.verdict(session: nil, environment: [:]) == nil)
    }

    @Test func anAutomatedRunNeverGetsTheDefaultSession() {
        var environment = automated
        environment[TestHookEnvironment.localHome] = "/tmp/nya-local-1"
        #expect(LocalRunGuard.verdict(session: nil, environment: environment) == .refuse)
        #expect(LocalRunGuard.verdict(session: "work", environment: environment) == .refuse)
    }

    @Test func anAutomatedRunNeedsAnIsolatedHome() {
        #expect(LocalRunGuard.verdict(session: "nyatest", environment: automated) == .refuse)
        for home in ["/Users/me", "/tmp/elsewhere", "/tmp/nya-x/../../Users/me"] {
            var environment = automated
            environment[TestHookEnvironment.localHome] = home
            #expect(LocalRunGuard.verdict(session: "nyatest", environment: environment) == .refuse)
        }
        var environment = automated
        environment[TestHookEnvironment.localHome] = "/tmp/nya-local-1"
        #expect(LocalRunGuard.verdict(session: "nyatest", environment: environment) == .isolated(home: "/tmp/nya-local-1"))
    }
}
#endif

@MainActor
private final class FakeBackgroundTime: BackgroundTime, @unchecked Sendable {
    var begun = 0
    var ended: [Int] = []
    var expiry: (@MainActor @Sendable () -> Void)?

    func begin(onExpiry: @escaping @MainActor @Sendable () -> Void) -> Int? {
        begun += 1
        expiry = onExpiry
        return begun
    }

    func end(_ token: Int) { ended.append(token) }
}

@Suite @MainActor struct TransferBackgroundKeeperTests {
    @Test func asksOnlyWhileBothHold() {
        let time = FakeBackgroundTime()
        let keeper = TransferBackgroundKeeper(time: time)
        keeper.transfersChanged(active: true)
        #expect(time.begun == 0)
        keeper.sceneChanged(inBackground: true)
        #expect(time.begun == 1)
        keeper.transfersChanged(active: true)
        #expect(time.begun == 1)
        keeper.transfersChanged(active: false)
        #expect(time.ended == [1])
        keeper.transfersChanged(active: true)
        #expect(time.begun == 2)
        keeper.sceneChanged(inBackground: false)
        #expect(time.ended == [1, 2])
    }

    @Test func runningOutGivesItBackOnce() {
        let time = FakeBackgroundTime()
        let keeper = TransferBackgroundKeeper(time: time)
        keeper.transfersChanged(active: true)
        keeper.sceneChanged(inBackground: true)
        time.expiry?()
        #expect(time.ended == [1])
        keeper.sceneChanged(inBackground: false)
        #expect(time.ended == [1])
    }

    /// Time that ran out was asked for again at the next transfer update, and again after that, for as long as the app stayed away.
    @Test func timeThatRanOutIsNotAskedForAgainUntilTheNextStay() {
        let time = FakeBackgroundTime()
        let keeper = TransferBackgroundKeeper(time: time)
        keeper.sceneChanged(inBackground: true)
        keeper.transfersChanged(active: true)
        #expect(time.begun == 1)
        time.expiry?()
        #expect(time.ended == [1])
        keeper.transfersChanged(active: true)
        keeper.transfersChanged(active: true)
        #expect(time.begun == 1, "not again in the same stay")
        keeper.sceneChanged(inBackground: false)
        keeper.sceneChanged(inBackground: true)
        #expect(time.begun == 2, "a new stay asks again")
    }
}

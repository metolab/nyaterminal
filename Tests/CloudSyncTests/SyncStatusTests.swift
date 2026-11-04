@testable import CloudSync
import Foundation
import Testing

/// What Settings says once the engine has finished a round.
@Suite struct SyncStatusTests {
    private let now = Date(timeIntervalSince1970: 1_000)

    /// A Production container without the schema refused every save, and the end of the send said "up to date" over it.
    @Test func aRefusedSendIsNotUpToDate() {
        #expect(CloudKitTransport.settled(failure: "Cannot create new type Machine", pending: false, now: now)
            == .failed("Cannot create new type Machine"))
        #expect(CloudKitTransport.settled(failure: "refused", pending: true, now: now) == .failed("refused"))
    }

    @Test func changesStillWaitingAreStillSyncing() {
        #expect(CloudKitTransport.settled(failure: nil, pending: true, now: now) == .syncing)
    }

    @Test func nothingLeftIsUpToDate() {
        #expect(CloudKitTransport.settled(failure: nil, pending: false, now: now) == .upToDate(now))
    }
}

import Darwin
@testable import SSHKit
import Testing

/// Between handshake and authentication nothing may open a channel. A socket that became writable then, with a packet waiting to
/// go out, was taken for inbound bytes on an idle connection, which starts a keepalive probe: a channel, before authenticating.
@Suite struct EngineRuleTests {
    @Test func writableWhileWaitingForAuthenticationOnlyFlushes() {
        let writable = Int16(POLLOUT)
        #expect(SocketWake(revents: writable, waitingForAuthentication: true, isIdle: true) == .nothing)
        #expect(SocketWake(revents: Int16(POLLHUP), waitingForAuthentication: true, isIdle: true) == .peerClosed)
        #expect(SocketWake(revents: writable | Int16(POLLHUP), waitingForAuthentication: true, isIdle: true) == .peerClosed)
        #expect(SocketWake(revents: Int16(POLLIN), waitingForAuthentication: false, isIdle: true) == .idleInbound)
        #expect(SocketWake(revents: Int16(POLLIN), waitingForAuthentication: false, isIdle: false) == .nothing)
        #expect(SocketWake(revents: 0, waitingForAuthentication: false, isIdle: true) == .nothing)
    }
}

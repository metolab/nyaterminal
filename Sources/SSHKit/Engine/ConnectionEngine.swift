import CLibSSH2
import Darwin
import Foundation

/// How many bytes one `libssh2_channel_read` may take, so that one busy stream yields to the others.
let engineReadQuantum = 64 * 1024

/// The single owner of one libssh2 session.
///
/// libssh2 sessions are not thread safe, so everything that touches one runs on this object's own
/// thread: it pumps channels and queued operations without blocking, and sleeps in `poll` when there
/// is nothing to do. Callers post work through the mailbox and exchange bytes through `ChannelCore`.
///
/// See "libssh2 engine rules" in docs/ARCHITECTURE.md for why each step is shaped as it is.
final class ConnectionEngine: @unchecked Sendable { // Thread-confined except the lock-guarded mailbox.
    let configuration: SSHConfiguration
    let context = SessionContext()
    let waker: Waker
    let fd: Int32
    /// Allocated once the init can no longer fail: a class's `deinit` does not run for an init that throws, and it leaked.
    let scratch: UnsafeMutablePointer<CChar>
    private let label: String

    private let mailboxLock = NSLock()
    private var mailbox: [@Sendable (ConnectionEngine) -> Void] = []
    private var acceptingWork = true
    private var stopReason: SSHError?
    private var tornDown = false
    private var closeWaiters: [CheckedContinuation<SSHError, Never>] = []

    // Engine thread only below this line.
    var session: OpaquePointer?
    var channels: [EngineChannel] = []
    var sftpSessions: [SFTPEngineSession] = []
    let controlQueue = OpQueue()
    var nextChannelToPump = 0
    var didPumpTransport = false
    var authenticated = false
    var keepaliveDue: PollDeadline?
    var nextProbe: PollDeadline?
    var probeActive = false
    var probesStarted = 0
    var idleInbound = false
    private var fatal: SSHError?
    var fatalIsSet: Bool { fatal != nil }
    private var stopRequested = false

    let stats = EngineStats()

    init(socket: ConnectedSocket, configuration: SSHConfiguration) throws {
        guard let fd = socket.take() else { throw SSHError.closed }
        guard LibSSH2Runtime.ensureInitialized() else {
            Darwin.close(fd)
            throw SSHError.protocolFailure(code: -1, "libssh2_init failed")
        }
        do {
            waker = try Waker()
        } catch {
            Darwin.close(fd)
            throw error
        }
        self.fd = fd
        self.configuration = configuration
        self.label = "nya-ssh \(configuration.host):\(configuration.port)"
        scratch = .allocate(capacity: engineReadQuantum)
        context.lastReceived = DispatchTime.now().uptimeNanoseconds
    }

    deinit {
        scratch.deallocate()
    }

    /// Starts the thread, which keeps this object alive until it has torn the session down.
    func start() {
        let thread = Thread { self.threadMain() }
        thread.name = label
        thread.stackSize = 1024 * 1024
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Runs `work` on the engine thread. False if the engine is gone.
    @discardableResult
    func post(_ work: @escaping @Sendable (ConnectionEngine) -> Void) -> Bool {
        mailboxLock.lock()
        guard acceptingWork else {
            mailboxLock.unlock()
            return false
        }
        mailbox.append(work)
        mailboxLock.unlock()
        waker.wake()
        return true
    }

    /// Asks the engine to stop. Everything still open ends with `.disconnected(.local, ...)`.
    func requestStop() {
        post { $0.stopRequested = true }
    }

    /// Why the engine stopped, if it has.
    var terminationError: SSHError? {
        mailboxLock.lock()
        defer { mailboxLock.unlock() }
        return stopReason
    }

    /// Waits until the session is torn down and all its descriptors are closed.
    func waitForTermination() async -> SSHError {
        await withCheckedContinuation { continuation in
            mailboxLock.lock()
            let reason = tornDown ? stopReason : nil
            if reason == nil { closeWaiters.append(continuation) }
            mailboxLock.unlock()
            if let reason { continuation.resume(returning: reason) }
        }
    }

    func noteFatal(_ error: SSHError) {
        if fatal == nil { fatal = error }
    }

    // MARK: Thread

    private func threadMain() {
        do {
            try createSession()
            tearDown(reason: runLoop())
        } catch let failure as SSHError {
            tearDown(reason: failure)
        } catch {
            tearDown(reason: .protocolFailure(code: -1, "\(error)"))
        }
    }

    private func runLoop() -> SSHError {
        while true {
            drainMailbox()
            if let fatal { return fatal }
            if stopRequested { return .disconnected(.local, "closed") }
            let progress = pumpOnce()
            if let fatal { return fatal }
            let queuedWork = runMaintenance()
            if !progress && !queuedWork && !stopRequested && fatal == nil && !hasMailbox { waitForEvents() }
        }
    }

    private var hasMailbox: Bool {
        mailboxLock.lock()
        defer { mailboxLock.unlock() }
        return !mailbox.isEmpty
    }

    private func drainMailbox() {
        mailboxLock.lock()
        let work = mailbox
        mailbox.removeAll()
        mailboxLock.unlock()
        work.forEach { $0(self) }
    }

    /// Sleeps until the socket, the waker or a timer needs attention. Every condition that could
    /// spin is handled upstream: the socket is always drained unless nothing can read it, which
    /// sets `idleInbound` and starts a probe, and POLLOUT is only requested with bytes to send.
    private func waitForEvents() {
        // Between handshake and authentication, while the host key verifier runs, nothing may read
        // the socket and a probe must not run: a channel cannot be opened yet. Asking for no events
        // keeps a readable socket from waking this in a loop, and a closed peer still reports POLLHUP.
        let waitingForAuthentication = isIdle && !authenticated
        var socketEvents = waitingForAuthentication ? Int16(0) : Int16(POLLIN)
        if !context.outbound.isEmpty { socketEvents |= Int16(POLLOUT) }
        var fds = [
            pollfd(fd: fd, events: socketEvents, revents: 0),
            pollfd(fd: waker.pollDescriptor, events: Int16(POLLIN), revents: 0)
        ]
        let ready = poll(&fds, 2, nextWakeMilliseconds())
        if ready > 0 && fds[1].revents != 0 { waker.drain() }
        guard ready > 0 else { return }
        switch SocketWake(revents: fds[0].revents, waitingForAuthentication: waitingForAuthentication, isIdle: isIdle) {
        case .peerClosed: noteFatal(.disconnected(.peerClosed, "the peer closed the connection"))
        case .idleInbound: idleInbound = true
        case .nothing: break
        }
    }

    private func nextWakeMilliseconds() -> Int32 {
        var wake: Int32 = 60_000
        if let keepaliveDue { wake = min(wake, keepaliveDue.remainingMilliseconds) }
        if let deadline = controlQueue.nextDeadline { wake = min(wake, deadline.remainingMilliseconds) }
        if let signal = nextClosingSignal { wake = min(wake, signal.remainingMilliseconds) }
        for sftp in sftpSessions {
            if let deadline = sftp.queue.nextDeadline { wake = min(wake, deadline.remainingMilliseconds) }
        }
        return wake
    }

    /// No channel and no operation, so nothing can drive libssh2's transport.
    var isIdle: Bool {
        channels.isEmpty && sftpSessions.isEmpty && controlQueue.isEmpty
    }

    // MARK: Teardown

    private func tearDown(reason: SSHError) {
        mailboxLock.lock()
        acceptingWork = false
        stopReason = reason
        let lateWork = mailbox
        mailbox.removeAll()
        mailboxLock.unlock()

        if case .disconnected(.local, _) = reason { sayGoodbye() }
        shutdown(fd, SHUT_RDWR)

        // Work posted before the stop still has callers waiting on it, and the queues below fail it.
        lateWork.forEach { $0(self) }
        controlQueue.failAll(reason)
        releaseSessionResources(reason: reason)
        Darwin.close(fd)
        stats.reset()

        mailboxLock.lock()
        tornDown = true
        let waiters = closeWaiters
        closeWaiters.removeAll()
        mailboxLock.unlock()
        waiters.forEach { $0.resume(returning: reason) }
    }
}

/// What a wake of `poll` on the socket means. Writable while waiting for authentication only means the loop can flush: taking it
/// for inbound bytes on an idle connection started a probe, which opens a channel, before authenticating.
enum SocketWake: Equatable {
    case nothing, idleInbound, peerClosed

    init(revents: Int16, waitingForAuthentication: Bool, isIdle: Bool) {
        if revents == 0 {
            self = .nothing
        } else if waitingForAuthentication {
            // Nothing but writability was asked for, so anything else is the peer going away.
            self = revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 ? .peerClosed : .nothing
        } else {
            self = isIdle ? .idleInbound : .nothing
        }
    }
}

/// Live channel counts, for pools and tests, updated by the engine.
final class EngineStats: @unchecked Sendable { // All state is guarded by `lock`.
    private let lock = NSLock()
    private var sessionChannels = 0
    private var allChannels = 0

    func opened(countsAsSession: Bool) {
        lock.lock()
        allChannels += 1
        if countsAsSession { sessionChannels += 1 }
        lock.unlock()
    }

    func released(countsAsSession: Bool) {
        lock.lock()
        allChannels -= 1
        if countsAsSession { sessionChannels -= 1 }
        lock.unlock()
    }

    func reset() {
        lock.lock()
        allChannels = 0
        sessionChannels = 0
        lock.unlock()
    }

    var snapshot: (session: Int, all: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (sessionChannels, allChannels)
    }
}

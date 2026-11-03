import Darwin
import Foundation
import HostLink
import os

/// Who a child process is, and how it ended.
///
/// `waitid` with `WNOWAIT` sees the end without collecting it, so that a process id stays taken, and `signal` under the lock can
/// never hit a stranger who got the same number afterwards. One small thread per process waits, since `waitpid` is exact and has no
/// race, where a dispatch process source misses a child that was already gone when it was set up.
final class LocalChild: Sendable {
    private struct State {
        var hasExited = false
        var status: RemoteExitStatus?
        var waiters: [CheckedContinuation<RemoteExitStatus, Never>] = []
    }

    let pid: pid_t
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(pid: pid_t) {
        self.pid = pid
        let thread = Thread { [self] in waitForExit() }
        thread.name = "nyaterminal.local.wait.\(pid)"
        thread.stackSize = 64 * 1024
        thread.start()
    }

    private func waitForExit() {
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) != 0, errno == EINTR {}
        state.withLock { $0.hasExited = true }
        var raw: Int32 = 0
        while waitpid(pid, &raw, 0) < 0, errno == EINTR {}
        let status = Self.decode(raw)
        let waiters = state.withLock { state -> [CheckedContinuation<RemoteExitStatus, Never>] in
            state.status = status
            defer { state.waiters = [] }
            return state.waiters
        }
        waiters.forEach { $0.resume(returning: status) }
    }

    private static func decode(_ raw: Int32) -> RemoteExitStatus {
        let signal = raw & 0x7F
        if signal == 0 { return RemoteExitStatus(code: (raw >> 8) & 0xFF) }
        return RemoteExitStatus(code: nil, signal: signalNames[signal] ?? String(signal))
    }

    private static let signalNames: [Int32: String] = [
        SIGTERM: "TERM", SIGKILL: "KILL", SIGHUP: "HUP", SIGINT: "INT", SIGPIPE: "PIPE", SIGSEGV: "SEGV",
        SIGABRT: "ABRT", SIGQUIT: "QUIT", SIGBUS: "BUS", SIGILL: "ILL"
    ]

    /// To its process group, which is its own since it leads a session. Nothing after it has gone: what it left running, such as a
    /// server it started, is no longer this link's business.
    func signal(_ number: Int32) {
        state.withLock { state in
            guard !state.hasExited else { return }
            killpg(pid, number)
        }
    }

    var hasEnded: Bool { state.withLock { $0.status != nil } }

    func exitStatus() async -> RemoteExitStatus {
        await withCheckedContinuation { continuation in
            let known = state.withLock { state -> RemoteExitStatus? in
                if state.status == nil { state.waiters.append(continuation) }
                return state.status
            }
            if let known { continuation.resume(returning: known) }
        }
    }
}

/// A child process as a stream: standard output to read, standard input to write, standard error as a bounded tail.
final class LocalProcessStream: ByteStream, Sendable {
    /// As over SSH: standard error is a tail, always consumed, so that ignoring it cannot stall standard output.
    private static let stderrLimit = 64 * 1024
    private static let exitGrace = Duration.seconds(1)

    private let child: LocalChild
    private let output: AsyncDescriptor
    private let input: AsyncDescriptor
    private let errorOutput: AsyncDescriptor
    private let registration: StreamRegistration
    private let tail = OSAllocatedUnfairLock(initialState: Data())
    private let closing = OSAllocatedUnfairLock(initialState: false)
    private let sawEndOfOutput = OSAllocatedUnfairLock(initialState: false)

    init(child: LocalChild, pipes: ChildPipes, registration: StreamRegistration) {
        self.child = child
        output = AsyncDescriptor(taking: pipes.output)
        input = AsyncDescriptor(taking: pipes.input)
        errorOutput = AsyncDescriptor(taking: pipes.error)
        self.registration = registration
        let (errorOutput, tail) = (errorOutput, tail)
        Task.detached {
            while let chunk = try? await errorOutput.read() {
                tail.withLock { tail in
                    tail.append(chunk)
                    if tail.count > Self.stderrLimit { tail = tail.suffix(Self.stderrLimit) }
                }
            }
        }
    }

    func read() async throws -> Data? {
        let chunk = try await output.read()
        if chunk == nil { sawEndOfOutput.withLock { $0 = true } }
        return chunk
    }

    func write(_ data: Data) async throws {
        do {
            try await input.write(data)
        } catch HostLinkError.disconnected {
            // The process closed its input, or has ended: that is what the end of output will say.
            throw HostLinkError.closed
        }
    }

    func closeWrite() async throws { input.finishWritingWhenDrained() }

    /// End of file, then TERM, repeated each second, as `SSHChannel.close` does: a signal sent right after a start can be lost.
    /// Unlike a remote one, this link can make sure of the end, so KILL follows if five seconds did not do it.
    ///
    /// A process that has closed its output is on its way out: a kernel closes descriptors before it reports an exit. TERM in that
    /// gap reaches the whole group, and so what it started in the background, such as a server. So it gets a moment first.
    /// `closingBetweenTheEndOfOutputAndTheEndOfTheProcessLeavesTheBackgroundAlone` holds this.
    func close() async {
        let first = closing.withLock { closing in
            defer { closing = true }
            return !closing
        }
        input.close()
        output.close()
        errorOutput.close()
        defer { registration.end() }
        guard first else { return }
        if sawEndOfOutput.withLock({ $0 }), await endedSoon(within: Self.exitGrace) { return }
        for _ in 0..<5 {
            if child.hasEnded { return }
            child.signal(SIGTERM)
            if await endedSoon(within: .seconds(1)) { return }
        }
        child.signal(SIGKILL)
    }

    /// Whether it ended in time. It does not outlive this wait by much, as the process is being signalled.
    private func endedSoon(within limit: Duration) async -> Bool {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < limit {
            if child.hasEnded { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return child.hasEnded
    }

    func exitStatus() async throws -> RemoteExitStatus? { await child.exitStatus() }

    func stderrTail() async -> Data { tail.withLock { $0 } }

    deinit {
        // Dropped without `close`, which nothing here does, but a process must not outlive its stream for that.
        child.signal(SIGTERM)
        registration.end()
    }
}

/// The parent's ends of a child's three standard streams.
struct ChildPipes {
    let input: Int32
    let output: Int32
    let error: Int32
}

enum LocalSpawn {
    /// Runs `commandLine` with `sh -c`, as sshd runs one with the account's shell. In a session of its own, with no terminal, in `directory`,
    /// with exactly `environment`. No other descriptor is inherited.
    static func start(
        commandLine: String, directory: String, environment: [String: String]
    ) throws -> (LocalChild, ChildPipes) {
        let pipes = try makePipes()
        let (stdinRead, stdinWrite) = pipes[0]
        let (stdoutRead, stdoutWrite) = pipes[1]
        let (stderrRead, stderrWrite) = pipes[2]
        defer { [stdinRead, stdoutWrite, stderrWrite].forEach { _ = Darwin.close($0) } }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, stdinRead, 0)
        posix_spawn_file_actions_adddup2(&actions, stdoutWrite, 1)
        posix_spawn_file_actions_adddup2(&actions, stderrWrite, 2)
        posix_spawn_file_actions_addchdir_np(&actions, directory)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attributes, Int16(flags))
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)

        let words: [String] = ["/bin/sh", "-c", commandLine]
        let argv: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }

        var pid: pid_t = 0
        let code = posix_spawn(&pid, "/bin/sh", &actions, &attributes, argv, envp)
        guard code == 0 else {
            [stdinWrite, stdoutRead, stderrRead].forEach { _ = Darwin.close($0) }
            throw HostLinkError.channelRefused("could not start a process: \(String(cString: strerror(code)))")
        }
        return (LocalChild(pid: pid), ChildPipes(input: stdinWrite, output: stdoutRead, error: stderrRead))
    }

    /// Three pipes, or none: a failure closes what was made before it.
    static func makePipes(
        using make: () throws -> (read: Int32, write: Int32) = makePipe,
        closing close: (Int32) -> Void = { _ = Darwin.close($0) }
    ) throws -> [(read: Int32, write: Int32)] {
        var made: [(read: Int32, write: Int32)] = []
        do {
            for _ in 0..<3 { made.append(try make()) }
            return made
        } catch {
            for pipe in made {
                close(pipe.read)
                close(pipe.write)
            }
            throw error
        }
    }

    static func makePipe() throws -> (read: Int32, write: Int32) {
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else {
            throw HostLinkError.channelRefused("could not make a pipe: \(String(cString: strerror(errno)))")
        }
        // `POSIX_SPAWN_CLOEXEC_DEFAULT` covers this link's own children. Anyone else in the process may start one too.
        ends.forEach { _ = fcntl($0, F_SETFD, FD_CLOEXEC) }
        return (ends[0], ends[1])
    }
}

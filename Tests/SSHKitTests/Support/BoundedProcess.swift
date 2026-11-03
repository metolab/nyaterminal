import Darwin
import Foundation

/// Child processes for tests, with every wait bounded.
///
/// Foundation's `Process.waitUntilExit` spins a run loop on the calling thread, and on a cooperative
/// thread it was seen to wait forever for a process that had already been killed. This uses
/// `posix_spawn` and `waitpid` directly, which have no such dependency.
enum BoundedProcess {
    struct Failure: Error, CustomStringConvertible {
        let status: Int32
        let output: String
        var description: String { "status \(status): \(output.suffix(2000))" }
    }

    /// Starts a tool with no inherited descriptors, standard streams on /dev/null unless given.
    /// - Parameter ownGroup: in a process group of its own, whose id is its pid, so that it and what it starts can be ended together.
    static func spawn(
        _ tool: String, _ arguments: [String], stdin: Int32? = nil, stdout: Int32? = nil, ownGroup: Bool = false
    ) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        if let stdin {
            posix_spawn_file_actions_adddup2(&actions, stdin, 0)
        } else {
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        }
        for target in [Int32(1), 2] {
            if let stdout {
                posix_spawn_file_actions_adddup2(&actions, stdout, target)
            } else {
                posix_spawn_file_actions_addopen(&actions, target, "/dev/null", O_WRONLY, 0)
            }
        }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Without this, a child inherits every listener and socket the tests have open.
        var flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
        if ownGroup {
            flags |= Int16(POSIX_SPAWN_SETPGROUP)
            posix_spawnattr_setpgroup(&attributes, 0)
        }
        posix_spawnattr_setflags(&attributes, flags)

        let argv: [UnsafeMutablePointer<CChar>?] = ([tool] + arguments).map { strdup($0) } + [nil]
        let environment: [UnsafeMutablePointer<CChar>?] =
            ProcessInfo.processInfo.environment.map { strdup("\($0)=\($1)") } + [nil]
        defer {
            argv.forEach { free($0) }
            environment.forEach { free($0) }
        }
        var pid: pid_t = 0
        let code = posix_spawn(&pid, tool, &actions, &attributes, argv, environment)
        guard code == 0 else { throw Failure(status: code, output: "cannot start \(tool)") }
        return pid
    }

    /// The exit status if the process has ended, reaping it. Never blocks.
    static func exitStatus(of pid: pid_t) -> Int32? {
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        if result == 0 { return nil }
        return result == pid ? status : -1
    }

    /// Like `reap`, and returns the status: `nil` if the process outlived `timeout`.
    static func waitForStatus(_ pid: pid_t, timeout: TimeInterval) -> Int32? {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let status = exitStatus(of: pid) { return status }
            usleep(2000)
        }
        return exitStatus(of: pid)
    }

    /// Waits for a process to end. False if it outlived `timeout`.
    @discardableResult
    static func reap(_ pid: pid_t, timeout: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if exitStatus(of: pid) != nil { return true }
            usleep(2000)
        }
        return exitStatus(of: pid) != nil
    }

    /// Runs a tool to its end and returns standard output and error together. On a timeout it is
    /// killed, so this returns within about `timeout` whatever the tool does.
    @discardableResult
    static func run(_ tool: String, _ arguments: [String], input: Data? = nil, timeout: TimeInterval = 30) throws -> String {
        var outPipe: [Int32] = [-1, -1]
        var inPipe: [Int32] = [-1, -1]
        guard pipe(&outPipe) == 0, input == nil || pipe(&inPipe) == 0 else {
            throw Failure(status: errno, output: "pipe")
        }
        let pid: pid_t
        do {
            pid = try spawn(tool, arguments, stdin: input == nil ? nil : inPipe[0], stdout: outPipe[1])
        } catch {
            for fd in outPipe + inPipe where fd >= 0 { close(fd) }
            throw error
        }
        close(outPipe[1])
        if let input {
            close(inPipe[0])
            // A child that exits without reading, such as a script refusing what it was given, must make this write fail, and not
            // end the whole test process with SIGPIPE.
            _ = fcntl(inPipe[1], F_SETNOSIGPIPE, 1)
            _ = input.withUnsafeBytes { write(inPipe[1], $0.baseAddress, $0.count) }
            close(inPipe[1])
        }
        defer { close(outPipe[0]) }
        let (output, finished) = readAll(outPipe[0], until: Date().addingTimeInterval(timeout))
        if !finished { kill(pid, SIGKILL) }
        guard let status = waitForStatus(pid, timeout: finished ? timeout : 2) else {
            kill(pid, SIGKILL)
            reap(pid, timeout: 2)
            throw Failure(status: -1, output: "\(tool) did not end: \(output)")
        }
        guard finished else { throw Failure(status: -1, output: "\(tool) timed out: \(output)") }
        guard status == 0 else { throw Failure(status: status, output: output) }
        return output
    }

    private static func readAll(_ fd: Int32, until end: Date) -> (String, Bool) {
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        var entry = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while true {
            let wait = Int32(max(0, end.timeIntervalSinceNow * 1000))
            guard poll(&entry, 1, wait) > 0 else { return (String(decoding: collected, as: UTF8.self), false) }
            let got = read(fd, &buffer, buffer.count)
            if got <= 0 { return (String(decoding: collected, as: UTF8.self), true) }
            collected.append(buffer, count: got)
        }
    }
}

import Darwin
import Foundation

/// The accept thread and connection threads of an in-process test server, which `stop` joins.
///
/// `shutdown` on a listening socket does not wake `accept` on Darwin, so the thread polls a stop pipe
/// along with the listener. Thread names carry the port, so a test can check that this server's own
/// threads are gone even with other tests running in parallel.
final class ServerThreads: @unchecked Sendable {
    let namePrefix: String
    private let listener: Int32
    private let stopRead: Int32
    private let stopWrite: Int32
    private let handler: @Sendable (Int32) -> Void
    private let group = DispatchGroup()
    private let lock = NSLock()
    private var clients: Set<Int32> = []
    private var stopped = false
    /// The accept loop closed its descriptors. Writing to the stop pipe after that would write into whatever reused the number.
    private var pipeClosed = false

    /// Takes ownership of `listener`.
    init(listener: Int32, name: String, handler: @escaping @Sendable (Int32) -> Void) {
        self.listener = listener
        self.namePrefix = "nya-test-\(name)"
        self.handler = handler
        var ends: [Int32] = [-1, -1]
        _ = pipe(&ends)
        stopRead = ends[0]
        stopWrite = ends[1]
        start { [self] in acceptLoop() }
    }

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    /// Ends all threads and waits for them, for a few seconds at most. Safe to call again.
    func stop() {
        lock.lock()
        let first = !stopped
        stopped = true
        clients.forEach { shutdown($0, SHUT_RDWR) }
        if first, !pipeClosed {
            var byte: UInt8 = 1
            _ = write(stopWrite, &byte, 1)
        }
        lock.unlock()
        guard first else { return }
        _ = group.wait(timeout: .now() + 3)
    }

    private func start(_ body: @escaping @Sendable () -> Void) {
        group.enter()
        let thread = Thread { [group] in
            body()
            group.leave()
        }
        thread.name = namePrefix
        thread.start()
    }

    private func acceptLoop() {
        defer {
            lock.lock()
            pipeClosed = true
            close(listener)
            close(stopRead)
            close(stopWrite)
            lock.unlock()
        }
        var fds = [pollfd(fd: listener, events: Int16(POLLIN), revents: 0), pollfd(fd: stopRead, events: Int16(POLLIN), revents: 0)]
        while poll(&fds, 2, -1) >= 0, fds[1].revents == 0 {
            guard fds[0].revents != 0 else { continue }
            let client = accept(listener, nil, nil)
            guard client >= 0 else { continue }
            var enabled: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
            guard track(client) else {
                close(client)
                return
            }
            start { [self] in
                handler(client)
                untrackAndClose(client)
            }
        }
    }

    private func track(_ client: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return false }
        clients.insert(client)
        return true
    }

    private func untrackAndClose(_ client: Int32) {
        lock.lock()
        clients.remove(client)
        lock.unlock()
        close(client)
    }
}

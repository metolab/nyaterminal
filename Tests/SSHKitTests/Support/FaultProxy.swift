import Darwin
import Foundation

/// A local TCP relay in front of a real server, that can go wrong in the ways a network does.
final class FaultProxy: @unchecked Sendable {
    enum Mode: Sendable {
        case forward
        /// Refuses nothing, and closes after this many bytes in total on the connection. The handshake is about 2 KiB.
        case dropAfter(bytes: Int)
        /// Accepts, and from then on passes nothing and closes nothing: a cable pulled somewhere further away.
        case stall
    }

    private let lock = NSLock()
    private var mode = Mode.forward
    private var generation = 0
    private var threads: ServerThreads?
    private let target: UInt16
    let port: UInt16

    init(target: UInt16) throws {
        self.target = target
        let (listener, bound) = try TestSockets.listen()
        port = bound
        threads = ServerThreads(listener: listener, name: "fault-\(bound)") { [self] client in relay(client) }
    }

    deinit {
        threads?.stop()
    }

    var namePrefix: String { threads?.namePrefix ?? "" }

    func set(_ new: Mode) {
        lock.lock()
        mode = new
        lock.unlock()
    }

    /// Stops passing bytes on connections that exist, for those that were connected at this moment, and leaves them open.
    func stallExisting() {
        lock.lock()
        stalledBelow = generation + 1
        lock.unlock()
    }

    /// Closes everything open now, whatever the mode.
    func dropExisting() {
        lock.lock()
        droppedBelow = generation + 1
        lock.unlock()
    }

    private var stalledBelow = 0
    private var droppedBelow = 0

    private func currentMode() -> Mode {
        lock.lock()
        defer { lock.unlock() }
        return mode
    }

    private func nextGeneration() -> Int {
        lock.lock()
        defer { lock.unlock() }
        generation += 1
        return generation
    }

    private func isDropped(_ connection: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return connection < droppedBelow
    }

    private func isStalled(_ connection: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return connection < stalledBelow
    }

    private func relay(_ client: Int32) {
        let connection = nextGeneration()
        let initial = currentMode()
        if case .stall = initial {
            waitWhileOpen(client, connection: connection)
            return
        }
        guard let server = TestSockets.connectTo(port: target) else { return }
        defer { close(server) }
        var remaining: Int?
        if case .dropAfter(let bytes) = initial { remaining = bytes }
        pump(client: client, server: server, connection: connection, remaining: &remaining)
    }

    private func waitWhileOpen(_ client: Int32, connection: Int) {
        var fds = [pollfd(fd: client, events: 0, revents: 0)]
        while !(threads?.isStopped ?? true), !isDropped(connection) {
            _ = poll(&fds, 1, 100)
            if fds[0].revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 { return }
        }
    }

    private func pump(client: Int32, server: Int32, connection: Int, remaining: inout Int?) {
        var buffer = [UInt8](repeating: 0, count: 65536)
        var fds = [pollfd(fd: client, events: Int16(POLLIN), revents: 0), pollfd(fd: server, events: Int16(POLLIN), revents: 0)]
        while !(threads?.isStopped ?? true), !isDropped(connection) {
            if isStalled(connection) {
                waitWhileOpen(client, connection: connection)
                return
            }
            guard poll(&fds, 2, 100) >= 0 else { return }
            for (index, source) in [client, server].enumerated() where fds[index].revents != 0 {
                let got = read(source, &buffer, buffer.count)
                guard got > 0 else { return }
                var allowed = got
                if let left = remaining { allowed = min(got, left) }
                var sent = 0
                while sent < allowed {
                    let wrote = buffer[sent..<allowed].withUnsafeBytes { write(source == client ? server : client, $0.baseAddress, $0.count) }
                    guard wrote > 0 else { return }
                    sent += wrote
                }
                if let left = remaining {
                    remaining = left - allowed
                    if left - allowed <= 0 { return }
                }
            }
        }
    }
}

/// A process that says it is a herdr server, on a real Unix socket, and misbehaves.
final class HostileHerdrServer: @unchecked Sendable {
    enum Reply: Sendable {
        case notJSON
        case halfALineThenClose
        case oversized(bytes: Int)
        case nothing
        case closeAtOnce
        case wrongID
        case errorForEverything
        case wrongTypes
        /// A real answer to `ping`, then this for everything else.
        case pingThen(FollowUp)
    }

    enum FollowUp: Sendable {
        case notJSON, oversized(bytes: Int), nothing, garbageEvents, arrayOfNonsense
    }

    private var threads: ServerThreads?
    private let lock = NSLock()
    private var reply: Reply
    private var requests = 0
    let path: String

    init(path: String, reply: Reply) throws {
        self.path = path
        self.reply = reply
        let parent = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        unlink(path)
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(listener, 16) == 0 else {
            close(listener)
            throw ShellFailure(status: errno, output: "listen on \(path)")
        }
        threads = ServerThreads(listener: listener, name: "hostile-\(UUID().uuidString.prefix(6))") { [self] client in serve(client) }
    }

    deinit {
        threads?.stop()
        unlink(path)
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    func set(_ new: Reply) {
        lock.lock()
        reply = new
        lock.unlock()
    }

    private func serve(_ client: Int32) {
        var buffer = [UInt8](repeating: 0, count: 65536)
        var line = Data()
        while !line.contains(0x0A) {
            let got = read(client, &buffer, buffer.count)
            guard got > 0 else { return }
            line.append(contentsOf: buffer[0..<got])
        }
        let request = (try? JSONSerialization.jsonObject(with: line.prefix { $0 != 0x0A })) as? [String: Any]
        let id = request?["id"] as? String ?? ""
        let method = request?["method"] as? String ?? ""
        lock.lock()
        requests += 1
        let current = reply
        lock.unlock()
        answer(client, id: id, method: method, reply: current)
    }

    private func answer(_ client: Int32, id: String, method: String, reply: Reply) {
        switch reply {
        case .notJSON: send(client, "this is not json at all\n")
        case .halfALineThenClose: send(client, "{\"id\":\"\(id)\",\"result\":{\"type\":\"po")
        case .oversized(let bytes): sendOversized(client, bytes: bytes)
        case .nothing: waitForClose(client)
        case .closeAtOnce: return
        case .wrongID: send(client, "{\"id\":\"someone-else\",\"result\":{\"type\":\"pong\",\"version\":\"0.9.3\",\"protocol\":22}}\n")
        case .errorForEverything: send(client, "{\"id\":\"\(id)\",\"error\":{\"code\":\"boom\",\"message\":\"no\"}}\n")
        case .wrongTypes: send(client, "{\"id\":\"\(id)\",\"result\":{\"type\":12,\"version\":[1],\"protocol\":\"x\"}}\n")
        case .pingThen(let followUp):
            if method == "ping" {
                send(client, "{\"id\":\"\(id)\",\"result\":{\"type\":\"pong\",\"version\":\"0.9.3\",\"protocol\":22,\"capabilities\":{}}}\n")
            } else {
                answerFollowUp(client, id: id, method: method, followUp)
            }
        }
    }

    private func answerFollowUp(_ client: Int32, id: String, method: String, _ followUp: FollowUp) {
        switch followUp {
        case .notJSON: send(client, "\u{1B}[2Jgarbage\n")
        case .oversized(let bytes): sendOversized(client, bytes: bytes)
        case .nothing: waitForClose(client)
        case .garbageEvents:
            send(client, "{\"id\":\"\(id)\",\"result\":{\"type\":\"subscription_started\"}}\n")
            for _ in 0..<200 { send(client, "{\"event\":\"workspace_created\",\"data\":{\"nonsense\":true}}\n[1,2,3]\nnot json\n") }
            waitForClose(client)
        case .arrayOfNonsense:
            let reply = method == "session.snapshot"
                ? "{\"id\":\"\(id)\",\"result\":{\"type\":\"session_snapshot\",\"snapshot\":{\"workspaces\":[1,null,{\"x\":1}],\"tabs\":\"no\",\"panes\":[{}],\"agents\":{}}}}\n"
                : "{\"id\":\"\(id)\",\"result\":{\"type\":\"subscription_started\"}}\n"
            send(client, reply)
            if method != "session.snapshot" { waitForClose(client) }
        }
    }

    private func send(_ client: Int32, _ text: String) {
        let bytes = Array(text.utf8)
        var sent = 0
        while sent < bytes.count {
            let wrote = bytes[sent...].withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
            guard wrote > 0 else { return }
            sent += wrote
        }
    }

    /// One line far past any bound, sent for as long as anyone reads. Nothing here keeps it in memory.
    private func sendOversized(_ client: Int32, bytes: Int) {
        let chunk = [UInt8](repeating: 0x41, count: 65536)
        var left = bytes
        while left > 0 {
            let wrote = chunk.prefix(min(left, chunk.count)).withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
            guard wrote > 0 else { return }
            left -= wrote
        }
    }

    private func waitForClose(_ client: Int32) {
        var buffer = [UInt8](repeating: 0, count: 1024)
        var fds = [pollfd(fd: client, events: Int16(POLLIN), revents: 0)]
        while !(threads?.isStopped ?? true) {
            guard poll(&fds, 1, 100) >= 0 else { return }
            if fds[0].revents != 0, read(client, &buffer, buffer.count) <= 0 { return }
        }
    }
}

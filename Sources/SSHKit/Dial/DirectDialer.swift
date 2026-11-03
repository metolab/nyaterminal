import Darwin
import Foundation

/// Connects over TCP. Addresses are tried in resolver order with families interleaved, a new one
/// starting every `staggerDelay` while earlier ones are still in progress (Happy Eyeballs, RFC 8305).
public struct DirectDialer: SocketDialer {
    public var staggerDelay: Duration

    public init(staggerDelay: Duration = .milliseconds(250)) {
        self.staggerDelay = staggerDelay
    }

    public func dial(host: String, port: UInt16, timeout: Duration) async throws -> ConnectedSocket {
        let stagger = staggerDelay
        let descriptor = try await runBlockingDial { signal in
            let deadline = PollDeadline(after: timeout)
            let addresses = try AddressResolver.resolve(host: host, port: port, deadline: deadline, signal: signal)
            var race = ConnectRace(addresses: addresses, stagger: stagger, deadline: deadline, signal: signal)
            return try race.run(label: "\(host):\(port)")
        }
        return ConnectedSocket(fd: descriptor)
    }
}

/// One resolved socket address, copied out of `addrinfo`.
struct ResolvedAddress: Sendable {
    let family: Int32
    let storage: Data
}

enum AddressResolver {
    /// Runs `getaddrinfo`, which cannot be cancelled, on its own thread and waits with a deadline.
    /// A resolver that outlives the wait frees its own result when it eventually returns.
    static func resolve(
        host: String, port: UInt16, deadline: PollDeadline, signal: CancelSignal
    ) throws -> [ResolvedAddress] {
        let finished = try CancelSignal()
        let box = ResolveBox()
        DispatchQueue.global(qos: .userInitiated).async {
            box.store(lookup(host: host, port: port))
            finished.cancel()
        }
        var fds = [
            pollfd(fd: finished.pollDescriptor, events: Int16(POLLIN), revents: 0),
            pollfd(fd: signal.pollDescriptor, events: Int16(POLLIN), revents: 0)
        ]
        while !finished.isCancelled {
            let ready = poll(&fds, 2, deadline.remainingMilliseconds)
            if signal.isCancelled { throw SSHError.cancelled }
            if ready == 0 { throw SSHError.connectTimedOut("resolving \(host)") }
        }
        return try box.result(host: host)
    }

    private static func lookup(host: String, port: UInt16) -> Result<[ResolvedAddress], LookupFailure> {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_flags = AI_ADDRCONFIG
        var head: UnsafeMutablePointer<addrinfo>?
        let code = getaddrinfo(host, String(port), &hints, &head)
        guard code == 0 else { return .failure(LookupFailure(message: String(cString: gai_strerror(code)))) }
        defer { freeaddrinfo(head) }
        var found: [ResolvedAddress] = []
        var node = head
        while let info = node {
            if let address = info.pointee.ai_addr {
                let storage = Data(bytes: address, count: Int(info.pointee.ai_addrlen))
                found.append(ResolvedAddress(family: info.pointee.ai_family, storage: storage))
            }
            node = info.pointee.ai_next
        }
        return .success(interleaved(found))
    }

    /// Keeps the resolver's order within each family, and alternates families starting with its first choice.
    static func interleaved(_ addresses: [ResolvedAddress]) -> [ResolvedAddress] {
        guard let first = addresses.first else { return [] }
        var preferred = addresses.filter { $0.family == first.family }[...]
        var other = addresses.filter { $0.family != first.family }[...]
        var merged: [ResolvedAddress] = []
        while !preferred.isEmpty || !other.isEmpty {
            if let next = preferred.popFirst() { merged.append(next) }
            if let next = other.popFirst() { merged.append(next) }
        }
        return merged
    }
}

struct LookupFailure: Error {
    let message: String
}

private final class ResolveBox: @unchecked Sendable { // `stored` is guarded by `lock`.
    private let lock = NSLock()
    private var stored: Result<[ResolvedAddress], LookupFailure>?

    func store(_ result: Result<[ResolvedAddress], LookupFailure>) {
        lock.lock()
        stored = result
        lock.unlock()
    }

    func result(host: String) throws -> [ResolvedAddress] {
        lock.lock()
        defer { lock.unlock() }
        switch stored {
        case .success(let addresses) where !addresses.isEmpty:
            return addresses
        case .failure(let failure):
            throw SSHError.networkUnreachable("resolving \(host): \(failure.message)")
        default:
            throw SSHError.networkUnreachable("resolving \(host): no addresses")
        }
    }
}

/// Non-blocking connects in flight. Owns their descriptors until one wins.
private struct ConnectRace {
    private var pending: ArraySlice<ResolvedAddress>
    private let stagger: Duration
    private let deadline: PollDeadline
    private let signal: CancelSignal
    private var attempts: [Int32] = []
    private var lastError: Int32 = 0

    init(addresses: [ResolvedAddress], stagger: Duration, deadline: PollDeadline, signal: CancelSignal) {
        self.pending = addresses[...]
        self.stagger = stagger
        self.deadline = deadline
        self.signal = signal
    }

    mutating func run(label: String) throws -> Int32 {
        defer { attempts.forEach { _ = Darwin.close($0) } }
        startNext()
        var nextStart = PollDeadline(after: stagger)
        while true {
            if attempts.isEmpty && pending.isEmpty {
                throw SSHError.networkUnreachable("connecting to \(label): \(posixMessage(lastError))")
            }
            if signal.isCancelled { throw SSHError.cancelled }
            if deadline.isExpired { throw SSHError.connectTimedOut("connecting to \(label)") }
            if attempts.isEmpty || (nextStart.isExpired && !pending.isEmpty) {
                startNext()
                nextStart = PollDeadline(after: stagger)
                continue
            }
            let wait = pending.isEmpty ? deadline.remainingMilliseconds
                : min(deadline.remainingMilliseconds, nextStart.remainingMilliseconds)
            if let winner = pollAttempts(waitMilliseconds: wait) { return winner }
        }
    }

    private mutating func startNext() {
        guard let address = pending.popFirst() else { return }
        let fd = socket(address.family, SOCK_STREAM, 0)
        guard fd >= 0 else {
            lastError = errno
            return
        }
        SocketOptions.prepare(fd)
        let code = address.storage.withUnsafeBytes { raw -> Int32 in
            guard let base = raw.bindMemory(to: sockaddr.self).baseAddress else { return -1 }
            return connect(fd, base, socklen_t(raw.count))
        }
        if code == 0 || errno == EINPROGRESS || errno == EINTR {
            attempts.append(fd)
        } else {
            lastError = errno
            Darwin.close(fd)
        }
    }

    /// Waits for any attempt to finish. Returns the winner, removed from the list so it stays open.
    private mutating func pollAttempts(waitMilliseconds: Int32) -> Int32? {
        var fds = attempts.map { pollfd(fd: $0, events: Int16(POLLOUT), revents: 0) }
        fds.append(pollfd(fd: signal.pollDescriptor, events: Int16(POLLIN), revents: 0))
        guard poll(&fds, nfds_t(fds.count), waitMilliseconds) > 0 else { return nil }
        for entry in fds.dropLast() where entry.revents != 0 {
            let error = socketError(entry.fd)
            attempts.removeAll { $0 == entry.fd }
            if error == 0 { return entry.fd }
            lastError = error
            Darwin.close(entry.fd)
        }
        return nil
    }

    private func socketError(_ fd: Int32) -> Int32 {
        var value: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &value, &length) == 0 else { return errno }
        return value
    }
}

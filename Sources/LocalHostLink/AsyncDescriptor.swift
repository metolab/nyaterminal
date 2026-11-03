import Darwin
import Dispatch
import Foundation
import HostLink
import os

/// Closes a descriptor once nothing can be using it. The dispatch sources' cancel handlers each hold one of these, which is how a
/// descriptor stays open until the kernel side of every source has let go of it, as dispatch requires.
private final class DescriptorOwner: Sendable {
    let descriptor: Int32

    init(_ descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        Darwin.close(descriptor)
    }
}

/// Remembers a cancellation that may arrive before the operation has reached the queue.
private final class CancelTicket: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)

    func cancel() {
        state.withLock { $0 = true }
    }

    var isCancelled: Bool { state.withLock { $0 } }
}

/// A non-blocking descriptor with `async` reads and writes.
///
/// `@unchecked Sendable`: every mutable field is touched only on `queue`, a serial queue private to this object. The compiler cannot
/// see that, and an actor would not help, because dispatch sources call back on a queue. Continuations are resumed on that queue,
/// and no lock is held there, so the rule about resuming under a lock from the M1a decisions cannot be broken here.
final class AsyncDescriptor: @unchecked Sendable {
    /// One `read(2)` at most. Nothing is read until someone asks, so a reader that stops holds the writer back, end to end.
    static let readChunk = 64 * 1024

    private struct PendingRead {
        let ticket: CancelTicket
        let continuation: CheckedContinuation<Data?, any Error>
    }

    private final class PendingWrite {
        let ticket: CancelTicket
        let data: Data
        var offset = 0
        let continuation: CheckedContinuation<Void, any Error>

        init(ticket: CancelTicket, data: Data, continuation: CheckedContinuation<Void, any Error>) {
            self.ticket = ticket
            self.data = data
            self.continuation = continuation
        }
    }

    private let queue = DispatchQueue(label: "nyaterminal.local.descriptor")
    private var owner: DescriptorOwner?
    private var reading: PendingRead?
    private var writes: [PendingWrite] = []
    private var readSource: (any DispatchSourceRead)?
    private var writeSource: (any DispatchSourceWrite)?
    private var readSuspended = false
    private var writeSuspended = false
    private var pendingFinish = false

    /// Takes over `descriptor`, and makes it non-blocking.
    init(taking descriptor: Int32) {
        owner = DescriptorOwner(descriptor)
        let flags = fcntl(descriptor, F_GETFL)
        _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        // Writing to a pipe or socket whose reader went away is an error here and not a signal.
        _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
    }

    deinit {
        tearDownSources()
    }

    // MARK: Reading

    /// The next bytes, or `nil` at end of file. Cancelling loses nothing: bytes are only taken when they can be handed over.
    func read() async throws -> Data? {
        let ticket = CancelTicket()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { self.startRead(PendingRead(ticket: ticket, continuation: continuation)) }
            }
        } onCancel: {
            ticket.cancel()
            queue.async { self.cancelRead(ticket) }
        }
    }

    private func startRead(_ pending: PendingRead) {
        guard !pending.ticket.isCancelled else { return pending.continuation.resume(throwing: HostLinkError.cancelled) }
        guard let owner else { return pending.continuation.resume(throwing: HostLinkError.closed) }
        reading = pending
        attemptRead(owner.descriptor)
    }

    private func attemptRead(_ descriptor: Int32) {
        guard let pending = reading else { return disarmRead() }
        var buffer = [UInt8](repeating: 0, count: Self.readChunk)
        let got = Darwin.read(descriptor, &buffer, buffer.count)
        let failure = errno
        if got < 0, failure == EAGAIN || failure == EINTR { return armRead(descriptor) }
        reading = nil
        disarmRead()
        if got > 0 {
            pending.continuation.resume(returning: Data(buffer[0..<got]))
        } else if got == 0 {
            pending.continuation.resume(returning: nil)
        } else {
            pending.continuation.resume(throwing: HostLinkError.disconnected(String(cString: strerror(failure))))
        }
    }

    private func cancelRead(_ ticket: CancelTicket) {
        guard let pending = reading, pending.ticket === ticket else { return }
        reading = nil
        disarmRead()
        pending.continuation.resume(throwing: HostLinkError.cancelled)
    }

    private func armRead(_ descriptor: Int32) {
        if let readSource {
            if readSuspended {
                readSuspended = false
                readSource.resume()
            }
            return
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.attemptRead(descriptor) }
        source.setCancelHandler { [owner] in withExtendedLifetime(owner) {} }
        readSource = source
        source.resume()
    }

    private func disarmRead() {
        guard let readSource, !readSuspended else { return }
        readSuspended = true
        readSource.suspend()
    }

    // MARK: Writing

    /// Returns when the kernel has taken all of `data`. A cancelled write may have sent a prefix.
    func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        let ticket = CancelTicket()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                queue.async {
                    self.startWrite(PendingWrite(ticket: ticket, data: data, continuation: continuation))
                }
            }
        } onCancel: {
            ticket.cancel()
            queue.async { self.cancelWrite(ticket) }
        }
    }

    private func startWrite(_ pending: PendingWrite) {
        guard !pending.ticket.isCancelled else { return pending.continuation.resume(throwing: HostLinkError.cancelled) }
        guard let owner else { return pending.continuation.resume(throwing: HostLinkError.closed) }
        writes.append(pending)
        pumpWrites(owner.descriptor)
    }

    private func pumpWrites(_ descriptor: Int32) {
        while let head = writes.first {
            let wrote = head.data.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.write(descriptor, base + head.offset, raw.count - head.offset)
            }
            if wrote < 0, errno == EAGAIN || errno == EINTR { return armWrite(descriptor) }
            if wrote < 0 {
                failWrites(HostLinkError.disconnected(String(cString: strerror(errno))))
                return
            }
            head.offset += wrote
            if head.offset == head.data.count {
                writes.removeFirst()
                head.continuation.resume()
            }
        }
        disarmWrite()
        if pendingFinish { finishWriting() }
    }

    private func failWrites(_ error: HostLinkError) {
        let failed = writes
        writes = []
        disarmWrite()
        failed.forEach { $0.continuation.resume(throwing: error) }
    }

    private func cancelWrite(_ ticket: CancelTicket) {
        guard let index = writes.firstIndex(where: { $0.ticket === ticket }) else { return }
        let pending = writes.remove(at: index)
        if writes.isEmpty { disarmWrite() }
        pending.continuation.resume(throwing: HostLinkError.cancelled)
    }

    private func armWrite(_ descriptor: Int32) {
        if let writeSource {
            if writeSuspended {
                writeSuspended = false
                writeSource.resume()
            }
            return
        }
        let source = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.pumpWrites(descriptor) }
        source.setCancelHandler { [owner] in withExtendedLifetime(owner) {} }
        writeSource = source
        source.resume()
    }

    private func disarmWrite() {
        guard let writeSource, !writeSuspended else { return }
        writeSuspended = true
        writeSource.suspend()
    }

    // MARK: Ending

    /// Half-close, once what was accepted is out. A socket stays open for reading. Anything else closes.
    func finishWritingWhenDrained() {
        queue.async {
            if self.writes.isEmpty { self.finishWriting() } else { self.pendingFinish = true }
        }
    }

    private func finishWriting() {
        pendingFinish = false
        guard let owner else { return }
        if Darwin.shutdown(owner.descriptor, SHUT_WR) != 0, errno == ENOTSOCK { closeNow() }
    }

    /// Pending reads and writes end with `.closed`. Safe to call more than once.
    func close() {
        queue.async { self.closeNow() }
    }

    private func closeNow() {
        guard owner != nil else { return }
        let pendingRead = reading
        reading = nil
        failWrites(.closed)
        pendingRead?.continuation.resume(throwing: HostLinkError.closed)
        tearDownSources()
        owner = nil
    }

    /// A suspended source has to be resumed for its cancellation to finish, and so for the cancel handler to let go of the descriptor.
    private func tearDownSources() {
        if let readSource {
            if readSuspended { readSource.resume() }
            readSource.cancel()
        }
        if let writeSource {
            if writeSuspended { writeSource.resume() }
            writeSource.cancel()
        }
        readSource = nil
        writeSource = nil
        readSuspended = false
        writeSuspended = false
    }
}

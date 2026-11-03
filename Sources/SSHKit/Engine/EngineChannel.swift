import CLibSSH2
import Foundation

/// The engine's own record of one libssh2 channel. Touched only on the engine thread.
final class EngineChannel {
    enum Phase {
        case open
        /// `libssh2_channel_close` was started, and it finishes when the peer's close arrives.
        case closing
    }

    let raw: OpaquePointer
    let core: ChannelCore
    let countsAsSession: Bool
    let hasStderr: Bool
    var phase = Phase.open
    var remoteEOF = false
    var exitDelivered = false
    /// How often `close` has asked the process to end, for an exec channel, and when to ask again.
    var signalsSent = 0
    var nextSignal: PollDeadline?

    init(raw: OpaquePointer, core: ChannelCore, countsAsSession: Bool, hasStderr: Bool) {
        self.raw = raw
        self.core = core
        self.countsAsSession = countsAsSession
        self.hasStderr = hasStderr
    }
}

/// How many times `close` signals a process, and how far apart.
private let closeSignalLimit = 5
private let closeSignalInterval = Duration.seconds(1)

/// Packets written per channel per pump, so that one busy writer yields to the others.
private let writeQuantumCalls = 2

extension ConnectionEngine {
    /// One pass over everything that can make progress. True if another pass should follow at once
    /// instead of sleeping, either because something moved or because bytes arrived that may have
    /// queued packets for a channel already visited in this pass.
    func pumpOnce() -> Bool {
        let receivedBefore = context.receivedBytes
        didPumpTransport = false
        var progress = flushOutbound()
        progress = controlQueue.runHead(on: self) || progress
        if !controlQueue.isEmpty { didPumpTransport = true }
        progress = pumpSFTPQueues() || progress
        progress = pumpChannels() || progress
        pumpTransportIfUntouched()
        progress = flushOutbound() || progress
        return progress || context.receivedBytes != receivedBefore
    }

    private func pumpSFTPQueues() -> Bool {
        var progress = false
        for sftp in sftpSessions where context.outbound.hasRoom {
            if !sftp.queue.isEmpty { didPumpTransport = true }
            if sftp.queue.runHead(on: self) { progress = true }
        }
        return progress
    }

    /// Round robin, so the first channel does not always get the socket first.
    private func pumpChannels() -> Bool {
        guard !channels.isEmpty else { return false }
        let ordered = rotated(channels, startingAt: nextChannelToPump)
        nextChannelToPump = nextChannelToPump &+ 1
        var progress = false
        for channel in ordered {
            if pump(channel) { progress = true }
            if fatalIsSet { return progress }
        }
        return progress
    }

    private func rotated(_ list: [EngineChannel], startingAt start: Int) -> [EngineChannel] {
        let pivot = start % list.count
        return Array(list[pivot...] + list[..<pivot])
    }

    private func pump(_ channel: EngineChannel) -> Bool {
        var progress = false
        if channel.phase == .open {
            progress = pumpWrites(channel)
            progress = pumpReads(channel) || progress
            progress = watchForRemoteClose(channel) || progress
        }
        return pumpClosing(channel) || progress
    }

    /// With every stream paused nothing would read the socket, and window updates, keepalive replies
    /// and a peer's disconnect would sit unnoticed. A zero-byte read runs the transport and consumes
    /// nothing. It is safe for flow control because libssh2 only grows a window when bytes are
    /// consumed, so the amount queued for a channel stays within its window.
    private func pumpTransportIfUntouched() {
        guard !didPumpTransport, !fatalIsSet else { return }
        let raw = channels.first { $0.phase == .open }?.raw ?? sftpSessions.first?.channel
        guard let raw else { return }
        let got = libssh2_channel_read_ex(raw, 0, scratch, 0)
        checkTransportResult(got, context: "reading from the connection")
    }

    private func checkTransportResult(_ result: Int, context label: String) {
        if result < 0, result != LIBSSH2_ERROR_EAGAIN {
            _ = failure(Int32(clamping: result), context: label)
        }
    }

    // MARK: Writes

    private func pumpWrites(_ channel: EngineChannel) -> Bool {
        var progress = false
        for _ in 0..<writeQuantumCalls where context.outbound.hasRoom {
            guard let request = channel.core.currentWrite else { break }
            if !request.inFlight && channel.core.isAbandoned(request) {
                channel.core.finishCurrentWrite()
                progress = true
                continue
            }
            guard writeOnce(request, channel) else { break }
            progress = true
            if request.offset == request.data.count { channel.core.finishCurrentWrite() }
        }
        return sendEOFIfDue(channel) || progress
    }

    /// True if bytes went out. During a rekey libssh2 can hold a packet header it built for this
    /// write, and the next call on the channel then sends that many bytes from whatever it is given,
    /// so the same bytes must be offered again before anything else.
    private func writeOnce(_ request: WriteRequest, _ channel: EngineChannel) -> Bool {
        let offset = request.offset
        let written = request.data.withUnsafeBytes { raw -> Int in
            guard let base = raw.bindMemory(to: CChar.self).baseAddress else { return 0 }
            return libssh2_channel_write_ex(channel.raw, 0, base + offset, raw.count - offset)
        }
        didPumpTransport = true
        if written > 0 {
            request.offset += written
            request.inFlight = false
            return true
        }
        request.inFlight = false
        if written == LIBSSH2_ERROR_EAGAIN {
            // With an open window this EAGAIN comes after libssh2 built the packet.
            request.inFlight = libssh2_channel_window_write_ex(channel.raw, nil) > 0
        } else if written < 0 {
            channel.core.writeFailed(failure(Int32(clamping: written), context: "writing to a channel"))
        }
        return false
    }

    private func sendEOFIfDue(_ channel: EngineChannel) -> Bool {
        guard channel.core.eofIsDue else { return false }
        let code = libssh2_channel_send_eof(channel.raw)
        if code == LIBSSH2_ERROR_EAGAIN {
            return false
        }
        channel.core.eofDidSend()
        return true
    }

    // MARK: Reads

    private func pumpReads(_ channel: EngineChannel) -> Bool {
        var progress = false
        if channel.hasStderr { progress = pumpStderr(channel) }
        guard !channel.remoteEOF else { return progress }
        let room = min(channel.core.inboundRoom(), engineReadQuantum)
        guard room > 0 else { return progress }
        let got = libssh2_channel_read_ex(channel.raw, 0, scratch, room)
        didPumpTransport = true
        if got > 0 {
            channel.core.deliver(Data(bytes: scratch, count: got))
            return true
        }
        if got < 0 {
            checkTransportResult(got, context: "reading from a channel")
        } else if libssh2_channel_eof(channel.raw) == 1 {
            channel.remoteEOF = true
            channel.core.inboundFinished()
            return true
        }
        return progress
    }

    /// Standard error is kept as a bounded tail and always consumed, so it never blocks standard output.
    private func pumpStderr(_ channel: EngineChannel) -> Bool {
        guard libssh2_poll_channel_read(channel.raw, 1) != 0 else { return false }
        let got = libssh2_channel_read_ex(channel.raw, 1, scratch, engineReadQuantum)
        didPumpTransport = true
        if got > 0 {
            channel.core.deliverStderr(Data(bytes: scratch, count: got))
            return true
        }
        checkTransportResult(got, context: "reading standard error")
        return false
    }

    /// After end of file, the peer's close is what tells the exit status has arrived.
    private func watchForRemoteClose(_ channel: EngineChannel) -> Bool {
        guard channel.remoteEOF, !channel.exitDelivered else { return false }
        let code = libssh2_channel_wait_closed(channel.raw)
        didPumpTransport = true
        if code == LIBSSH2_ERROR_EAGAIN {
            return false
        }
        if code < 0 {
            checkTransportResult(Int(code), context: "waiting for a channel to close")
            return false
        }
        channel.exitDelivered = true
        channel.core.remoteClosed(exitStatus(of: channel))
        channel.phase = .closing
        return true
    }

    private func exitStatus(of channel: EngineChannel) -> SSHExitStatus {
        guard channel.hasStderr else { return SSHExitStatus(code: nil, signal: nil) }
        var signal: UnsafeMutablePointer<CChar>?
        var length = 0
        let code = libssh2_channel_get_exit_signal(channel.raw, &signal, &length, nil, nil, nil, nil)
        var signalName: String?
        if code == 0, let signal {
            signalName = String(cString: signal)
            libssh2_free(session, signal)
        }
        if let signalName { return SSHExitStatus(code: nil, signal: signalName) }
        return SSHExitStatus(code: libssh2_channel_get_exit_status(channel.raw), signal: nil)
    }

    // MARK: Closing

    /// Waits for the peer's close before freeing, so the server's session slot is really free by the
    /// time the caller's `close` returns. A dead peer is handled by keepalive, which ends all of this.
    private func pumpClosing(_ channel: EngineChannel) -> Bool {
        if channel.phase == .open && channel.core.closeRequested { channel.phase = .closing }
        guard channel.phase == .closing else { return false }
        if let request = channel.core.currentWrite {
            guard !request.inFlight else {
                _ = writeOnce(request, channel)
                return false
            }
            channel.core.finishCurrentWrite()
        }
        guard askProcessToEnd(channel) else { return false }
        let closeCode = libssh2_channel_close(channel.raw)
        didPumpTransport = true
        if closeCode == LIBSSH2_ERROR_EAGAIN {
            return false
        }
        if closeCode < 0, !SSHErrorMapping.isConnectionUsable(after: closeCode) {
            _ = failure(closeCode, context: "closing a channel")
            return false
        }
        return freeChannel(channel)
    }

    /// sshd keeps a session and its `MaxSessions` slot until the process exits, and a process that
    /// does not read standard input would never learn the channel closed. A signal sent just after
    /// exec can be lost, which was seen about once in 150 closes, so it repeats while the close is
    /// pending. False only if the signal has to be sent again before going on.
    private func askProcessToEnd(_ channel: EngineChannel) -> Bool {
        guard channel.hasStderr, !channel.exitDelivered, channel.signalsSent < closeSignalLimit else { return true }
        if let next = channel.nextSignal, !next.isExpired { return true }
        let code = libssh2_channel_signal_ex(channel.raw, "TERM", 4)
        didPumpTransport = true
        if code == LIBSSH2_ERROR_EAGAIN { return false }
        channel.signalsSent += 1
        channel.nextSignal = PollDeadline(after: closeSignalInterval)
        return true
    }

    /// When a closing channel next needs attention without any bytes arriving.
    var nextClosingSignal: PollDeadline? {
        channels.filter { $0.phase == .closing && $0.signalsSent < closeSignalLimit }
            .compactMap(\.nextSignal)
            .min { $0.remainingMilliseconds < $1.remainingMilliseconds }
    }

    private func freeChannel(_ channel: EngineChannel) -> Bool {
        let code = libssh2_channel_free(channel.raw)
        if code == LIBSSH2_ERROR_EAGAIN {
            return false
        }
        channels.removeAll { $0 === channel }
        stats.released(countsAsSession: channel.countsAsSession)
        channel.core.released(error: nil)
        return true
    }
}

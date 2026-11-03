import CLibSSH2
import Darwin
import Foundation

extension ConnectionEngine {
    /// Timers and the idle transport, run after each pump. True if it queued work, so that the
    /// loop steps that work right away and does not sleep on it.
    func runMaintenance() -> Bool {
        let probesBefore = probesStarted
        if idleInbound {
            idleInbound = false
            startProbe()
        }
        if authenticated, configuration.keepalive.isEnabled { checkLiveness() }
        return probesStarted != probesBefore
    }

    func startKeepalive() {
        guard configuration.keepalive.isEnabled else { return }
        context.lastReceived = DispatchTime.now().uptimeNanoseconds
        keepaliveDue = PollDeadline(after: configuration.keepalive.interval)
    }

    /// Declares the peer dead after the configured silence, and otherwise probes it when quiet.
    /// Silence is measured from the last received byte, so a busy link is never probed.
    private func checkLiveness() {
        let keepalive = configuration.keepalive
        let nanos = DispatchTime.now().uptimeNanoseconds - context.lastReceived
        let silence = Duration.nanoseconds(Int64(clamping: nanos))
        if silence >= keepalive.detectionBound {
            noteFatal(.disconnected(.keepaliveTimeout, "no answer for \(keepalive.detectionBound)"))
            return
        }
        guard silence >= keepalive.interval else {
            nextProbe = nil
            keepaliveDue = PollDeadline(after: keepalive.interval - silence)
            return
        }
        if nextProbe?.isExpired ?? true {
            startProbe()
            nextProbe = PollDeadline(after: keepalive.interval)
        }
        // Sleep until whichever comes first, the next probe or the moment the peer counts as dead.
        let untilDead = PollDeadline(after: keepalive.detectionBound - silence)
        let probeFirst = (nextProbe?.remainingMilliseconds ?? 0) < untilDead.remainingMilliseconds
        keepaliveDue = probeFirst ? nextProbe : untilDead
    }

    /// Opens a session channel and closes it again, as the only way this code tests a connection.
    ///
    /// libssh2 offers no call that reads the socket when no channel is open, so an idle connection
    /// needs this anyway. It also replaces `libssh2_keepalive_send`, whose replies would otherwise
    /// stay in the session's packet list until the session ends.
    ///
    /// No process starts on the server, and any answer, even a refusal, proves the peer is alive.
    private func startProbe() {
        guard !probeActive else { return }
        probeActive = true
        probesStarted &+= 1
        let probe = ProbeChannel()
        let operation = EngineOp(
            deadline: nil, timeoutLabel: "probe", isAbandoned: { false }, failure: { _ in },
            step: { engine in
                guard probe.step(engine) else { return .blocked }
                engine.probeActive = false
                return .finished
            }
        )
        controlQueue.append(operation)
    }

    // MARK: Teardown

    /// Tells the peer we are leaving, if the socket takes it without waiting long.
    func sayGoodbye() {
        let deadline = PollDeadline(after: .milliseconds(300))
        while !deadline.isExpired {
            let code = libssh2_session_disconnect_ex(session, SSH_DISCONNECT_BY_APPLICATION, "closing", "")
            flushOutbound()
            if code != LIBSSH2_ERROR_EAGAIN && context.outbound.isEmpty { return }
            var entry = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            _ = poll(&entry, 1, deadline.remainingMilliseconds)
            if fatalIsSet { return }
        }
    }

    /// Frees all libssh2 objects, in order, after the socket has been shut down so nothing can block.
    /// libssh2 returns EAGAIN only while a socket would block, which a shut down socket never does,
    /// but these loops stay bounded so a surprise can cost a small leak and never a hung thread.
    func releaseSessionResources(reason: SSHError) {
        for sftp in sftpSessions {
            sftp.queue.close(with: reason)
            sftp.closeEverything()
            retryBounded { libssh2_sftp_shutdown(sftp.raw) }
            stats.released(countsAsSession: true)
        }
        sftpSessions.removeAll()
        for channel in channels {
            retryBounded { libssh2_channel_free(channel.raw) }
            channel.core.released(error: reason)
        }
        channels.removeAll()
        if let session {
            retryBounded { libssh2_session_free(session) }
            self.session = nil
        }
    }

    func retryBounded(_ call: () -> Int32) {
        for _ in 0..<16 where call() != LIBSSH2_ERROR_EAGAIN {
            return
        }
    }
}

/// See `startProbe`. Failures of the channel itself still prove the peer answered, and a dead
/// transport has already been noted by the time they are seen.
private final class ProbeChannel {
    private var raw: OpaquePointer?

    /// True when finished.
    func step(_ engine: ConnectionEngine) -> Bool {
        if raw == nil {
            raw = "session".withCString {
                libssh2_channel_open_ex(engine.session, $0, 7, 32768, 32768, nil, 0)
            }
            guard raw != nil else { return openFailedFinally(engine) }
        }
        let code = libssh2_channel_close(raw)
        if code == LIBSSH2_ERROR_EAGAIN {
            return false
        }
        if code < 0 { _ = engine.failure(code, context: "closing a probe channel") }
        let freed = libssh2_channel_free(raw)
        if freed == LIBSSH2_ERROR_EAGAIN {
            return false
        }
        return true
    }

    private func openFailedFinally(_ engine: ConnectionEngine) -> Bool {
        let code = libssh2_session_last_errno(engine.session)
        if code == LIBSSH2_ERROR_EAGAIN {
            return false
        }
        _ = engine.failure(code, context: "opening a probe channel")
        return true
    }
}

extension ConnectionEngine {
    func channelMemorySnapshot() -> [SSHChannelMemory] {
        channels.map { channel in
            var queued: UInt = 0
            let window = libssh2_channel_window_read_ex(channel.raw, &queued, nil)
            return SSHChannelMemory(
                bufferedForReader: channel.core.bufferedBytes, queuedInLibrary: Int(queued), window: Int(window)
            )
        }
    }
}

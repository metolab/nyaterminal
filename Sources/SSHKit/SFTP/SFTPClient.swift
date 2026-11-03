import CLibSSH2
import Foundation

extension ConnectionEngine {
    func openSFTP() async throws -> SFTPEngineSession {
        try await run(
            timeout: configuration.channelOpenTimeout, label: "opening SFTP",
            discard: { engine, session in engine.closeSFTPLater(session) },
            step: { engine in
                guard let raw = libssh2_sftp_init(engine.session) else {
                    try engine.noteNullResult(context: "opening SFTP")
                    return nil
                }
                let session = SFTPEngineSession(raw: raw)
                engine.sftpSessions.append(session)
                engine.stats.opened(countsAsSession: true)
                return session
            }
        )
    }

    /// Shuts down an SFTP session after whatever is queued on it.
    func closeSFTPLater(_ session: SFTPEngineSession) {
        let operation = EngineOp(
            deadline: nil, timeoutLabel: "closing SFTP", isAbandoned: { false }, failure: { _ in },
            step: { engine in engine.stepSFTPShutdown(session) ? .finished : .blocked }
        )
        session.queue.append(operation)
    }

    func stepSFTPShutdown(_ session: SFTPEngineSession) -> Bool {
        for handle in session.handles where !handle.closed {
            if libssh2_sftp_close_handle(handle.raw) == LIBSSH2_ERROR_EAGAIN {
                return false
            }
            handle.closed = true
        }
        session.handles.removeAll()
        let code = libssh2_sftp_shutdown(session.raw)
        if code == LIBSSH2_ERROR_EAGAIN {
            return false
        }
        if code < 0 { _ = failure(code, context: "closing SFTP") }
        session.queue.close(with: .closed)
        sftpSessions.removeAll { $0 === session }
        stats.released(countsAsSession: true)
        return true
    }

    /// Maps the outcome of an SFTP call that returns a status. `nil` means retry.
    func sftpResult(_ code: Int32, session: SFTPEngineSession, path: String) throws -> Bool? {
        if code == LIBSSH2_ERROR_EAGAIN {
            return nil
        }
        guard code < 0 else { return true }
        throw sftpError(code, session: session, path: path.description)
    }

    /// An SFTP call that would block on a subsystem whose channel has ended would block for ever: libssh2 answers EAGAIN at the
    /// channel's end and nothing more arrives to wake it. sshd keeps the connection when `sftp-server` exits, so the connection
    /// being up says nothing about this.
    func requireSFTPAlive(_ session: SFTPEngineSession, afterBlocking: Bool) throws {
        if !session.hasEnded {
            guard afterBlocking, let channel = session.channel, libssh2_channel_eof(channel) != 0 else { return }
            session.markEnded()
        }
        throw SSHError.disconnected(.peerClosed, "the SFTP subsystem ended")
    }

    func sftpError(_ code: Int32, session: SFTPEngineSession, path: String) -> SSHError {
        if code == LIBSSH2_ERROR_SFTP_PROTOCOL {
            return .sftp(SFTPStatus(rawCode: libssh2_sftp_last_error(session.raw)), path: path.description)
        }
        return failure(code, context: "SFTP on \(path)")
    }
}

/// A file system client over one SFTP subsystem channel. Calls run one at a time in submission
/// order, with file transfers interleaved at chunk boundaries.
public final class SFTPClient: Sendable {
    let session: SFTPEngineSession
    let owner: SSHConnection
    /// The bound on each call but those moving file data, which can rightly take long. `nil` for none.
    let callTimeout: Duration?
    private var engine: ConnectionEngine { owner.engine }

    init(session: SFTPEngineSession, owner: SSHConnection, callTimeout: Duration? = nil) {
        self.session = session
        self.owner = owner
        self.callTimeout = callTimeout
    }

    /// False once its subsystem ended, which can happen while the connection under it lives on, or once that connection ended.
    public var isAlive: Bool { !session.hasEnded && owner.isAlive }

    /// The connection it runs on, for giving up on both when a call stops answering.
    public var connection: SSHConnection { owner }

    deinit {
        let session = session
        owner.engine.post { $0.closeSFTPLater(session) }
    }

    /// Closes the subsystem after anything already queued, and waits for that.
    public func close() async {
        let session = session
        _ = try? await engine.run(queue: session.queue, label: "closing SFTP") { engine -> Bool? in
            engine.stepSFTPShutdown(session) ? true : nil
        }
    }

    /// - Parameter bounded: whether `callTimeout` applies. Not to file data, see there.
    func run<Value: Sendable>(
        _ label: String, bounded: Bool = true, step: @escaping (ConnectionEngine) throws -> Value?
    ) async throws -> Value {
        let session = session
        let timeout = bounded ? callTimeout : nil
        return try await engine.run(queue: session.queue, timeout: timeout, label: label) { engine in
            try engine.requireSFTPAlive(session, afterBlocking: false)
            if let value = try step(engine) { return value }
            try engine.requireSFTPAlive(session, afterBlocking: true)
            return nil
        }
    }

    /// The server's idea of `path` made absolute. `.` gives the user's home directory.
    public func realPath(_ path: SFTPPath) async throws -> SFTPPath {
        let session = session
        let buffer = EngineOnly(UnsafeMutableTemporaryBuffer(count: 4096))
        return try await run("resolving \(path)") { engine in
            let code = libssh2_sftp_symlink_ex(
                session.raw, path.chars, path.length, buffer.value.base, 4095, LIBSSH2_SFTP_REALPATH
            )
            guard try engine.sftpResult(code, session: session, path: path.description) != nil else { return nil }
            return SFTPPath(bytes: buffer.value.bytes(length: Int(code)))
        }
    }

    /// Follows symlinks.
    public func stat(_ path: SFTPPath) async throws -> SFTPAttributes {
        try await statCall(path, type: LIBSSH2_SFTP_STAT)
    }

    /// Does not follow symlinks.
    public func lstat(_ path: SFTPPath) async throws -> SFTPAttributes {
        try await statCall(path, type: LIBSSH2_SFTP_LSTAT)
    }

    private func statCall(_ path: SFTPPath, type: Int32) async throws -> SFTPAttributes {
        let session = session
        return try await run("stat \(path)") { engine in
            var attributes = LIBSSH2_SFTP_ATTRIBUTES()
            let code = libssh2_sftp_stat_ex(session.raw, path.chars, path.length, type, &attributes)
            guard try engine.sftpResult(code, session: session, path: path.description) != nil else { return nil }
            return SFTPAttributes(attributes)
        }
    }

    /// Permission bits only. Size, owner and times stay as they are.
    public func setPermissions(_ path: SFTPPath, permissions: UInt32) async throws {
        let session = session
        _ = try await run("chmod \(path)") { engine in
            var attributes = LIBSSH2_SFTP_ATTRIBUTES()
            attributes.flags = UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS)
            attributes.permissions = UInt(permissions & 0o7777)
            let code = libssh2_sftp_stat_ex(session.raw, path.chars, path.length, LIBSSH2_SFTP_SETSTAT,
                &attributes)
            return try engine.sftpResult(code, session: session, path: path.description)
        }
    }

    public func makeDirectory(_ path: SFTPPath, permissions: UInt32 = 0o755) async throws {
        let session = session
        _ = try await run("mkdir \(path)") { engine in
            let code = libssh2_sftp_mkdir_ex(session.raw, path.chars, path.length, Int(permissions))
            return try engine.sftpResult(code, session: session, path: path.description)
        }
    }

    public func removeDirectory(_ path: SFTPPath) async throws {
        let session = session
        _ = try await run("rmdir \(path)") { engine in
            let code = libssh2_sftp_rmdir_ex(session.raw, path.chars, path.length)
            return try engine.sftpResult(code, session: session, path: path.description)
        }
    }

    public func removeFile(_ path: SFTPPath) async throws {
        let session = session
        _ = try await run("unlink \(path)") { engine in
            let code = libssh2_sftp_unlink_ex(session.raw, path.chars, path.length)
            return try engine.sftpResult(code, session: session, path: path.description)
        }
    }

    /// Without `overwrite` the rename fails if the target exists, as SFTP version 3 defines it. With
    /// it, the OpenSSH `posix-rename` extension replaces the target atomically.
    public func rename(_ source: SFTPPath, to target: SFTPPath, overwrite: Bool = false) async throws {
        let session = session
        _ = try await run("rename \(source)") { engine in
            let code = overwrite
                ? libssh2_sftp_posix_rename_ex(
                    session.raw, source.chars, Int(source.length), target.chars, Int(target.length)
                )
                : libssh2_sftp_rename_ex(session.raw, source.chars, source.length, target.chars, target.length, 0)
            return try engine.sftpResult(code, session: session, path: source.description)
        }
    }
}

/// A byte buffer with a stable address, as libssh2 needs one for a call it may ask to have repeated.
final class UnsafeMutableTemporaryBuffer {
    let base: UnsafeMutablePointer<CChar>
    let count: Int

    init(count: Int) {
        self.count = count
        base = .allocate(capacity: count)
    }

    deinit {
        base.deallocate()
    }

    func bytes(length: Int) -> [UInt8] {
        Array(UnsafeRawBufferPointer(start: base, count: length))
    }

    func data(length: Int) -> Data {
        Data(bytes: base, count: length)
    }
}

/// Paths that are known to be text, for callers with nothing stranger.
extension SFTPClient {
    public func realPath(_ path: String) async throws -> String { try await realPath(SFTPPath(path)).description }
    public func stat(_ path: String) async throws -> SFTPAttributes { try await stat(SFTPPath(path)) }
    public func lstat(_ path: String) async throws -> SFTPAttributes { try await lstat(SFTPPath(path)) }
    public func setPermissions(_ path: String, permissions: UInt32) async throws {
        try await setPermissions(SFTPPath(path), permissions: permissions)
    }
    public func makeDirectory(_ path: String, permissions: UInt32 = 0o755) async throws {
        try await makeDirectory(SFTPPath(path), permissions: permissions)
    }
    public func removeDirectory(_ path: String) async throws { try await removeDirectory(SFTPPath(path)) }
    public func removeFile(_ path: String) async throws { try await removeFile(SFTPPath(path)) }
    public func rename(_ source: String, to target: String, overwrite: Bool = false) async throws {
        try await rename(SFTPPath(source), to: SFTPPath(target), overwrite: overwrite)
    }
    public func list(_ path: String) async throws -> [SFTPEntry] { try await list(SFTPPath(path)) }
    public func list(_ path: String, limit: Int) async throws -> SFTPListing {
        try await list(SFTPPath(path), limit: limit)
    }
    public func openRead(_ path: String, offset: UInt64 = 0) async throws -> SFTPFileReader {
        try await openRead(SFTPPath(path), offset: offset)
    }
    public func openWrite(
        _ path: String, mode: SFTPWriteMode = .truncate, permissions: UInt32 = 0o644, offset: UInt64 = 0
    ) async throws -> SFTPFileWriter {
        try await openWrite(SFTPPath(path), mode: mode, permissions: permissions, offset: offset)
    }
}

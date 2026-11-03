import CLibSSH2
import Foundation

private let readChunk = 256 * 1024

extension SFTPClient {
    /// Entries of a directory, without `.` and `..`.
    public func list(_ path: SFTPPath) async throws -> [SFTPEntry] {
        try await list(path, limit: Int.max).entries
    }

    /// At most `limit` entries. A directory can hold more than the app can keep in memory, and a server can say anything.
    ///
    /// One queue entry per batch and not one for the whole listing: other calls on this connection take their turn in between, so
    /// that a transfer is not held up by a directory of 100,000 names.
    public func list(_ path: SFTPPath, limit: Int) async throws -> SFTPListing {
        let session = session
        let lister = EngineOnly(DirectoryLister(session: session, path: path, limit: limit))
        let handle = try await open(path, flags: UInt(LIBSSH2_FXF_READ), mode: 0, type: LIBSSH2_SFTP_OPENDIR)
        do {
            while try await run("listing \(path)", step: { engine -> Bool? in
                try lister.value.readBatch(engine, handle: handle)
            }) {}
        } catch {
            // Maybe cancelled, so this cannot be awaited.
            owner.engine.post { $0.closeHandleLater(handle, session: session) }
            throw error
        }
        try await closeHandle(handle, path: path)
        return try await run("listing \(path)") { _ -> SFTPListing? in lister.value.listing }
    }

    /// Opens a file for reading, positioned at `offset`.
    public func openRead(_ path: SFTPPath, offset: UInt64 = 0) async throws -> SFTPFileReader {
        let handle = try await open(path, flags: UInt(LIBSSH2_FXF_READ), mode: 0, type: LIBSSH2_SFTP_OPENFILE)
        try await position(handle, at: offset)
        return SFTPFileReader(client: self, handle: handle, path: path)
    }

    /// - Parameter offset: where the first write lands. Writes carry their offset on the wire, so what a dead connection's
    ///   server may still be writing behind this cannot get in the way.
    public func openWrite(
        _ path: SFTPPath, mode: SFTPWriteMode = .truncate, permissions: UInt32 = 0o644, offset: UInt64 = 0
    ) async throws -> SFTPFileWriter {
        let handle = try await open(path, flags: mode.openFlags, mode: Int(permissions), type: LIBSSH2_SFTP_OPENFILE)
        try await position(handle, at: offset)
        return SFTPFileWriter(client: self, handle: handle, path: path)
    }

    /// Moves a handle just opened to `offset`. If that fails, as when the caller was cancelled, nothing holds the handle yet to close
    /// it: it is closed here, or it stayed open on the server until the SFTP session ended.
    private func position(_ handle: SFTPEngineHandle, at offset: UInt64) async throws {
        guard offset > 0 else { return }
        do {
            _ = try await run("seeking") { _ -> Bool? in
                libssh2_sftp_seek64(handle.raw, offset)
                return true
            }
        } catch {
            let session = session
            // Maybe cancelled, so this cannot be awaited.
            owner.engine.post { $0.closeHandleLater(handle, session: session) }
            throw error
        }
    }

    private func open(_ path: SFTPPath, flags: UInt, mode: Int, type: Int32) async throws -> SFTPEngineHandle {
        let session = session
        return try await owner.engine.run(
            queue: session.queue, timeout: callTimeout, label: "opening \(path)",
            discard: { engine, handle in engine.closeHandleLater(handle, session: session) },
            step: { engine in
                try engine.requireSFTPAlive(session, afterBlocking: false)
                if let handle = try engine.stepOpen(session, path: path, flags: flags, mode: mode, type: type) {
                    return handle
                }
                try engine.requireSFTPAlive(session, afterBlocking: true)
                return nil
            }
        )
    }

    /// Closes a handle after whatever is queued.
    func closeHandle(_ handle: SFTPEngineHandle, path: SFTPPath) async throws {
        let session = session
        _ = try await run("closing \(path)") { engine -> Bool? in
            guard !handle.closed else { return true }
            let code = libssh2_sftp_close_handle(handle.raw)
            if code == LIBSSH2_ERROR_EAGAIN {
                return nil
            }
            session.forget(handle)
            if code < 0 { throw engine.sftpError(code, session: session, path: path.description) }
            return true
        }
    }
}

extension ConnectionEngine {
    fileprivate func stepOpen(
        _ session: SFTPEngineSession, path: SFTPPath, flags: UInt, mode: Int, type: Int32
    ) throws -> SFTPEngineHandle? {
        let raw = libssh2_sftp_open_ex(session.raw, path.chars, path.length, flags, mode, type)
        guard let raw else {
            let code = libssh2_session_last_errno(self.session)
            if code == LIBSSH2_ERROR_EAGAIN {
                return nil
            }
            throw sftpError(code, session: session, path: path.description)
        }
        let handle = SFTPEngineHandle(raw: raw)
        session.handles.append(handle)
        return handle
    }

    /// Closes a handle whose owner went away, ignoring the outcome.
    func closeHandleLater(_ handle: SFTPEngineHandle, session: SFTPEngineSession) {
        let operation = EngineOp(
            deadline: nil, timeoutLabel: "closing a file", isAbandoned: { false }, failure: { _ in },
            step: { engine in
                guard !handle.closed else { return .finished }
                let code = libssh2_sftp_close_handle(handle.raw)
                if code == LIBSSH2_ERROR_EAGAIN {
                    return .blocked
                }
                session.forget(handle)
                if code < 0 { _ = engine.sftpError(code, session: session, path: "") }
                return .finished
            }
        )
        session.queue.append(operation)
    }
}

/// A directory being read. Only ever touched on the engine, in turn with everything else.
private final class DirectoryLister {
    /// Reading stops between entries, which is the one place the session can do something else. A reply holds many names.
    private static let batch = 256

    private let session: SFTPEngineSession
    private let path: SFTPPath
    private let limit: Int
    private var entries: [SFTPEntry] = []
    private var finishedReading = false
    private var isTruncated = false
    private var batchRead = 0
    private let name = UnsafeMutableTemporaryBuffer(count: 4096)

    init(session: SFTPEngineSession, path: SFTPPath, limit: Int) {
        self.session = session
        self.path = path
        self.limit = limit
    }

    var listing: SFTPListing { SFTPListing(entries: entries, isTruncated: isTruncated) }

    /// `nil` to be stepped again, `true` for another batch and `false` at the end.
    func readBatch(_ engine: ConnectionEngine, handle: SFTPEngineHandle) throws -> Bool? {
        while !finishedReading, batchRead < Self.batch {
            // A call that would block must be repeated before anything else runs on this session.
            guard try readEntry(engine, handle) else { return nil }
            batchRead += 1
        }
        batchRead = 0
        return !finishedReading
    }

    /// True if the listing moved on, and false if it would block.
    private func readEntry(_ engine: ConnectionEngine, _ handle: SFTPEngineHandle) throws -> Bool {
        var attributes = LIBSSH2_SFTP_ATTRIBUTES()
        let length = libssh2_sftp_readdir_ex(handle.raw, name.base, name.count, nil, 0, &attributes)
        if length == LIBSSH2_ERROR_EAGAIN {
            return false
        }
        if length < 0 {
            throw engine.sftpError(length, session: session, path: path.description)
        }
        if length == 0 {
            finishedReading = true
            return true
        }
        let entryName = name.bytes(length: Int(length))
        guard entryName != [0x2E] && entryName != [0x2E, 0x2E] else { return true }
        guard entries.count < limit else {
            isTruncated = true
            finishedReading = true
            return true
        }
        entries.append(SFTPEntry(rawName: entryName, attributes: SFTPAttributes(attributes)))
        return true
    }
}

/// Reads a remote file in order. The next chunk is requested only when `read` is called, so a slow
/// consumer holds back the transfer and other work keeps going in between.
public final class SFTPFileReader: Sendable {
    private let client: SFTPClient
    private let handle: SFTPEngineHandle
    private let path: SFTPPath

    init(client: SFTPClient, handle: SFTPEngineHandle, path: SFTPPath) {
        self.client = client
        self.handle = handle
        self.path = path
    }

    deinit {
        let (handle, session) = (handle, client.session)
        client.owner.engine.post { $0.closeHandleLater(handle, session: session) }
    }

    /// The next chunk, or `nil` at end of file. After a cancellation the position is unknown, so
    /// close this reader and open another at the desired offset.
    public func read() async throws -> Data? {
        let (handle, session, path) = (handle, client.session, path)
        let buffer = EngineOnly(UnsafeMutableTemporaryBuffer(count: readChunk))
        return try await client.run("reading \(path)", bounded: false) { engine -> Data?? in
            guard !handle.closed else { throw SSHError.closed }
            let got = libssh2_sftp_read(handle.raw, buffer.value.base, readChunk)
            if got == LIBSSH2_ERROR_EAGAIN {
                return nil
            }
            if got < 0 { throw engine.sftpError(Int32(clamping: got), session: session, path: path.description) }
            return .some(got == 0 ? nil : buffer.value.data(length: got))
        }
    }

    public func close() async {
        try? await client.closeHandle(handle, path: path)
    }
}

/// Writes a remote file in order. `write` returns once the server acknowledged the bytes.
public final class SFTPFileWriter: Sendable {
    private let client: SFTPClient
    private let handle: SFTPEngineHandle
    private let path: SFTPPath

    init(client: SFTPClient, handle: SFTPEngineHandle, path: SFTPPath) {
        self.client = client
        self.handle = handle
        self.path = path
    }

    deinit {
        let (handle, session) = (handle, client.session)
        client.owner.engine.post { $0.closeHandleLater(handle, session: session) }
    }

    public func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        let (handle, session, path) = (handle, client.session, path)
        let cursor = EngineOnly(WriteCursor())
        _ = try await client.run("writing \(path)", bounded: false) { engine -> Bool? in
            guard !handle.closed else { throw SSHError.closed }
            let done = try engine.stepWrite(data, cursor: cursor.value, handle: handle, session: session, path: path)
            return done ? true : nil
        }
    }

    /// Closes the file, and reports a failure the server only notices at that point.
    public func finish() async throws {
        try await client.closeHandle(handle, path: path)
    }

    public func close() async {
        try? await client.closeHandle(handle, path: path)
    }
}

private final class WriteCursor {
    var offset = 0
}

extension ConnectionEngine {
    /// True when all bytes are acknowledged. libssh2 sends ahead and returns what was acknowledged,
    /// so the next call starts past those, which it needs in order to match them to its own queue.
    fileprivate func stepWrite(
        _ data: Data, cursor: WriteCursor, handle: SFTPEngineHandle, session: SFTPEngineSession, path: SFTPPath
    ) throws -> Bool {
        while cursor.offset < data.count {
            let written = data.withUnsafeBytes { raw -> Int in
                guard let base = raw.bindMemory(to: CChar.self).baseAddress else { return 0 }
                return libssh2_sftp_write(handle.raw, base + cursor.offset, raw.count - cursor.offset)
            }
            if written == LIBSSH2_ERROR_EAGAIN {
                return false
            }
            if written < 0 { throw sftpError(Int32(clamping: written), session: session, path: path.description) }
            cursor.offset += written
        }
        return true
    }
}

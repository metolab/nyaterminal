import CLibSSH2
import Foundation
import os

/// A directory entry or stat result.
public struct SFTPAttributes: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case file, directory, symlink, other, unknown
    }

    public var kind: Kind
    public var size: UInt64?
    /// Permission bits only.
    public var permissions: UInt32?
    /// Seconds since 1970.
    public var modified: UInt64?
    public var accessed: UInt64?
    public var uid: UInt32?
    public var gid: UInt32?

    init(_ raw: LIBSSH2_SFTP_ATTRIBUTES) {
        let flags = Int32(truncatingIfNeeded: raw.flags)
        kind = .unknown
        if flags & LIBSSH2_SFTP_ATTR_SIZE != 0 { size = raw.filesize }
        if flags & LIBSSH2_SFTP_ATTR_UIDGID != 0 {
            uid = UInt32(truncatingIfNeeded: raw.uid)
            gid = UInt32(truncatingIfNeeded: raw.gid)
        }
        if flags & LIBSSH2_SFTP_ATTR_ACMODTIME != 0 {
            modified = UInt64(raw.mtime)
            accessed = UInt64(raw.atime)
        }
        if flags & LIBSSH2_SFTP_ATTR_PERMISSIONS != 0 {
            permissions = UInt32(truncatingIfNeeded: raw.permissions & 0o7777)
            kind = Self.kind(mode: raw.permissions)
        }
    }

    private static func kind(mode: UInt) -> Kind {
        switch Int32(truncatingIfNeeded: mode) & LIBSSH2_SFTP_S_IFMT {
        case LIBSSH2_SFTP_S_IFREG: .file
        case LIBSSH2_SFTP_S_IFDIR: .directory
        case LIBSSH2_SFTP_S_IFLNK: .symlink
        default: .other
        }
    }
}

public struct SFTPEntry: Hashable, Sendable {
    /// For showing. U+FFFD stands for bytes that are not UTF-8, and `rawName` is what the server has.
    public var name: String { SFTPPath(bytes: rawName).description }
    public let rawName: [UInt8]
    public let attributes: SFTPAttributes
}

/// A path as bytes, since a server's names need not be UTF-8. libssh2 takes a pointer and a length, so there is no terminator.
public struct SFTPPath: Hashable, Sendable, CustomStringConvertible {
    let chars: [CChar]

    public init(bytes: [UInt8]) {
        chars = bytes.map { CChar(bitPattern: $0) }
    }

    public init(_ text: String) {
        self.init(bytes: Array(text.utf8))
    }

    public var bytes: [UInt8] { chars.map { UInt8(bitPattern: $0) } }
    var length: UInt32 { UInt32(chars.count) }

    /// What can be shown of it, with U+FFFD for what cannot.
    public var description: String {
        let bytes = bytes
        if let text = String(bytes: bytes, encoding: .utf8) { return text }
        var scalars = String.UnicodeScalarView()
        var decoder = UTF8()
        var iterator = bytes.makeIterator()
        while true {
            switch decoder.decode(&iterator) {
            case .scalarValue(let scalar): scalars.append(scalar)
            case .error: scalars.append("\u{FFFD}")
            case .emptyInput: return String(scalars)
            }
        }
    }
}

/// A directory's entries, up to a limit.
public struct SFTPListing: Hashable, Sendable {
    public let entries: [SFTPEntry]
    public let isTruncated: Bool
}

public enum SFTPWriteMode: Hashable, Sendable {
    case truncate, createNew, append
    /// The file must exist, and nothing in it changes until it is written over.
    case existing

    var openFlags: UInt {
        let common = UInt(LIBSSH2_FXF_WRITE | LIBSSH2_FXF_CREAT)
        switch self {
        case .truncate: return common | UInt(LIBSSH2_FXF_TRUNC)
        case .createNew: return common | UInt(LIBSSH2_FXF_EXCL)
        case .append: return common | UInt(LIBSSH2_FXF_APPEND)
        case .existing: return UInt(LIBSSH2_FXF_WRITE)
        }
    }
}

/// libssh2's state for one SFTP subsystem. Touched only on the engine thread.
final class SFTPEngineSession: @unchecked Sendable { // See above.
    let raw: OpaquePointer
    let channel: OpaquePointer?
    /// libssh2 keeps per-operation state in the SFTP session, so its calls run one at a time.
    let queue = OpQueue()
    /// Open handles, because `libssh2_sftp_shutdown` does not free them.
    var handles: [SFTPEngineHandle] = []
    /// Set on the engine thread, read anywhere: the subsystem's channel saw its end while the connection may live on.
    private let ended = OSAllocatedUnfairLock(initialState: false)

    var hasEnded: Bool { ended.withLock { $0 } }

    func markEnded() {
        ended.withLock { $0 = true }
    }

    init(raw: OpaquePointer) {
        self.raw = raw
        self.channel = libssh2_sftp_get_channel(raw)
    }

    /// For teardown, when the socket is already shut down and nothing can block.
    func closeEverything() {
        for handle in handles where !handle.closed {
            for _ in 0..<16 where libssh2_sftp_close_handle(handle.raw) != LIBSSH2_ERROR_EAGAIN {
                break
            }
            handle.closed = true
        }
        handles.removeAll()
    }

    func forget(_ handle: SFTPEngineHandle) {
        handle.closed = true
        handles.removeAll { $0 === handle }
    }
}

/// An open file or directory. Touched only on the engine thread.
final class SFTPEngineHandle: @unchecked Sendable { // See above.
    let raw: OpaquePointer
    var closed = false

    init(raw: OpaquePointer) {
        self.raw = raw
    }
}

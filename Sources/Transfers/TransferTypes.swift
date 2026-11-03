import Domain
import Foundation
import HostLink

public struct TransferID: Hashable, Sendable {
    public let rawValue: UUID

    public init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

/// What to do about a target that already exists.
public enum ConflictPolicy: Hashable, Sendable {
    /// Waits for a person, one target at a time.
    case ask
    case skip
    /// Replaces it atomically, once the new file is complete.
    case overwrite
    /// Picks a free name beside it, `report (1).txt`.
    case keepBoth
}

public enum ConflictDecision: Hashable, Sendable {
    case skip, overwrite, keepBoth
}

/// A person's answer is wanted about this.
public struct TransferConflict: Hashable, Sendable {
    public let target: String
    /// Can only be skipped or kept beside: nothing here ever replaces a directory with a file.
    public let targetIsDirectory: Bool
    public let targetSize: UInt64?

    public init(target: String, targetIsDirectory: Bool, targetSize: UInt64?) {
        self.target = target
        self.targetIsDirectory = targetIsDirectory
        self.targetSize = targetSize
    }
}

/// One thing to transfer: a file, or a directory with what is under it.
public enum TransferRequest: Hashable, Sendable {
    case upload(local: URL, toDirectory: RemotePath, policy: ConflictPolicy)
    case download(remote: RemotePath, toDirectory: URL, policy: ConflictPolicy)

    public var name: String {
        switch self {
        case .upload(let local, _, _): local.lastPathComponent
        case .download(let remote, _, _): remote.lastComponent
        }
    }

    public var isUpload: Bool {
        if case .upload = self { return true }
        return false
    }

    var policy: ConflictPolicy {
        switch self {
        case .upload(_, _, let policy), .download(_, _, let policy): policy
        }
    }
}

/// Why a transfer stopped. Each says what the person can do about it.
public enum TransferFailure: Error, Hashable, Sendable {
    case permissionDenied(String)
    case notFound(String)
    case noSpace(String)
    /// Gave up after trying for a while. What was transferred is gone, and trying again starts over.
    case disconnected(String)
    /// Not one that can be retried without a person: host key, login, the machine went away.
    case machineUnavailable(String)
    /// More files than a transfer may hold in memory. See `TransferLimits.maxEntries`.
    case tooManyEntries(limit: Int)
    /// The server gave a name that cannot be a file's name, such as `../x`.
    case refusedName(String)
    case targetExists(String)
    case other(String)
}

public enum TransferState: Hashable, Sendable {
    case queued
    /// Finding out what is under a directory.
    case scanning
    case running
    /// Waits for `TransferCenter.resolve`.
    case waitingForDecision(TransferConflict)
    /// The connection went away. It goes on from where it was, if the source did not change.
    case reconnecting(attempt: Int)
    case finished
    case failed(TransferFailure)
    case cancelled

    public var isFinal: Bool {
        switch self {
        case .finished, .failed, .cancelled: true
        default: false
        }
    }
}

public struct TransferProgress: Hashable, Sendable {
    public var bytesDone: UInt64 = 0
    /// `nil` while scanning.
    public var bytesTotal: UInt64?
    public var filesDone = 0
    public var filesTotal: Int?

    public init() {}

    /// From 0 to 1, if it is known.
    public var fraction: Double? {
        guard let bytesTotal else { return nil }
        guard bytesTotal > 0 else {
            guard let filesTotal, filesTotal > 0 else { return nil }
            return Double(filesDone) / Double(filesTotal)
        }
        return min(Double(bytesDone) / Double(bytesTotal), 1)
    }
}

/// Something under a transfer that was left out. The transfer itself carries on.
public struct TransferNote: Hashable, Sendable {
    public enum Reason: Hashable, Sendable {
        case symlink, specialFile, refusedName, skippedExisting, unreadable, targetNotDirectory
    }

    public let path: String
    public let reason: Reason

    public init(path: String, reason: Reason) {
        self.path = path
        self.reason = reason
    }
}

public struct TransferRecord: Hashable, Sendable, Identifiable {
    public let id: TransferID
    public let machine: MachineID
    public let request: TransferRequest
    public var state: TransferState = .queued
    public var progress = TransferProgress()
    /// At most `TransferLimits.maxNotes`, with the rest only counted.
    public var notes: [TransferNote] = []
    public var noteCount = 0
    /// Where the last file finished up.
    public var lastResult: String?

    public init(id: TransferID, machine: MachineID, request: TransferRequest) {
        self.id = id
        self.machine = machine
        self.request = request
    }
}

/// How `Transfers` gets at a machine's files. `AppComposition` answers this from the fleet. Throwing is the normal answer for
/// a machine that cannot be reached now.
public protocol FileSystemProviding: Sendable {
    func fileSystem(for machine: MachineID) async throws -> any RemoteFileSystem
}

/// The provider's answer while a machine might come back by itself.
public enum FileSystemUnavailable: Error, Hashable, Sendable {
    case notNow(String)
    /// It will not come back without a person, or it is gone.
    case needsPerson(String)
}

public struct TransferLimits: Sendable {
    /// Jobs running at once on one machine. A job does one file at a time. SFTP calls are served in turn on one connection,
    /// so more than this only shares the same pipe more thinly.
    public var maxConcurrentJobs = 2
    /// How much of a local file is held at a time. An upload waits for the server's answer once per chunk, so this is also what sets
    /// its speed on a link with some delay. Remote reads have their own, in `SSHKit`.
    public var chunkSize = 1024 * 1024
    /// Files and directories under one job. A plan holds a path for each.
    public var maxEntries = 100_000
    public var maxDepth = 64
    public var maxNotes = 100
    /// Tries in a row with no progress before giving up: 1, 2, 4, 8, 16, 30, 30, 30 seconds, about two minutes.
    public var maxAttempts = 8
    public var retryBase: Duration = .seconds(1)
    public var retryMaximum: Duration = .seconds(30)
    /// How long an attempt may go with nothing moved and nothing answered before its connection is given up on. A chunk is the unit
    /// here, so this also means a link slower than about 9 KB/s is taken for a stall on upload, and 2 KB/s on download.
    public var stallTimeout: Duration = .seconds(120)
    /// How often progress is reported, at most.
    public var progressInterval: Duration = .milliseconds(100)
    /// Finished records kept per machine.
    public var keptRecords = 100
    /// Bound on removing a temporary file after a cancel. If the connection is gone it is retried later.
    public var cleanupTimeout: Duration = .seconds(10)

    public init() {}

    public static let standard = TransferLimits()

    func delay(attempt: Int) -> Duration {
        let exponent = max(0, min(attempt - 1, 12))
        return min(retryBase * (1 << exponent), retryMaximum)
    }
}

/// Reads a thrown error for what it means to a transfer.
enum TransferErrors {
    /// Worth trying again, by itself, on another connection.
    static func isTransient(_ error: any Error) -> Bool {
        switch error {
        case FileSystemUnavailable.notNow: return true
        case let error as HostLinkError:
            switch error {
            case .disconnected, .networkUnreachable, .timedOut, .proxyFailure, .channelRefused, .closed: return true
            default: return false
            }
        default: return false
        }
    }

    static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if case HostLinkError.cancelled = error { return true }
        return false
    }

    static func isNotFound(_ error: any Error) -> Bool {
        if case HostLinkError.fileSystem(.notFound, _) = error { return true }
        return false
    }

    static func failure(from error: any Error, path: String) -> TransferFailure {
        switch error {
        case FileSystemUnavailable.notNow(let why): return .disconnected(why)
        case FileSystemUnavailable.needsPerson(let why): return .machineUnavailable(why)
        case let failure as LocalFileFailure: return failure.transferFailure
        case let failure as TransferFailure: return failure
        case let error as HostLinkError: return failure(from: error, path: path)
        default: return .other(String(describing: error))
        }
    }

    private static func failure(from error: HostLinkError, path: String) -> TransferFailure {
        switch error {
        case .fileSystem(let kind, let place): return failure(kind, at: place.isEmpty ? path : place)
        case .disconnected(let why), .networkUnreachable(let why), .timedOut(let why), .proxyFailure(let why),
             .channelRefused(let why):
            return .disconnected(why)
        case .closed: return .disconnected("closed")
        case .authenticationFailed(let why), .configuration(let why): return .machineUnavailable(why)
        case .hostKeyUnknown: return .machineUnavailable("unknown host key")
        case .hostKeyChanged: return .machineUnavailable("changed host key")
        case .protocolFailure(let why): return .other(why)
        case .cancelled: return .other("cancelled")
        }
    }

    private static func failure(_ kind: FileSystemFailure, at path: String) -> TransferFailure {
        switch kind {
        case .permissionDenied: .permissionDenied(path)
        case .notFound: .notFound(path)
        case .noSpace: .noSpace(path)
        case .alreadyExists: .targetExists(path)
        default: .other("\(kind): \(path)")
        }
    }
}

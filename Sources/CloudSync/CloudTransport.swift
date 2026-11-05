import Foundation

/// One item as iCloud holds it. Everything in it is end-to-end encrypted: CloudKit sees the record's name and type only.
public struct CloudRecord: Hashable, Sendable {
    /// What this build writes. A record of a later format is left alone rather than misread.
    public static let currentFormat = 1

    public var item: SyncItem
    public var format: Int
    /// When the change was made, on the device that made it. The later one wins a conflict.
    public var modifiedAt: Date
    /// The item itself, as JSON.
    public var body: Data
    /// Its secrets: a key's private part, a machine's passwords. Missing never means deleted: a device keeps what it has, and one
    /// that has what a record lacks sends it again with it (`lacksWhatIsHere`). Only a record from a version with a switch that
    /// kept them back, or from a device without the password, comes without.
    public var secret: Data?

    public init(item: SyncItem, format: Int = currentFormat, modifiedAt: Date, body: Data, secret: Data?) {
        self.item = item
        self.format = format
        self.modifiedAt = modifiedAt
        self.body = body
        self.secret = secret
    }
}

/// How iCloud is doing, for Settings to say.
public enum CloudStatus: Hashable, Sendable {
    /// Sync is off on this device, or this build cannot use iCloud.
    case off
    case starting
    case syncing
    case upToDate(Date)
    /// No iCloud account, or one this app may not use.
    case noAccount
    case failed(String)
}

/// Where records go: CloudKit in the app, an in-memory server in tests. It owns ordering, retries and whatever it needs to know
/// about the server's copies; it asks its delegate for a record's content only when it sends it, so what goes is what is current.
public protocol CloudTransport: AnyObject, Sendable {
    func start(delegate: any CloudTransportDelegate) async
    /// A later save or deletion of the same item replaces an earlier one that has not gone yet.
    func enqueue(saves: [SyncItem], deletions: [SyncItem]) async
    /// Fetches, then sends, now rather than when the transport would on its own.
    func syncNow() async
    /// Every record the server has, as it is now, to the delegate's `received`, as if none had been seen before: a check of all of
    /// them, where a fetch brings only what changed. `false` if the server could not be read, to try again another time.
    func fetchEverything() async -> Bool
    func stop() async
    /// Which records the server is known to have, and which wait to be sent.
    func progress() async -> CloudProgress
}

/// What a transport knows of where each record is, by `SyncItem.recordName`.
public struct CloudProgress: Equatable, Sendable {
    /// The server has a version of these, saved from here or fetched.
    public var confirmed: Set<String>
    /// Saves and deletions not sent yet, or sent and not yet answered.
    public var pending: Set<String>

    public init(confirmed: Set<String> = [], pending: Set<String> = []) {
        self.confirmed = confirmed
        self.pending = pending
    }
}

/// What a transport needs from the device: current content, and somewhere to put what arrives.
public protocol CloudTransportDelegate: AnyObject, Sendable {
    /// The item as it is now. `nil` if it is gone or no longer synced, and then nothing is sent.
    func record(for item: SyncItem) async -> CloudRecord?
    /// What the server has that this device has not seen, from a fetch or a conflict, and records that were deleted there,
    /// from a fetch or from a save that found it gone. Where the version here is newer, the delegate enqueues it again itself.
    func received(_ records: [CloudRecord], deletions: [SyncItem]) async
    /// Everything this device has to offer, for the first sync and after the server lost it all.
    func everything() async -> [SyncItem]
    func statusChanged(_ status: CloudStatus) async
}

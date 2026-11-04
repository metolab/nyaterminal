import CloudKit
import Foundation

/// How a `CloudRecord` is a `CKRecord`. Every field is in `encryptedValues`, so the server holds ciphertext only, and the keys for it
/// are in the account's iCloud Keychain.
enum CloudKitRecords {
    static let zoneID = CKRecordZone.ID(zoneName: "Machines", ownerName: CKCurrentUserDefaultName)

    private enum Field {
        static let format = "format"
        static let modifiedAt = "modifiedAt"
        static let body = "body"
        static let secret = "secret"
    }

    static func recordID(_ item: SyncItem) -> CKRecord.ID {
        CKRecord.ID(recordName: item.recordName, zoneID: zoneID)
    }

    /// Writes `cloud` into `record`, which carries the server's version when there is one. A missing secret clears the field.
    static func encode(_ cloud: CloudRecord, into record: CKRecord) {
        record.encryptedValues[Field.format] = cloud.format
        record.encryptedValues[Field.modifiedAt] = cloud.modifiedAt
        record.encryptedValues[Field.body] = cloud.body
        record.encryptedValues[Field.secret] = cloud.secret
    }

    static func decode(_ record: CKRecord) -> CloudRecord? {
        guard let item = SyncItem(recordName: record.recordID.recordName),
              let body: Data = record.encryptedValues[Field.body],
              let modifiedAt: Date = record.encryptedValues[Field.modifiedAt] else { return nil }
        let format: Int = record.encryptedValues[Field.format] ?? 1
        let secret: Data? = record.encryptedValues[Field.secret]
        return CloudRecord(item: item, format: format, modifiedAt: modifiedAt, body: body, secret: secret)
    }

    /// The server's version of a record, without its content, so that the next save names the version it replaces.
    static func systemFields(of record: CKRecord) -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        return archiver.encodedData
    }

    static func record(fromSystemFields data: Data) -> CKRecord? {
        guard let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        unarchiver.requiresSecureCoding = true
        defer { unarchiver.finishDecoding() }
        return CKRecord(coder: unarchiver)
    }
}

/// What the CloudKit transport keeps between runs, in `cloud-engine.json`: the engine's own state, which holds what is still to send
/// and where fetching left off, and the server's version of each record.
struct CloudKitState: Codable {
    var engine: CKSyncEngine.State.Serialization?
    var systemFields: [String: Data] = [:]
}

struct CloudKitStateFile: Sendable {
    let url: URL

    init(directory: URL) {
        url = directory.appendingPathComponent("cloud-engine.json")
    }

    func load() -> CloudKitState {
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(CloudKitState.self, from: data) else { return CloudKitState() }
        return state
    }

    func save(_ state: CloudKitState) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

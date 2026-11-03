import Foundation

/// A catalog file's JSON, before it is decoded into hosts.
public typealias CatalogJSON = [String: Any]

/// The file format's version and how to bring older files up to it.
///
/// To change the format: bump `current`, and add a step keyed by the version it upgrades from. Each
/// step takes a document of that version and returns one of the next version.
public struct CatalogSchema: Sendable {
    public typealias Step = @Sendable (CatalogJSON) throws -> CatalogJSON

    public static let currentVersion = 1
    public static let live = CatalogSchema(current: currentVersion, steps: [:])

    public let current: Int
    public let steps: [Int: Step]

    public init(current: Int, steps: [Int: Step]) {
        self.current = current
        self.steps = steps
    }

    /// Brings `document` from `version` to the current one, a step at a time.
    func migrate(_ document: inout CatalogJSON, from version: Int) throws {
        var version = version
        while version < current {
            guard let step = steps[version] else {
                throw CatalogFileError.noMigration(from: version)
            }
            document = try step(document)
            version += 1
            document[CatalogFile.versionKey] = version
        }
    }
}

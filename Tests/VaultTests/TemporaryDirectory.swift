import Foundation

/// A directory that goes when the last thing holding it does. A test value is dropped when its test ends, whichever way it ends, so
/// that neither test data nor a development secrets file stays behind in `$TMPDIR`.
final class TemporaryDirectory: Sendable {
    let url: URL

    init(_ prefix: String) {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

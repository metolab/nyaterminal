import CLibSSH2
import Foundation

/// The libssh2 this target is linked against. Its types stay inside this target.
public enum SSHKitBuildInfo {
    public static var libraryVersion: String {
        libssh2_version(0).map { String(cString: $0) } ?? "unknown"
    }
}

/// libssh2 needs one process-wide init before the first session, and it is not thread safe.
/// A `static let` runs exactly once, and the library then stays up for the life of the process.
enum LibSSH2Runtime {
    private static let initResult: Int32 = libssh2_init(0)

    static func ensureInitialized() -> Bool { initResult == 0 }
}

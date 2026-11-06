#if DEBUG
import Domain
import Foundation
import TerminalBackend

/// Debug builds only: with `NYA_TEST_FRAME_LOG` set to a file, the end of every frame each pane gets, escapes spelled out, for finding
/// out what the server said about the cursor and the modes. Compiled out of Release, which `scripts/check.sh` verifies by the name.
enum FrameLog {
    private static let path = ProcessInfo.processInfo.environment["NYA_TEST_FRAME_LOG"]

    static func append(_ frame: TerminalFrame, pane: PaneID) {
        guard let path else { return }
        let tail = frame.bytes.suffix(200)
        // Byte by byte: a tail can start inside a character. Text is kept as it is, controls spelled out, the rest a dot.
        let shown = tail.map { byte -> String in
            switch byte {
            case 0x1B: "ESC"
            case 0x0D: "\\r"
            case 0x0A: "\\n"
            case 0x20..<0x7F: String(UnicodeScalar(byte))
            default: "·"
            }
        }.joined()
        let line = "\(Date().timeIntervalSince1970) \(pane.rawValue) seq \(frame.seq) full \(frame.full) "
            + "\(frame.width)x\(frame.height) \(frame.bytes.count)B ...\(shown)\n"
        guard let handle = FileHandle(forWritingAtPath: path) ?? create(path) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
    }

    private static func create(_ path: String) -> FileHandle? {
        FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
        return FileHandle(forWritingAtPath: path)
    }
}
#endif

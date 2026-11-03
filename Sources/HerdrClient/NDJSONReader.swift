import Foundation
import HostLink

/// Splits a stream into lines, with a bound per line so that a surprise cannot exhaust memory.
actor NDJSONReader {
    private let stream: any ByteStream
    private let maxLineBytes: Int
    private var buffer = Data()
    private var scanned = 0
    private var ended = false

    init(stream: any ByteStream, maxLineBytes: Int) {
        self.stream = stream
        self.maxLineBytes = maxLineBytes
    }

    /// The next non-empty line, without its newline, or `nil` at end of stream. A last line with no
    /// newline still counts.
    func nextLine() async throws -> Data? {
        while true {
            if let line = try takeBufferedLine() {
                if line.isEmpty { continue }
                return line
            }
            if buffer.count > maxLineBytes { throw HerdrError.responseTooLarge(limit: maxLineBytes) }
            if ended { return takeRemainder() }
            guard let chunk = try await stream.read() else {
                ended = true
                continue
            }
            buffer.append(chunk)
        }
    }

    private func takeBufferedLine() throws -> Data? {
        guard let newline = buffer[(buffer.startIndex + scanned)...].firstIndex(of: UInt8(ascii: "\n")) else {
            scanned = buffer.count
            return nil
        }
        let line = Data(buffer[buffer.startIndex..<newline])
        buffer = Data(buffer[(newline + 1)...])
        scanned = 0
        if line.count > maxLineBytes { throw HerdrError.responseTooLarge(limit: maxLineBytes) }
        return line.last == UInt8(ascii: "\r") ? Data(line.dropLast()) : line
    }

    private func takeRemainder() -> Data? {
        defer {
            buffer = Data()
            scanned = 0
        }
        return buffer.isEmpty ? nil : buffer
    }
}

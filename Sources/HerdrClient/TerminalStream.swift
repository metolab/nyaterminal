import Foundation
import HostLink
import TerminalBackend

/// One `herdr terminal session control` process: records from it, commands to it.
///
/// Reading is pull based. Nothing is read until `next` asks, so a consumer that stops asking stops the transport's
/// window, then sshd, then herdr, which coalesces what it has not sent. No buffer here can grow beyond one line.
/// Holds no reconnect policy: whoever opened it decides what an end means.
public actor TerminalStream {
    /// `herdr terminal session control` with the options this client always uses.
    public static func controlArguments(target: String, takeover: Bool, cols: UInt16, rows: UInt16) -> [String] {
        var arguments = ["terminal", "session", "control", target]
        if takeover { arguments.append("--takeover") }
        arguments += ["--cols", String(cols), "--rows", String(rows)]
        return arguments
    }

    /// A long line is a frame of a large grid in base64. A 500 by 200 grid in truecolor stays well below this.
    public static let maxLineBytes = 16 * 1024 * 1024

    private let stream: any ByteStream
    private let reader: NDJSONReader
    private var decoder = TerminalRecordDecoder()
    private var isClosed = false

    public init(stream: any ByteStream, maxLineBytes: Int = TerminalStream.maxLineBytes) {
        self.stream = stream
        reader = NDJSONReader(stream: stream, maxLineBytes: maxLineBytes)
    }

    /// The next record, or `nil` at end of stream. Throws `HerdrError`: `.responseTooLarge` for a line past its bound,
    /// after which the stream cannot continue, since the rest of that line would read as garbage.
    public func next() async throws -> TerminalRecord? {
        do {
            while let line = try await reader.nextLine() {
                if let record = decoder.decode(line) { return record }
            }
            return nil
        } catch {
            throw HerdrError.from(error)
        }
    }

    /// Returns once the transport accepted the line. Suspends while it is full. A command with nothing to send, input
    /// past the server's bound, is dropped here.
    public func send(_ command: TerminalCommand) async throws {
        guard let line = command.encodedLine() else { return }
        do {
            try await stream.write(line)
        } catch {
            throw HerdrError.from(error)
        }
    }

    /// Why the process ended, as far as there is anything to say. An exec that never reached herdr ends with no records.
    public func failureDetail() async -> String {
        String(bytes: await stream.stderrTail().suffix(400), encoding: .utf8) ?? ""
    }

    /// Ends the process: end of file, then SIGTERM, and waits for the transport, a few seconds at most. Safe to repeat.
    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        await stream.close()
    }
}

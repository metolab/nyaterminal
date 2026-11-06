import Domain
import Foundation
import HostLink
import TerminalBackend

/// A pane's terminal on herdr: one `terminal session control` process. See "Terminal streams" in docs/ARCHITECTURE.md.
struct HerdrTerminalOpener: PaneTerminalOpening {
    let link: any HostLink
    let herdrPath: String
    let session: String?

    func openTerminal(
        _ target: String, pane: PaneID, takeover: Bool, cols: UInt16, rows: UInt16
    ) async throws -> any PaneTerminalStream {
        let arguments = TerminalStream.controlArguments(target: target, takeover: takeover, cols: cols, rows: rows)
        do {
            let process = try await link.exec(HerdrEndpoint.command(herdrPath: herdrPath, session: session, arguments))
            return HerdrPaneTerminal(stream: TerminalStream(stream: process))
        } catch {
            throw HerdrError.from(error).terminalStreamFailure
        }
    }
}

/// `TerminalStream` with its failures said in the terms every backend uses.
struct HerdrPaneTerminal: PaneTerminalStream {
    let stream: TerminalStream

    func next() async throws -> TerminalRecord? {
        do {
            return try await stream.next()
        } catch {
            throw HerdrError.from(error).terminalStreamFailure
        }
    }

    func send(_ command: TerminalCommand) async throws {
        do {
            try await stream.send(command)
        } catch {
            throw HerdrError.from(error).terminalStreamFailure
        }
    }

    func failureDetail() async -> String {
        await stream.failureDetail()
    }

    func close() async {
        await stream.close()
    }
}

extension HerdrError {
    /// What it means for a pane's terminal stream.
    var terminalStreamFailure: TerminalStreamFailure {
        switch self {
        case .link(.cancelled), .cancelled: .cancelled
        case .link(let link): .link(link)
        case .responseTooLarge(let limit): .protocolError("a record went past \(limit) bytes")
        case .malformed(let text), .timedOut(let text), .unsupported(let text), .invalidEndpoint(let text):
            .protocolError(text)
        case .connectionClosed(let detail): .endOfStream(detail: detail)
        case .server(let code, let message): .protocolError("\(code): \(message)")
        }
    }
}

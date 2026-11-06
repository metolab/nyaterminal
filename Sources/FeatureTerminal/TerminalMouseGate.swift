import Foundation
import Observation
import TerminalBackend

/// What a pane says when a click could not reach its application.
public struct TerminalMouseNotice: Hashable, Sendable {
    /// What the server said it is.
    public let serverVersion: String
    /// The first version with `terminal.mouse`.
    public let minimumVersion: String
}

/// Whether a pane's pointer events can reach its application, and saying so when they cannot. A server without
/// `terminal.mouse` does not know the command, so nothing is sent to it. A click that goes nowhere without a word looks like a
/// broken terminal: that is how a Local machine whose server was older than its binary looked, see docs/ARCHITECTURE.md.
@MainActor
@Observable
public final class TerminalMouseGate {
    /// Shown for a few seconds after the first press of an attach on a server without the mouse.
    public private(set) var notice: TerminalMouseNotice?

    @ObservationIgnored private let duration: Duration
    @ObservationIgnored private var server: BackendInfo?
    @ObservationIgnored private var saidSoThisAttach = false
    @ObservationIgnored private var hide: Task<Void, Never>?

    init(duration: Duration) {
        self.duration = duration
    }

    /// Whether this attach can send pointer events. False while nothing is attached.
    var isSupported: Bool { server?.supportsTerminalMouse ?? false }
    /// Whether this attach hands on what a program copies with OSC 52.
    var deliversProgramCopies: Bool { server?.deliversProgramCopies ?? false }

    func attached(to server: BackendInfo) {
        self.server = server
        saidSoThisAttach = false
    }

    func detached() {
        server = nil
    }

    /// Whether to send this event. A press that cannot be sent is said once per attach.
    func admit(_ event: TerminalPointerEvent) -> Bool {
        guard let server else { return false }
        if server.supportsTerminalMouse { return true }
        if event.action == .press, !saidSoThisAttach {
            saidSoThisAttach = true
            show(TerminalMouseNotice(
                serverVersion: server.versionText,
                minimumVersion: server.terminalMouseMinimum?.description ?? ""
            ))
        }
        return false
    }

    public func dismiss() {
        hide?.cancel()
        hide = nil
        notice = nil
    }

    private func show(_ notice: TerminalMouseNotice) {
        self.notice = notice
        hide?.cancel()
        let duration = duration
        hide = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }
}

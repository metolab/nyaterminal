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
    /// The server of the latest attach, kept across the gap before the next: where a press goes must not depend on whether a
    /// reattach happens to be under way, or one drag would be the surface's selection and, once attached, the program's too.
    @ObservationIgnored private var lastServer: BackendInfo?
    @ObservationIgnored private var saidSoThisAttach = false
    @ObservationIgnored private var hide: Task<Void, Never>?

    init(duration: Duration) {
        self.duration = duration
    }

    /// Whether this attach can send pointer events. False while nothing is attached.
    var isSupported: Bool { server?.supportsTerminalMouse ?? false }
    /// Whether the latest attach handed on what a program copies with OSC 52.
    var deliversProgramCopies: Bool { lastServer?.deliversProgramCopies ?? false }
    /// Whether a press reached the program on the latest attach, between attaches too.
    var reachedProgramLastAttach: Bool { lastServer?.supportsTerminalMouse ?? false }

    func attached(to server: BackendInfo) {
        self.server = server
        lastServer = server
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

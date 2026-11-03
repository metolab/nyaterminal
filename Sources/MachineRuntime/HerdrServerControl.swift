import Foundation
import HerdrClient
import HostLink

/// Commands for the server's lifetime. Each is `sh -c` with a one-line script and the command as separate words, so the login shell has
/// nothing to parse, see `RemoteCommand`.
enum HerdrServerControl {
    /// Detached: this exec ends right away and the server must not. Output goes nowhere, so that the channel can close. In a session
    /// of its own (`setsid`, else perl's `POSIX::setsid` where there is none, as on a Mac), since closing the exec channel signals its
    /// process group, through sshd, and so did the session's end: a server left in that group could be ended by its own start, as a
    /// Local one was in M5. A background job of a shell without job control is not a group leader, so `setsid` makes a new session
    /// without forking. Not `nohup`: on macOS it exits with "can't detach from console" in some sessions.
    static func startCommand(herdrPath: String, session: String?) -> RemoteCommand {
        let server = HerdrEndpoint.arguments(herdrPath: herdrPath, session: session, ["server"])
        return .script(startScript, name: "herdr-start", arguments: server)
    }

    /// The script's own output stays open until its sleep is over: a stream that ended at once was closed, and closing signals the
    /// exec's group, at once, which still held the server on its way to a session of its own. Only the server's streams go nowhere.
    static let startScript = #"if command -v setsid >/dev/null; then setsid "$@" </dev/null >/dev/null 2>&1 & "#
        + #"elif command -v perl >/dev/null; "#
        + #"then perl -MPOSIX -e "POSIX::setsid(); exec @ARGV" "$@" </dev/null >/dev/null 2>&1 & "#
        + #"else trap "" HUP; "$@" </dev/null >/dev/null 2>&1 & fi; sleep 0.5"#

    /// `server live-handoff`, from the binary the machine has now, which is the one the new server is started from. Its report is on
    /// standard error, so both streams are read.
    static func liveHandoffCommand(herdrPath: String, session: String?) -> RemoteCommand {
        let handoff = HerdrEndpoint.arguments(
            herdrPath: herdrPath, session: session, ["server", "live-handoff", "--import-exe", herdrPath]
        )
        return .script(#"exec "$@" 2>&1"#, name: "herdr-handoff", arguments: handoff)
    }

    /// `herdr update`, which replaces the binary on the machine with the latest release of its channel. Not `--handoff`: that hands
    /// off the default session's server, and the machine may use another, which `liveHandoffCommand` then restarts. Both streams are
    /// read, and the exit status is said last, since an exec's own status does not come back through the link.
    static func updateCommand(herdrPath: String) -> RemoteCommand {
        .script(#""$@" 2>&1; echo "nya-exit $?""#, name: "herdr-update", arguments: [herdrPath, "update"])
    }

    /// Runs a short command and reads what it says, within `limit`, as `HerdrError.timedOut` past it. A command that hangs must not
    /// hold a person's button for ever. The stream is closed whichever way it ends, which also ends a read that is waiting.
    static func output(
        of command: RemoteCommand, on link: any HostLink, limit: Duration, label: String, maxBytes: Int = 64 * 1024
    ) async throws -> Data {
        let stream = try await link.exec(command)
        let started = ContinuousClock.now
        do {
            let output = try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask { try await stream.readToEnd(limit: maxBytes) }
                group.addTask {
                    try await Task.sleep(for: limit)
                    await stream.close()
                    throw HerdrError.timedOut("\(label) did not finish in \(limit)")
                }
                defer { group.cancelAll() }
                return try await group.next() ?? Data()
            }
            await stream.close()
            return output
        } catch {
            await stream.close()
            // Closing the stream at the bound can end the read first, with the stream's own error: it is still the bound.
            if ContinuousClock.now - started >= limit {
                throw HerdrError.timedOut("\(label) did not finish in \(limit)")
            }
            throw error
        }
    }
}

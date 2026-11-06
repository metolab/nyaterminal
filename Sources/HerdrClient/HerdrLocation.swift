import Foundation
import HostLink
import TerminalBackend

/// What one exec found on the machine: where herdr's files live, and whether the binary and socket exist.
public struct HerdrLocation: Hashable, Sendable {
    public let home: RemotePath
    public let configDirectory: RemotePath
    /// `nil` if no binary was found. The server can still be running, for example from another install.
    public let herdrPath: String?
    public let herdrVersion: String?
    public let socketPath: RemotePath
    public let socketExists: Bool

    public init(
        home: RemotePath, configDirectory: RemotePath, herdrPath: String?, herdrVersion: String?,
        socketPath: RemotePath, socketExists: Bool
    ) {
        self.home = home
        self.configDirectory = configDirectory
        self.herdrPath = herdrPath
        self.herdrVersion = herdrVersion
        self.socketPath = socketPath
        self.socketExists = socketExists
    }

    /// What the app shows of it.
    public var backendLocation: BackendLocation {
        BackendLocation(binaryPath: herdrPath, binaryVersion: herdrVersion, serverAddress: socketPath.value)
    }

    /// Runs one short command. Throws only for the transport: finding nothing is a result.
    public static func locate(
        session: String?, on link: any HostLink, timeout: Duration
    ) async throws -> HerdrLocation {
        let command = RemoteCommand.script(script, name: "herdr-locate", arguments: [session ?? ""])
        do {
            return try await withHerdrDeadline(timeout, label: "looking for herdr") {
                let stream = try await link.exec(command)
                do {
                    let output = try await stream.readToEnd(limit: 64 * 1024)
                    await stream.close()
                    return try parse(output: String(bytes: output, encoding: .utf8) ?? "")
                } catch {
                    await stream.close()
                    throw error
                }
            }
        } catch {
            throw HerdrError.from(error)
        }
    }

    /// One line, for `RemoteCommand.script`. `$1` is the session name, empty for the default session. `XDG_CONFIG_HOME` is what herdr itself
    /// reads. A login shell is tried last, since it may print anything and take its time, and not at all on the Mac this runs on,
    /// see `LocalEnvironment`. Both variables are set only by that link, and `NYA_LOCATE_NAMED` is a binary a person named, which is the
    /// only one looked at then: saying "not found" beats quietly using another version.
    static let script = [
        #"h="$HOME"; c="${XDG_CONFIG_HOME:-$h/.config}/herdr""#,
        #"if [ -n "$1" ]; then s="$c/sessions/$1/herdr.sock"; else s="$c/herdr.sock"; fi"#,
        #"printf 'home=%s\nconfig=%s\nsocket=%s\n' "$h" "$c" "$s""#,
        #"if [ -S "$s" ]; then echo socket_exists=1; fi"#,
        #"p=$(command -v herdr 2>/dev/null); b="""#,
        #"if [ -n "$NYA_LOCATE_NAMED" ]; then if [ -x "$NYA_LOCATE_NAMED" ]; then b="$NYA_LOCATE_NAMED"; fi; "#
            + #"NYA_LOCATE_NO_LOGIN_SHELL=1; "#
            + #"else for q in "$p" "$h/.local/bin/herdr" "$h/.cargo/bin/herdr" /usr/local/bin/herdr "#
            + #"/opt/homebrew/bin/herdr "$h/.nix-profile/bin/herdr"; do "#
            + #"if [ -n "$q" ] && [ -x "$q" ]; then b="$q"; break; fi; done; fi"#,
        #"if [ -z "$b" ] && [ -n "$SHELL" ] && [ -z "$NYA_LOCATE_NO_LOGIN_SHELL" ]; then "#
            + #"q=$("$SHELL" -lc 'command -v herdr' 2>/dev/null </dev/null | tail -n 1); "#
            + #"if [ -n "$q" ] && [ -x "$q" ]; then b="$q"; fi; fi"#,
        #"if [ -n "$b" ]; then printf 'herdr=%s\nversion=%s\n' "$b" "$("$b" --version 2>/dev/null | head -n 1)"; fi"#
    ].joined(separator: "; ")

    public static func parse(output: String) throws -> HerdrLocation {
        var values: [String: String] = [:]
        for line in output.split(separator: "\n") {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<equals])
            // First answer wins: a shell profile cannot override what the script said, as it speaks later.
            if values[key] == nil { values[key] = String(line[line.index(after: equals)...]) }
        }
        guard let home = values["home"], home.hasPrefix("/"),
              let config = values["config"], config.hasPrefix("/"),
              let socket = values["socket"], socket.hasPrefix("/") else {
            throw HerdrError.malformed("the machine did not report an absolute home directory")
        }
        return HerdrLocation(
            home: RemotePath(home), configDirectory: RemotePath(config),
            herdrPath: values["herdr"].flatMap { $0.isEmpty ? nil : $0 },
            herdrVersion: values["version"].flatMap { $0.isEmpty ? nil : $0 },
            socketPath: RemotePath(socket), socketExists: values["socket_exists"] == "1"
        )
    }
}

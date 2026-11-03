import Foundation
import HostLink

public enum AuthorizedKeysResult: Hashable, Sendable {
    case added
    case alreadyPresent
    /// The key is there, but on a line with options before it (`command=`, `restrict`, `from=` and the like). sshd uses the first
    /// line that matches, so adding another after it would change nothing. Nothing was changed, and a person has to look.
    case presentWithOptions
}

/// Installs public keys on a host.
enum AuthorizedKeys {
    /// The key travels on standard input, never through a command line, so nothing in its comment
    /// can reach a shell. `RemoteCommand.script` hands it to `sh` whatever the login shell is. A key already present under any
    /// comment is left alone.
    ///
    /// Present means a line whose first two fields are the key's type and blob: an active line with no options. A commented-out
    /// line is not active, so the key is added. A line with options before the key (its type is not the first field) is reported,
    /// not added to, since sshd would go on using that line. Matching whole fields, not text anywhere in a line, is what tells these
    /// apart.
    static let script = [
        "set -f", "umask 077", "line=$(cat)", "set -- $line", "kind=$1", "blob=$2",
        #"dir="$HOME/.ssh""#, #"file="$dir/authorized_keys""#,
        #"mkdir -p "$dir" && chmod 700 "$dir" && touch "$file" && chmod 600 "$file" || exit 3"#,
        #"found=$(awk -v k="$kind" -v b="$blob" "\$1 == k && \$2 == b { print \"present\"; exit } \$1 == k { next } "#
            + ##"index(\$1, \"#\") == 1 { next } { for (i = 2; i < NF; i++) if (\$i == k && \$(i + 1) == b) "##
            + #"{ print \"options\"; exit } }" "$file") || exit 6"#,
        #"if [ "$found" = present ]; then echo present; exit 0; fi"#,
        #"if [ "$found" = options ]; then echo options; exit 0; fi"#,
        #"if [ -s "$file" ] && [ -n "$(tail -c 1 "$file")" ]; then echo >> "$file" || exit 4; fi"#,
        #"printf "%s\n" "$line" >> "$file" || exit 5"#,
        "echo added"
    ].joined(separator: "; ")

    static func install(_ line: String, on link: any HostLink) async throws -> AuthorizedKeysResult {
        let trimmed = try validated(line)
        let stream = try await link.exec(RemoteCommand.script(script, name: "nya-authorized-keys"))
        do {
            try await stream.write(Data((trimmed + "\n").utf8))
            try await stream.closeWrite()
            let output = try await stream.readToEnd(limit: 64 * 1024)
            let status = try await stream.exitStatus()
            let stderr = await stream.stderrTail()
            await stream.close()
            return try interpret(output: output, status: status, stderr: stderr)
        } catch {
            await stream.close()
            throw error
        }
    }

    private static func interpret(
        output: Data, status: RemoteExitStatus?, stderr: Data
    ) throws -> AuthorizedKeysResult {
        guard status?.code == 0 else {
            let detail = String(bytes: stderr.suffix(512), encoding: .utf8) ?? ""
            throw HostLinkError.protocolFailure(
                "installing the key failed, status \(status?.code ?? -1): \(detail)"
            )
        }
        // A login shell's startup files may print something first, so look at the end only.
        let text = (String(bytes: output, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasSuffix("present") { return .alreadyPresent }
        if text.hasSuffix("options") { return .presentWithOptions }
        if text.hasSuffix("added") { return .added }
        throw HostLinkError.protocolFailure("installing the key gave an unexpected answer")
    }

    /// One `type base64 [comment]` line and nothing else. Options before the type are refused, as
    /// they would change what the key may do.
    static func validated(_ line: String) throws -> String {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let fields = trimmed.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        let kinds = ["ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "ssh-rsa"]
        guard fields.count >= 2, kinds.contains(String(fields[0])),
              !fields[1].isEmpty, Data(base64Encoded: String(fields[1])) != nil else {
            throw HostLinkError.configuration("this is not a public key line")
        }
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw HostLinkError.configuration("a public key line must be a single line of text")
        }
        return trimmed
    }
}

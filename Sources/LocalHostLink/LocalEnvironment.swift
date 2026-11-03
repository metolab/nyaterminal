import Darwin
import Foundation

/// The environment and search path for what this link starts.
///
/// A GUI app inherits launchd's short `PATH`, and a developer's app started from a shell inherits everything, including `HERDR_*`
/// from a pane this was started in, which would point a child at that pane's server. So nothing is passed on by default: only the
/// few variables a child can need, from this list.
public enum LocalEnvironment {
    private static let passedOn = [
        "USER", "LOGNAME", "LANG", "LC_ALL", "LC_CTYPE", "TMPDIR", "XDG_CONFIG_HOME", "SHELL"
    ]

    /// - Parameters:
    ///   - home: what `$HOME` will be.
    ///   - extraDirectories: searched first, such as the directory of a binary a person picked.
    ///   - inherited: this process's environment, in tests a chosen one.
    static func make(
        home: String, extraDirectories: [String], inherited: [String: String], pathFile: (String) -> String? = readFile
    ) -> [String: String] {
        var result = inherited.filter { passedOn.contains($0.key) }
        result["HOME"] = home
        // A home that was changed must not use the real config directory.
        if inherited["HOME"] != home { result["XDG_CONFIG_HOME"] = nil }
        result["PATH"] = searchPath(home: home, extraDirectories: extraDirectories, pathFile: pathFile)
            .joined(separator: ":")
        return result
    }

    /// Where herdr is found on a Mac, the same as the remote locator's list, then what the system says itself. `/etc/paths` and
    /// `/etc/paths.d` are data, read by `path_helper`. Shell startup files are code, and running them can do anything, including
    /// touching a protected folder in this app's name. So they are never read or run, and someone with herdr elsewhere names the
    /// binary in the machine's settings.
    static func searchPath(
        home: String, extraDirectories: [String], pathFile: (String) -> String? = readFile
    ) -> [String] {
        let wellKnown = [
            "\(home)/.local/bin", "\(home)/.cargo/bin", "/opt/homebrew/bin", "/usr/local/bin",
            "\(home)/.nix-profile/bin", "/run/current-system/sw/bin", "/nix/var/nix/profiles/default/bin", "\(home)/bin"
        ]
        var system = lines(of: pathFile("/etc/paths"))
        let extras = ((try? FileManager.default.contentsOfDirectory(atPath: "/etc/paths.d")) ?? []).sorted()
        for name in extras { system += lines(of: pathFile("/etc/paths.d/\(name)")) }
        var seen = Set<String>()
        let all = extraDirectories + wellKnown + system + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        return all.filter { seen.insert($0).inserted }
    }

    private static func lines(of text: String?) -> [String] {
        (text ?? "").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("/") }
    }

    private static func readFile(_ path: String) -> String? {
        try? String(contentsOfFile: path, encoding: .utf8)
    }

    /// The account's real home, from the user database. `$HOME` can be anything in a process started by a person.
    public static func accountHome() -> String {
        guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else {
            return NSHomeDirectory()
        }
        return String(cString: directory)
    }

    /// The account's shell, for `$SHELL` when launchd did not set one. herdr's panes start it.
    static func accountShell() -> String? {
        guard let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell else { return nil }
        return String(cString: shell)
    }
}

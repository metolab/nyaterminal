import Foundation
import HostLink
import TerminalBackend

/// The git branch of directories on the machine, for the sidebar's second line. herdr's API has no branch, so the machine is asked
/// with one exec for every directory at once.
extension MachineRuntime {
    /// Each directory's branch, or a short commit for a detached head. A directory that is not in a repository, or a machine without
    /// git, has no entry. Empty unless the machine is online.
    public func gitBranches(in directories: [String]) async -> [String: String] {
        let unique = Array(Set(directories)).sorted()
        guard current.connection == .online, let link = linkHandle?.link, !unique.isEmpty else { return [:] }
        let command = RemoteCommand.script(Self.branchScript, name: "nya-git-branch", arguments: unique)
        guard let output = try? await LinkCommand.output(
            of: command, on: link, limit: configuration.gitTimeout, label: "git branch"
        ), let text = String(bytes: output, encoding: .utf8) else { return [:] }
        return Self.branches(from: text, asked: Set(unique))
    }

    /// One line per directory: the directory, a tab, its branch. Nothing for one that is not a repository.
    static let branchScript = #"for d in "$@"; do b=$(git -C "$d" symbolic-ref --short -q HEAD 2>/dev/null"#
        + #" || git -C "$d" rev-parse --short HEAD 2>/dev/null) && [ -n "$b" ]"#
        + #" && printf '%s\t%s\n' "$d" "$b"; done; true"#

    /// Only directories that were asked about, so that a name with a tab or a line break in it cannot make up another's.
    nonisolated static func branches(from text: String, asked: Set<String>) -> [String: String] {
        var found: [String: String] = [:]
        for line in text.split(separator: "\n") {
            guard let tab = line.lastIndex(of: "\t") else { continue }
            let directory = String(line[..<tab])
            let branch = String(line[line.index(after: tab)...])
            if asked.contains(directory), !branch.isEmpty { found[directory] = branch }
        }
        return found
    }
}

import FeatureNotifications
import Foundation

#if DEBUG
/// Environment read by Debug builds only, for UI tests and scripted runs.
enum TestHookEnvironment {
    /// Keeps a test run's data out of the developer's.
    static let dataDirectory = "NYA_TEST_DATA_DIR"
    /// Path of a private key to import on launch, once. It is never printed.
    static let importKeyPath = "NYA_TEST_IMPORT_KEY_PATH"
    /// The name to import it under.
    static let importKeyName = "NYA_TEST_IMPORT_KEY_NAME"
    /// Stands for what a person would pick in the upload picker, which automation cannot drive.
    static let uploadFile = "NYA_TEST_UPLOAD_FILE"
    /// And in the download folder picker.
    static let downloadDirectory = "NYA_TEST_DOWNLOAD_DIR"
    /// `$HOME` for a Local machine in an automated run, which must be under a temporary directory.
    static let localHome = "NYA_TEST_LOCAL_HOME"
}

/// Keeps every automated run away from the person's real local herdr, whose default session a Local machine is made for: attaching
/// to a pane there passes `--takeover`, and could take a live terminal from someone. An automated run is any with a data directory
/// override. It gets a Local machine only with session `nyatest` and an isolated home. Otherwise a link that refuses everything.
enum LocalRunGuard {
    enum Verdict: Equatable {
        case refuse
        case isolated(home: String)
    }

    /// `nil` when this is not an automated run, so the person who started it gets what they asked for.
    static func verdict(
        session: String?, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Verdict? {
        guard environment[TestHookEnvironment.dataDirectory] != nil else { return nil }
        guard session == "nyatest", let home = environment[TestHookEnvironment.localHome],
              isTemporary(home), home.utf8.count < 60 else { return .refuse }
        return .isolated(home: home)
    }

    /// Short too: this has to fit a socket path below it into `sun_path`.
    private static func isTemporary(_ path: String) -> Bool {
        ["/tmp/nya-", "/private/tmp/nya-"].contains { path.hasPrefix($0) } && !path.contains("/../")
    }
}

extension AppGraph {
    /// The test-only way to get an existing private key into the app. Compiled out of Release, and
    /// `scripts/check.sh` verifies that from the Release binaries.
    func runTestHooks() async {
        let environment = ProcessInfo.processInfo.environment
        noteLaunch(environment)
        guard let path = environment[TestHookEnvironment.importKeyPath],
              let name = environment[TestHookEnvironment.importKeyName],
              let pem = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return }
        let existing = (try? await vault.keys()) ?? []
        guard !existing.contains(where: { $0.name == name }) else { return }
        _ = try? await vault.importKey(name: name, pem: pem)
    }

    /// One line per process, for a test to tell a relaunch from a link into a running app.
    private func noteLaunch(_ environment: [String: String]) {
        guard environment[TestHookEnvironment.dataDirectory] != nil else { return }
        let file = dataDirectory.appendingPathComponent("launches.log")
        let line = Data("\(ProcessInfo.processInfo.processIdentifier)\n".utf8)
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        try? (((try? Data(contentsOf: file)) ?? Data()) + line).write(to: file)
    }
}
/// What a scripted run posts notices to: it keeps them, and reaches neither the system nor its prompt.
@MainActor
final class SilentNoticePoster: AgentNoticePosting {
    private(set) var posted: [AgentNotice] = []
    private var answer = NoticePermission.undecided
    var onOpen: (@MainActor (String, URL?) -> Void)?

    func permission() async -> NoticePermission { answer }

    func requestPermission() async -> NoticePermission {
        answer = .allowed
        return answer
    }

    func post(_ notice: AgentNotice) async { posted.append(notice) }

    func withdraw(_ ids: [String]) async { posted.removeAll { ids.contains($0.id) } }
}
#else
extension AppGraph {
    func runTestHooks() async {}
}
#endif

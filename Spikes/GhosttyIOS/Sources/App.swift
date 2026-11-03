import GhosttyTerminal
import UIKit

// Runs on the iOS simulator: host-managed session, bytes in, text and input back out, on screen.

final class SpikeViewController: UIViewController {
    final class Box: @unchecked Sendable {
        let lock = NSLock()
        var written = Data()
    }

    let box = Box()
    lazy var session: InMemoryTerminalSession = { [box] in
        InMemoryTerminalSession(
            write: { data in box.lock.lock(); box.written.append(data); box.lock.unlock() },
            resize: { v in NSLog("SPIKE viewport %dx%d", Int(v.columns), Int(v.rows)) }
        )
    }()
    let terminal = TerminalView(frame: .zero)

    override func viewDidLoad() {
        super.viewDidLoad()
        terminal.frame = view.bounds.insetBy(dx: 0, dy: 60)
        terminal.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        terminal.controller = TerminalController()
        terminal.configuration = TerminalSurfaceOptions(backend: .inMemory(session))
        view.addSubview(terminal)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [self] in run() }
    }

    func run() {
        session.receive(Data("\u{1b}[1;35mnyaterminal\u{1b}[0m on iOS\r\n\u{1b}[38;2;255;160;50mtruecolor\u{1b}[0m 日本語 ✓\r\n".utf8))
        session.waitForPendingOutput()
        NSLog("SPIKE text: %@", (session.readViewportText() ?? "nil").split(separator: "\n").prefix(3).joined(separator: " | "))
        session.receive(Data("\u{1b}[c".utf8))
        session.waitForPendingOutput()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
            box.lock.lock(); let reply = box.written; box.written = Data(); box.lock.unlock()
            NSLog("SPIKE DA1 reply bytes: %d", reply.count)
            _ = terminal.sendKey(TerminalKeyPress(typing: "a")!)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
                box.lock.lock(); let key = box.written; box.lock.unlock()
                NSLog("SPIKE key bytes: %@", String(decoding: key, as: UTF8.self))
                NSLog("SPIKE done")
            }
        }
    }
}

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        window = UIWindow(frame: UIScreen.main.bounds)
        window?.rootViewController = SpikeViewController()
        window?.makeKeyAndVisible()
        return true
    }
}

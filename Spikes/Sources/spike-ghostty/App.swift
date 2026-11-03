import AppKit
import Foundation
import GhosttyTerminal

// Spike (d): host-managed libghostty session, plus replay of recorded control streams.
//   spike-ghostty basic <out.png>             feed bytes, read text back, capture input, screenshot
//   spike-ghostty replay <dir> <name> [out]   feed a recording, compare at each checkpoint
// Needs a window server session, because libghostty renders to a Metal layer in a real view.

@MainActor
final class Terminal {
    let window: NSWindow
    let view: TerminalView
    let session: InMemoryTerminalSession
    private let box = OutputBox()

    final class OutputBox: @unchecked Sendable {
        let lock = NSLock()
        var written = Data()
        var viewport: InMemoryTerminalViewport?
    }

    var written: Data { box.lock.lock(); defer { box.lock.unlock() }; return box.written }
    var viewport: InMemoryTerminalViewport? { box.lock.lock(); defer { box.lock.unlock() }; return box.viewport }
    func clearWritten() { box.lock.lock(); box.written = Data(); box.lock.unlock() }

    init(controller: TerminalController, frame: NSRect, visible: Bool, origin: NSPoint = .init(x: 40, y: 40)) {
        let box = box
        session = InMemoryTerminalSession(
            write: { data in box.lock.lock(); box.written.append(data); box.lock.unlock() },
            resize: { viewport in box.lock.lock(); box.viewport = viewport; box.lock.unlock() }
        )
        view = TerminalView(frame: frame)
        view.autoresizingMask = [.width, .height]
        window = NSWindow(contentRect: NSRect(origin: origin, size: frame.size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        view.controller = controller
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(session))
        window.contentView = view
        if visible { window.orderFrontRegardless() } else { window.alphaValue = 0.01; window.orderFrontRegardless() }
    }

    func spin(_ seconds: Double) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// Resizes the view until the reported grid equals the target. The in-memory viewport reports
    /// no cell metrics here, so this converges from points per cell.
    func setGrid(cols: Int, rows: Int) -> Bool {
        for _ in 0..<60 {
            guard let v = viewport, v.columns > 0, v.rows > 0 else { spin(0.05); continue }
            if Int(v.columns) == cols, Int(v.rows) == rows { return true }
            let size = view.frame.size
            let cw = size.width / Double(v.columns), ch = size.height / Double(v.rows)
            var w = size.width, h = size.height
            if Int(v.columns) != cols { w = (Double(cols) + 0.5) * cw }
            if Int(v.rows) != rows { h = (Double(rows) + 0.5) * ch }
            let new = NSSize(width: w.rounded(), height: h.rounded())
            window.setContentSize(new)
            view.frame = NSRect(origin: .zero, size: new)
            view.needsLayout = true
            spin(0.1)
        }
        return viewport.map { Int($0.columns) == cols && Int($0.rows) == rows } ?? false
    }

    func feed(_ data: Data) {
        session.receive(data)
        session.waitForPendingOutput()
    }

    func text() -> [String] {
        (session.readViewportText() ?? "").components(separatedBy: "\n").map { line in
            var s = line
            while s.last == " " { s.removeLast() }
            return s
        }
    }

    func screenshot(to path: String) {
        window.level = .floating
        window.orderFrontRegardless()
        spin(1.0)
        let id = window.windowNumber
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l", "\(id)", path]
        try? p.run()
        p.waitUntilExit()
    }
}

func normalized(_ lines: [String]) -> [String] {
    var out = lines.map { line -> String in
        var s = line
        while s.last == " " { s.removeLast() }
        return s
    }
    while out.last == "" { out.removeLast() }
    return out
}

@MainActor
func basic(out: String) {
    let controller = TerminalController()
    let t = Terminal(controller: controller, frame: NSRect(x: 0, y: 0, width: 760, height: 460), visible: true)
    t.spin(1.0)
    print("viewport reported: \(t.viewport.map { "\($0.columns)x\($0.rows) cell=\($0.cellWidthPixels)x\($0.cellHeightPixels)" } ?? "none")")
    t.feed(Data("\u{1b}[1;32mnyaterminal\u{1b}[0m libghostty spike\r\n\u{1b}[38;2;255;120;50mtruecolor\u{1b}[0m \u{1b}[7minverse\u{1b}[0m 日本語 ✓\r\n".utf8))
    t.feed(Data((1...5).map { "line \($0)\r\n" }.joined().utf8))
    print("readViewportText: \(t.text().prefix(8).filter { !$0.isEmpty })")
    t.clearWritten()
    t.feed(Data("\u{1b}[c".utf8))
    t.spin(0.3)
    print("terminal -> host, DA1 reply bytes: \(t.written.map { $0 < 32 ? String(format: "\\x%02x", $0) : String(UnicodeScalar($0)) }.joined())")
    t.clearWritten()
    t.window.makeKey()
    t.window.makeFirstResponder(t.view)
    print("sendKey 'a' accepted: \(t.view.sendKey(TerminalKeyPress(typing: "a")!))")
    t.spin(0.2)
    print("terminal -> host, key a: \(String(decoding: t.written, as: UTF8.self).debugDescription)")
    t.clearWritten()
    print("paste accepted: \(t.view.paste(text: "pasted\nline2"))")
    t.spin(0.2)
    print("terminal -> host, paste with mode off: \(String(decoding: t.written, as: UTF8.self).debugDescription)")
    t.clearWritten()
    t.feed(Data("\u{1b}[?2004h".utf8))
    _ = t.view.paste(text: "pasted")
    t.spin(0.2)
    print("terminal -> host, paste with ?2004h fed: \(String(decoding: t.written, as: UTF8.self).debugDescription)")
    t.feed(Data("\u{1b}[?2004l".utf8))
    print("setGrid 100x30: \(t.setGrid(cols: 100, rows: 30)) -> \(t.viewport.map { "\($0.columns)x\($0.rows)" } ?? "?")")
    t.feed(Data("\u{1b}[2J\u{1b}[H\u{1b}[1;35mnyaterminal\u{1b}[0m rendered by libghostty via InMemoryTerminalSession\r\n\u{1b}[38;2;255;160;50mtruecolor \u{1b}[48;5;24m bg \u{1b}[0m 日本語 ✓ \u{1b}]8;;https://example.com\u{1b}\\link\u{1b}]8;;\u{1b}\\\r\n".utf8))
    t.screenshot(to: out)
    print("screenshot written: \(FileManager.default.fileExists(atPath: out)) \(out)")
}

struct Rec {
    var bytes: Data
    var width: Int
    var height: Int
    var full: Bool
}

@MainActor
func replay(dir: String, name: String, shot: String?) throws {
    let lines = try String(contentsOfFile: "\(dir)/\(name).ndjson", encoding: .utf8).split(separator: "\n")
    let frames: [Rec] = lines.compactMap { line in
        guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              o["type"] as? String == "terminal.frame",
              let b = o["bytes"] as? String, let d = Data(base64Encoded: b) else { return nil }
        return Rec(bytes: d, width: o["width"] as? Int ?? 0, height: o["height"] as? Int ?? 0, full: o["full"] as? Bool ?? false)
    }
    let cps = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: "\(dir)/\(name).checkpoints.json"))) as? [[String: Any]] ?? []
    let controller = TerminalController()
    let a = Terminal(controller: controller, frame: NSRect(x: 0, y: 0, width: 900, height: 600), visible: true)
    let b = Terminal(controller: controller, frame: NSRect(x: 0, y: 0, width: 900, height: 600), visible: false, origin: .init(x: 80, y: 80))
    a.spin(1.0)
    var index = 0
    var cols = 0, rows = 0
    var pass = 0, fail = 0
    for cp in cps {
        let upto = cp["afterFrameIndex"] as? Int ?? 0
        while index < min(upto, frames.count) {
            let f = frames[index]
            if f.width != cols || f.height != rows {
                cols = f.width; rows = f.height
                if !a.setGrid(cols: cols, rows: rows) { print("  could not set grid \(cols)x\(rows)") }
            }
            a.clearWritten()
            a.feed(f.bytes)
            index += 1
        }
        a.spin(0.03)
        let got = normalized(a.text())
        let ref = Data(base64Encoded: cp["refFrame"] as? String ?? "") ?? Data()
        let cpCols = cp["cols"] as? Int ?? cols, cpRows = cp["rows"] as? Int ?? rows
        _ = b.setGrid(cols: cpCols, rows: cpRows)
        b.feed(Data("\u{1b}[2J\u{1b}[H".utf8))
        b.feed(ref)
        b.spin(0.03)
        let fresh = normalized(b.text())
        let server = normalized(unwrapVisible(cp["visible"] as? String ?? ""))
        let d1 = diffCount(got, fresh)
        let d2 = diffCount(got, server)
        let ok = d1.isEmpty && d2.isEmpty
        if ok { pass += 1 } else { fail += 1 }
        print("  \(ok ? "MATCH" : "DIFF ") \(cp["label"] as? String ?? "?") grid=\(cols)x\(rows) rows=\(got.count) vsFreshFullFrame=\(d1.count) vsPaneRead=\(d2.count)")
        for line in d1.prefix(3) { print("     fresh: \(line)") }
        for line in d2.prefix(3) { print("     paneRead: \(line)") }
        if let shot, cp["label"] as? String == "pagedown x5" || cp["label"] as? String == "opened" || cp["label"] as? String == "streaming 3" || cp["label"] as? String == "tree" {
            a.screenshot(to: "\(shot)-\(name)-\((cp["label"] as? String ?? "x").replacingOccurrences(of: " ", with: "_")).png")
        }
    }
    print("\(name): checkpoints pass=\(pass) fail=\(fail); frames fed=\(index)/\(frames.count); terminal->host bytes during last feed=\(a.written.count)")
}

func unwrapVisible(_ s: String) -> [String] { s.components(separatedBy: "\n") }

func diffCount(_ a: [String], _ b: [String]) -> [String] {
    var out: [String] = []
    for i in 0..<max(a.count, b.count) {
        let x = i < a.count ? a[i] : "", y = i < b.count ? b[i] : ""
        if x != y { out.append("row \(i): \"\(x.prefix(70))\" != \"\(y.prefix(70))\"") }
    }
    return out
}

@main
struct Main {
    @MainActor static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let args = CommandLine.arguments
        switch args.dropFirst().first {
        case "basic": basic(out: args.count > 2 ? args[2] : "/tmp/nya-ghostty.png")
        case "replay": try replay(dir: args[2], name: args[3], shot: args.count > 4 ? args[4] : nil)
        default: print("usage: spike-ghostty basic <png> | replay <dir> <name> [shotprefix]")
        }
    }
}

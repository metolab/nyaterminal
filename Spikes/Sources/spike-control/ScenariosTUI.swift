import Foundation
import SpikeSSH
import Darwin

/// Records a control stream plus reference states, for `spike-ghostty replay` to compare.
final class TUIRecorder {
    let lab: Lab
    let name: String
    let pane: String
    let control: TermStream
    var cols: Int
    var rows: Int
    var checkpoints: [[String: Any]] = []

    init(lab: Lab, name: String, cols: Int, rows: Int) throws {
        self.lab = lab
        self.name = name
        self.cols = cols
        self.rows = rows
        pane = try lab.newWorkspace(name)
        control = try lab.control(pane, cols: cols, rows: rows)
        try control.wait(5) { !control.frames.isEmpty }
        try control.settle()
    }

    /// Input, then wait for quiet.
    func type(_ text: String, quiet: Double = 0.4, max maxWait: Double = 5) throws {
        try control.input(text)
        try control.settle(quiet, max: maxWait)
    }

    func resize(_ newCols: Int, _ newRows: Int) throws {
        cols = newCols
        rows = newRows
        try control.resize(cols: newCols, rows: newRows)
        try control.settle(0.5)
    }

    /// A fresh observer's first full frame and the server's own grid text at this moment.
    func checkpoint(_ label: String) throws {
        try control.settle(0.3, max: 2)
        let observer = try lab.observe(pane, cols: cols, rows: rows, label: "ref")
        try observer.wait(5) { !observer.frames.isEmpty }
        let visible = try lab.visible(pane)
        try control.pump(timeout: 0.05)
        checkpoints.append([
            "label": label,
            "afterFrameIndex": control.frames.count,
            "afterSeq": control.frames.last?.seq ?? 0,
            "cols": cols, "rows": rows,
            "visible": visible,
            "refFrame": observer.frames.first?.bytes.base64EncodedString() ?? "",
            "refFull": observer.frames.first?.full ?? false,
        ])
        observer.channel.close()
        // An idle observer outlives its channel; see scenarioLifecycle.
        try lab.sh("pkill -f '[h]erdr --session nyatest terminal session observe'; true")
        say("  checkpoint \(label): seq=\(control.frames.last?.seq ?? 0) \(control.summary())")
    }

    func finish() throws {
        try control.saveRecording(to: "\(lab.outDir)/\(name).ndjson")
        let data = try JSONSerialization.data(withJSONObject: checkpoints, options: [.prettyPrinted])
        try data.write(to: URL(fileURLWithPath: "\(lab.outDir)/\(name).checkpoints.json"))
        let all = control.frames.reduce(Data()) { $0 + $1.bytes }
        let text = String(decoding: all, as: UTF8.self)
        let probes = ["?1049h", "?1049l", "?1000h", "?1002h", "?1003h", "?1006h", "?2004h", "?1004h", "?2026h", "\u{1b}]0;", "\u{1b}]2;", "\u{1b}]52;", "\u{1b}[c", "\u{1b}[6n", "\u{1b}[>c", "\u{1b}]8;;h", "\u{1b}[?u", "\u{1b}[>1u", "\u{7}"]
        let hits = probes.map { "\(preview($0))=\(text.components(separatedBy: $0).count - 1)" }.joined(separator: " ")
        say("  escape census: \(hits)")
        say("  other records: \(control.others.prefix(3)) stderr=\(String(decoding: control.channel.stderrText, as: UTF8.self).prefix(200))")
    }
}

func scenarioTUI(_ lab: Lab) throws {
    try lab.sh("mkdir -p /tmp/nyatest/cursor; seq 1 400 > /tmp/nyatest/v.txt")
    let esc = "\u{1b}"

    let only = ProcessInfo.processInfo.environment["NYA_TUI_ONLY"]
    if only == nil {
    say("vim")
    let v = try TUIRecorder(lab: lab, name: "vim", cols: 100, rows: 30)
    try v.type("vim -u NONE /tmp/nyatest/v.txt\r", quiet: 0.6)
    try v.checkpoint("opened")
    try v.type("G")
    try v.checkpoint("bottom")
    try v.type("gg")
    try v.type(":set number\r")
    try v.checkpoint("numbered")
    for _ in 0..<5 { try v.type("\u{6}", quiet: 0.15) }
    try v.checkpoint("pagedown x5")
    try v.type(":vsplit\r")
    try v.checkpoint("vsplit")
    try v.type(":syntax on\r:set ft=c\r")
    try v.type("ihello 世界 from 控制 \(esc)")
    try v.checkpoint("insert wide chars")
    try v.resize(70, 20)
    try v.checkpoint("resized 70x20")
    try v.type("\u{17}o")
    try v.checkpoint("only window")
    try v.resize(100, 30)
    try v.checkpoint("resized back")
    try v.type(":q!\r", quiet: 0.6)
    try v.checkpoint("quit vim, primary screen restored")
    try v.finish()
    v.control.channel.close()

    say("htop")
    let h = try TUIRecorder(lab: lab, name: "htop", cols: 120, rows: 35)
    try h.type("htop -d 100\r", quiet: 0.8)
    try h.checkpoint("opened")
    try h.type("\(esc)[B\(esc)[B\(esc)[B")
    try h.checkpoint("down")
    try h.type("t")
    try h.checkpoint("tree")
    try h.type("\(esc)OQ")
    try h.checkpoint("f2 setup")
    try h.type("\(esc)")
    try h.checkpoint("back")
    try h.resize(90, 25)
    try h.checkpoint("resized")
    try h.type("q", quiet: 0.6)
    try h.checkpoint("quit")
    try h.finish()
    h.control.channel.close()

    }
    say("cursor-agent")
    // cursor-agent took 40s+ to draw on this host, on a plain ssh PTY as well as under herdr, and
    // handled queued keys only then. A fresh directory keeps the trust prompt path reproducible.
    let dir = "/tmp/nyatest/cursor-\(Int(Date().timeIntervalSince1970))"
    try lab.sh("mkdir -p \(dir)")
    let c = try TUIRecorder(lab: lab, name: "cursor", cols: 110, rows: 32)
    try c.type("cd \(dir) && /root/.local/bin/cursor-agent\r", quiet: 3, max: 12)
    try c.checkpoint("started")
    say("  screen: \(try lab.visible(c.pane).split(separator: "\n").prefix(12).joined(separator: " | ").prefix(500))")
    // Answer the trust prompt, and allow for a slow start before the composer draws.
    let trustDeadline = now() + 90
    var attempts = 0
    while now() < trustDeadline {
        let screen = try lab.visible(c.pane)
        if screen.contains("Plan, search") || screen.contains("Cursor Agent") && !screen.contains("Workspace Trust") { break }
        if screen.contains("Trust this workspace") { attempts += 1; try c.control.input("a") }
        try c.control.settle(2, max: 4)
    }
    say(String(format: "  composer after %.0fs of allowance, trust attempts=%d", 90 - (trustDeadline - now()), attempts))
    try c.checkpoint("after trust")
    say("  screen: \(try lab.visible(c.pane).split(separator: "\n").suffix(8).joined(separator: " | ").prefix(500))")
    try c.type("Reply with exactly the word: nyatest. Do not run any tools.", quiet: 0.5)
    try c.checkpoint("typed prompt")
    try c.control.input("\r")
    for i in 0..<6 {
        try c.control.settle(1.5, max: 6)
        try c.checkpoint("streaming \(i)")
    }
    say("  agent status: \(try lab.h("pane get \(c.pane)").prefix(160))")
    say("  screen: \(try lab.visible(c.pane).split(separator: "\n").suffix(10).joined(separator: " | ").prefix(600))")
    try c.resize(80, 24)
    try c.checkpoint("resized 80x24")
    try c.type("\u{3}", quiet: 0.5)
    try c.type("\u{3}", quiet: 1)
    try c.checkpoint("exited")
    try c.finish()
    c.control.channel.close()
}

/// Which application terminal modes survive the rendered frame stream?
func scenarioModes(_ lab: Lab) throws {
    try lab.sh("""
    cat > /tmp/nyatest/probe.sh <<'PROBE'
    printf '\\033[?2004h\\033[?1000h\\033[?1006h\\033[?1004h\\033[5 q\\033]2;mode-title\\007\\007\\033]52;c;aGk=\\007\\033]7;file:///tmp/nyatest\\007\\033]8;;https://example.com\\033\\\\\\\\LINKTEXT\\033]8;;\\033\\\\\\\\ \\033[38;2;1;2;3mTRUECOLOR\\033[0m done-probe\\n'
    sleep 1
    printf '\\033[?1000l\\033[?1006l\\033[?2004l\\033[?1004l\\033[0 q'
    PROBE
    """)
    let probe = "bash /tmp/nyatest/probe.sh"
    let censusProbes = ["?2004h", "?1000h", "?1006h", "?1004h", "\u{1b}[5 q", "]2;", "]0;", "]52;", "]7;", "]8;;https", "38;2;1;2;3", "\u{7}", "LINKTEXT", "TRUECOLOR"]
    let census: (String) -> String = { text in
        censusProbes.map { "\(preview($0))=\(text.components(separatedBy: $0).count - 1)" }.joined(separator: " ")
    }
    let pane = try lab.newWorkspace("modes")
    let c = try lab.control(pane, cols: 100, rows: 30)
    try c.wait(5) { !c.frames.isEmpty }
    try c.settle()
    let mark = c.frames.count
    try c.input(probe + "\r")
    try c.settle(1.5, max: 5)
    let text = String(decoding: c.frames[mark...].reduce(Data()) { $0 + $1.bytes }, as: UTF8.self)
    say("control: \(census(text))")
    say("pane title via API: \(try lab.paneInfo(pane).contains("mode-title"))")
    c.channel.close()

    let info = try lab.paneInfo(pane)
    let obj = try JSONSerialization.jsonObject(with: Data(info.utf8)) as? [String: Any]
    let terminal = ((obj?["result"] as? [String: Any])?["pane"] as? [String: Any])?["terminal_id"] as? String ?? "?"
    let p = try lab.session.openExec("\(herdr) terminal attach \(terminal)", pty: (cols: 100, rows: 30))
    var collected = Data()
    func pumpAttach(_ seconds: Double) throws {
        let end = now() + seconds
        while now() < end {
            try p.drain()
            collected.append(p.takeBuffered())
            Thread.sleep(forTimeInterval: 0.02)
        }
    }
    try pumpAttach(1)
    let attachFirst = collected.count
    say("attach on PTY: first output \(attachFirst)b: \(preview(String(decoding: collected, as: UTF8.self), 240))")
    collected = Data()
    let t0 = now()
    try p.write(probe + "\r")
    try pumpAttach(2.5)
    say("attach: \(census(String(decoding: collected, as: UTF8.self))) bytes=\(collected.count)")
    var lat: [Double] = []
    for i in 0..<30 {
        collected = Data()
        let t1 = now()
        try p.write(String(UnicodeScalar(UInt8(97 + i % 26))))
        while collected.isEmpty, now() - t1 < 2 {
            try p.drain()
            collected.append(p.takeBuffered())
            if collected.isEmpty { Thread.sleep(forTimeInterval: 0.001) }
        }
        lat.append(now() - t1)
        try pumpAttach(0.08)
    }
    say("attach keystroke to output: \(percentiles(lat)) (t0=\(String(format: "%.1f", now() - t0)))")
    p.close()
}

func scenarioMaxSessions(_ lab: Lab) throws {
    var streams: [TermStream] = []
    var panes: [String] = []
    defer { streams.forEach { $0.channel.close() } }
    say("concurrent exec channels on one SSH connection:")
    for i in 0..<14 {
        do {
            let pane = try lab.newWorkspace("ms\(i)")
            panes.append(pane)
            let s = try lab.control(pane, cols: 80, rows: 24, label: "ms\(i)")
            try s.wait(5) { !s.frames.isEmpty || s.ended }
            guard !s.frames.isEmpty else { say("  #\(i + 1): no frame"); break }
            streams.append(s)
            say("  #\(i + 1): ok")
        } catch {
            say("  #\(i + 1): FAILED: \(error)")
            break
        }
    }
    // Fill every session slot, then see what still opens.
    let home0 = try lab.sh("printf %s $HOME")
    var holders: [SSHChannel] = []
    while holders.count < 3, let held = try? lab.session.openExec("sleep 20") { holders.append(held) }
    say("slots filled with \(streams.count) controls + \(holders.count) sleepers")
    say("  another exec: \((try? lab.session.openExec("true")) == nil ? "REFUSED" : "opened")")
    let atLimit = try lab.session.openStreamLocal("\(home0)/.config/herdr/sessions/nyatest/herdr.sock")
    try atLimit.write("{\"id\":\"p\",\"method\":\"ping\",\"params\":{}}\n")
    say("  streamlocal at limit: reply=\((try atLimit.readLine(timeout: 5))?.count ?? -1)b")
    atLimit.close()
    if let s = streams.first {
        try s.input("echo alive\r")
        try s.settle()
        say("  first stream still alive=\(!s.ended)")
    }
    holders.forEach { $0.close() }
    for s in streams.prefix(3) { s.channel.close() }
    Thread.sleep(forTimeInterval: 1)
    let home = try lab.sh("printf %s $HOME")
    let sock = "\(home)/.config/herdr/sessions/nyatest/herdr.sock"
    var rtt: [Double] = []
    for _ in 0..<5 {
        let t0 = now()
        let ch = try lab.session.openStreamLocal(sock)
        try ch.write("{\"id\":\"p\",\"method\":\"ping\",\"params\":{}}\n")
        _ = try ch.readLine(timeout: 5)
        ch.close()
        rtt.append(now() - t0)
    }
    say("after closing 3: streamlocal \(percentiles(rtt)), panes=\(panes.count)")
}

/// Control channel while a real herdr TUI client is attached to the same session.
func scenarioTuiClient(_ lab: Lab) throws {
    let pane = try lab.newWorkspace("tuiclient")
    let tui = try lab.session.openExec("\(herdr)", pty: (cols: 160, rows: 50))
    Thread.sleep(forTimeInterval: 1.5)
    try tui.drain()
    say("TUI client attached, bytes=\(tui.takeBuffered().count) pane: \(try scrollInfo(lab, pane))")
    let c = try lab.control(pane, cols: 70, rows: 20)
    try c.wait(5) { !c.frames.isEmpty || c.ended }
    try tui.drain()
    _ = tui.takeBuffered()
    say("control with TUI attached: \(c.summary()) others=\(c.others) pane: \(try scrollInfo(lab, pane))")
    try c.input("clear; stty size\r")
    try c.settle(0.5)
    say("  stty: \(try lab.visible(pane).split(separator: "\n").prefix(2).joined(separator: "|"))")
    try tui.drain()
    _ = tui.takeBuffered()
    let mark = c.frames.count
    // Resize the TUI client's window: does it take the pane back from the controller?
    try tui.requestPTYSize(cols: 150, rows: 45)
    Thread.sleep(forTimeInterval: 1)
    try tui.drain()
    _ = tui.takeBuffered()
    try c.settle(0.4)
    say("  after TUI activity: \(c.summary(from: mark)) ended=\(c.ended) pane: \(try scrollInfo(lab, pane))")
    c.channel.close()
    Thread.sleep(forTimeInterval: 1)
    try tui.drain()
    _ = tui.takeBuffered()
    say("  controller gone, TUI still attached: pane: \(try scrollInfo(lab, pane))")
    try tui.requestPTYSize(cols: 140, rows: 42)
    Thread.sleep(forTimeInterval: 1)
    try tui.drain()
    _ = tui.takeBuffered()
    say("  TUI resized again: pane: \(try scrollInfo(lab, pane))")
    tui.close()
    Thread.sleep(forTimeInterval: 1)
    say("cleanup: helper processes=\(try procCount(lab))")
}

/// Raw API samples for Tests/Fixtures/herdr. Written verbatim; sanitized afterwards.
func scenarioSnapshot(_ lab: Lab) throws {
    let home = try lab.sh("printf %s $HOME")
    let sock = "\(home)/.config/herdr/sessions/nyatest/herdr.sock"
    func rpc(_ method: String, _ params: String = "{}") throws -> String {
        let ch = try lab.session.openStreamLocal(sock)
        defer { ch.close() }
        try ch.write("{\"id\":\"req\",\"method\":\"\(method)\",\"params\":\(params)}\n")
        guard let line = try ch.readLine(timeout: 5) else { throw SpikeError("no reply to \(method)") }
        return String(decoding: line, as: UTF8.self)
    }
    let events = try lab.session.openStreamLocal(sock)
    let types = ["workspace.metadata_updated", "worktree.created", "worktree.opened", "worktree.removed", "workspace.created", "workspace.updated", "workspace.renamed", "workspace.moved", "workspace.reordered", "workspace.closed", "workspace.focused", "tab.created", "tab.closed", "tab.focused", "tab.renamed", "tab.moved", "pane.created", "pane.updated", "pane.closed", "pane.focused", "pane.moved", "pane.exited", "pane.agent_detected", "layout.updated"]
    let subs = types.map { "{\"type\":\"\($0)\"}" }.joined(separator: ",")
    try events.write("{\"id\":\"sub\",\"method\":\"events.subscribe\",\"params\":{\"subscriptions\":[\(subs)]}}\n")
    let ack = String(decoding: try events.readLine(timeout: 5) ?? Data(), as: UTF8.self)
    say("ack: \(ack)")
    if !ack.contains("subscription_started") { say("SUBSCRIBE REJECTED"); return }

    var samples: [String: String] = ["events.subscribe.ack": ack]
    samples["ping"] = try rpc("ping")
    let created = try rpc("workspace.create", "{\"cwd\":\"/tmp/nyatest\",\"label\":\"fixture\"}")
    samples["workspace.create"] = created
    let obj = try JSONSerialization.jsonObject(with: Data(created.utf8)) as? [String: Any]
    let result = obj?["result"] as? [String: Any]
    let wid = (result?["workspace"] as? [String: Any])?["workspace_id"] as? String ?? "?"
    let pid = (result?["root_pane"] as? [String: Any])?["pane_id"] as? String ?? "?"
    let tid = (result?["tab"] as? [String: Any])?["tab_id"] as? String ?? "\(wid):t1"
    let paneEvents = try lab.session.openStreamLocal(sock)
    try paneEvents.write("{\"id\":\"sub2\",\"method\":\"events.subscribe\",\"params\":{\"subscriptions\":[{\"type\":\"pane.agent_status_changed\",\"pane_id\":\"\(pid)\"},{\"type\":\"pane.scroll_changed\",\"pane_id\":\"\(pid)\"}]}}\n")
    samples["events.subscribe.pane_scoped.ack"] = String(decoding: try paneEvents.readLine(timeout: 5) ?? Data(), as: UTF8.self)
    samples["pane.split"] = try rpc("pane.split", "{\"target_pane_id\":\"\(pid)\",\"direction\":\"right\"}")
    samples["tab.create"] = try rpc("tab.create", "{\"workspace_id\":\"\(wid)\",\"label\":\"second\"}")
    samples["workspace.rename"] = try rpc("workspace.rename", "{\"workspace_id\":\"\(wid)\",\"label\":\"fixture-renamed\"}")
    samples["tab.rename"] = try rpc("tab.rename", "{\"tab_id\":\"\(tid)\",\"label\":\"first\"}")
    samples["layout.export"] = try rpc("layout.export", "{\"tab_id\":\"\(tid)\"}")
    samples["pane.get"] = try rpc("pane.get", "{\"pane_id\":\"\(pid)\"}")
    samples["pane.read"] = try rpc("pane.read", "{\"pane_id\":\"\(pid)\",\"source\":\"visible\",\"lines\":5}")
    samples["error.unknown_method"] = try rpc("no.such.method")
    samples["error.not_found"] = try rpc("pane.get", "{\"pane_id\":\"w99:p99\"}")

    // Agent status events: a harmless cursor-agent turn in the fixture pane.
    let dir = "/tmp/nyatest/cursor-fx-\(Int(Date().timeIntervalSince1970))"
    try lab.sh("mkdir -p \(dir)")
    try lab.h("pane run \(pid) 'cd \(dir) && /root/.local/bin/cursor-agent'")
    // Startup is slow, see scenarioTUI. Answer trust, wait for the composer, run one harmless turn.
    let startDeadline = now() + 120
    while now() < startDeadline {
        let screen = try lab.visible(pid)
        if screen.contains("Trust this workspace") { try lab.h("pane send-keys \(pid) a") }
        if screen.contains("Plan, search") { break }
        Thread.sleep(forTimeInterval: 3)
    }
    samples["session.snapshot.agent_idle"] = try rpc("session.snapshot")
    try lab.h("pane send-text \(pid) 'Reply with exactly the word: nyatest. Do not run any tools.'")
    try lab.h("pane send-keys \(pid) enter")
    Thread.sleep(forTimeInterval: 2)
    samples["session.snapshot.agent_working"] = try rpc("session.snapshot")
    let turnDeadline = now() + 90
    while now() < turnDeadline {
        if try lab.paneInfo(pid).contains("\"agent_status\":\"done\"") { break }
        Thread.sleep(forTimeInterval: 2)
    }
    samples["session.snapshot"] = try rpc("session.snapshot")
    samples["agent.list"] = try rpc("agent.list")

    let c = try lab.control(pid, cols: 80, rows: 24)
    try c.wait(5) { !c.frames.isEmpty }
    try c.send("{\"type\":\"terminal.scroll\",\"direction\":\"up\",\"lines\":3}")
    try c.settle()
    c.channel.close()
    samples["workspace.close"] = try rpc("tab.close", "{\"tab_id\":\"\(wid):t2\"}")

    var eventLines: [String] = []
    while let line = try events.readLine(timeout: 0.5) { eventLines.append(String(decoding: line, as: UTF8.self)) }
    events.close()
    while let line = try paneEvents.readLine(timeout: 0.5) { eventLines.append(String(decoding: line, as: UTF8.self)) }
    paneEvents.close()
    let data = try JSONSerialization.data(withJSONObject: samples, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: URL(fileURLWithPath: "\(lab.outDir)/api-samples.json"))
    try (eventLines.joined(separator: "\n") + "\n").write(toFile: "\(lab.outDir)/events.ndjson", atomically: true, encoding: .utf8)
    say("samples=\(samples.count) events=\(eventLines.count)")
    for (k, v) in samples.sorted(by: { $0.key < $1.key }) where v.contains("\"error\"") { say("  error reply \(k): \(v.prefix(220))") }
}

func procCount(_ lab: Lab) throws -> String {
    try lab.sh("pgrep -f '[h]erdr --session nyatest terminal session' | wc -l").trimmingCharacters(in: .whitespacesAndNewlines)
}

func scrollInfo(_ lab: Lab, _ pane: String) throws -> String {
    let out = try lab.paneInfo(pane)
    guard let r = out.range(of: "\"scroll\":") else { return "?" }
    return String(out[r.upperBound...].prefix(70))
}

func scenarioLifecycle(_ lab: Lab) throws {
    say("baseline helper processes: \(try procCount(lab))")
    let pane = try lab.newWorkspace("life")
    say("new pane size: \(try scrollInfo(lab, pane))")

    // Observer on an idle pane: it never reads stdin, so what ends it?
    let o = try lab.observe(pane, cols: 90, rows: 33)
    try o.wait(5) { !o.frames.isEmpty }
    say("observer 90x33 only: pane \(try scrollInfo(lab, pane))")
    o.channel.close()
    Thread.sleep(forTimeInterval: 3)
    say("observe, channel closed, idle pane, after 3s: processes=\(try procCount(lab))")

    let c = try lab.control(pane, cols: 77, rows: 22)
    try c.wait(5) { !c.frames.isEmpty }
    say("control 77x22: pane \(try scrollInfo(lab, pane)), processes=\(try procCount(lab))")
    try c.input("echo tickle\r")
    try c.settle()
    Thread.sleep(forTimeInterval: 1)
    say("after pane output, stale observer gets SIGPIPE: processes=\(try procCount(lab))")
    c.channel.close()
    Thread.sleep(forTimeInterval: 2)
    say("control, channel closed: processes=\(try procCount(lab)) pane \(try scrollInfo(lab, pane))")

    // Hard network loss: socket vanishes with no SSH disconnect.
    let target = try SpikeTarget.fromEnvironment()
    let fd = try dialTCP(host: target.host, port: target.port)
    let other = try connectSession(fd: fd, target: target)
    let ch = try other.openExec("\(herdr) terminal session control \(pane) --cols 70 --rows 21")
    let dead = TermStream(label: "dead", channel: ch)
    try dead.wait(5) { !dead.frames.isEmpty }
    say("control on second connection: processes=\(try procCount(lab)) frames=\(dead.frames.count)")
    shutdown(fd, SHUT_RDWR)
    Thread.sleep(forTimeInterval: 3)
    say("3s after TCP shutdown: processes=\(try procCount(lab))")
    let again = try lab.control(pane, cols: 70, rows: 21, label: "retry")
    try again.wait(5) { !again.frames.isEmpty || again.ended }
    say("re-attach without takeover after drop: ended=\(again.ended) \(again.summary()) others=\(again.others)")
    // Two exec channels in the same pane, stale controller from a dead TCP connection is the real case:
    again.channel.close()
    say("final processes=\(try procCount(lab))")
    say("unreachable targets ignored; list: \(try lab.sh("pgrep -fa '[h]erdr --session nyatest terminal session' | cut -c1-90"))")
}

/// Frames hide the application's bracketed-paste mode. What reaches the pane on each path?
func scenarioPaste(_ lab: Lab) throws {
    let pane = try lab.newWorkspace("paste")
    let c = try lab.control(pane, cols: 100, rows: 30)
    try c.wait(5) { !c.frames.isEmpty }
    try c.settle()
    let lines: (String) throws -> String = { _ in try lab.visible(pane).split(separator: "\n").suffix(4).joined(separator: " | ") }
    try c.input("cat -v\r")
    try c.settle()
    try c.input("\u{1b}[200~one\u{1b}[201~\r")
    try c.settle()
    say("cat -v (mode off), terminal.input with brackets: \(try lines(""))")
    try lab.h("pane send-text \(pane) sendtext-api")
    try c.input("\r")
    try c.settle()
    say("cat -v, pane.send_text: \(try lines(""))")
    try c.input("\u{4}")
    try c.settle()
    // Same terminal with mode on: a program that enables 2004 and shows raw bytes.
    try lab.sh("""
    cat > /tmp/nyatest/bp.sh <<'S'
    printf '\\033[?2004h'; stty -echo -icanon; dd bs=1 count=30 2>/dev/null | od -c | head -3 > /tmp/nyatest/bp.out; stty sane; printf '\\033[?2004l'; echo bp-done
    S
    """)
    try c.input("bash /tmp/nyatest/bp.sh\r")
    try c.settle()
    try lab.h("pane send-text \(pane) sendtext-with-mode-on-xxxxxxxxxxxxx")
    try c.settle(0.6)
    say("mode on, pane.send_text raw bytes: \(try lab.sh("cat /tmp/nyatest/bp.out"))")
    c.channel.close()
}

/// Paste and mouse through a PTY `terminal attach`, against `terminal.input`, into a program
/// that shows raw bytes. `cat -v` never enables bracketed paste, so a mode-aware path strips brackets.
func scenarioAttachInput(_ lab: Lab) throws {
    let pane = try lab.newWorkspace("attachinput")
    let info = try JSONSerialization.jsonObject(with: Data(try lab.paneInfo(pane).utf8)) as? [String: Any]
    let terminal = ((info?["result"] as? [String: Any])?["pane"] as? [String: Any])?["terminal_id"] as? String ?? "?"
    let p = try lab.session.openExec("\(herdr) terminal attach \(terminal)", pty: (cols: 100, rows: 30))
    func pump(_ s: Double) throws { let e = now() + s; while now() < e { try p.drain(); _ = p.takeBuffered(); Thread.sleep(forTimeInterval: 0.02) } }
    let tail: () throws -> String = { try lab.visible(pane).split(separator: "\n").suffix(3).joined(separator: " | ") }
    try pump(0.8)
    try p.write("cat -v\r")
    try pump(0.4)
    try p.write("\u{1b}[200~paste-mode-off\u{1b}[201~\r")
    try pump(0.4)
    say("attach, cat -v, brackets written: \(try tail())")
    try p.write("\u{1b}[<0;5;5M\u{1b}[<0;5;5m\r")
    try pump(0.4)
    say("attach, cat -v, app mouse off, SGR click: \(try tail())")
    try p.write("\u{4}")
    try pump(0.3)
    try lab.sh("""
    cat > /tmp/nyatest/ms.sh <<'S'
    printf '\\033[?2004h\\033[?1000h\\033[?1006h'; stty -echo -icanon; dd bs=1 count=64 2>/dev/null | od -c > /tmp/nyatest/ms.out; stty sane; printf '\\033[?1000l\\033[?1006l\\033[?2004l'
    S
    """)
    try p.write("bash /tmp/nyatest/ms.sh\r")
    try pump(0.5)
    try p.write("\u{1b}[200~ok\u{1b}[201~")
    try pump(0.2)
    try p.write("\u{1b}[<0;5;5M\u{1b}[<0;5;5m")
    try pump(0.2)
    try p.write(String(repeating: "z", count: 64))
    try pump(0.5)
    say("attach, app modes on, raw bytes seen by app:\n\(try lab.sh("cat /tmp/nyatest/ms.out | head -8"))")
    p.close()

    // Same program through control's terminal.input and terminal.mouse.
    let c = try lab.control(pane, cols: 100, rows: 30)
    try c.wait(5) { !c.frames.isEmpty }
    try c.settle()
    try c.input("bash /tmp/nyatest/ms.sh\r")
    try c.settle()
    try c.send("{\"type\":\"terminal.mouse\",\"action\":\"down\",\"column\":4,\"row\":4}")
    try c.send("{\"type\":\"terminal.mouse\",\"action\":\"up\",\"column\":4,\"row\":4}")
    try c.input(String(repeating: "y", count: 64))
    try c.settle(0.5)
    say("control, terminal.mouse then 64 y:\n\(try lab.sh("cat /tmp/nyatest/ms.out | head -5")) stderr=\(String(decoding: c.channel.stderrText, as: UTF8.self).prefix(200))")
    c.channel.close()
}

/// Paste and mouse through control, with brackets in a message of their own.
func scenarioControlInput(_ lab: Lab) throws {
    let pane = try lab.newWorkspace("ctlinput")
    let c = try lab.control(pane, cols: 100, rows: 30)
    try c.wait(5) { !c.frames.isEmpty }
    try c.settle()
    let tail: () throws -> String = { try lab.visible(pane).split(separator: "\n").suffix(3).joined(separator: " | ") }
    try c.input("cat -v\r")
    try c.settle()
    try c.input("\u{1b}[200~alone-mode-off\u{1b}[201~")
    try c.settle(0.3)
    try c.input("\r")
    try c.settle(0.3)
    say("control, cat -v, brackets alone in one terminal.input: \(try tail())")
    try c.input("\u{1b}[200~with-trailing-cr\u{1b}[201~\r")
    try c.settle(0.3)
    say("control, cat -v, brackets plus trailing CR in one message: \(try tail())")
    try c.input("\u{1b}[200~multi\nline\u{1b}[201~")
    try c.settle(0.3)
    try c.input("\r")
    try c.settle(0.3)
    say("control, cat -v, multiline paste: \(try tail())")
    try c.input("\u{4}")
    try c.settle()
    try lab.sh("""
    rm -f /tmp/nyatest/ms.out; cat > /tmp/nyatest/ms.sh <<'S'
    printf '\\033[?2004h\\033[?1000h\\033[?1006h'; stty -echo -icanon; dd bs=1 count=48 2>/dev/null | od -c > /tmp/nyatest/ms.out; stty sane; printf '\\033[?1000l\\033[?1006l\\033[?2004l'
    S
    """)
    try c.input("bash /tmp/nyatest/ms.sh\r")
    try c.settle(0.5)
    try c.input("\u{1b}[200~ok\u{1b}[201~")
    try c.settle(0.2)
    try c.send("{\"type\":\"terminal.mouse\",\"action\":\"down\",\"column\":4,\"row\":4}")
    try c.send("{\"type\":\"terminal.mouse\",\"action\":\"up\",\"column\":4,\"row\":4}")
    try c.settle(0.2)
    try c.send("{\"type\":\"terminal.scroll\",\"direction\":\"up\",\"lines\":1,\"column\":2,\"row\":2}")
    try c.settle(0.2)
    try c.input(String(repeating: "y", count: 48))
    try c.settle(0.5)
    say("control, modes on, raw bytes seen by app:\n\(try lab.sh("cat /tmp/nyatest/ms.out | head -6"))stderr=\(String(decoding: c.channel.stderrText, as: UTF8.self).prefix(160))")
    c.channel.close()
}

func scenarioCursorProbe(_ lab: Lab) throws {
    let pane = try lab.newWorkspace("cursorprobe")
    let c = try lab.control(pane, cols: 110, rows: 32)
    try c.wait(5) { !c.frames.isEmpty }
    try c.settle()
    try c.input("cd /tmp/nyatest/cursor && /root/.local/bin/cursor-agent\r")
    for i in 0..<8 {
        try c.settle(2.5, max: 5)
        say("t\(i): \(c.summary()) screen: \(try lab.visible(pane).split(separator: "\n").suffix(6).joined(separator: " | ").prefix(300))")
    }
    say("server log tail: \(try lab.sh("tail -3 ~/.config/herdr/sessions/nyatest/herdr-server.log | cut -c1-200"))")
    try c.input("\u{3}")
    try c.settle(0.5)
    try c.input("\u{3}")
    try c.settle(0.5)
    c.channel.close()
}

/// Stops the nyatest server with live streams attached. Run this last.
func scenarioShutdown(_ lab: Lab) throws {
    let pane = try lab.newWorkspace("shutdown")
    let c = try lab.control(pane, cols: 80, rows: 24)
    let o = try lab.observe(pane, cols: 80, rows: 24)
    let home = try lab.sh("printf %s $HOME")
    let events = try lab.session.openStreamLocal("\(home)/.config/herdr/sessions/nyatest/herdr.sock")
    try events.write("{\"id\":\"s\",\"method\":\"events.subscribe\",\"params\":{\"subscriptions\":[{\"type\":\"workspace.closed\"}]}}\n")
    _ = try events.readLine(timeout: 5)
    try c.wait(5) { !c.frames.isEmpty }
    try o.wait(5) { !o.frames.isEmpty }
    say("stop: \(try lab.h("server stop").prefix(200))")
    try c.wait(8) { c.ended }
    try o.wait(8) { o.ended }
    say("control: ended=\(c.ended) exit=\(c.channel.exitStatus()) others=\(c.others) stderr=\(String(decoding: c.channel.stderrText, as: UTF8.self).prefix(200))")
    say("observe: ended=\(o.ended) exit=\(o.channel.exitStatus()) others=\(o.others)")
    let last = try events.readLine(timeout: 3)
    say("events channel: eof=\(events.isEOF) last=\(last.map { String(decoding: $0, as: UTF8.self).prefix(160) } ?? "nil")")
    events.close()
    say("ping after stop, channel open result: \((try? lab.session.openStreamLocal("\(home)/.config/herdr/sessions/nyatest/herdr.sock")) == nil ? "refused" : "opened")")
    c.channel.close(); o.channel.close()
}

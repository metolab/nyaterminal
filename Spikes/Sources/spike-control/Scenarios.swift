import Foundation
import SpikeSSH

func scenarioFirstFrame(_ lab: Lab) throws {
    let pane = try lab.newWorkspace("first")
    say("pane \(pane)")
    let t0 = now()
    let c = try lab.control(pane, cols: 100, rows: 30)
    try c.wait(5) { !c.frames.isEmpty }
    guard let first = c.frames.first else {
        say("NO FIRST FRAME within 5s; stderr=\(String(decoding: c.channel.stderrText, as: UTF8.self))")
        return
    }
    say(String(format: "first frame after %.0fms seq=%llu %dx%d full=%@ enc=%@ bytes=%d", (first.time - t0) * 1000, first.seq, first.width, first.height, "\(first.full)", first.encoding, first.bytes.count))
    say("first bytes: \(preview(first.text, 300))")
    try c.settle(1.0)
    say("idle pass: \(c.summary())")
    say("idle pass frames: \(c.frames.map { "\($0.seq)/\($0.full ? "F" : "i")/\($0.bytes.count)" })")
    say("stty via input:")
    try c.input("stty size\r")
    try c.settle()
    say(try lab.visible(pane).split(separator: "\n").suffix(3).joined(separator: " | "))
    say("after: \(c.summary())")
    say("pane get: \(try lab.paneInfo(pane).prefix(400))")
    try c.saveRecording(to: "\(lab.outDir)/first.ndjson")
    try c.send("{\"type\":\"terminal.release\"}")
    try c.wait(3) { c.ended }
    say("release: ended=\(c.ended) exit=\(c.channel.exitStatus()) others=\(c.others) stderr=\(String(decoding: c.channel.stderrText, as: UTF8.self))")
    c.channel.close()
}

func scenarioInput(_ lab: Lab) throws {
    let pane = try lab.newWorkspace("input")
    let c = try lab.control(pane, cols: 100, rows: 30)
    try c.wait(5) { !c.frames.isEmpty }
    try c.settle()
    // Keystroke to echo latency: one character each, measuring until the next frame.
    var lat: [Double] = []
    for i in 0..<50 {
        let before = c.frames.count
        let t0 = now()
        try c.input(String(UnicodeScalar(UInt8(97 + i % 26))))
        if try c.wait(3, until: { c.frames.count > before }) { lat.append(now() - t0) }
        try c.settle(0.05, max: 0.3)
    }
    say("keystroke to frame: \(percentiles(lat))")
    try c.input("\u{15}")
    try c.settle()
    // bytes form, control characters, multibyte, paste-like.
    let b64 = Data("printf 'bytes-ok-日本語\\n'\r".utf8).base64EncodedString()
    try c.send("{\"type\":\"terminal.input\",\"bytes\":\"\(b64)\"}")
    try c.settle()
    say("bytes input visible: \(try lab.visible(pane).contains("bytes-ok-日本語"))")
    let bulk = (0..<1250).map { _ in String(repeating: "x", count: 79) }.joined(separator: "\r")
    let t1 = now()
    try c.input("cat > /tmp/nyatest/bulk.txt\r\(bulk)\r\u{4}")
    try c.settle(1.0, max: 15)
    say(String(format: "100kB input: %.0fms, remote wc: %@", (now() - t1) * 1000, try lab.sh("wc -c /tmp/nyatest/bulk.txt")))
    // Malformed commands must not kill the stream.
    try c.send("{\"type\":\"terminal.nonsense\"}")
    try c.send("not json")
    try c.send("{\"type\":\"terminal.resize\",\"cols\":0,\"rows\":0}")
    try c.input("echo still-alive\r")
    try c.settle()
    say("after malformed: alive=\(!c.ended) visible=\(try lab.visible(pane).contains("still-alive")) stderr=\(String(decoding: c.channel.stderrText, as: UTF8.self).prefix(300))")
    c.channel.close()
}

func scenarioResize(_ lab: Lab) throws {
    let pane = try lab.newWorkspace("resize")
    let c = try lab.control(pane, cols: 100, rows: 30)
    try c.wait(5) { !c.frames.isEmpty }
    try c.settle()
    for (cols, rows) in [(80, 24), (132, 50), (40, 10), (100, 30)] {
        let start = c.frames.count
        let t0 = now()
        try c.resize(cols: cols, rows: rows)
        try c.wait(3) { c.frames.count > start }
        let first = c.frames.count > start ? String(format: "%.0fms", (c.frames[start].time - t0) * 1000) : "none"
        try c.settle(0.4)
        try c.input("clear; stty size\r")
        try c.settle(0.4)
        let size = try lab.visible(pane).split(separator: "\n").first { $0.contains(" ") && $0.allSatisfy { $0.isNumber || $0 == " " } } ?? "?"
        say("resize \(cols)x\(rows): firstFrame=\(first) \(c.summary(from: start)) firstIsFull=\(c.frames.count > start ? c.frames[start].full : false) stty=\(size)")
    }
    c.channel.close()
}

func scenarioScroll(_ lab: Lab) throws {
    let pane = try lab.newWorkspace("scroll")
    let c = try lab.control(pane, cols: 80, rows: 24)
    try c.wait(5) { !c.frames.isEmpty }
    try c.settle()
    try c.input("clear; seq 1 3000\r")
    try c.settle(0.5)
    say("after seq: \(c.summary())")
    say("visible tail: \(try lab.visible(pane).split(separator: "\n").suffix(2).joined(separator: "|"))")
    var start = c.frames.count
    let t0 = now()
    try c.send("{\"type\":\"terminal.scroll\",\"direction\":\"up\",\"lines\":10}")
    try c.wait(3) { c.frames.count > start }
    let ms = c.frames.count > start ? (c.frames[start].time - t0) * 1000 : -1
    try c.settle(0.3)
    say(String(format: "scroll up 10: firstFrame=%.0fms ", ms) + c.summary(from: start) + " firstIsFull=\(c.frames.count > start && c.frames[start].full)")
    if c.frames.count > start { say("  bytes: \(preview(c.frames[start].text, 240))") }
    say("  pane read visible tail: \(try lab.visible(pane).split(separator: "\n").suffix(2).joined(separator: "|"))")
    say("  pane scroll: \(try lab.paneInfo(pane).prefix(600))")
    start = c.frames.count
    try c.send("{\"type\":\"terminal.scroll\",\"direction\":\"up\",\"lines\":60000}")
    try c.settle(0.3)
    say("scroll to top: \(c.summary(from: start)) \(c.frames.last.map { preview($0.text, 120) } ?? "")")
    start = c.frames.count
    try c.send("{\"type\":\"terminal.scroll\",\"direction\":\"down\",\"lines\":60000}")
    try c.settle(0.3)
    say("scroll to bottom: \(c.summary(from: start))")
    start = c.frames.count
    try c.send("{\"type\":\"terminal.scroll\",\"direction\":\"up\",\"lines\":5}")
    try c.settle(0.3)
    let scrolled = c.frames.count
    try c.input("echo input-while-scrolled\r")
    try c.settle(0.5)
    say("input while scrolled: frames=\(c.summary(from: scrolled)) visibleHas=\(try lab.visible(pane).contains("input-while-scrolled"))")
    start = c.frames.count
    try c.send("{\"type\":\"terminal.scroll\",\"direction\":\"up\",\"lines\":24,\"source\":\"page_key\"}")
    try c.settle(0.3)
    say("page_key scroll in shell: \(c.summary(from: start))")
    // Alternate screen: wheel scroll should reach the app or be dropped.
    try c.send("{\"type\":\"terminal.scroll\",\"direction\":\"down\",\"lines\":60000}")
    try c.input("clear; seq 1 500 > /tmp/nyatest/s.txt; less /tmp/nyatest/s.txt\r")
    try c.settle(0.5)
    start = c.frames.count
    let before = try lab.visible(pane).split(separator: "\n").first ?? ""
    try c.send("{\"type\":\"terminal.scroll\",\"direction\":\"down\",\"lines\":3,\"column\":1,\"row\":1}")
    try c.settle(0.5)
    say("wheel in less (alt screen): \(c.summary(from: start)) top before=\(before) after=\(try lab.visible(pane).split(separator: "\n").first ?? "")")
    try c.input("q")
    try c.settle()
    try c.saveRecording(to: "\(lab.outDir)/scroll.ndjson")
    c.channel.close()
}

func scenarioTakeover(_ lab: Lab) throws {
    let pane = try lab.newWorkspace("takeover")
    let a = try lab.control(pane, cols: 100, rows: 30, label: "A")
    try a.wait(5) { !a.frames.isEmpty }
    try a.settle()
    let b = try lab.control(pane, cols: 90, rows: 25, label: "B-no-takeover")
    try b.wait(3) { b.ended || !b.frames.isEmpty }
    try b.settle(0.5, max: 2)
    say("second controller, no --takeover: ended=\(b.ended) exit=\(b.channel.exitStatus()) \(b.summary()) others=\(b.others) stderr=\(String(decoding: b.channel.stderrText, as: UTF8.self).prefix(300))")
    try a.pump(timeout: 0.2)
    say("  A still alive=\(!a.ended)")
    b.channel.close()
    let aBefore = a.frames.count
    let c = try lab.control(pane, cols: 90, rows: 25, takeover: true, label: "C-takeover")
    try c.wait(5) { !c.frames.isEmpty }
    try a.wait(3) { a.ended }
    try a.settle(0.3, max: 1)
    say("takeover: C \(c.summary()) firstFull=\(c.frames.first?.full ?? false)")
    say("  A after takeover: ended=\(a.ended) exit=\(a.channel.exitStatus()) newFrames=\(a.frames.count - aBefore) others=\(a.others) stderr=\(String(decoding: a.channel.stderrText, as: UTF8.self).prefix(300))")
    // Old controller's input must not reach the pane.
    try? a.input("echo from-old-controller\r")
    try c.input("echo from-new-controller\r")
    try c.settle()
    let v = try lab.visible(pane)
    say("  input routing: new=\(v.contains("from-new-controller\n") || v.contains("from-new-controller")) old=\(v.contains("from-old-controller"))")
    a.channel.close()
    c.channel.close()
}

func scenarioObserver(_ lab: Lab) throws {
    let pane = try lab.newWorkspace("observer")
    let o = try lab.observe(pane, cols: 120, rows: 40)
    try o.wait(5) { !o.frames.isEmpty }
    try o.settle()
    say("observer alone: \(o.summary()) paneSize: \(try lab.h("pane layout \(pane)").prefix(300))")
    let c = try lab.control(pane, cols: 80, rows: 24)
    try c.wait(5) { !c.frames.isEmpty }
    try c.input("clear; stty size\r")
    try c.settle(0.5)
    try o.settle(0.5)
    say("controller 80x24: control \(c.summary())")
    say("  observer \(o.summary()) last=\(o.frames.last.map { "\($0.width)x\($0.height) full=\($0.full)" } ?? "")")
    say("  pane visible: \(try lab.visible(pane).split(separator: "\n").prefix(3).joined(separator: "|"))")
    say("  observer last bytes: \(o.frames.last.map { preview($0.text, 200) } ?? "")")
    let mark = o.frames.count
    try c.resize(cols: 60, rows: 20)
    try c.settle(0.5)
    try o.settle(0.5)
    say("controller resize 60x20: observer \(o.summary(from: mark))")
    let o2 = try lab.observe(pane, cols: 200, rows: 60, label: "o2")
    try o2.wait(5) { !o2.frames.isEmpty }
    try c.pump(timeout: 0.2)
    say("second observer asks 200x60 while controlled: \(o2.summary())")
    try c.input("clear; stty size\r")
    try c.settle(0.4)
    say("  pane stty after second observer: \(try lab.visible(pane).split(separator: "\n").prefix(2).joined(separator: "|"))")
    // Observer while it is the only client after controller detaches.
    c.channel.close()
    Thread.sleep(forTimeInterval: 0.5)
    try o.settle(0.5)
    try o2.settle(0.5)
    say("controller gone: o=\(o.frames.last.map { "\($0.width)x\($0.height)" } ?? "") o2=\(o2.frames.last.map { "\($0.width)x\($0.height)" } ?? "")")
    say("  observe stdin input is ignored? sending:")
    try? o.input("echo observer-input\r")
    try o.settle(0.4)
    say("  visible has observer-input: \(try lab.visible(pane).contains("observer-input"))")
    
    o.channel.close()
    o2.channel.close()
    Thread.sleep(forTimeInterval: 1)
    
}

func scenarioClosed(_ lab: Lab) throws {
    // Invalid target.
    let bad = try lab.control("w99:p99", cols: 80, rows: 24, label: "bad")
    try bad.wait(4) { bad.ended }
    say("invalid target: ended=\(bad.ended) exit=\(bad.channel.exitStatus()) \(bad.summary()) others=\(bad.others) stderr=\(String(decoding: bad.channel.stderrText, as: UTF8.self).prefix(300))")
    bad.channel.close()
    // Pane closes while controlled.
    let p1 = try lab.newWorkspace("closed1")
    let a = try lab.control(p1, cols: 80, rows: 24)
    let o = try lab.observe(p1, cols: 80, rows: 24)
    try a.wait(5) { !a.frames.isEmpty }
    try o.wait(5) { !o.frames.isEmpty }
    try lab.h("pane close \(p1)")
    try a.wait(5) { a.ended }
    try o.wait(5) { o.ended }
    say("pane closed: control ended=\(a.ended) exit=\(a.channel.exitStatus()) others=\(a.others) stderr=\(String(decoding: a.channel.stderrText, as: UTF8.self).prefix(200))")
    say("  observe ended=\(o.ended) exit=\(o.channel.exitStatus()) others=\(o.others)")
    a.channel.close(); o.channel.close()
    // Shell exits in the pane.
    let p2 = try lab.newWorkspace("closed2")
    let b = try lab.control(p2, cols: 80, rows: 24)
    try b.wait(5) { !b.frames.isEmpty }
    try b.settle()
    try b.input("exit\r")
    try b.wait(5) { b.ended }
    try b.settle(0.3, max: 1)
    say("shell exit: ended=\(b.ended) exit=\(b.channel.exitStatus()) others=\(b.others) stderr=\(String(decoding: b.channel.stderrText, as: UTF8.self).prefix(200)) panes: \(try lab.h("pane list").prefix(200))")
    b.channel.close()
    // Control channel closed abruptly with no release.
    let p3 = try lab.newWorkspace("closed3")
    let d = try lab.control(p3, cols: 80, rows: 24)
    try d.wait(5) { !d.frames.isEmpty }
    d.channel.close()
    Thread.sleep(forTimeInterval: 1)
    let e = try lab.control(p3, cols: 80, rows: 24, label: "after-abrupt")
    try e.wait(5) { !e.frames.isEmpty || e.ended }
    say("re-control after abrupt close, no takeover: ended=\(e.ended) \(e.summary()) stderr=\(String(decoding: e.channel.stderrText, as: UTF8.self).prefix(200))")
    
    // TCP drop with no SSH close is covered by a separate client in the report; server stop is last.
    e.channel.close()
}

func scenarioFlood(_ lab: Lab) throws {
    let pane = try lab.newWorkspace("flood")
    let c = try lab.control(pane, cols: 100, rows: 30)
    try c.wait(5) { !c.frames.isEmpty }
    try c.settle()
    var start = c.frames.count
    let t0 = now()
    try c.input("seq 1 300000; echo flood-done\r")
    try c.wait(30) { c.frames.last.map { $0.text.contains("flood-done") } ?? false }
    let dt = now() - t0
    try c.settle()
    let f = c.frames[start...]
    say(String(format: "seq 300000: %.1fs, ", dt) + c.summary(from: start) + " maxFrame=\(f.map(\.bytes.count).max() ?? 0)b fullCount=\(f.filter(\.full).count)")
    // Stall the reader, as a backgrounded or slow client would.
    start = c.frames.count
    try c.input("clear; for i in $(seq 1 150); do seq 1 2000; echo tick-$i; sleep 0.02; done; echo stall-done\r")
    Thread.sleep(forTimeInterval: 8)
    let resume = now()
    try c.wait(30) { c.frames.last.map { $0.text.contains("stall-done") } ?? false }
    try c.settle()
    let g = c.frames[start...]
    let seqs = g.map(\.seq)
    let gaps = zip(seqs, seqs.dropFirst()).filter { $1 != $0 + 1 }.count
    say(String(format: "after 8s stall: drained in %.1fs, ", now() - resume) + c.summary(from: start) + " seqGaps=\(gaps) fulls=\(g.filter(\.full).count)")
    say("  visible tail: \(try lab.visible(pane).split(separator: "\n").suffix(2).joined(separator: "|"))")
    try c.saveRecording(to: "\(lab.outDir)/flood.ndjson")
    c.channel.close()
}

func scenarioSplit(_ lab: Lab) throws {
    let p1 = try lab.newWorkspace("split")
    let split = try lab.h("pane split \(p1) --direction right")
    say("split: \(split.prefix(300))")
    let obj = try JSONSerialization.jsonObject(with: Data(split.utf8)) as? [String: Any]
    let p2 = ((obj?["result"] as? [String: Any])?["pane"] as? [String: Any])?["pane_id"] as? String ?? "?"
    let a = try lab.control(p1, cols: 70, rows: 40)
    let b = try lab.control(p2, cols: 50, rows: 20, label: "b")
    try a.wait(5) { !a.frames.isEmpty }
    try b.wait(5) { !b.frames.isEmpty }
    try a.input("clear; stty size\r")
    try b.input("clear; stty size\r")
    try a.settle(); try b.settle()
    say("p1 \(a.summary()) stty=\(try lab.visible(p1).split(separator: "\n").prefix(2).joined(separator: "|"))")
    say("p2 \(b.summary()) stty=\(try lab.visible(p2).split(separator: "\n").prefix(2).joined(separator: "|"))")
    say("layout export: \(try lab.h("api snapshot").prefix(0))")
    a.channel.close(); b.channel.close()
}

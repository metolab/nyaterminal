import Foundation
import SpikeSSH

// Spike (b): direct-streamlocal vs exec of `herdr remote-api-bridge`.
// Usage: NYA_E2E_* set; spike-rpc [count]. Only ever talks to session `nyatest`.

let herdrPath = ProcessInfo.processInfo.environment["NYA_HERDR"] ?? "/root/.local/bin/herdr"
let herdr = "\(herdrPath) --session nyatest"
let count = CommandLine.arguments.dropFirst().first.flatMap(Int.init) ?? 100
let target = try SpikeTarget.fromEnvironment()
let session = try connectSession(fd: try dialTCP(host: target.host, port: target.port), target: target)
let homeChannel = try session.openExec("printf %s \"$HOME\"")
let home = String(decoding: try homeChannel.readAll(timeout: 5), as: UTF8.self)
homeChannel.close()
let socketPath = "\(home)/.config/herdr/sessions/nyatest/herdr.sock"

func ping(_ id: Int) -> String { "{\"id\":\"p\(id)\",\"method\":\"ping\",\"params\":{}}\n" }

func isPong(_ line: Data?, id: Int) -> Bool {
    guard let line, let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return false }
    return obj["id"] as? String == "p\(id)" && obj["result"] != nil
}

func run(_ label: String, _ body: (Int) throws -> Void) {
    var latencies: [Double] = []
    var failures: [String] = []
    let start = now()
    for i in 0..<count {
        let t0 = now()
        do { try body(i); latencies.append(now() - t0) } catch { failures.append("\(i): \(error)") }
    }
    print("\(label): ok=\(latencies.count) fail=\(failures.count) wall=\(String(format: "%.1f", now() - start))s \(percentiles(latencies))")
    failures.prefix(5).forEach { print("  failure \($0)") }
}

run("streamlocal, one channel per ping") { i in
    let ch = try session.openStreamLocal(socketPath)
    defer { ch.close() }
    try ch.write(ping(i))
    let line = try ch.readLine(timeout: 5)
    guard isPong(line, id: i) else { throw SpikeError("bad reply \(line.map { String(decoding: $0, as: UTF8.self) } ?? "nil")") }
}

run("exec bridge, one process per ping") { i in
    let ch = try session.openExec("\(herdr) remote-api-bridge")
    defer { ch.close() }
    try ch.write(ping(i))
    let line = try ch.readLine(timeout: 5)
    guard isPong(line, id: i) else {
        throw SpikeError("bad reply \(line.map { String(decoding: $0, as: UTF8.self) } ?? "nil") stderr=\(String(decoding: ch.stderrText, as: UTF8.self))")
    }
}

// Where the time goes, per phase.
func phases(_ label: String, _ open: () throws -> SSHChannel) {
    var opened: [Double] = [], replied: [Double] = [], closed: [Double] = []
    for i in 0..<min(count, 30) {
        do {
            let t0 = now()
            let ch = try open()
            let t1 = now()
            try ch.write(ping(i))
            _ = try ch.readLine(timeout: 5)
            let t2 = now()
            ch.close()
            let t3 = now()
            opened.append(t1 - t0); replied.append(t2 - t1); closed.append(t3 - t2)
        } catch { print("  phase failure: \(error)") }
    }
    print("\(label) phases\n  open  \(percentiles(opened))\n  reply \(percentiles(replied))\n  close \(percentiles(closed))")
}
phases("streamlocal") { try session.openStreamLocal(socketPath) }
phases("exec bridge") { try session.openExec("\(herdr) remote-api-bridge") }

// Second request on one connection.
func secondRequest(_ label: String, _ open: () throws -> SSHChannel) throws {
    let ch = try open()
    defer { ch.close() }
    try ch.write(ping(1))
    let first = try ch.readLine(timeout: 5)
    let eofAfterFirst = ch.isEOF
    try? ch.write(ping(2))
    let second = try? ch.readLine(timeout: 3)
    print("\(label): first=\(isPong(first, id: 1)) second=\(isPong(second ?? nil, id: 2)) eofAfterFirst=\(eofAfterFirst) eofNow=\(ch.isEOF) exit=\(ch.exitStatus())")
}
try secondRequest("streamlocal, second request on same channel") { try session.openStreamLocal(socketPath) }
try secondRequest("exec bridge, second request in same process") { try session.openExec("\(herdr) remote-api-bridge") }

// Pipelined batch into one bridge process.
do {
    let ch = try session.openExec("\(herdr) remote-api-bridge")
    try ch.write((10..<15).map(ping).joined())
    var replies = 0
    while let line = try ch.readLine(timeout: 2), !line.isEmpty { replies += 1 }
    print("exec bridge, 5 pipelined requests in one write: replies=\(replies)")
    ch.close()
}

// Path handling.
for path in [".config/herdr/sessions/nyatest/herdr.sock", "~/.config/herdr/sessions/nyatest/herdr.sock", "/nonexistent/herdr.sock"] {
    do {
        let ch = try session.openStreamLocal(path)
        try ch.write(ping(0))
        let reply = try ch.readLine(timeout: 3)
        print("streamlocal path \"\(path)\": opened, reply=\(isPong(reply, id: 0)) eof=\(ch.isEOF)")
        ch.close()
    } catch { print("streamlocal path \"\(path)\": \(error)") }
}

// Bridge against a session that is not running, and a missing binary: what the app will see.
do {
    let ch = try session.openExec("\(herdrPath) --session nya-no-such-session remote-api-bridge")
    try ch.write(ping(0))
    let out = try ch.readAll(timeout: 5)
    print("bridge, session not running: stdout=\(out.count)b stderr=\"\(String(decoding: ch.stderrText, as: UTF8.self).prefix(200))\" eof=\(ch.isEOF) exit=\(ch.exitStatus())")
    ch.close()
    let ch2 = try session.openExec("herdr-does-not-exist remote-api-bridge")
    _ = try ch2.readAll(timeout: 5)
    print("missing binary: stderr=\"\(String(decoding: ch2.stderrText, as: UTF8.self).prefix(120))\" exit=\(ch2.exitStatus())")
    ch2.close()
}

// Multiplexing: a subscription stays open while RPCs run on the same SSH session.
do {
    let events = try session.openStreamLocal(socketPath)
    try events.write("{\"id\":\"sub\",\"method\":\"events.subscribe\",\"params\":{\"subscriptions\":[{\"type\":\"workspace.created\"},{\"type\":\"workspace.closed\"}]}}\n")
    let ack = try events.readLine(timeout: 5)
    print("subscribe ack: \(ack.map { String(decoding: $0, as: UTF8.self) } ?? "nil")")
    func rpc(_ body: String) throws -> Data? {
        let ch = try session.openStreamLocal(socketPath)
        defer { ch.close() }
        try ch.write(body + "\n")
        return try ch.readLine(timeout: 5)
    }
    let created = try rpc("{\"id\":\"c\",\"method\":\"workspace.create\",\"params\":{\"cwd\":\"/tmp/nyatest\",\"label\":\"rpc-spike\"}}")
    let createdObj = created.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    let result = createdObj?["result"] as? [String: Any]
    let workspace = result?["workspace"] as? [String: Any]
    let id = workspace?["workspace_id"] as? String ?? "?"
    print("created workspace \(id)")
    let event = try events.readLine(timeout: 5)
    print("event while multiplexed: \(event.map { String(decoding: $0, as: UTF8.self).prefix(160) } ?? "nil")")
    _ = try rpc("{\"id\":\"x\",\"method\":\"workspace.close\",\"params\":{\"workspace_id\":\"\(id)\"}}")
    let closed = try events.readLine(timeout: 5)
    print("event while multiplexed: \(closed.map { String(decoding: $0, as: UTF8.self).prefix(160) } ?? "nil")")
    events.close()
}
print("keepalive next interval: \(try session.sendKeepalive())")

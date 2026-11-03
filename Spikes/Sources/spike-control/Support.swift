import Foundation
import SpikeSSH

// Helpers for spike (c). All commands go through `herdr --session <SESSION>`.

let herdrPath = ProcessInfo.processInfo.environment["NYA_HERDR"] ?? "/root/.local/bin/herdr"
let herdr = "\(herdrPath) --session nyatest"

struct Frame {
    let time: Double
    let seq: UInt64
    let width: Int
    let height: Int
    let full: Bool
    let encoding: String
    let bytes: Data
    var text: String { String(decoding: bytes, as: UTF8.self) }
}

final class TermStream {
    let label: String
    let channel: SSHChannel
    var frames: [Frame] = []
    var others: [String] = []
    var raw: [String] = []
    var ended = false

    init(label: String, channel: SSHChannel) {
        self.label = label
        self.channel = channel
    }

    /// Reads every complete line currently available, returns count of new frames.
    @discardableResult func pump(timeout: Double = 0) throws -> Int {
        var added = 0
        while true {
            guard let line = try channel.readLine(timeout: added > 0 ? 0 : timeout) else {
                if channel.isEOF { ended = true }
                return added
            }
            let text = String(decoding: line, as: UTF8.self)
            raw.append(text)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                others.append("unparsed: \(text.prefix(120))")
                continue
            }
            if obj["type"] as? String == "terminal.frame", let b64 = obj["bytes"] as? String, let bytes = Data(base64Encoded: b64) {
                frames.append(Frame(time: now(), seq: (obj["seq"] as? NSNumber)?.uint64Value ?? 0,
                                    width: obj["width"] as? Int ?? 0, height: obj["height"] as? Int ?? 0,
                                    full: obj["full"] as? Bool ?? false, encoding: obj["encoding"] as? String ?? "?",
                                    bytes: bytes))
                added += 1
            } else {
                others.append(text)
            }
        }
    }

    func send(_ json: String) throws { try channel.write(json + "\n") }
    func input(_ text: String) throws {
        let data = try JSONSerialization.data(withJSONObject: ["type": "terminal.input", "text": text])
        try channel.write(data + Data([10]))
    }
    func resize(cols: Int, rows: Int) throws { try send("{\"type\":\"terminal.resize\",\"cols\":\(cols),\"rows\":\(rows)}") }

    /// Pumps until the condition or deadline. Returns true if met.
    @discardableResult func wait(_ timeout: Double, until condition: () -> Bool) throws -> Bool {
        let deadline = now() + timeout
        while now() < deadline {
            if condition() { return true }
            try pump(timeout: min(0.05, max(0.001, deadline - now())))
            if ended { return condition() }
        }
        return condition()
    }

    func settle(_ quiet: Double = 0.4, max maxWait: Double = 5) throws {
        let deadline = now() + maxWait
        var last = now()
        while now() < deadline, now() - last < quiet {
            if try pump(timeout: 0.05) > 0 { last = now() }
            if ended { return }
        }
    }

    func summary(from start: Int = 0) -> String {
        let f = frames[min(start, frames.count)...]
        let fulls = f.filter(\.full).count
        let sizes = Set(f.map { "\($0.width)x\($0.height)" }).sorted().joined(separator: ",")
        let total = f.reduce(0) { $0 + $1.bytes.count }
        let seqs = f.map(\.seq)
        return "frames=\(f.count) full=\(fulls) sizes=[\(sizes)] bytes=\(total) seq=\(seqs.first ?? 0)..\(seqs.last ?? 0)"
    }

    /// Writes a replay file: one JSON record per received line, with arrival time.
    func saveRecording(to path: String) throws {
        try (raw.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    }
}

final class Lab {
    let session: SSHSession
    let outDir: String

    init() throws {
        let target = try SpikeTarget.fromEnvironment()
        session = try connectSession(fd: try dialTCP(host: target.host, port: target.port), target: target)
        outDir = ProcessInfo.processInfo.environment["NYA_SPIKE_OUT"] ?? "/tmp/nya-spike"
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    }

    @discardableResult func sh(_ command: String, timeout: Double = 15) throws -> String {
        let ch = try session.openExec(command)
        defer { ch.close() }
        let out = try ch.readAll(timeout: timeout)
        return String(decoding: out + ch.stderrText, as: UTF8.self)
    }

    /// Runs a herdr CLI subcommand on session nyatest.
    @discardableResult func h(_ args: String, timeout: Double = 15) throws -> String { try sh("\(herdr) \(args)", timeout: timeout) }

    func control(_ target: String, cols: Int, rows: Int, takeover: Bool = false, label: String = "control") throws -> TermStream {
        let flag = takeover ? " --takeover" : ""
        let ch = try session.openExec("\(herdr) terminal session control \(target)\(flag) --cols \(cols) --rows \(rows)")
        return TermStream(label: label, channel: ch)
    }

    func observe(_ target: String, cols: Int, rows: Int, label: String = "observe") throws -> TermStream {
        let ch = try session.openExec("\(herdr) terminal session observe \(target) --cols \(cols) --rows \(rows)")
        return TermStream(label: label, channel: ch)
    }

    /// Creates a workspace and returns its root pane id.
    func newWorkspace(_ label: String) throws -> String {
        let out = try h("workspace create --cwd /tmp/nyatest --label \(label)")
        guard let obj = try JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any],
              let result = obj["result"] as? [String: Any],
              let root = result["root_pane"] as? [String: Any] ?? result["pane"] as? [String: Any],
              let id = root["pane_id"] as? String
        else { throw SpikeError("no pane id in: \(out.prefix(400))") }
        return id
    }

    func visible(_ pane: String) throws -> String { try h("pane read \(pane) --source visible") }
    func paneInfo(_ pane: String) throws -> String { try h("pane get \(pane)") }
    func save(_ name: String, _ text: String) throws { try text.write(toFile: "\(outDir)/\(name)", atomically: true, encoding: .utf8) }
}

func say(_ s: String) { print(s); fflush(stdout) }

func preview(_ s: String, _ n: Int = 200) -> String {
    let e = s.unicodeScalars.prefix(n).map { c -> String in
        if c == "\u{1b}" { return "\\e" }
        if c.value < 32 { return String(format: "\\x%02x", c.value) }
        return String(c)
    }.joined()
    return e
}

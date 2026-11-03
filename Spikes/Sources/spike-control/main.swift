import Foundation
import SpikeSSH

// Spike (c): `terminal session control`. Usage: NYA_E2E_* set, spike-control <scenario>...
// Only ever operates on the isolated herdr session `nyatest`.

let lab = try Lab()
say("server: \(try lab.h("status server").split(separator: "\n").prefix(2).joined(separator: " "))")
let scenarios: [String: (Lab) throws -> Void] = [
    "first": scenarioFirstFrame, "input": scenarioInput, "resize": scenarioResize,
    "scroll": scenarioScroll, "takeover": scenarioTakeover, "observer": scenarioObserver,
    "closed": scenarioClosed, "flood": scenarioFlood, "split": scenarioSplit,
    "tui": scenarioTUI, "shutdown": scenarioShutdown, "cursorprobe": scenarioCursorProbe, "controlinput": scenarioControlInput, "attachinput": scenarioAttachInput, "paste": scenarioPaste, "modes": scenarioModes, "maxsessions": scenarioMaxSessions, "tuiclient": scenarioTuiClient, "lifecycle": scenarioLifecycle, "snapshot": scenarioSnapshot,
]
for name in CommandLine.arguments.dropFirst() {
    guard let run = scenarios[name] else { say("unknown \(name)"); continue }
    say("\n=== \(name)")
    do { try run(lab) } catch { say("SCENARIO FAILED \(name): \(error)") }
}

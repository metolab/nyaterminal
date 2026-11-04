#if DEBUG
import Foundation

/// Rows dragged as a person drags them: pressed, moved over the list a few points at a time, and let go, through the events AppKit
/// would send. The list's own move once did nothing for a pointer while a test that called the model passed.
extension AutomationRun {
    /// Drags the row reported as `row` to just above the middle of the row reported as `target`, or just below it, and checks the
    /// line shows where it will go before letting go.
    func drag(row: String, onto target: String, below: Bool) async throws {
        let frames = graph.frameRecorder.frames
        let from = try unwrap(frames[row], "where \(row) is")
        let over = try unwrap(frames[target], "where \(target) is")
        let window = try unwrap(graph.frameRecorder.windowNumber(of: row), "the window \(row) is in")
        // AppKit's window coordinates go up: above a row's middle is before it, below it after.
        let shift = over.height * 0.3
        let point = CGPoint(x: over.midX, y: below ? over.midY - shift : over.midY + shift)
        var line: CGRect?
        await surface.drag(from: CGPoint(x: from.midX, y: from.midY), to: point, inWindow: window) {
            try? await self.settle(.milliseconds(150))
            line = self.graph.frameRecorder.frames["reorder.line"]
        }
        let shown = try unwrap(line, "a line shows where \(row) will go")
        if below {
            try require(shown.midY < over.midY, "the line is under \(target) (\(shown.midY), its middle \(over.midY))")
        } else {
            try require(abs(shown.midY - over.maxY) < 8, "the line is over \(target) (\(shown.midY), top \(over.maxY))")
        }
        try await settle(.milliseconds(300))
        try require(graph.frameRecorder.frames["reorder.line"] == nil, "and goes once \(row) is let go")
    }

    /// Drags the row reported as `row` level with the top of `target` but `aside` points to the right, out of the list, and lets go.
    func drag(row: String, levelWith target: String, aside: CGFloat) async throws {
        let frames = graph.frameRecorder.frames
        let from = try unwrap(frames[row], "where \(row) is")
        let over = try unwrap(frames[target], "where \(target) is")
        let window = try unwrap(graph.frameRecorder.windowNumber(of: row), "the window \(row) is in")
        let point = CGPoint(x: over.maxX + aside, y: over.midY + over.height * 0.3)
        var line: CGRect?
        await surface.drag(from: CGPoint(x: from.midX, y: from.midY), to: point, inWindow: window) {
            try? await self.settle(.milliseconds(150))
            line = self.graph.frameRecorder.frames["reorder.line"]
        }
        try require(line == nil, "no line while \(row) is out of the list")
    }

    /// A press and a release where they were: a click, which chooses the row and drags nothing.
    func click(row: String) async throws {
        let frame = try unwrap(graph.frameRecorder.frames[row], "where \(row) is")
        let window = try unwrap(graph.frameRecorder.windowNumber(of: row), "the window \(row) is in")
        let point = CGPoint(x: frame.midX, y: frame.midY)
        await surface.drag(from: point, to: point, inWindow: window) {}
    }
}
#endif
